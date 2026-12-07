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
# =====================

D=/sdcard/Android/data/$APP_PKG/files
OUT="$D/fps.txt"
TMP="$D/fps.txt.tmp"
LOGDIR=/sdcard/Download/DFM-FPS
SLOG=/data/local/tmp/fpsd.log

mkdir -p "$D" "$LOGDIR" 2>/dev/null
renice 10 $$ >/dev/null 2>&1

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
fgt=0
fg=-1
lastidle=0

echo "$(date +%T) daemon start pid=$$" >> "$SLOG"
csv_init

while true; do
  now=$(now_ms)

  # 前台判断：最多 3 秒一次，避免 dumpsys activity 太费
  if [ "$fg" = "-1" ] || [ $((now - fgt)) -ge 3000 ]; then
    act=$(dumpsys activity activities 2>/dev/null | grep -m1 topResumedActivity)
    case "$act" in
      *$TARGET_PKG*) fg=1 ;;
      *)             fg=0 ;;
    esac
    fgt=$now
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
  res=$(dumpsys SurfaceFlinger --timestats -dump 2>/dev/null | awk -v pkg="$TARGET_PKG" '
    /^layerName = / { inb = (index($0, pkg) > 0 && index($0, "SurfaceView") > 0); next }
    inb && /^totalFrames = / { split($0, a, "= "); tf = a[length(a)] }
    inb && /^displayRefreshRate = / { split($0, a, "= "); hz = a[length(a)]; sub(/[^0-9].*$/, "", hz) }
    inb && /^averageFPS = / { split($0, a, "= "); avg = a[length(a)] }
    inb && /^droppedFrames = / { split($0, a, "= "); dr = a[length(a)] }
    END { if (tf != "") print tf, (hz == "" ? 0 : hz), (avg == "" ? "-" : avg), (dr == "" ? "-" : dr) }
  ')

  tf=""; hz=0; avg=""; dr=""
  if [ -n "$res" ]; then
    set -- $res
    tf=$1; hz=$2; avg=$3; dr=$4
    [ -z "$hz" ] && hz=0
  fi

  if [ -n "$prev" ] && [ -n "$tf" ] && [ "$tf" -ge "$prev" ]; then
    d=$((tf - prev))
    t=$((now - prevt))
    # 采样间隔必须在合理区间，否则 dumpsys 抖动会写出脏数据
    if [ "$t" -ge 400 ] && [ "$t" -le 4000 ]; then
      fps=$(awk -v d=$d -v t=$t 'BEGIN{ printf "%.0f", d * 1000 / t }')
      if [ -n "$fps" ] && [ "$fps" -ge 5 ] && [ "$fps" -le 180 ]; then
        note="ok"
        # 超过刷新率只可能是采样抖动，钳到刷新率
        if [ "$hz" -gt 0 ] 2>/dev/null && [ "$fps" -gt "$hz" ]; then fps=$hz; note="clamp"; fi
        printf -- "%s %s\n" "$fps" "$hz" > "$TMP"
        mv -f "$TMP" "$OUT"
        echo "$(date +%T),$fps,$hz,$avg,$note" >> "$(csv_path)"
      fi
    fi
  fi

  if [ -n "$tf" ]; then
    prev=$tf
    prevt=$now
  else
    prev=""; prevt=0
  fi

  sleep 1
done
