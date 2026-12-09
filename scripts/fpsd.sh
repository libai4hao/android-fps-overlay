#!/system/bin/sh
# 实时帧率采集守护（在 adb shell / uid 2000 下常驻运行）
#
# 做什么：
#   1) 每秒读一次 `dumpsys SurfaceFlinger --timestats -dump`，按包名匹配出帧的
#      SurfaceView 图层，挑出这一秒还在出帧的那个，对 totalFrames 做差分，
#      用 /proc/uptime 的毫秒时间算速率
#   2) 结果写给浮层 App（共享文件），同时每秒追加一行 CSV 便于事后复盘
#
# 产物：
#   /sdcard/Android/data/<APP_PKG>/files/fps.txt   "<fps> <hz>"，游戏不在前台时 "-- 0"
#   /data/local/tmp/fps.txt                        同一份内容的镜像（0644，App 优先读）
#   /data/local/tmp/fpsd.beat                      采集心跳，每拍无条件刷新，给守护脚本判活
#   /sdcard/Download/DFM-FPS/fps-YYYYMMDD.csv      time,fps,hz,sf_avg,note

# ======== 配置 ========
# 要统计的目标应用包名（默认是某款射击手游，换成你自己的即可）
TARGET_PKG=com.tencent.tmgp.dfm
# 浮层 App 包名，同时决定共享文件目录
APP_PKG=com.doubao.fpsoverlay
# 四个解析器（与脚本一起推到 /data/local/tmp）
AWK_PARSE=/data/local/tmp/timestats.awk
AWK_SEL=/data/local/tmp/select_layer.awk
AWK_FPS=/data/local/tmp/fps_delta.awk
AWK_ACT=/data/local/tmp/top_activity.awk
# =====================

D=/sdcard/Android/data/$APP_PKG/files
OUT="$D/fps.txt"
TMP="$D/fps.txt.tmp"
# 外部目录里的文件属主是 shell（0660），部分 ROM 的 FUSE/SELinux 会挡住 App 读取，
# 所以再同步一份到 /data/local/tmp（0644，App 可读）；App 两份都看，按 mtime 取新的
OUT2=/data/local/tmp/fps.txt
TMP2=/data/local/tmp/fps.txt.tmp
# 采集心跳：每拍无条件刷新，不经过 publish。守护脚本据此判活——只盯输出文件的话，
# 发布链路坏掉时会把"进程活着但写不出去"误判成"进程卡死"，而两份输出只更新了一份时
# 又会被判成健康。
BEAT=/data/local/tmp/fpsd.beat
LOGDIR=/sdcard/Download/DFM-FPS
SLOG=/data/local/tmp/fpsd.log
# 上一拍的解析结果（每个图层一行），用来算帧差、挑这一秒在出帧的图层
SNAP=/data/local/tmp/fpsd-snap.txt
SNAPT=/data/local/tmp/fpsd-snap.txt.tmp

# 落盘：两份文件都从本拍的 $TMP 发布，各自独立判失败。
# 不能像旧版那样拿已经发布的 $OUT 复制出备用文件：$OUT 替换失败时那份还是上一轮的内容，
# 复制过去顺手刷新了 mtime，App 按新鲜度挑文件，就会把旧读数当成这一秒的读数一直显示。
publish() {
  pub_fail=0

  # /data/local/tmp（0644，App 优先读这份，绕开部分 ROM 对 external files 的 FUSE 限制）
  if cp -f "$TMP" "$TMP2" 2>/dev/null &&
     chmod 644 "$TMP2" 2>/dev/null &&
     mv -f "$TMP2" "$OUT2" 2>/dev/null; then
    :
  else
    pub_fail=1
    rm -f "$TMP2" 2>/dev/null
  fi

  # external files（历史路径）
  mv -f "$TMP" "$OUT" 2>/dev/null || pub_fail=1

  # 发布失败时就到此为止：不复制、不刷新任何旧文件的时间戳，让 App 按 6 秒新鲜度自己隐藏，
  # 而不是把上一轮的读数当成这一秒的。日志限到一分钟一条，别把 fpsd.log 灌满。
  if [ "$pub_fail" = "0" ]; then
    pubfail_at=0
  elif [ "$pubfail_at" = "0" ] || [ $((now - pubfail_at)) -ge 60000 ]; then
    pubfail_at=$now
    echo "$(date +%T) publish failed: $OUT / $OUT2" >> "$SLOG"
  fi
}

# 清掉差分基线：退到后台、计数器被 -clear 重置之后，累计帧数不是同一个基数
reset_baseline() {
  rm -f "$SNAP"
  previd=""
  prevt=0
}

mkdir -p "$D" "$LOGDIR" 2>/dev/null
renice 10 $$ >/dev/null 2>&1

# 解析器缺失时直接退出，避免每秒钟静默空转
if [ ! -f "$AWK_PARSE" ] || [ ! -f "$AWK_SEL" ] || [ ! -f "$AWK_FPS" ] || [ ! -f "$AWK_ACT" ]; then
  echo "$(date +%T) missing awk parser: $AWK_PARSE / $AWK_SEL / $AWK_FPS / $AWK_ACT" >> "$SLOG"
  exit 1
fi

# 毫秒级时间：date +%s 只有秒精度，会把 120fps 算成 141fps
now_ms() {
  awk '{ printf "%d", $1 * 1000 }' /proc/uptime
}

csv_path() {
  echo "$LOGDIR/fps-$(date +%Y%m%d).csv"
}

# 追加一行：表头跟着文件走。
# 旧版只在启动和前台复检时 csv_init（最多 10 秒一次），跨午夜后的第一条数据早就
# 用 >> 写进新文件了，之后 csv_init 见文件已存在就不再补表头，那一整天都没有表头。
csv_append() {
  f=$(csv_path)
  if [ ! -s "$f" ]; then
    echo "time,fps,hz,sf_avg,note" > "$f" 2>/dev/null || return 0
  fi
  echo "$1" >> "$f"
}

# 前台判断按包名边界匹配。子串匹配会让 com.example.game 命中 com.example.game.beta：
# 同机装了相似包名的应用时，可能误采别的 SurfaceView，也可能把别的应用当前台。
is_target_fg() {
  case "$1" in
    "$TARGET_PKG"/*|*[!A-Za-z0-9_.]"$TARGET_PKG"/*) return 0 ;;
  esac
  return 1
}

prevt=0
tick=0
need_clear=0
fg_checked_at=0
fg=-1
lastidle=0
zeros=0
previd=""
# 这一段 stall 是否已经补探过前台（见下面的零帧判断）
stallprobe=0
# 上一次记 publish failed 的时刻（毫秒），用来限流日志
pubfail_at=0

echo "$(date +%T) daemon start pid=$$" >> "$SLOG"
tick=$(now_ms)
# 上一轮留下的快照不能当基线：进程刚重启，计数与时间都对不上
rm -f "$SNAP"

while true; do
  now=$(now_ms)

  # 心跳先写：这一拍活着的证据，与发布成败无关
  date +%s > "$BEAT" 2>/dev/null

  # 前台判断：最多 10 秒一次，且只 dump 一次（每次 dumpsys activity 都要拿 AM/WM 的锁，
  # 3 秒一轮、还带一次补偿调用，在 120fps 游戏里会变成周期性卡顿）
  # 各 ROM/版本输出标签不同：topResumedActivity= / mResumedActivity: / ResumedActivity:，
  # 优先 topResumedActivity，其余写法只在没有 top 时回退（见 scripts/top_activity.awk）
  if [ "$fg" = "-1" ] || [ $((now - fg_checked_at)) -ge 10000 ]; then
    act=$(timeout 5 dumpsys activity activities 2>/dev/null | awk -f "$AWK_ACT")
    if [ -n "$act" ]; then
      if is_target_fg "$act"; then fg=1; else fg=0; fi
      fg_checked_at=$now
    else
      # dumpsys 被限流 / 超时的时候输出是空的，不能当成"退到后台"——那会让浮层白藏 10 秒。
      # 保持上一次判断，3 秒后再试；首轮就拿不到输出时先按前台试采样。
      [ "$fg" = "-1" ] && fg=1
      fg_checked_at=$((now - 7000))
    fi
  fi

  # 不在前台：写 "-- 0"，清掉基线，一分钟记一条退出标记
  if [ "$fg" = "0" ]; then
    printf -- "-- 0\n" > "$TMP"; publish
    reset_baseline
    if [ $((now - lastidle)) -ge 60000 ]; then
      csv_append "$(date +%T),,,,exit_game"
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
    reset_baseline
  fi

  # 只取带 SurfaceView 的图层：窗口层只在 UI 变化时出帧，会把数字拉得很低。
  # timestats.awk 报出所有候选图层的累计值，select_layer.awk 用上一拍快照的差值挑出
  # 这一秒还在出帧的那个：累计帧数最多的图层可能是已经停止出帧的旧实例（Activity 重建、
  # ROM 保留旧统计），按总量挑会一直锁死在它上面。
  snap=$(timeout 5 dumpsys SurfaceFlinger --timestats -dump 2>/dev/null |
         awk -v pkg="$TARGET_PKG" -f "$AWK_PARSE")
  # 差分用"取完快照"的时刻，而不是这一拍的起点：dump 本身要 150–300ms，
  # 用起点算出来的窗口比帧数实际覆盖的窗口短，会系统性把读数算高（clamp 的主因）
  dump_at=$(now_ms)

  # id / 总帧数 / 刷新率分桶 / 合并 averageFPS / droppedFrames / 与上一拍的帧差 /
  # 该图层上一拍的分桶
  # （第 5 列只进 CSV 不进计算；第 6 列为 - 表示上一拍没有这个图层，基线待建）
  id=""; bk=""; avg=""; df=""; pb=""
  if [ -n "$snap" ]; then
    printf '%s\n' "$snap" > "$SNAPT"
    # 第一拍没有上一份快照，别把不存在的路径丢给 awk（有的 awk 会往 stderr 抱怨）
    prev_arg=""
    [ -f "$SNAP" ] && prev_arg=$SNAP
    res=$(awk -v prev="$prev_arg" -v last="$previd" -f "$AWK_SEL" "$SNAPT")
    if [ -n "$res" ]; then
      set -- $res
      id=$1; bk=$3; avg=$4; df=$6; pb=$7
    fi
  fi

  # 基线按图层各取各的（第 7 列就是这个图层上一拍的分桶），所以换图层那一拍也能直接
  # 出读数；只有这一拍才冒出来的图层（Activity 重建出的新实例）才没有基线，下一拍再说。
  if [ -n "$id" ] && [ "$df" != "-" ] && [ -n "$pb" ] && [ "$pb" != "-" ] && [ "$prevt" -gt 0 ]; then
    t=$((dump_at - prevt))
    # 合法性与钳制都在 fps_delta.awk 里，非法样本不输出
    cal=$(awk -v d="$df" -v t="$t" -v pb="$pb" -v cb="$bk" -f "$AWK_FPS")
    if [ -n "$cal" ]; then
      set -- $cal
      # 零帧有两种来源，数值上分不开：真的卡住，或者"已经离开游戏、TimeStats 还留着这层的
      # 累计计数"——后者的帧差永远是 0，会被当成连续零帧。所以 stall 时补探一次前台：
      # 不在游戏里就切到"不在游戏"状态、这一拍不记；否则退到桌面后的几秒会变成假的
      # 0/stall 行（浮层先红一下 0，CSV 多出几行假记录，最后还会进导出汇总）。
      # 每段 stall 的第一拍一定探，确认真卡顿之后退到 2 秒一次：卡顿时整秒一次
      # dumpsys activity 会把 AM/WM 的锁占得更死，反而加重卡顿。
      if [ "$2" = "stall" ] && { [ "$stallprobe" = "0" ] || [ $((now - fg_checked_at)) -ge 2000 ]; }; then
        stallprobe=1
        act=$(timeout 5 dumpsys activity activities 2>/dev/null | awk -f "$AWK_ACT")
        if [ -n "$act" ]; then
          if is_target_fg "$act"; then
            fg_checked_at=$now
          else
            # 不在游戏里：不记这一拍，状态切到"不在游戏"，下一拍走正常的 "-- 0" 分支
            fg=0
            fg_checked_at=$now
            zeros=0
            stallprobe=0
            reset_baseline
            continue
          fi
        fi
      fi
      printf -- "%s %s\n" "$1" "$3" > "$TMP"
      publish
      csv_append "$(date +%T),$1,$3,$avg,$2"
      # 出了 stall 就清标志：下一段 stall 的第一拍重新立刻探
      [ "$2" = "stall" ] || stallprobe=0
    fi
    if [ "$df" -eq 0 ]; then zeros=$((zeros + 1)); else zeros=0; fi
  fi

  # 本拍快照留档给下一拍算帧差；没有匹配到图层就清掉，避免下一拍拿旧基线乱减
  if [ -n "$snap" ]; then
    mv -f "$SNAPT" "$SNAP" 2>/dev/null
    previd=$id; prevt=$dump_at
  else
    reset_baseline
  fi

  # 连续 3 秒零帧：可能锁在不出帧的图层上，或计数器冻结，下一轮重建基线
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
