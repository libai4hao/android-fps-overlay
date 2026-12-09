#!/usr/bin/env bash
# 采集侧单元测试：只依赖 awk 与 sh，不需要手机。
#
#   bash tests/shell/run.sh
#
# 覆盖三个解析器（scripts/timestats.awk、select_layer.awk、fps_delta.awk）、前台 Activity
# 解析（scripts/top_activity.awk），以及两个 shell 脚本的语法与换行（CRLF 会让
# #!/system/bin/sh 失效）。

set -u

here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
parse="$root/scripts/timestats.awk"
sel="$root/scripts/select_layer.awk"
fpsawk="$root/scripts/fps_delta.awk"
actawk="$root/scripts/top_activity.awk"
fixtures="$root/tests/fixtures"

pass=0
fail=0

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

eq() {
    name=$1
    expected=$2
    actual=$3
    if [ "$expected" = "$actual" ]; then
        pass=$((pass + 1))
        printf 'PASS  %s\n' "$name"
    else
        fail=$((fail + 1))
        printf 'FAIL  %s\n        expected: [%s]\n        actual:   [%s]\n' "$name" "$expected" "$actual"
    fi
}

command -v awk >/dev/null 2>&1 || { echo 'awk 不可用，跳过'; exit 1; }

parse_of() { awk -v pkg='com.tencent.tmgp.dfm' -f "$parse" "$fixtures/$1"; }

# ---------- timestats.awk：只解析，不选图层 ----------

got=$(parse_of timestats_a.txt)
eq '真机样本：两个刷新率桶累加' '5564 1636 120:1588,60:48 111.8 0' "$got"

got=$(sed 's/$/\r/' "$fixtures/timestats_a.txt" | awk -v pkg='com.tencent.tmgp.dfm' -f "$parse" | cut -d' ' -f2)
eq 'CRLF 输入也能解析' '1636' "$got"

got=$(awk -v pkg='com.tencent.tmgp.notexist' -f "$parse" "$fixtures/timestats_a.txt")
eq '包名不匹配时无输出' '' "$got"

got=$(printf '' | awk -v pkg='com.tencent.tmgp.dfm' -f "$parse")
eq '空输入无输出' '' "$got"

# 双图层：4001 累计 50000（已停止出帧的旧实例），4002 累计 180（当前实例）
parse_of timestats_two_layers.txt > "$tmp/two.txt"
got=$(sort -n -k1,1 "$tmp/two.txt" | cut -d' ' -f1,2 | tr '\n' ' ')
eq '双图层：两个 SurfaceView 都报出来，窗口层不算' '4001 50000 4002 180 ' "$got"

got=$(grep -c '^4003 ' "$tmp/two.txt")
eq '窗口层（不带 SurfaceView）不进候选' '0' "$got"

# 包名按边界匹配：com.example.game 不能命中 com.example.game.beta（前缀相同）与
# com.example.game2（后缀加字符），否则同机装了相似包名的应用就会采到别人家的 SurfaceView
got=$(awk -v pkg='com.example.game' -f "$parse" "$fixtures/timestats_pkg_boundary.txt")
eq '相似包名（前缀/后缀）不命中，只认完整包名' '4010 60 120:60 120.0 0' "$got"

# ---------- select_layer.awk：按帧差挑活跃图层 ----------

got=$(awk -v prev="$fixtures/timestats_two_layers_prev.txt" -v last=4001 -f "$sel" "$tmp/two.txt")
eq '双图层：选本秒出帧的新图层，而不是累计帧数最多的旧图层' '4002 180 120:180 120.0 0 120 120:60' "$got"

got=$(awk -v prev="$fixtures/timestats_old_only_prev.txt" -f "$sel" "$tmp/two.txt")
eq '新图层未出现在上一拍：选中它且帧差记 -' '4002 180 120:180 120.0 0 - -' "$got"

got=$(awk -v prev='' -f "$sel" "$tmp/two.txt")
eq '首拍无基线：退回累计帧数最多的图层（只为建基线）' '4001 50000 120:50000 121.0 7 - -' "$got"

# 计数器被 -clear 重置（帧数为负差）：按基线待建处理，输出 - 而不是负数
got=$(awk -v prev="$fixtures/timestats_reset_prev.txt" -f "$sel" "$tmp/two.txt")
eq '帧数为负差时不出读数（帧差记 -）' '4002 180 120:180 120.0 0 - -' "$got"

# ---------- fps_delta.awk ----------

calc() { awk -v d="$1" -v t="$2" -v hz="$3" -f "$fpsawk"; }

eq '正常一帧不差：118/1000ms' '118 ok 120' "$(calc 118 1000 120)"
eq '四舍五入到整数（118.75 -> 119）' '119 ok 120' "$(calc 475 4000 120)"
eq '超过刷新率被钳制' '120 clamp 120' "$(calc 130 1000 120)"
eq '刷新率未知时不钳制' '130 ok 0' "$(calc 130 1000 0)"
eq '采样间隔过短丢弃' '' "$(calc 118 100 120)"
eq '采样间隔过长丢弃' '' "$(calc 118 5000 120)"
eq '零帧记为卡顿' '0 stall 120' "$(calc 0 1000 120)"
eq '异常高值丢弃' '' "$(calc 190 1000 0)"
eq '边界 400ms 保留' '118 ok 120' "$(calc 47 400 120)"

# ---------- 端到端：三拍快照 -> 选图层 -> 帧差 -> 一次读数 ----------

# 第一拍（无基线）：4001=50000、4002=60，只能拿累计帧数建基线，不出读数
# 第二拍：4002 增长到 180 -> 切到新图层，用第 7 列（4002 在上一拍的分桶 120:60）当基线，
#         这一拍就能出读数，不再白丢一秒
# 第三拍：4002 增长到 300 -> 与第二拍同图层，出读数 120
sed 's/^totalFrames = 180$/totalFrames = 60/' "$fixtures/timestats_two_layers.txt" > "$tmp/t1.txt"
parse_of timestats_two_layers.txt > "$tmp/t2.txt"
sed 's/^totalFrames = 180$/totalFrames = 300/' "$fixtures/timestats_two_layers.txt" > "$tmp/t3.txt"
awk -v pkg='com.tencent.tmgp.dfm' -f "$parse" "$tmp/t1.txt" > "$tmp/t1.parsed"
awk -v pkg='com.tencent.tmgp.dfm' -f "$parse" "$tmp/t3.txt" > "$tmp/t3.parsed"

pick1=$(awk -v prev='' -f "$sel" "$tmp/t1.parsed")
pick2=$(awk -v prev="$tmp/t1.parsed" -v last=4001 -f "$sel" "$tmp/t2.txt")
pick3=$(awk -v prev="$tmp/t2.txt" -v last=4002 -f "$sel" "$tmp/t3.parsed")

eq '冷启动：只用累计帧数建基线' '4001' "$(echo "$pick1" | cut -d' ' -f1)"
eq '图层切换：改选新出帧的图层，帧差仍是 120' '4002 120' "$(echo "$pick2" | cut -d' ' -f1,6)"
eq '切换后保持同一图层' '4002 120' "$(echo "$pick3" | cut -d' ' -f1,6)"
eq '第 7 列给出所选图层上一拍的分桶' '120:60' "$(echo "$pick2" | cut -d' ' -f7)"

# 切层那一拍就能出读数：d 用本拍帧差，pb 用第 7 列（同一图层上一拍的分桶）
got=$(awk -v d="$(echo "$pick2" | cut -d' ' -f6)" -v t=1000 \
          -v pb="$(echo "$pick2" | cut -d' ' -f7)" -v cb="$(echo "$pick2" | cut -d' ' -f3)" \
          -f "$fpsawk")
eq '切层那一拍出读数（不再丢一秒）' '120 ok 120' "$got"

got=$(awk -v d="$(echo "$pick3" | cut -d' ' -f6)" -v t=1000 \
          -v pb="$(echo "$pick3" | cut -d' ' -f7)" -v cb="$(echo "$pick3" | cut -d' ' -f3)" \
          -f "$fpsawk")
eq '端到端读数与刷新率' '120 ok 120' "$got"

# ---------- top_activity.awk ----------

top_of() { awk -f "$actawk" "$fixtures/$1"; }

got=$(top_of activity_top_wins.txt | grep -c 'topResumedActivity=.*com.tencent.tmgp.dfm')
eq '前台解析：topResumedActivity 优先于更早的 ResumedActivity' '1' "$got"

got=$(top_of activity_no_top.txt | grep -c 'mResumedActivity:.*com.tencent.tmgp.dfm')
eq '前台解析：没有 top 时退回 mResumedActivity' '1' "$got"

got=$(top_of activity_top_null.txt | grep -c 'launcher3')
eq '前台解析：top 为 null 时退回其它写法' '1' "$got"

got=$(top_of activity_none.txt)
eq '前台解析：没有任何前台字段时不输出' '' "$got"

# ---------- fpsd.sh 主循环：离开游戏后不能记假 stall ----------
#
# 跑真实的 fpsd.sh，只把环境换掉：路径指向临时目录、毫秒时钟改成读文件、sleep 换成"改时钟"
# （30 秒模拟时间毫秒级跑完）、dumpsys 换成假实现。背景是：退出游戏后 TimeStats 仍保留该
# 图层的累计计数，帧差冻结为 0，和真的零帧在数值上完全一样；旧实现按帧差记 stall，退到
# 桌面后的几秒会变成假的 0/stall 行，进而污染导出汇总。

sim_setup() {
    s=$tmp/sim_$1
    rm -rf "$s"; mkdir -p "$s/bin" "$s/dlt" "$s/sdcard/Download"
    cp "$root"/scripts/timestats.awk "$root"/scripts/select_layer.awk \
       "$root"/scripts/fps_delta.awk "$root"/scripts/top_activity.awk "$s/dlt/"
    sed -e "s#/data/local/tmp#$s/dlt#g" -e "s#/sdcard#$s/sdcard#g" \
        -e "s#/proc/uptime#$s/clock_s#g" "$root/scripts/fpsd.sh" > "$s/fpsd.sh"

    cat > "$s/bin/timeout" <<'FAKE'
#!/bin/sh
shift
exec "$@"
FAKE
    cat > "$s/bin/sleep" <<'FAKE'
#!/bin/sh
n=$(cat "$SIMROOT/n" 2>/dev/null || echo 0); n=$((n + 1)); echo "$n" > "$SIMROOT/n"
printf '%.3f' "$(awk -v c="$(cat "$SIMROOT/clock_s")" -v d="$1" 'BEGIN { print c + d }')" \
    > "$SIMROOT/clock_s"
# 真实的 sleep 被换掉了，靠这个让脚本在第 30 拍收摊
[ "$n" -ge 30 ] && kill -TERM "$PPID" 2>/dev/null
exit 0
FAKE
    cat > "$s/bin/dumpsys" <<'FAKE'
#!/bin/sh
now=$(awk '{ printf "%.0f", $1 * 1000 }' "$SIMROOT/clock_s")
if [ "$1" = "SurfaceFlinger" ]; then
    case "$*" in
        *-dump*)
            f=$(cat "$SIMROOT/frames")
            if [ "$now" -lt "$FREEZE_AT" ]; then
                f=$((f + 110)); echo "$f" > "$SIMROOT/frames"
            fi
            cat <<SNAP
displayRefreshRate = 120 fps
layerName = bb12000 SurfaceView[com.tencent.tmgp.dfm/com.epicgames.ue4.GameActivity](BLAST)#4002
totalFrames = $f
droppedFrames = 0
averageFPS = 120.000
SNAP
            ;;
    esac
    exit 0
fi
if [ "$1" = "activity" ]; then
    # 相似包名场景：同机装 com.tencent.tmgp.dfm.beta 并把它切到前台
    if [ -f "$SIMROOT/decoy" ]; then
        echo "      topResumedActivity=ActivityRecord{7f19aa u0 com.tencent.tmgp.dfm.beta/com.tencent.tmgp.dfm.beta.MainActivity t9}"
        exit 0
    fi
    if [ "$LEAVE_AT" = "-" ] || [ "$now" -lt "$LEAVE_AT" ]; then
        echo "      topResumedActivity=ActivityRecord{2e1b7c3 u0 com.tencent.tmgp.dfm/com.epicgames.ue4.GameActivity t123}"
    else
        echo "      topResumedActivity=ActivityRecord{92aa11 u0 com.miui.home/.launcher.Launcher t5}"
    fi
    exit 0
fi
FAKE
    chmod +x "$s/bin/timeout" "$s/bin/sleep" "$s/bin/dumpsys"
}

# $1 名字，$2 离开游戏的模拟毫秒（"-" 表示一直在游戏里），$3 帧数冻结的模拟毫秒，
# $4 模拟时钟起点（秒，默认 1000.000）
sim_run() {
    printf '%s' "${4:-1000.000}" > "$s/clock_s"
    echo 0 > "$s/frames"
    ( cd "$s" && SIMROOT="$s" LEAVE_AT="$2" FREEZE_AT="$3" LIMIT=30 \
        PATH="$s/bin:$PATH" sh ./fpsd.sh >/dev/null 2>&1 ) 2>/dev/null
    sim_csv=$(ls "$s"/sdcard/Download/DFM-FPS/*.csv)
}

# 路径替换失效时（脚本改了读取时钟/路径的写法），下面几条会退化成"什么都没跑"，先说清楚
sim_setup leave
got=$(grep -c '/proc/uptime' "$s/fpsd.sh")
eq '采集模拟：路径与时钟替换生效（否则下面的用例无意义）' '0' "$got"

# 模拟时钟从 1000.000s 起（= 1000000ms）：第 8 秒退出游戏，计数同时冻结
sim_run leave 1008000 1008000
got=$(grep -c ',ok$' "$sim_csv")
[ "$got" -ge 5 ] && got='>=5'
eq '采集模拟：在游戏里照常出读数' '>=5' "$got"
got=$(grep -c ',stall$' "$sim_csv")
eq '退出游戏后不记假 stall' '0' "$got"
got=$(head -1 "$s/dlt/fps.txt")
eq '退出游戏后浮层读到 --' '-- 0' "$got"

# 同样的冻结计数，但一直停在游戏前台：真卡顿必须照常记录
sim_setup stall
sim_run stall - 1008000
got=$(grep -c ',stall$' "$sim_csv")
[ "$got" -ge 3 ] && got='>=3'
eq '真卡顿（仍在游戏前台）照常记 stall' '>=3' "$got"

# ---------- 发布链路：external 写失败时不能让旧读数冒充新读数 ----------
#
# 旧 publish() 不判 mv 的退出码，接着把 $OUT（上一轮内容）复制成 $OUT2 并刷新 mtime。
# App 按 mtime 挑最新的一份，于是上一轮的读数被当成这一秒的读数一直显示。

sim_setup pubfail
mkdir -p "$s/sdcard/Android/data/com.doubao.fpsoverlay/files"
printf '999 120\n' > "$s/sdcard/Android/data/com.doubao.fpsoverlay/files/fps.txt"
printf '999 120\n' > "$s/dlt/fps.txt"
# 只让"替换 external fps.txt"这一步失败，模拟 FUSE/SELinux 报错
cat > "$s/bin/mv" <<'FAKE'
#!/bin/sh
for a in "$@"; do last=$a; done
case "$last" in
    */files/fps.txt) echo "mv: busy" >&2; exit 1 ;;
esac
exec /bin/mv "$@"
FAKE
chmod +x "$s/bin/mv"
sim_run pubfail 1008000 1008000
got=$(head -1 "$s/dlt/fps.txt")
eq '发布失败时备用文件拿到本拍读数，而不是上一轮的 999' '-- 0' "$got"
got=$(grep -c 'publish failed' "$s/dlt/fpsd.log")
[ "$got" -ge 1 ] && got='>=1'
eq '发布失败写进 fpsd.log' '>=1' "$got"

# ---------- 跨午夜：新一天的第一条数据必须自己补表头 ----------
#
# 旧版只在启动和前台复检（最多 10 秒一次）跑 csv_init，00:00 之后的第一条早就用 >>
# 写进新文件了；之后 csv_init 见文件已存在就跳过，那一整天都没有表头。

sim_setup midnight
cat > "$s/bin/date" <<'FAKE'
#!/bin/sh
exec /bin/date -u -d "@$(cat "$SIMROOT/clock_s")" "$@"
FAKE
chmod +x "$s/bin/date"
# 2024-01-01 23:59:56 UTC 起跑，第 5 拍跨天
sim_run midnight - 99999999999999 1704153596.000
got=$(head -1 "$s/sdcard/Download/DFM-FPS/fps-20240102.csv" 2>/dev/null)
eq '跨午夜后新 CSV 带表头' 'time,fps,hz,sf_avg,note' "$got"
got=$(head -1 "$s/sdcard/Download/DFM-FPS/fps-20240101.csv" 2>/dev/null)
eq '午夜前的 CSV 也有表头' 'time,fps,hz,sf_avg,note' "$got"

# ---------- 前台判断：相似包名不能算目标游戏 ----------

sim_setup decoy
touch "$s/decoy"
sim_run decoy - 99999999999999
got=$(grep -c ',ok$' "$sim_csv")
eq '前台是 com.tencent.tmgp.dfm.beta 时不采样' '0' "$got"
got=$(head -1 "$s/dlt/fps.txt")
eq '前台是相似包名时浮层读到 --' '-- 0' "$got"

# ---------- 守护脚本：判活看采集心跳，不看单个输出文件 ----------

guard_setup() {
    g=$tmp/guard_$1
    rm -rf "$g"; mkdir -p "$g/bin" "$g/dlt" "$g/sdcard/Android/data/com.doubao.fpsoverlay/files"
    sed -e "s#/data/local/tmp#$g/dlt#g" -e "s#/sdcard#$g/sdcard#g" \
        "$root/scripts/fpsd_guard.sh" > "$g/guard.sh"
    # 采集进程"在"；浮层 App 也"在"，这样循环只走判活分支
    printf '#!/bin/sh\necho 4242\n' > "$g/bin/pgrep"
    printf '#!/bin/sh\nexit 0\n' > "$g/bin/pidof"
    # 真实的 sleep 20 太慢，换成计数并在第 2 次收摊
    cat > "$g/bin/sleep" <<'FAKE'
#!/bin/sh
n=$(cat "$GUARDROOT/n" 2>/dev/null || echo 0); n=$((n + 1)); echo "$n" > "$GUARDROOT/n"
[ "$n" -ge 2 ] && kill -TERM "$PPID" 2>/dev/null
exit 0
FAKE
    chmod +x "$g/bin/pgrep" "$g/bin/pidof" "$g/bin/sleep"
}

guard_run() {
    ( cd "$g" && GUARDROOT="$g" PATH="$g/bin:$PATH" sh ./guard.sh >/dev/null 2>&1 ) 2>/dev/null
    g_log=$g/dlt/fpsd.log
}

# 心跳新鲜、两份输出都停在旧时间：进程活着，不该重启（重启也治不了写不出去）
guard_setup freshbeat
touch -d '2026-12-09 10:00:00' "$g/sdcard/Android/data/com.doubao.fpsoverlay/files/fps.txt"
touch -d '2026-12-09 10:00:00' "$g/dlt/fps.txt"
touch "$g/dlt/fpsd.beat"
guard_run
got=$(grep -cE '重启|restart' "$g_log")
eq '心跳新鲜时，输出旧也不重启' '0' "$got"

# 心跳超过 120 秒：采集循环卡死，重启
guard_setup stalebeat
touch -d '2026-12-09 10:00:00' "$g/dlt/fpsd.beat"
guard_run
got=$(grep -cE '重启|restart' "$g_log")
[ "$got" -ge 1 ] && got='>=1'
eq '心跳超过 120 秒时重启采集' '>=1' "$got"

# 被 SIGSTOP 挂住的旧进程收不到 TERM：guard 要先 CONT 再杀，否则它会一直挂在进程表里，
# pgrep 计数长期为 2，guard 就卡在去重分支、不再判活（真机 2026-12-10 遇到）
guard_setup stuckdup
sleep 30 & p1=$!
sleep 30 & p2=$!
kill -STOP "$p1" 2>/dev/null
cat > "$g/bin/pgrep" <<FAKE
#!/bin/sh
printf '%s\n%s\n' "$p1" "$p2"
FAKE
chmod +x "$g/bin/pgrep"
touch "$g/dlt/fpsd.beat"
guard_run
if kill -0 "$p1" 2>/dev/null; then got='仍挂在进程表里'; else got='已清掉'; fi
eq '挂起的重复进程：CONT 之后能杀掉' '已清掉' "$got"
if kill -0 "$p2" 2>/dev/null; then got='在'; else got='没了'; fi
eq '去重保留最新进程' '在' "$got"
kill -9 "$p1" "$p2" 2>/dev/null
wait 2>/dev/null

# 部署命令的命令行里也带 "sh /data/local/tmp/fpsd.sh"（setsid sh /data/local/tmp/fpsd.sh ...），
# 宽匹配会把它数成采集进程，guard 于是把正在部署的 shell 当重复进程杀掉——真机上表现为
# start-mobile.ps1 报 "启动采集与看护 失败（adb 退出码 143）"。锚定匹配只能命中采集进程本身。
deploy_line='/system/bin/sh -c setsid sh /data/local/tmp/fpsd.sh >/data/local/tmp/fpsd.out 2>&1 & echo started'
daemon_line='sh /data/local/tmp/fpsd.sh'
got=$(printf '%s\n%s\n' "$deploy_line" "$daemon_line" | grep -cE '^sh /data/local/tmp/fpsd\.sh$')
eq '锚定匹配只认采集进程本身' '1' "$got"

got=$(grep -cE '(pgrep|pkill) -f "sh \$DAEMON"' "$root/scripts/fpsd_guard.sh")
eq '守护不再用宽匹配找采集进程' '0' "$got"

got=$(grep -c 'pgrep -f "\$DAEMON_RE"' "$root/scripts/fpsd_guard.sh")
[ "$got" -ge 2 ] && got='>=2'
eq '守护用锚定模式找采集进程' '>=2' "$got"



for f in "$root/scripts/fpsd.sh" "$root/scripts/fpsd_guard.sh"; do
    if sh -n "$f" 2>/dev/null; then
        pass=$((pass + 1)); printf 'PASS  语法检查 %s\n' "$(basename "$f")"
    else
        fail=$((fail + 1)); printf 'FAIL  语法检查 %s\n' "$(basename "$f")"
    fi
done

# 设备端按 LF 解析，CRLF 会让 shebang 变成 "/system/bin/sh\r"
for f in "$root/scripts/fpsd.sh" "$root/scripts/fpsd_guard.sh" \
         "$root/scripts/timestats.awk" "$root/scripts/select_layer.awk" \
         "$root/scripts/fps_delta.awk" "$root/scripts/top_activity.awk"; do
    if grep -q "$(printf '\r')" "$f"; then
        fail=$((fail + 1)); printf 'FAIL  换行检查 %s（存在 CRLF）\n' "$(basename "$f")"
    else
        pass=$((pass + 1)); printf 'PASS  换行检查 %s\n' "$(basename "$f")"
    fi
done

echo
echo "通过 $pass，失败 $fail"
[ "$fail" -eq 0 ] || exit 1
