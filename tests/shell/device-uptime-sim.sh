#!/system/bin/sh
# 真机 mksh 32 位溢出复验（1.8.14）：在真机自带的 /system/bin/sh（mksh）上跑真实 fpsd.sh 的模拟框架，
# 分别用"开机 1000 秒"和"开机 3000000 秒（约 34.7 天）"两种时钟各跑 12 拍，检查是否照常出读数。
# 1.8.13 及更早版本在 3000000s 下会 0 行产出（秒数*1000 溢出成负数，prevt>0 恒假）；1.8.14 起两种时钟都出数。
#
# 用法（在手机上）：sh device-uptime-sim.sh <脚本目录>
#   <脚本目录> 需含 fpsd.sh 与 timestats_select.awk / top_activity.awk / hist_stats.awk；
#   由 tools/verify-uptime-sim.ps1 推到 /data/local/tmp/fps-uptime-sim/src 后调用。
# 退出码：0 通过；1 至少一项不通过。
base=/data/local/tmp/fps-uptime-sim
root=${1:-$base/src}
tmp=$base/run
rm -rf "$tmp"; mkdir -p "$tmp"
rc=0

# ---------- 假环境（与 tests/shell/run.sh 的 sim 框架同源，只保留本检查需要的分支） ----------
mk_zone() {
    mkdir -p "$s/thermal/$1"
    printf '%s' "$2" > "$s/thermal/$1/type"
    printf '%s' "$3" > "$s/thermal/$1/temp"
}

sim_setup() {
    s=$tmp/sim_$1
    rm -rf "$s"; mkdir -p "$s/bin" "$s/dlt" "$s/sdcard/Download"
    mk_zone thermal_zone0 battery 27900
    cp "$root"/scripts/timestats_select.awk "$root"/scripts/top_activity.awk \
       "$root"/scripts/hist_stats.awk "$s/dlt/" 2>/dev/null || \
    cp "$root"/timestats_select.awk "$root"/top_activity.awk \
       "$root"/hist_stats.awk "$s/dlt/"
    sed -e "s#/data/local/tmp#$s/dlt#g" -e "s#/sdcard#$s/sdcard#g" \
        -e "s#/proc/uptime#$s/clock_s#g" "$root/fpsd.sh" > "$s/fpsd.sh"
    mkdir -p "$s/proc"
    sed -i "s|^PROC_ROOT=.*|PROC_ROOT=$s/proc|" "$s/fpsd.sh"

    cat > "$s/bin/timeout" <<'FAKE'
#!/bin/sh
shift
exec "$@"
FAKE
    cat > "$s/bin/pidof" <<'FAKE'
#!/bin/sh
[ -n "$1" ] && echo 999999
FAKE
    chmod +x "$s/bin/pidof"
    cat > "$s/bin/sleep" <<'FAKE'
#!/bin/sh
n=$(cat "$SIMROOT/n" 2>/dev/null || echo 0); n=$((n + 1)); echo "$n" > "$SIMROOT/n"
d=$1
echo "$d" >> "$SIMROOT/sleep_d"
printf '%.3f' "$(awk -v c="$(cat "$SIMROOT/clock_s")" -v d="$d" 'BEGIN { print c + d }')" \
    > "$SIMROOT/clock_s"
[ "$n" -ge "${LIMIT:-30}" ] && kill -TERM "$PPID" 2>/dev/null
exit 0
FAKE
    cat > "$s/bin/dumpsys" <<'FAKE'
#!/bin/sh
echo "$*" >> "$SIMROOT/dumpsys_calls"
now=$(awk '{ printf "%.0f", $1 * 1000 }' "$SIMROOT/clock_s")
if [ "$1" = "SurfaceFlinger" ]; then
    case "$*" in
        *-enable*) : > "$SIMROOT/ts_on"; exit 0 ;;
        *-disable*) rm -f "$SIMROOT/ts_on"; exit 0 ;;
        *-clear*) exit 0 ;;
        *-dump*) [ -f "$SIMROOT/ts_on" ] || exit 0 ;;
    esac
    case "$*" in
        *-dump*)
            f=$(cat "$SIMROOT/frames" 2>/dev/null || echo 0)
            f=$((f + 110)); echo "$f" > "$SIMROOT/frames"
            cat <<SNAP
displayRefreshRate = 120 fps
layerName = bb12000 SurfaceView[com.tencent.tmgp.dfm/com.epicgames.ue4.GameActivity](BLAST)#4002
totalFrames = $f
droppedFrames = 0
averageFPS = 120.000
present2present histogram is as below:
16ms=$f 33ms=0
desired2present histogram is as below:
20ms=$f 40ms=0
SNAP
            ;;
    esac
    exit 0
fi
if [ "$1" = "battery" ]; then
    echo "Current Battery Service state:"
    echo "  temperature: 279"
    exit 0
fi
if [ "$1" = "activity" ]; then
    echo "      topResumedActivity=ActivityRecord{2e1b7c3 u0 com.tencent.tmgp.dfm/com.epicgames.ue4.GameActivity t123}"
    exit 0
fi
FAKE
    chmod +x "$s/bin/timeout" "$s/bin/sleep" "$s/bin/dumpsys"
}

# $1 名字，$2 模拟时钟起点（秒），$3 跑多少拍
sim_run() {
    printf '%s' "$2" > "$s/clock_s"
    echo 0 > "$s/frames"
    ( cd "$s" && SIMROOT="$s" LEAVE_AT="-" FREEZE_AT=900000000 LIMIT="${3:-12}" SWITCH_AT="-" \
        GAME_PKG="com.tencent.tmgp.dfm" RETURN_AT="-" SLOW_AT="-" \
        TEMP_ROOT="$s/thermal" PATH="$s/bin:$PATH" sh ./fpsd.sh >/dev/null 2>&1 ) 2>/dev/null
    sim_csv=$(ls "$s"/sdcard/Download/DFM-FPS/*.csv 2>/dev/null | head -n 1)
}

# 断言：CSV 里有 >=5 条 ok 读数、浮层读数正常、且 CSV 是十二列
check_case() {
    name=$1; start=$2
    sim_setup "$name"
    sim_run "$name" "$start" 12
    ok=$(grep -c ',ok,' "$sim_csv" 2>/dev/null); ok=${ok:-0}
    fps=$(cat "$s/dlt/fps.txt" 2>/dev/null)
    fpsok=$(printf '%s\n' "$fps" | awk '{ print ($1 ~ /^(110|120)$/ && $2==120 && $3==16 && $4=="0.0" && $5==27 && $6=="BAT") ? "ok" : "bad" }')
    cols=$(awk -F, 'NR>1{print NF}' "$sim_csv" 2>/dev/null | sort -u | tr -d ' \n')
    mono=$(awk -F, 'NR>1 && $5=="ok"{print $11}' "$sim_csv" 2>/dev/null | head -n 1)
    echo "== $name: uptime ${start}s =="
    echo "ok_rows=$ok cols=[$cols] fps=[$fps] first_mono_ms=[$mono]"
    if [ "$ok" -ge 5 ] && [ "$cols" = "12" ] && [ "$fpsok" = "ok" ]; then
        echo "PASS  $name"
    else
        echo "FAIL  $name"
        echo "--- fpsd.log tail ---"; tail -n 6 "$s/dlt/fpsd.log" 2>/dev/null
        rc=1
    fi
}

check_case up1000 1000.000
check_case up3000000 3000000.000
rm -rf "$tmp"
[ "$rc" = "0" ] && echo "RESULT: all passed" || echo "RESULT: failed"
exit $rc