#!/system/bin/sh
# 看护脚本：保证采集进程和浮层 App 都在跑，被杀后自动拉起
#
#   - 采集进程不在 -> 拉起
#   - 进程在但采集心跳超过 120 秒没更新（卡死）-> 杀掉重启
#   - 浮层 App 进程不在 -> 以静默模式启动（不弹界面）

# ======== 配置（与 fpsd.sh 保持一致）========
APP_PKG=com.doubao.fpsoverlay
DAEMON=/data/local/tmp/fpsd.sh
# 采集进程的命令行精确匹配。
# 宽匹配（只写 "sh $DAEMON"）会命中任何命令行里带这个路径的进程：部署脚本的
# `setsid sh /data/local/tmp/fpsd.sh ...`、guard 自己的 pgrep 都在其中。真机上出现过
# guard 把正在部署的 shell 当成"第二个采集进程"杀掉（adb 退出码 143）。
DAEMON_RE="^sh $DAEMON\$"
# 采集心跳：fpsd.sh 每拍无条件刷新，不经过 publish
BEAT=/data/local/tmp/fpsd.beat
# ===========================================

LOG=/data/local/tmp/fpsd.log
FPSFILE=/sdcard/Android/data/$APP_PKG/files/fps.txt
FPSFILE2=/data/local/tmp/fps.txt
POSFILE=/sdcard/Android/data/$APP_PKG/files/pos.txt

echo "$(date +%T) guard start pid=$$" >> "$LOG"

# 文件年龄（秒）；取不到 mtime 时输出空串
file_age() {
  mt=$(date -r "$1" +%s 2>/dev/null) || return 0
  [ -n "$mt" ] || return 0
  echo $(( $(date +%s) - mt ))
}

# 判活看采集心跳，不看单个输出文件。
# 旧版只盯 external files 的 fps.txt：App 实际按 mtime 优先读 /data/local/tmp 那份，
# 两边健康状况不一致时，会出现"App 读到过期读数、guard 却认为一切正常"，
# 或者"采集进程活得好好的、只因为 external 写失败就被每 20 秒杀一次"。
# 心跳由 fpsd 每拍无条件写，发布链路坏了也不会停，所以它才代表"采集循环还活着"。
beat_age() {
  a=$(file_age "$BEAT")
  if [ -n "$a" ]; then
    echo "$a"
    return 0
  fi
  # 兼容只更新了 guard、没重推 fpsd.sh 的旧设备：退回到两份输出里较新的那份
  a1=$(file_age "$FPSFILE")
  a2=$(file_age "$FPSFILE2")
  if [ -n "$a1" ] && [ -n "$a2" ]; then
    [ "$a1" -lt "$a2" ] && echo "$a1" || echo "$a2"
  elif [ -n "$a1" ]; then
    echo "$a1"
  elif [ -n "$a2" ]; then
    echo "$a2"
  fi
}

start_daemon() {
  echo "$(date +%T) guard: start fpsd" >> "$LOG"
  setsid sh "$DAEMON" >/data/local/tmp/fpsd.out 2>&1 < /dev/null &
}

# 杀掉除最新（pid 最大）外的采集进程。
# 被 SIGSTOP / 系统 freezer 挂住的进程收不到 TERM（信号会一直挂着），必须先 CONT 放它跑一下
# 才能杀掉；否则它名字一直在，`pgrep | wc -l` 长期是 2，guard 会卡在去重分支不再判活。
kill_dups() {
  for p in $(pgrep -f "$DAEMON_RE" | awk 'NR>1{print p} {p=$1}'); do
    kill -CONT "$p" 2>/dev/null
    kill "$p" 2>/dev/null
  done
}

while true; do
  # 用 pgrep 而不是 grep，避免把 grep 自身的命令行算成一个进程
  n=$(pgrep -f "$DAEMON_RE" | wc -l)
  if [ "$n" -lt 1 ]; then
    start_daemon
  else
    if [ "$n" -gt 1 ]; then
      # 两个采集进程会同时写 CSV，产生重复行/跳秒：只留最新的
      echo "$(date +%T) guard: 发现 ${n} 个 fpsd，保留最新" >> "$LOG"
      kill_dups
    fi

    # 判活放在去重之后，且不管上面有没有去重都要跑：留着一个杀不掉的旧进程时，
    # 不能因此就不再判断心跳
    age=$(beat_age)
    if [ -n "$age" ] && [ "$age" -gt 120 ]; then
      echo "$(date +%T) guard: 采集心跳 ${age}s 未更新，重启" >> "$LOG"
      pkill -f "$DAEMON_RE"
      sleep 1
      # 同上：挂起状态的老进程 TERM 杀不掉，CONT 之后补一刀
      for p in $(pgrep -f "$DAEMON_RE"); do
        kill -CONT "$p" 2>/dev/null
        kill "$p" 2>/dev/null
      done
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
