#!/system/bin/sh
# 看护脚本：保证采集进程和浮层 App 都在跑，被杀后自动拉起
#
#   - 采集进程不在 -> 拉起
#   - 进程在但采集心跳超过 120 秒没更新（卡死）-> 杀掉重启
#   - 浮层 App 进程不在 -> 直接拉起 OverlayService（不经过 Activity，不抢焦点）
#   - 进程被系统冻进 freezer 时真机不接受后台起服务（见 start_overlay_service 注释）：
#     App 侧用 1×1 透明可见窗口防冻结；guard 只做无焦点重试与退避，对局中绝不 am start MainActivity
#     （那会把整个 App 任务拉到前台，让 fpsd 误判退出、清 TimeStats、一局被切碎还丢样本）。

# ======== 状态转换速查（1.8.5 P3 注释整理，不改变行为）========
# guard 每轮（默认 20 秒）按以下顺序判断，只有状态变化才用 note() 落一条日志：
#   1) collect.txt=off -> 不巡检采集进程（等 App 写回 on），避免"停了又自己复活"
#   2) 采集进程：不在/重复 -> 按 starttime 选保留实例、必要时拉起或重启；心跳 >120s 才判卡死
#   3) 浮层恢复：pos=off / 用户主动停止（overlay.state stopping=1 / 无权限）-> 不动
#      - 读数新鲜且有效（reading_active）即"对局中"：只允许无焦点
#        `am start-foreground-service`，失败按 SERVICE_RETRY_GAP=120s 退避，绝不 `am start MainActivity`
#      - 不在对局：进程缺失时可按服务未导出/权限拒绝特征退回 WakeActivity（1.8.20+ 才有入口）；服务失联且读数 `--` 时等进游戏
#      - 进程被冻结：先看读数再决定是否无焦点拉服务；仍冻结则等退出对局后恢复
#   4) 日志：note() 去重 + 每轮顶部按 LOG_MAX 轮转；历史目录按 PRUNE_INTERVAL 清 30 天前 CSV
# 故障日志：`guard: ...` 前缀（拉起失败/仍冻结/权限未授/状态未知/collect 开关切换等）都在
# /data/local/tmp/fpsd.log，与 fpsd.sh 共用并由这里统一轮转。

# ======== 配置（与 fpsd.sh 保持一致）========
APP_PKG=com.libai4hao.fpsoverlay
DAEMON=/data/local/tmp/fpsd.sh
# 采集进程的命令行精确匹配。
# 宽匹配（只写 "sh $DAEMON"）会命中任何命令行里带这个路径的进程：部署脚本的
# `setsid sh /data/local/tmp/fpsd.sh ...`、guard 自己的 pgrep 都在其中。真机上出现过
# guard 把正在部署的 shell 当成"第二个采集进程"杀掉（adb 退出码 143）。
DAEMON_RE="^sh $DAEMON\$"
# 采集心跳：fpsd.sh 每拍无条件刷新，不经过 publish
BEAT=/data/local/tmp/fpsd.beat
# 采集进程自己写的单实例指针，去重时优先认它
PIDF=/data/local/tmp/fpsd.pid
# ===========================================

LOG=/data/local/tmp/fpsd.log
FPSFILE=/sdcard/Android/data/$APP_PKG/files/fps.txt
FPSFILE2=/data/local/tmp/fps.txt
POSFILE=/sdcard/Android/data/$APP_PKG/files/pos.txt
# 采集开关：off = 用户在设置页点了「停止采集」，采集进程已退出，guard 不能再拉起它
# （否则 20 秒后自己复活，和"停了"的语义相反）。pos.txt 只管浮层显隐，两者互不替代。
COLLECTFILE=/sdcard/Android/data/$APP_PKG/files/collect.txt
# 浮层 Service 的健康状态：App 侧每 10 秒覆盖写一次（attached / pos / retry 变化时立即写）。pidof 只能证明"进程还在"，
# 证明不了 Service 还在——addView 重试到上限后 OverlayService 会 stopSelf()，
# 进程留着、服务已经停了，只按 pidof 判活会把这种情况当成"已恢复"。
STATE=/sdcard/Android/data/$APP_PKG/files/overlay.state
# 心跳超过这个秒数没更新，判 Service 失联（App 每 10 秒写一次：留 3 个周期，可容忍丢 2 次写）
SERVICE_STALE=30
# 服务失联后的重试间隔：不设间隔的话，悬浮窗权限一直没给时每 20 秒拉起一次服务
# （虽不抢焦点，但会空转）；对局中冻结/进程丢失也按这个间隔重试，避免每轮都打日志/拉进程
SERVICE_RETRY_GAP=120

# 测试里指到临时目录；真机上就是 /sys/fs/cgroup
CGROUP_ROOT=${CGROUP_ROOT:-/sys/fs/cgroup}
# 回车符常量：state_field 用它去掉 CRLF 文件末尾的 \r（mksh / dash 都没有 $'\r' 语法，
# guard 里也不允许调格式化输出命令；启动时 fork 一次 tr 取到，之后 state_field 全程 0 fork）
CR=$(echo x | tr x '\015')

# 日志用量：guard 与 fpsd 共用 fpsd.log，采集侧只追加，guard 统一在每轮顶部按 LOG_MAX 轮转。旧版两边都不轮转，
# pos=off 时每 20 秒写一行"不拉起浮层"，一天 4300 行；再叠上采集侧的 need_clear / 无图层提示，跑几天就能把
# /data/local/tmp 顶满，出事时那份日志也翻不动。
# 两条约束：状态没变就不写（note），大小超了就挪成 .1（rotate_log）。
# 大小检查放在每轮循环顶部，而不是只挂在写入路径上——状态稳定时根本不写日志，
# 挂在写入路径上就永远轮转不了；fpsd 写进去的量也因此一并被封住。
LOG_MAX=1048576
# 历史数据保留：App 侧 files/history 与 Download 那份各一天一个文件，不清就一直长。
# 30 天按 mtime 删，单文件 2MB 上限由采集侧轮转换成 -2.csv 承担（见 fpsd.sh）。
# 每轮 20 秒都 find 两个目录没必要，按小时跑一次。
HIST_KEEP_DAYS=30
PRUNE_INTERVAL=3600
FILES_DIR=/sdcard/Android/data/$APP_PKG/files
HISTDIR="$FILES_DIR/history"
CSV_DIR=/sdcard/Download/DFM-FPS
prune_at=0
# 上一轮的采集开关值（"" = 还没判过），用来只在状态变化时记日志
collect_last=""
last_note=""
# 上一次尝试恢复浮层 Service 的时刻（epoch 秒），用来给"权限一直没给"的情况退避
svc_retry_at=0

rotate_log() {
  sz=$(wc -c < "$LOG" 2>/dev/null)
  # wc 读不到（文件刚建/被轮转走）时按 0 算，不要把空串喂给 test
  case "$sz" in ''|*[!0-9]*) sz=0 ;; esac
  if [ "$sz" -gt "$LOG_MAX" ]; then
    mv -f "$LOG" "$LOG.1" 2>/dev/null
  fi
  return 0
}

logline() {
  rotate_log
  echo "$(date +%T) $1" >> "$LOG"
}

# 30 天前的 fps-*.csv 直接删。目录不存在（没跑过采集、App 没装）就跳过。
# find -delete 不是所有 toybox 都有，失败退回 -exec rm；两条都失败也只是这轮没清，不阻塞守护。
prune_history() {
  t=$(date +%s)
  case "$t" in ''|*[!0-9]*) return 0 ;; esac
  [ $((t - prune_at)) -ge "$PRUNE_INTERVAL" ] || return 0
  prune_at=$t
  for dir in "$HISTDIR" "$CSV_DIR"; do
    [ -d "$dir" ] || continue
    find "$dir" -type f -name 'fps-*.csv*' -mtime +"$HIST_KEEP_DAYS" -delete 2>/dev/null && continue
    find "$dir" -type f -name 'fps-*.csv*' -mtime +"$HIST_KEEP_DAYS" -exec rm -f {} + 2>/dev/null
  done
  return 0
}

# 同一句话只记一次：状态翻转时才落新行，同一状态持续多久都不会刷屏
note() {
  [ "$1" = "$last_note" ] && return 0
  last_note=$1
  logline "$1"
}

logline "guard start pid=$$"

# 文件 mtime（epoch 秒）；取不到时输出空串
file_mtime() {
  date -r "$1" +%s 2>/dev/null
}

# 文件年龄（秒）；取不到 mtime 时输出空串。
# 时钟回拨时 mtime 可能落在"未来"，差值成负数会让判活/判新鲜全部失真，按 0 算。
file_age() {
  mt=$(file_mtime "$1")
  [ -n "$mt" ] || return 0
  age=$(( $(date +%s) - mt ))
  [ "$age" -lt 0 ] && age=0
  echo "$age"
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
  logline 'guard: start fpsd'
  setsid sh "$DAEMON" >/data/local/tmp/fpsd.out 2>&1 < /dev/null &
}

# 直接启动浮层的前台服务：1.8.4 起 OverlayService 导出，并挂 android:permission=DUMP
# （signature|privileged，只有 shell/root 持用），所以 adb shell 可以无焦点拉起它。
# 相比 am start MainActivity：不创建 Activity、不改变前台焦点；服务已存在时 onStartCommand
# 返回 START_STICKY 幂等，不会重建浮层。
# 真机实测（PKG110 / Android 17）：
#   - 进程缺失（含 am force-stop）或进程在但服务停止：直接起服务成功，top 不变；
#   - 进程已经冻在 freezer（cgroup.freeze=1）：ColorOS 拒绝 startService，am 打印
#     "Not found; no service started." / 非零，也不会因此解冻 —— 所以防冻结靠 App 侧
#     无读数时保留 1×1 透明可见窗口（OverlayService.setCompactWindow），冻结分支仍尝试
#     起服务（别的 ROM 可能有效）但绝不退回 am start 抢焦点。
# am 遇到权限拒绝/服务不存在时可能仍返回 0，所以既看退出码也看输出。
# 失败特征与 docs/contracts/runtime-protocol.md 第 4 节一致：rc≠0、空输出、
# Error/Exception/Permission Denial/Not found/no service started/Requires permission。
# 返回 0 = 启动失败（函数名读作"服务启动失败了吗"）。
service_start_failed() {
  [ "${2:-0}" -eq 0 ] || return 0
  [ -n "${1:-}" ] || return 0
  case "$1" in
    *Error*|*Exception*|*"Permission Denial"*|*"Not found"*|*"no service started"*|*"Requires permission"*) return 0 ;;
  esac
  return 1
}

start_overlay_service() {
  out=$(am start-foreground-service -n $APP_PKG/.OverlayService 2>&1)
  rc=$?
  service_start_failed "$out" "$rc" && return 1
  return 0
}

# 真正的采集进程 pid（每行一个），按真实启动先后排序：早的在前，最新的一行在最后。
# `pgrep -f` 还会命中采集进程自己的子 shell：sh 跑管道时会 fork 一个 argv 与父进程
# 完全相同的子进程（`$(外部命令 | awk ...)` 这种命令替换），而 fpsd 每拍都有一两个这样的管道。
# 真机 2026-12-10 实测：guard 每 6–7 分钟就会"发现 2 个 fpsd"，第二次 `pgrep` 又只剩一个。
# 这些子 shell 的父进程就是采集进程本身，按 ppid 排掉；不排的话更糟——kill_dups 保留的是
# "最新那个"，那正是刚 fork 出来的子 shell，反过来把真进程杀掉。
#
# 排序必须用 /proc/PID/stat 第 22 列（starttime），不能用 pid 大小，更不能按字符串排：
# `sort -u` 下 "10000 9999" 的最后一行是 9999，去重时正好杀错新进程；而 pid 本身会复用，
# 大 pid 也不等于后启动。
list_daemons() {
  all=$(pgrep -f "$DAEMON_RE" | sort -u)
  # shellcheck disable=SC2086  # 故意按空格拼成 pid 列表，用来判断"父进程是不是也在候选里"
  # 1.8.11：用内建循环 + echo 拼串/输出（mksh 没有内建格式化输出命令，旧写法每调一次都 fork 一个外部进程）
  allsp=""
  for p in $all; do allsp="$allsp$p "; done
  for p in $all; do
    # 1.8.21：原来每个 pid 起两次 awk 读 /proc/$p/stat（ppid=$4、starttime=$22），空闲时 guard 每 20 秒
    # 也要起 2–3 个 awk；改成内建 read + set -- 切词，0 fork。comm 可能带空格或括号（`(a) b)`），
    # 所以先剥到最后一个 ") "：其后第 1 个词是 state（字段 3）、第 2 个是 ppid（字段 4）、
    # 第 20 个是 starttime（字段 22）。读不到（进程刚退出 / 没权限）就跳过，与旧 awk 空输出时
    # 空 ppid 命中 `"  "` 被当父进程过滤掉的结果一致。
    _sl=""
    { IFS= read -r _sl < "/proc/$p/stat"; } 2>/dev/null
    case "$_sl" in
      *') '*) _sl=${_sl##*') '} ;;
      *) continue ;;
    esac
    set -f
    # shellcheck disable=SC2086  # 故意按空格切词取字段（stat 只有数字与单字母状态，不含通配符）
    set -- $_sl
    set +f
    pp=${2:-}
    case " $allsp " in
      *" $pp "*) continue ;;
    esac
    st=${20:-}
    case "$st" in ''|*[!0-9]*) st=0 ;; esac
    echo "$st $p"
  done | sort -n -k1,1 -k2,2 | while read -r _sd _sp; do [ -n "$_sp" ] && echo "$_sp"; done
}

# 去重时保留哪个实例：优先 fpsd.pid 里那个自己写的单实例指针（命令行对得上、心跳新鲜），
# 它比"pid 大小"和"启动时间"都更贴近"正在正常采集的那个"；指针缺失/失效时才退回
# list_daemons 的最后一员（启动时间最新）。
keeper_pid() {
  cand=$(cat "$PIDF" 2>/dev/null)
  if [ -n "$cand" ] && kill -0 "$cand" 2>/dev/null; then
    cb=$(tr '\0' ' ' < "/proc/$cand/cmdline" 2>/dev/null)
    case "$cb" in
      "sh $DAEMON "*)
        age=$(file_age "$BEAT")
        if [ -n "$age" ] && [ "$age" -le 10 ]; then
          echo "$cand"
          return 0
        fi
        ;;
    esac
  fi
  list_daemons | tail -n 1
}

# 杀掉保留实例以外的采集进程，杀完必须回读确认。
# 被 SIGSTOP / 系统 freezer 挂住的进程收不到 TERM（信号会一直挂着），必须先 CONT 放它跑一下
# 才能杀掉；否则它名字一直在，`pgrep | wc -l` 长期是 2，guard 会卡在去重分支不再判活。
# 真机 2026-12-10 还出现过 TERM 发出去没生效、连续 7 拍都记"保留最新"却始终是 2 个进程，
# 半小时里 CSV 写了 139 个重复时间戳：只发信号不算完，要回读、要留 pid+状态、要补一刀 KILL。
kill_dups() {
  keep=$(keeper_pid)
  for p in $(list_daemons); do
    [ "$p" = "$keep" ] && continue
    kill -CONT "$p" 2>/dev/null
    kill "$p" 2>/dev/null
  done

  sleep 1
  n2=$(list_daemons | wc -l)
  [ "$n2" -gt 1 ] || return 0

  # 还有残留：记下 pid 与进程状态（D=不可中断、T=挂起），只补刀保留实例以外的
  detail=""
  for p in $(list_daemons); do
    [ "$p" = "$keep" ] && continue
    # 1.8.21：状态字段与 list_daemons 同一套内建切词（原来再起一个 awk 读 $3）
    _sl=""
    { IFS= read -r _sl < "/proc/$p/stat"; } 2>/dev/null
    case "$_sl" in
      *') '*) _sl=${_sl##*') '} ;;
      *) _sl="" ;;
    esac
    set -f
    # shellcheck disable=SC2086
    set -- $_sl
    set +f
    st=${1:-}
    detail="$detail $p(${st:-?})"
    kill -CONT "$p" 2>/dev/null
    kill -9 "$p" 2>/dev/null
  done
  sleep 1
  logline "guard: TERM 未生效，残留${detail:- 未知}，已补 KILL，现存 $(list_daemons | wc -l) 个"
}

# 进程是否被系统 freezer 冻住。pidof 只能证明"这个 pid 还在"，冻住的进程
# handler 不再回调：真机 2026-12-10 从游戏切回桌面再切回来，浮层一直是隐藏的
# （窗口在、mViewVisibility=0x8），pidof 正常、服务 isForeground=true，
# 只有 /sys/fs/cgroup/.../cgroup.freeze 是 1。
# 路径在 Android 14+ 是 apps/uid_<uid>/pid_<pid>/，更早是 uid_<uid>/pid_<pid>/，两边都看。
is_frozen() {
  pid=$(pidof $APP_PKG 2>/dev/null)
  [ -n "$pid" ] || return 1
  pid=${pid%% *}
  # 1.8.21：Uid 改内建 read（原来每轮一个 awk 读 /proc/$pid/status），cgroup.freeze 也改内建 read（少一个 cat）
  [ -r "/proc/$pid/status" ] || return 1
  uid=""
  while read -r _fk _fv _fr; do
    if [ "$_fk" = "Uid:" ]; then uid=$_fv; break; fi
  done < "/proc/$pid/status"
  [ -n "$uid" ] || return 1
  for f in "$CGROUP_ROOT/apps/uid_$uid/pid_$pid/cgroup.freeze" \
           "$CGROUP_ROOT/uid_$uid/pid_$pid/cgroup.freeze"; do
    [ -r "$f" ] || continue
    _fz=""
    { IFS= read -r _fz < "$f"; } 2>/dev/null
    [ "$_fz" = "1" ] && return 0
  done
  return 1
}

# 读数是否代表"游戏在前台"：文件新鲜（6 秒内）且首行不是 "--"。
# 只在真要看浮层的时候才去解冻，免得游戏没开也每 20 秒把进程叫醒一次。
#
# 挑文件的规则必须和 App 的 OverlayReader.sample() 完全一致：两份读数按 mtime 从新到旧，
# 同一秒打平时 /data/local/tmp 那份优先（与 App 倒序排序平局时保留的顺序一致）；最新一份已过期就两份都算过期。
# "--" 是空闲；无效行（空串 / --foo / abc / NaN 等）跳过试下一份；有效数字才算活跃。
# 旧版固定先看 external 再看 /data/local/tmp，见到第一份不是数字就直接返回——而 App 可能
# 正在读另一份已经更新成新帧率的文件。两边判断相反时，App 显示正常、guard 认为游戏不在前台，
# 被冻结的进程就永远等不到唤醒。
reading_active() {
  m1=$(file_mtime "$FPSFILE")
  m2=$(file_mtime "$FPSFILE2")
  order=""
  if [ -n "$m1" ] && [ -n "$m2" ]; then
    if [ "$m2" -ge "$m1" ]; then order="$FPSFILE2 $FPSFILE"; else order="$FPSFILE $FPSFILE2"; fi
  elif [ -n "$m2" ]; then
    order="$FPSFILE2"
  elif [ -n "$m1" ]; then
    order="$FPSFILE"
  else
    return 1
  fi

  for f in $order; do
    a=$(file_age "$f")
    [ -n "$a" ] && [ "$a" -le 6 ] || continue
    first=$(head -n 1 "$f" 2>/dev/null | tr -d '\r')
    # 空文件是 publish() 刚截断的那一瞬间，读不到内容不等于"游戏在前台"
    [ -n "$first" ] || continue
    # 与 Java Reading.readingTokenState() 同一套规则（docs/contracts/runtime-protocol.md）：
    # 精确 "--" = 空闲；纯十进制数字（可带小数点）= 有效；其它（--foo / abc / NaN / 负数…）
    # = 非法行，跳过试下一份。1.8.5 前用 `--*` 且把任意非空首行都当有效，与 App 边界不一致。
    set -- $first
    tok=${1:-}
    case "$tok" in
      --) return 1 ;;
      ''|*[!0-9.]*|.*|*.|*.*.*) continue ;;
    esac
    return 0
  done
  return 1
}

# 从 overlay.state 里取一个字段；文件缺失时输出空串
# 1.8.15：原来 tr | tr | sed | head 每调一次 fork 4 个外部进程（一轮最多 4 次 = 16 个，
# 占 guard 每轮外部进程的大头），改成内建 read + 参数展开切词，0 fork。
# overlay.state 是 App 写的一行 "key=value key=value ..."（允许 CRLF）。
state_field() {
  [ -r "$STATE" ] || return 0
  _stline=""
  _stval=""
  if IFS= read -r _stline < "$STATE" 2>/dev/null || [ -n "$_stline" ]; then
    _stline=${_stline%"$CR"}
    set -f
    for _kv in $_stline; do
      case "$_kv" in
        "$1="*) _stval=${_kv#*=}; break ;;
      esac
    done
    set +f
  fi
  [ -n "$_stval" ] && echo "$_stval"
  return 0
}

# Service 心跳距今的秒数；没有状态文件或字段不合法时输出空串（"未知"，不是"已死"）
state_age() {
  b=$(state_field beat)
  case "$b" in ''|*[!0-9]*) return 0 ;; esac
  echo $(( $(date +%s) - b ))
}

# 悬浮窗权限：denied 时反复 am start 只会在游戏上闪一下选择器，没有任何恢复作用。
# 查不到（老 ROM 没有 appops）时按"可能可以"处理，不能因此放弃恢复。
overlay_perm() {
  o=$(appops get "$APP_PKG" SYSTEM_ALERT_WINDOW 2>/dev/null)
  case "$o" in
    *deny*) echo deny ;;
    *allow*) echo allow ;;
    *) echo unknown ;;
  esac
}


while true; do
  # 每轮先查一次日志大小：这是唯一一个能封住"fpsd 一直往里写"的地方，
  # 只在自己的写入路径上查，会在状态稳定时永远不触发
  rotate_log
  # 历史文件按小时清一次 30 天前的（内部有时间闸门，不是每轮都 find）
  prune_history

  # 采集开关：用户点了「停止采集」就什么都不做——既不拉起采集，也不去唤醒浮层。
  # 采集侧已经发布过 "-- 0"，浮层会按 6 秒新鲜度自己隐藏。
  # 只在状态变化时记一条：每 20 秒记一次会把只有 1MB 的日志刷满。
  # tr -d '\r'：开关文件带 CRLF 时值是 "off\r"，直接比较会认不出来，守护就白拉一晚上采集
  # 1.8.21：改内建 read + 手工去 CR（原来每轮 fork 一个 tr，与采集侧开关文件同一套写法）
  collect=""
  { IFS= read -r collect < "$COLLECTFILE"; } 2>/dev/null
  collect=${collect%"$CR"}
  if [ "$collect" = "off" ]; then
    [ "$collect_last" = "off" ] || note "guard: collect=off，不拉起采集（等 App 写回 on）"
    collect_last=off
    sleep 20
    continue
  fi
  if [ "$collect_last" != "on" ]; then
    [ "$collect_last" = "off" ] && note "guard: collect=on，恢复巡检"
    collect_last=on
  fi

  # 用 list_daemons 而不是裸 pgrep：要排掉采集进程自己的管道子 shell（见上面的说明）。
  # 1.8.11：一轮只取一次快照，计数用内建循环（不 fork wc）；去重日志复用这份快照，
  # kill_dups 内部仍重新调 list_daemons 回读真实进程状态，不复用旧快照。
  daemons=$(list_daemons)
  n=0
  for p in $daemons; do n=$((n + 1)); done
  if [ "$n" -lt 1 ]; then
    start_daemon
  else
    if [ "$n" -gt 1 ]; then
      # 两个采集进程会同时写 CSV，产生重复行/跳秒：只留一个（优先 fpsd.pid，其次启动时间最新）
      pids=""
      for p in $daemons; do pids="$pids$p "; done
      keep=$(keeper_pid)
      logline "guard: 发现 ${n} 个 fpsd（${pids% }），保留 $keep"
      kill_dups
    fi

    # 判活放在去重之后，且不管上面有没有去重都要跑：留着一个杀不掉的旧进程时，
    # 不能因此就不再判断心跳
    age=$(beat_age)
    if [ -n "$age" ] && [ "$age" -gt 120 ]; then
      logline "guard: 采集心跳 ${age}s 未更新，重启"
      pkill -f "$DAEMON_RE"
      sleep 1
      # 同上：挂起状态的老进程 TERM 杀不掉，CONT 之后补一刀
      for p in $(list_daemons); do
        kill -CONT "$p" 2>/dev/null
        kill "$p" 2>/dev/null
      done
      # 确认清干净再拉起，否则新旧并存又要走一轮去重
      sleep 1
      for p in $(list_daemons); do
        kill -9 "$p" 2>/dev/null
      done
      start_daemon
    fi
  fi

  apppid=$(pidof $APP_PKG 2>/dev/null)
  apppid=${apppid%% *}
  # 1.8.21：内建 read 代替 cat（每轮少 fork 一个进程；pos.txt 是单行）
  pos=""
  { IFS= read -r pos < "$POSFILE"; } 2>/dev/null

  if [ -z "$apppid" ]; then
    # 用户点过「关闭浮层」就别再拉起，否则每 20 秒复活一次
    if [ "$pos" = "off" ]; then
      # 这里原来每 20 秒一行：用户关掉浮层、把采集也停了之后，一天能写 4300 行
      note "guard: pos=off, 不拉起浮层"
    elif reading_active; then
      # 对局中进程不在：只拉起 Service，不能 am start Activity。
      # 真机实测 force-stop 后 am start-foreground-service 能直接起进程与服务、top 不变；
      # 旧版在 Android 17 上广播起 FGS 被拒后回退 am start，整个 App 任务被拉到前台，
      # fpsd 立刻记"已退出"、清 TimeStats，下一拍再"进入"，对局被切成两段并留 20 秒空窗。
      if [ $(( $(date +%s) - svc_retry_at )) -ge "$SERVICE_RETRY_GAP" ]; then
        svc_retry_at=$(date +%s)
        if start_overlay_service; then
          logline "guard: 进程不在，直接拉起浮层服务（不拉起界面）"
        else
          note "guard: 进程不在且浮层服务拉起失败，对局中不拉起界面（等退出对局后恢复）"
        fi
      fi
    else
      # 不在对局：先试无焦点拉起服务；1.8.20+ 服务未导出/权限拒绝特征时退回 WakeActivity 解冻
      if start_overlay_service; then
        note "guard: start overlay service"
      else
        note "guard: start overlay app"
        am start -n $APP_PKG/.WakeActivity >/dev/null 2>&1
      fi
    fi
  elif is_frozen; then
    # 进程在但被系统 freezer 冻住：1.8.4 起主要靠 App 侧 1×1 透明可见窗口防止进入冻结态。
    # 万一仍被冻住，ColorOS 会拒绝后台起服务（am 报 Not found）、广播也进不去，且没有任何
    # 不抢焦点的 shell 手段能解冻——只能每 120 秒无焦点重试一次起服务（其他 ROM 可能有效），
    # 绝不对局中 am start 抢焦点；解不开就等退出对局后系统解冻/下次进对局前恢复。
    # pos=off（用户点过"关闭浮层"）时不解冻：拉起来只会读 off 立刻自停，每 20 秒空转一轮。
    if [ "$pos" = "off" ]; then
      note "guard: pos=off, 不拉起浮层"
    elif reading_active; then
      if [ $(( $(date +%s) - svc_retry_at )) -ge "$SERVICE_RETRY_GAP" ]; then
        svc_retry_at=$(date +%s)
        if start_overlay_service; then
          logline "guard: 浮层进程被冻结，已直接拉起前台服务"
        else
          note "guard: 浮层进程被冻结，服务拉起失败，对局中不抢焦点"
        fi
        sleep 2
        if is_frozen; then
          note "guard: 浮层进程仍被冻结，对局中不拉起界面（等退出对局后恢复）"
        fi
      fi
    fi
  elif [ "$pos" = "off" ]; then
    note "guard: pos=off, 不拉起浮层"
  else
    # 进程在 ≠ Service 在：addView 重试到上限（约两分钟）后 OverlayService 会 stopSelf()，
    # 进程留着、服务已经停了。只按 pidof 判活会把这种情况当成"已恢复"，用户只能手动重开 App。
    # 这里看 Service 自己写的心跳：缺失 = 未知（老版本 App 不写，不能当成已死），
    # 超时 = 确认失联，才尝试恢复。
    sa=$(state_age)
    if [ -z "$sa" ]; then
      note "guard: 浮层服务状态未知（无 overlay.state）"
    elif [ "$sa" -gt "$SERVICE_STALE" ]; then
      if [ "$(state_field stopping)" = "1" ]; then
        note "guard: 浮层服务已按命令停止"
      elif [ "$(overlay_perm)" = "deny" ]; then
        # 没给悬浮窗权限时拉起只会让服务再重试两分钟后自停
        note "guard: 服务未运行，悬浮窗权限未授予，跳过拉起"
      elif ! reading_active; then
        # 游戏不在前台时没有浮层可看，等进游戏那一拍再恢复
        note "guard: 服务未运行，游戏不在前台，等进游戏再拉起"
      elif [ $(( $(date +%s) - svc_retry_at )) -lt "$SERVICE_RETRY_GAP" ]; then
        # 刚试过还没恢复：退避，别每 20 秒重复拉服务/打日志
        :
      else
        svc_retry_at=$(date +%s)
        logline "guard: 服务未运行（心跳 ${sa}s，attached=$(state_field attached)，retry=$(state_field retry)），直接拉起前台服务"
        if ! start_overlay_service; then
          note "guard: 服务拉起失败，对局中不拉起界面"
        fi
        sleep 2
        sa2=$(state_age)
        if [ -z "$sa2" ] || [ "$sa2" -gt "$SERVICE_STALE" ]; then
          note "guard: 服务仍未恢复，对局中不拉起界面（等退出对局后恢复）"
        fi
      fi
    fi
  fi

  sleep 20
done
