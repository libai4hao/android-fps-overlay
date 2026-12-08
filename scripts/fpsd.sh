#!/system/bin/sh
# 实时帧率采集守护（在 adb shell / uid 2000 下常驻运行）
#
# 做什么：
#   1) 每秒读一次 `dumpsys SurfaceFlinger --timestats -dump`，按包名匹配出帧的
#      SurfaceView 图层，对 totalFrames 做差分，用 /proc/uptime 的毫秒时间算速率
#   2) 结果写给浮层 App（共享文件），同时每秒追加一行 CSV 便于事后复盘
#
# 产物：
#   /sdcard/Android/data/<APP_PKG>/files/fps.txt   "<fps> <hz>"，游戏不在前台时 "-- 0"
#   /sdcard/Download/DFM-FPS/fps-YYYYMMDD.csv      time,fps,hz,sf_avg,note

# ======== 配置 ========
# 要统计的目标应用包名（默认是某款射击手游，换成你自己的即可）
TARGET_PKG=com.tencent.tmgp.dfm
# 浮层 App 包名，同时决定共享文件目录
APP_PKG=com.doubao.fpsoverlay
# 两个解析器（与脚本一起推到 /data/local/tmp）
AWK_PARSE=/data/local/tmp/timestats.awk
AWK_FPS=/data/local/tmp/fps_delta.awk
# =====================

D=/sdcard/Android/data/$APP_PKG/files
OUT="$D/fps.txt"
TMP="$D/fps.txt.tmp"
# 外部目录里的文件属主是 shell（0660），部分 ROM 的 FUSE/SELinux 会挡住 App 读取，
# 所以再同步一份到 /data/local/tmp（0644，App 可读），App 优先读这一份
OUT2=/data/local/tmp/fps.txt
TMP2=/data/local/tmp/fps.txt.tmp
LOGDIR=/sdcard/Download/DFM-FPS
SLOG=/data/local/tmp/fpsd.log

# 落盘：先写外部目录（历史路径），再镜像到 /data/local/tmp
publish() {
  mv -f "$TMP" "$OUT" 2>/dev/null
  if [ -f "$OUT" ]; then
    cat "$OUT" > "$TMP2" 2>/dev/null || return 0
    chmod 644 "$TMP2" 2>/dev/null
    mv -f "$TMP2" "$OUT2" 2>/dev/null
  fi
}

mkdir -p "$D" "$LOGDIR" 2>/dev/null
renice 10 $$ >/dev/null 2>&1

# 解析器缺失时直接退出，避免每秒钟静默空转
if [ ! -f "$AWK_PARSE" ] || [ ! -f "$AWK_FPS" ]; then
  echo "$(date +%T) missing awk parser: $AWK_PARSE / $AWK_FPS" >> "$SLOG"
  exit 1
fi

# 毫秒级时间：date +%s 只有秒精度，会把 120fps 算成 141fps
now_ms() {
  awk '{ printf "%d", $1 * 1000 }' /proc/uptime
}

csv_path() {
  echo "$LOGDIR/fps-$(date +%Y%m%d).csv"
}

csv_init() {
  f=$(csv_path)
  [ -f "$f" ] || echo "time,fps,hz,sf_avg,note" > "$f"
}

prev=""
prevt=0
tick=0
need_clear=0
fg_checked_at=0
fg=-1
lastidle=0
zeros=0
previd=""
prevb=""

echo "$(date +%T) daemon start pid=$$" >> "$SLOG"
csv_init
tick=$(now_ms)

while true; do
  now=$(now_ms)

  # 前台判断：最多 10 秒一次，且只 dump 一次（每次 dumpsys activity 都要拿 AM/WM 的锁，
  # 3 秒一轮、还带一次补偿调用，在 120fps 游戏里会变成周期性卡顿）
  # 各 ROM/版本输出标签不同：topResumedActivity= / mResumedActivity: / ResumedActivity:
  if [ "$fg" = "-1" ] || [ $((now - fg_checked_at)) -ge 10000 ]; then
    act=$(timeout 5 dumpsys activity activities 2>/dev/null | grep -m1 -iE 'topResumedActivity|resumedactivity')
    case "$act" in
      *$TARGET_PKG*) fg=1 ;;
      *)             fg=0 ;;
    esac
    fg_checked_at=$now
    csv_init
  fi

  # 不在前台：写 "-- 0"，清掉基线，一分钟记一条退出标记
  if [ "$fg" = "0" ]; then
    printf -- "-- 0\n" > "$TMP"; publish
    prev=""; prevt=0
    if [ $((now - lastidle)) -ge 60000 ]; then
      echo "$(date +%T),,,,exit_game" >> "$(csv_path)"
      lastidle=$now
    fi
    sleep 2
    tick=$(now_ms)
    continue
  fi

  # 计数器冻结的自愈：只在"连续零帧"标记需要时重建基线。
  # 早期版本每 110 秒无条件 -clear 一次，实测每轮会丢掉 3–4 秒样本（clear + 立即 dump 拿不到增量），
  # 一局 20 分钟掉十几次，看起来就是"偶尔卡一下、数字断一下"。
  if [ "$need_clear" = "1" ]; then
    echo "$(date +%T) need_clear：连续零帧，重建基线" >> "$SLOG"
    timeout 5 dumpsys SurfaceFlinger --timestats -enable >/dev/null 2>&1
    timeout 5 dumpsys SurfaceFlinger --timestats -clear >/dev/null 2>&1
    need_clear=0
    prev=""; prevt=0
  fi

  # 只取带 SurfaceView 的图层：窗口层只在 UI 变化时出帧，会把数字拉得很低
  res=$(timeout 5 dumpsys SurfaceFlinger --timestats -dump 2>/dev/null | awk -v pkg="$TARGET_PKG" -f "$AWK_PARSE")
  # 差分用"取完快照"的时刻，而不是这一拍的起点：dump 本身要 150–300ms，
  # 用起点算出来的窗口比帧数实际覆盖的窗口短，会系统性把读数算高（clamp 的主因）
  dump_at=$(now_ms)

  # id / 总帧数 / 刷新率分桶 / 合并 averageFPS；第 5 列 droppedFrames 只进 CSV 不进计算
  id=""; tf=""; bk=""; avg=""
  if [ -n "$res" ]; then
    set -- $res
    id=$1; tf=$2; bk=$3; avg=$4
  fi

  # 只在同一图层之间做差分：切图层时累计值不是同一个基数
  if [ -n "$prev" ] && [ -n "$tf" ] && [ "$id" = "$previd" ] && [ "$tf" -ge "$prev" ]; then
    d=$((tf - prev))
    t=$((dump_at - prevt))
    # 合法性与钳制都在 fps_delta.awk 里，非法样本不输出
    cal=$(awk -v d="$d" -v t="$t" -v pb="$prevb" -v cb="$bk" -f "$AWK_FPS")
    if [ -n "$cal" ]; then
      set -- $cal
      printf -- "%s %s\n" "$1" "$3" > "$TMP"
      publish
      echo "$(date +%T),$1,$3,$avg,$2" >> "$(csv_path)"
    fi
    if [ "$d" -eq 0 ]; then zeros=$((zeros + 1)); else zeros=0; fi
  fi

  if [ -n "$tf" ]; then
    prev=$tf; prevt=$dump_at; previd=$id; prevb=$bk
  else
    prev=""; prevt=0
  fi

  # 连续 3 秒零帧：可能锁在旧图层上，下一轮重建基线
  if [ "$zeros" -ge 3 ]; then need_clear=1; zeros=0; fi

  # 固定 1 秒节拍用绝对锚点推进，而不是"每轮补差额"：补差额会把每轮的 fork/sleep
  # 开销（约 50–60ms）累加进去，实测周期变成 1.06 秒，约 18 秒就越过一个整秒，
  # CSV 里表现为规律性缺一条。锚点法不受单轮开销影响，落过的整秒直接跳过、不补拍。
  tick=$((tick + 1000))
  cur=$(now_ms)
  while [ "$tick" -le "$cur" ]; do tick=$((tick + 1000)); done
  wait_s=$(awk -v d=$((tick - cur)) 'BEGIN { printf "%.2f", d / 1000 }')
  sleep "$wait_s"
done
