#!/system/bin/sh
# 看护脚本：保证采集进程和浮层 App 都在跑，被杀后自动拉起
#
#   - 采集进程不在 -> 拉起
#   - 进程在但 fps.txt 超过 120 秒没更新（卡死）-> 杀掉重启
#   - 浮层 App 进程不在 -> 以静默模式启动（不弹界面）

# ======== 配置（与 fpsd.sh 保持一致）========
APP_PKG=com.doubao.fpsoverlay
DAEMON=/data/local/tmp/fpsd.sh
# ===========================================

LOG=/data/local/tmp/fpsd.log
FPSFILE=/sdcard/Android/data/$APP_PKG/files/fps.txt
POSFILE=/sdcard/Android/data/$APP_PKG/files/pos.txt

echo "$(date +%T) guard start pid=$$" >> "$LOG"

start_daemon() {
  echo "$(date +%T) guard: start fpsd" >> "$LOG"
  setsid sh "$DAEMON" >/data/local/tmp/fpsd.out 2>&1 < /dev/null &
}

while true; do
  # 用 pgrep 而不是 grep，避免把 grep 自身的命令行算成一个进程
  n=$(pgrep -f "sh $DAEMON" | wc -l)
  if [ "$n" -lt 1 ]; then
    start_daemon
  elif [ "$n" -gt 1 ]; then
    # 两个采集进程会同时写 CSV，产生重复行/跳秒：只留最新的（pid 升序，杀掉除最后一个外的所有）
    echo "$(date +%T) guard: 发现 ${n} 个 fpsd，保留最新" >> "$LOG"
    for p in $(pgrep -f "sh $DAEMON" | awk 'NR>1{print p} {p=$1}'); do kill "$p" 2>/dev/null; done
  else
    # mtime 取不到（文件尚未生成/不支持 -r）视为新鲜：宁可不杀也不误判 stale 重启
    mt=$(date -r "$FPSFILE" +%s 2>/dev/null)
    [ -z "$mt" ] && mt=$(date +%s)
    age=$(( $(date +%s) - mt ))
    if [ "$age" -gt 120 ]; then
      echo "$(date +%T) guard: fps.txt stale ${age}s, restart" >> "$LOG"
      pkill -f "sh $DAEMON"
      sleep 1
      start_daemon
    fi
  fi

  if ! pidof $APP_PKG >/dev/null 2>&1; then
    # 用户点过「关闭浮层」就别再拉起，否则每 20 秒复活一次
    pos=$(cat "$POSFILE" 2>/dev/null)
    if [ "$pos" = "off" ]; then
      echo "$(date +%T) guard: pos=off, 不拉起浮层" >> "$LOG"
    else
      echo "$(date +%T) guard: start overlay app" >> "$LOG"
      am start -n $APP_PKG/.MainActivity --ez silent true >/dev/null 2>&1
    fi
  fi

  sleep 20
done
