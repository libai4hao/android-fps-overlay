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
LOGDIR=/sdcard/Download/DFM-FPS
SLOG=/data/local/tmp/fpsd.log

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
lastclear=0
fg_checked_at=0
fg=-1
lastidle=0

echo "$(date +%T) daemon start pid=$$" >> "$SLOG"
csv_init

while true; do
  now=$(now_ms)

  # 前台判断：最多 3 秒一次，避免 dumpsys activity 太费
  # 各 ROM/版本输出标签不同：topResumedActivity= / mResumedActivity: / ResumedActivity:
  if [ "$fg" = "-1" ] || [ $((now - fg_checked_at)) -ge 3000 ]; then
    act=$(dumpsys activity activities 2>/dev/null | grep -m1 topResumedActivity)
    [ -z "$act" ] && act=$(dumpsys activity activities 2>/dev/null | grep -m1 -i resumedactivity)
    case "$act" in
      *$TARGET_PKG*) fg=1 ;;
      *)             fg=0 ;;
    esac
    fg_checked_at=$now
    csv_init
  fi

  # 不在前台：写 "-- 0"，清掉基线，一分钟记一条退出标记
  if [ "$fg" = "0" ]; then
    printf -- "-- 0\n" > "$TMP"; mv -f "$TMP" "$OUT"
    prev=""; prevt=0
    if [ $((now - lastidle)) -ge 60000 ]; then
      echo "$(date +%T),,,,exit_game" >> "$(csv_path)"
      lastidle=$now
    fi
    sleep 2
    continue
  fi

  # timestats 的累计计数在部分 ROM 上会冻结（表现为一直显示 0），定期重建基线
  if [ $((now - lastclear)) -ge 110000 ]; then
    dumpsys SurfaceFlinger --timestats -enable >/dev/null 2>&1
    dumpsys SurfaceFlinger --timestats -clear >/dev/null 2>&1
    lastclear=$now
    prev=""; prevt=0
    sleep 1
    continue
  fi

  # 只取带 SurfaceView 的图层：窗口层只在 UI 变化时出帧，会把数字拉得很低
  res=$(dumpsys SurfaceFlinger --timestats -dump 2>/dev/null | awk -v pkg="$TARGET_PKG" -f "$AWK_PARSE")

  # total_frames / hz / avg;第 4 列是 droppedFrames，目前只落在 awk 输出里不参与计算
  total_frames=""; hz=0; avg=""
  if [ -n "$res" ]; then
    set -- $res
    total_frames=$1; hz=$2; avg=$3
    [ -z "$hz" ] && hz=0
  fi

  if [ -n "$prev" ] && [ -n "$total_frames" ] && [ "$total_frames" -ge "$prev" ]; then
    d=$((total_frames - prev))
    t=$((now - prevt))
    # 合法性与钳制都在 fps_delta.awk 里，非法样本不输出
    cal=$(awk -v d="$d" -v t="$t" -v hz="$hz" -f "$AWK_FPS")
    if [ -n "$cal" ]; then
      set -- $cal
      fps=$1
      note=$2
      printf -- "%s %s\n" "$fps" "$hz" > "$TMP"
      mv -f "$TMP" "$OUT"
      echo "$(date +%T),$fps,$hz,$avg,$note" >> "$(csv_path)"
    fi
  fi

  if [ -n "$total_frames" ]; then
    prev=$total_frames
    prevt=$now
  else
    prev=""; prevt=0
  fi

  sleep 1
done
