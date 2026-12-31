#!/system/bin/sh
# 实时帧率采集守护（在 adb shell / uid 2000 下常驻运行）
#
# 做什么：
#   1) 每拍（默认 1 秒；App 设置页开了 2 秒省电档时 2 秒，见 files/rate.txt）读一次
#      `dumpsys SurfaceFlinger --timestats -dump`，按包名匹配出帧的 SurfaceView 图层，
#      挑出这一拍还在出帧的那个，对 totalFrames 做差分，用 /proc/uptime 的毫秒时间算速率
#   2) 结果写给浮层 App（共享文件），同时每拍追加一行 CSV 便于事后复盘
#
# 1.8.10：采集热路径减负（不改采样语义）——mksh 内建 echo / rename 代替外部 printf / mv，
# umask 022 免每拍 chmod，awk 预过滤非图层行，dump 直接进 awk 管道（不再落 /data 文件）。
# 产物：
#   /sdcard/Android/data/<APP_PKG>/files/fps.txt   "<fps> <hz> <帧间隔P95> <卡顿%> <温度℃> <温度来源>"，
#                                                  游戏不在前台时 "-- 0"；各项算不出来时写 "-"，
#                                                  温度来源是 BAT / SOC / CPU（1.7.7 起）
#   /data/local/tmp/fps.txt                        同一份内容的镜像（0644，App 优先读）
#   /data/local/tmp/fpsd.beat                      采集心跳，每拍无条件刷新，给守护脚本判活
#   /data/local/tmp/fpsd.ver                       脚本版本（SCRIPT_VER，0644）：App 设置页拿它和
#                                                  App versionName 比对，不一致提示"采集脚本需重新部署"（1.8.2 起）
#   /data/local/tmp/fpsd-hist.txt                  最近 10 拍的直方图窗口（算 P95 用）
#   /data/local/tmp/fpsd.pid                       当前采集进程 pid（单实例自检）
#   /sdcard/Android/data/<APP_PKG>/files/history/fps-YYYYMMDD.csv   同一行双写一份，App 历史页读它
#   /sdcard/Download/DFM-FPS/fps-YYYYMMDD.csv                       人看/电脑端取
#       time,fps,hz,sf_avg,note,dropped,jank,interval_p95,latency_p95,pkg,mono_ms,session
#       （十二列 v4；口径见 docs/data-format.md）

# ======== 状态转换速查（1.8.5 P3 注释整理，不改变行为）========
# 采集循环围绕"游戏是否在前台 / 是否同包 / 是否在停止采集"三个判断推进：
#   collect=off  -> 每 5 秒看一次 collect.txt；为 off 时发布一次 "-- 0"、执行一次
#                   `timestats -disable`、记日志后直接退出（不再出数；守护也不会再拉起）
#   不在前台     -> 发布 "-- 0"、清掉选层基线；从"在游戏中"跌出时补一条 leave（不带读数）
#                   与一条 exit_game 收尾（只写一次，空闲期不重复写空行）
#   进入游戏     -> `-clear` 清理旧图层记录、重建基线，这一拍只建基线不出版读数，之后正常出数
#   对局中       -> 每拍差分选层 -> fps / 帧间隔 P95 / 卡顿 / 温度 -> 写两份 fps.txt、心跳与 CSV
#   换目标包     -> 写一条 switch 标记（带旧包名）、`-clear`、重建基线（A→B 不混成一局）
#   冻结/短切屏  -> 前台探针看不到时先 `-clear`/重置基线，回来首拍记 resume（P95 写 `-`）
# 常见故障日志（/data/local/tmp/fpsd.log）：`publish failed`（镜像/external 写失败）、
# `need_clear` / `nolayer`（缺图层或需重新 -enable）、`collect=off`、（退出游戏）`leave` 等；
# 日志由守护侧的状态去重（note()）与每轮 LOG_MAX 轮转控制，避免长期运行顶满
# /data/local/tmp。
# 1.8.7 起每 60 秒（或离开游戏时的残窗）额外写一行 `HH:MM:SS stat <窗口>ms: n=… exp=… valid=…
# pub_tmp_ok=… pub_ext_ok=… pub_all_fail=… missed=… dump_to=… dump_err=… parse_err=… csv_err=…
# nolayer=… cycle_max=…ms cycle_avg=…ms dump_avg=…ms parse_avg=…ms calc_avg=…ms write_avg=…ms
# cpu=…%`，用于定位采集侧耗时与失败来源：valid 是采样/计算有效的拍数（1.8.9 起不再把两份
# 读数都发布失败也当成“已发布”），pub_* 是这些拍里两条发布路径各自的成败。只写日志，不改
# 读数与 CSV 的内容。

# ======== 配置 ========
# 脚本版本号：必须与 app/AndroidManifest.xml 的 versionName 相同，tests/docs/check.ps1 会核对。
# 每次起守护时写到 /data/local/tmp/fpsd.ver（0644，App 可读）。App 内更新只换 APK，
# /data/local/tmp 里的脚本要靠 Shizuku 或电脑端重新部署；两边版本对不上，设置页会提示。
SCRIPT_VER=1.8.21
# 要统计的目标应用包名，空格分隔可以写多个（同一时刻只采当前在前台的那个）。
# 默认是某款射击手游，换成你自己的即可：TARGET_PKG="com.a.game com.b.game"
TARGET_PKG=com.tencent.tmgp.dfm
# 多包名时"这一拍采的是哪个"由前台判定给出（fg_pkg）。还没命中过、或者单包场景，
# 一律用第一个包——这样老版本的 CSV（pkg 列 == TARGET_PKG）语义保持不变。
PKG_DEFAULT=${TARGET_PKG%% *}
# 浮层 App 包名，同时决定共享文件目录
APP_PKG=com.libai4hao.fpsoverlay
# 两个 awk 解析器（与脚本一起推到 /data/local/tmp）。
# 1.8.7-B：原来的 timestats + select_layer 合并成 timestats_select（解析完直接选层），
# frame_pct + jank_delta 合并成 hist_stats（同时把窗口裁剪回 HIST），fps_delta 的整数
# 逻辑内联成 shell 函数 calc_fps_delta——每拍少 5 次 fork 和一次中间文件读写。
# 1.8.16：hist_stats 也算进 timestats_select 同一次调用（每拍只起一个 awk），见下方 HIST 注释。
AWK_TS=/data/local/tmp/timestats_select.awk
AWK_ACT=/data/local/tmp/top_activity.awk
# 温度：按 thermal_zone 的 type 匹配，顺序即优先级，只在 1–120℃ 之间认。
# 真机（PKG110 / Android 17）有 100+ 个 zone，读数里混着 0 和 -273000（传感器未接）。
# 名字因厂商而异：高通常见 battery / cpuss-0 / skin-msm-therm，MTK 常见 mtktsbattery /
# mtktscpu，三星常见 battery。这里只写"电池温度"的几个精确名，其余靠下面的 *batt* 兜底。
#
# 分三层，每层都带来源标签（浮层据此写"电池41℃"还是"SoC45℃"）：
#   1) 电池精确名 battery / battery_therm / mtktsbattery，再退到 type 里带 *batt* 的节点 → BAT
#   2) 都没有就问 dumpsys battery（0.1℃ 口径）→ BAT
#   3) 电池一个都读不到，才退 SoC / CPU 白名单（socd / cpuss-0 …）→ SOC / CPU
#
# 为什么必须带标签：把 socd / cpuss-0 的值直接写进第 5 列，等于在没有电池节点的 ROM 上
# 把 45℃ 的 SoC 标成电池温度（1.7.4 复核发现），比写 "-" 更误导。宁缺毋滥，但也别把
# 好不容易读到的温度直接丢掉——标上来源就是真话。皮肤温度（skin-msm-therm）既不是电池
# 也不是 SoC/CPU，不在任何一层里，读不到就写 "-"。
#
# 单位只按 milli-degree 解释（÷1000），不再按量级猜：
#   27900 → 27℃   8500 → 8℃   33500 → 33℃
# 旧版按量级猜（>=1000 就当百分之一度），8.5℃ 会算成 85℃——冬天、空调房、室外导航
# 整屏假高温。真正的 mV 节点（如 vbat 4185）本来就不在这份白名单里，不需要为它猜单位。
# 白名单与 *batt* 兜底都没命中时，再问 dumpsys battery（0.1℃ 口径，见 read_temp_dumpsys）。
# 三层都是电池温度，优先级从高到低；读到的值一律标 BAT（见下面的 TEMP_SRC）。
TEMP_TYPES="battery battery_therm mtktsbattery"
# 电池节点一个都没有的 ROM，才退到 SoC / CPU 节点，并**标上来源**（SOC / CPU）：
# 浮层原来只写"45℃"，在那类机器上会被当成电池温度——电池 45℃ 和 SoC 45℃ 是两件严重
# 程度完全不同的事。宁可显示"电池 -"，也不把 SoC 冒充电池；真要显示就老实标 SOC。
TEMP_SOC_TYPES="socd soc_therm soc-thermal soc_max"
TEMP_CPU_TYPES="cpuss-0 cpuss-1 cpuss-2 cpu-0-0 cpu-therm cpu-therm-0"
# thermal 根目录：真机是 /sys/class/thermal，单测用假目录注入（导出即可覆盖）
TEMP_ROOT=${TEMP_ROOT:-/sys/class/thermal}
# /proc 根：真机是 /proc，单测用假目录注入（导出即可覆盖），否则前台判断没法造多 pid 场景
PROC_ROOT=${PROC_ROOT:-/proc}
# 温度是慢变量：每 TEMP_EVERY 拍读一次（1 秒档 5 拍 ≈ 5 秒，2 秒档 3 拍 ≈ 6 秒；由 apply_rate 设定）
# =====================

D=/sdcard/Android/data/$APP_PKG/files
# 包名也可以不改脚本：files/target.txt 里写一行"包名[ 包名…]"，启动时覆盖上面的默认值。
# 这样 Shizuku 把包内默认脚本释放过来时，不会把电脑端 start-mobile -Package 设的包名冲掉。
TARGET_FILE="$D/target.txt"
if [ -f "$TARGET_FILE" ]; then
  tp=$(tr -d '\r' < "$TARGET_FILE" 2>/dev/null | head -n 1)
  # 只接受包名字符（字母数字、点、下划线、空格）：空行、注释、路径一律忽略
  tp_bad=$(printf '%s' "$tp" | tr -d 'A-Za-z0-9_. ')
  if [ -n "$tp" ] && [ -z "$tp_bad" ]; then
    TARGET_PKG=$tp
    PKG_DEFAULT=${TARGET_PKG%% *}
  fi
fi
OUT="$D/fps.txt"
# 外部目录里的文件属主是 shell（0660），部分 ROM 的 FUSE/SELinux 会挡住 App 读取，
# 所以再同步一份到 /data/local/tmp（0644，App 可读）；App 两份都看，按 mtime 取新的
OUT2=/data/local/tmp/fps.txt
TMP2=/data/local/tmp/fps.txt.tmp
# 采集心跳：每拍无条件刷新，不经过 publish。守护脚本据此判活——只盯输出文件的话，
# 发布链路坏掉时会把"进程活着但写不出去"误判成"进程卡死"，而两份输出只更新了一份时
# 又会被判成健康。
BEAT=/data/local/tmp/fpsd.beat
# 脚本版本标记文件（见顶部 SCRIPT_VER）：给 App 设置页读，判断采集脚本是否跟上了 APK
VER=/data/local/tmp/fpsd.ver
LOGDIR=/sdcard/Download/DFM-FPS
# App 侧历史（1.5.0 起）：同一行再写一份到 external files 的 history/，App 直接读这里——
# 存不用碰分区存储、不用申请任何权限。Download 那份留给人看（Excel / 电脑端工具）。
# 两份是同一条行的两次追加，各自判失败；不是"写完再 cp 一份"（那是每秒 0.5MB 的写放大）。
HISTDIR="$D/history"
SLOG=/data/local/tmp/fpsd.log
# 直方图滑动窗口：每拍一行"<图层id> <present2present> <desired2present>"，只留最近 10 行。
# 1 秒窗口里只有几十到一百来帧，算 P95 会随一帧抖动跳桶，10 秒窗口才稳定。
HIST=/data/local/tmp/fpsd-hist.txt
# 1.8.16：timestats_select.awk 算完裁剪窗口先写这里，本拍合法读数成立后才 rename 提交到 HIST
HISTT=/data/local/tmp/fpsd-hist.tmp
# 1.8.20 省电档（App 设置页写 files/rate.txt）：采样周期 RATE 秒，1 = 默认，2 = 省电（dump/解析次数减半）。
# 下面所有原先按 1 秒写死的阈值统一由 apply_rate 按周期重算；热切换在读 collect.txt 的同一个
# 5 秒检查点检查（见主循环），切换时保留 SNAP/prevt 基线、清直方图窗口与连续零帧计数。
RATEFILE="$D/rate.txt"
RATE=1
apply_rate() {
  PERIOD_MS=$((RATE * 1000))
  if [ "$RATE" -ge 2 ]; then
    # 2 秒档：正常拍距 2 秒，漏一拍约 4 秒。上限放宽到 7000ms，否则偶发卡顿/漏拍会被整拍丢弃。
    CALC_MAX_MS=7000
    RESUME_MS=5000
    HIST_MAX=5          # 5 拍 × 2 秒 = 10 秒窗口，与 1 秒档 10 拍等长
    ZEROS_LIMIT=2       # 连续 2 拍零帧 ≈ 4 秒（1 秒档 3 拍）
    NOLAYER_LIMIT=15    # 15 拍 ≈ 30 秒（1 秒档 30 拍）
    TEMP_EVERY=3        # 3 拍 ≈ 6 秒读一次温度（1 秒档 5 拍 ≈ 5 秒）
  else
    CALC_MAX_MS=4000
    RESUME_MS=3000
    HIST_MAX=10
    ZEROS_LIMIT=3
    NOLAYER_LIMIT=30
    TEMP_EVERY=5
  fi
}
# 单实例自检用的 pid 文件
PIDF=/data/local/tmp/fpsd.pid
# 1.8.15：TimeStats 归属标记。本进程 -enable 成功（ts_owned=1）时建，-disable 成功后删。
# 进程被 kill -9 / 系统杀掉时 cleanup 跑不到，统计会一直开着留在系统里；下次启动见到这个
# 标记就说明上次没收到尾，补一次 -disable 再删。只是"本工具开过且没收尾"的线索，
# 不是独占锁：别的 FPS 工具同样可能开着/关着它（见 docs/architecture.md）。
TSMARK=/data/local/tmp/fpsd.ts_owned
# 采集开关（App 设置页写）：off = 停止采集并关掉 TimeStats，on / 不存在 = 正常采集。
# 和 pos.txt（只隐藏浮层、采集照常）是两个独立开关，见 docs/architecture.md。
COLLECT="$D/collect.txt"
# 上一拍的解析结果（每个图层一行），用来算帧差、挑这一秒在出帧的图层
SNAP=/data/local/tmp/fpsd-snap.txt
SNAPT=/data/local/tmp/fpsd-snap.txt.tmp
# 1.8.10：dump 不再落 /data/local/tmp 文件（/data 是 f2fs 不是 tmpfs），由主循环直接管道进
# timestats_select.awk；dumpsys 的退出码与结束时刻用 `__end <rc> <uptime秒>` 标记行带出
# （1.8.20 P2 起主 dump 用 dumpsys 自带 `-t 5` 限时，超时哨兵由 awk 改写成 rc=124）。
#
# 1.8.10 热路径约定：Android 的 /system/bin/sh 是 mksh，没有内建 printf（每调一次都 fork
# /system/bin/printf），echo、rename、read 才是内建。显式 umask 022 让新建文件直接是 0644，
# 不再每拍 chmod；mvf 优先用 mksh 内建 rename（rename(2) 原子覆盖），其它 sh 回退 mv -f。
# 注意：mksh / dash 的 echo 会解释反斜杠转义，这里写出的内容只允许数字、逗号、包名与 `--` 等安全字符。
umask 022 2>/dev/null
# 读开关文件时去掉 CRLF 用；启动时取一次，之后 5 检查点零 fork
CR=$(printf '\r')
if [ -n "${KSH_VERSION:-}" ] && [ "$(command -v rename)" = "rename" ]; then
  mvf() { rename "$1" "$2"; }
else
  mvf() { mv -f "$1" "$2"; }
fi

# 落盘：两份文件都由本拍内容各自独立发布，互不依赖（每拍都以参数直接写目标文件，不经中间文件）。
# 不能拿已经发布的 $OUT 复制出备用文件：$OUT 替换失败时
# 那份还是上一轮的内容，复制过去顺手刷新了 mtime，App 按新鲜度挑文件，就会把旧读数当成这一秒的读数。
#
# $1 = 这一行的内容（所有调用点都传入）。external 那份写不进去时（Android 11+ 上 shell 进不去别的 App 的
# Android/data 是常见形态；files/ 被系统重建后也可能只读），用它直接把同一行写进镜像——
# 两条路径互不影响，一条写不进去不会拖垮另一条。
publish() {
  # 1.8.9：两条发布路径各自记录成败（pub_tmp_ok / pub_ext_ok），调用方据此统计
  # pub_tmp_ok / pub_ext_ok / pub_all_fail；下面用两者是否都为 1 做发布失败日志限流。
  pub_tmp_ok=0
  pub_ext_ok=0

  # /data/local/tmp（0644，App 优先读这份，绕开部分 ROM 对 external files 的 FUSE 限制）。
  # 1.8.10：内建 echo 写临时文件（umask 022 下新建即 0644，不用逐拍 chmod），内建 rename 原子替换。
  if echo "$1" > "$TMP2" 2>/dev/null &&
     mvf "$TMP2" "$OUT2" 2>/dev/null; then
    pub_tmp_ok=1
  else
    rm -f "$TMP2" 2>/dev/null
  fi

  # external files（历史路径）：1.8.10 起原地覆盖（不再 rename 覆盖，少一次 FUSE 目录项操作），
  # 只在新建时 chmod 664——脚本是 shell（uid 2000），App 是另一个 uid，而在 ColorOS / Android 17
  # 上 /sdcard/Android/data 走的是 unix 权限（不看包名），660 会让 App 读不到这份读数。
  # 读方撞上截断窗口时 OverlayReader 会换读 tmpfs 那份（先写的镜像），写不进去只影响这一份。
  _out_new=0
  [ -e "$OUT" ] || _out_new=1
  if echo "$1" > "$OUT" 2>/dev/null; then
    [ "$_out_new" = "1" ] && chmod 664 "$OUT" 2>/dev/null
    pub_ext_ok=1
  fi

  # 发布失败时就到此为止：不复制、不刷新任何旧文件的时间戳，让 App 按 6 秒新鲜度自己隐藏，
  # 而不是把上一轮的读数当成这一秒的。日志限到一分钟一条，别把 fpsd.log 灌满。
  if [ "$pub_tmp_ok" = "1" ] && [ "$pub_ext_ok" = "1" ]; then
    pubfail_at=0
  else
    if [ "$pubfail_at" = "0" ] || [ $((now - pubfail_at)) -ge 60000 ]; then
      pubfail_at=$now
      echo "$(date +%T) publish failed: $OUT / $OUT2" >> "$SLOG"
    fi
  fi
}

# 主 dump（1.8.21 复审）：优先用 dumpsys 自带 `-t 5` 限时，每拍少 fork 一个 timeout 进程；
# 启动探测发现 ROM 不认 `-t`（DUMP_T=0）时回退外层 `timeout 5`。两种方式都把退出码与结束
# 时刻拼成 `__end <rc> <uptime秒>` 标记行，由 timestats_select.awk 识别并带到 stdout。
dump_main() {
  if [ "$DUMP_T" = "1" ]; then
    dumpsys -t 5 SurfaceFlinger --timestats -dump 2>/dev/null
  else
    timeout 5 dumpsys SurfaceFlinger --timestats -dump 2>/dev/null
  fi
  _drc=$?
  _up=""
  read -r _up _ < /proc/uptime 2>/dev/null
  echo
  echo "__end $_drc ${_up:-0}"
}

# 清掉差分基线：退到后台、计数器被 -clear 重置之后，累计帧数不是同一个基数。
# 直方图窗口同理必须一起清：换层/重置后首末两拍不是同一条累计曲线，差分会得到负数。
reset_baseline() {
  rm -f "$SNAP" "$HIST" "$HISTT"
  previd=""
  hist_id=""
  prevt=0
}

# 更新"连续零帧"计数 zeros（全局）：$1 = 本拍合法帧差 df（无效采样传空串）。
#   0           → 计数 +1（这一秒确实零帧）
#   正数        → 清零（出帧了）
#   空串/非数字 → 清零（没选出图层、还没基线、df 是 "-"：这是无效采样，不是"仍然零帧"）
# 1.8.2 外审复核：以前无效采样不清零，零帧 → 零帧 → 无效 → 零帧 会被拼成"连续 3 秒零帧"，
# 触发不必要的 need_clear 重建基线、白丢样本。1.8.5 复审发现调用当时仍留在合法基线分支内、
# 无效采样走不到，已挪到分支外（见主循环 zarg）。
# 用函数而不是内联 case 是为了能在 tests/shell 里单独喂序列验证；不要套 $( ) 调用——热路径少一个子 shell。
update_zeros() {
  case "$1" in
    0) zeros=$((zeros + 1)) ;;
    *) zeros=0 ;;
  esac
}

# 由帧差与耗时算速率、做区间过滤/钳制/刷新率判定（原 fps_delta.awk 内联，1.8.7-B 省一次 fork）。
# 入参：$1=帧差 d  $2=耗时毫秒 t  $3=上一拍分桶 pb  $4=本拍分桶 cb
#       $5=可选：cb 为空时直接采用的刷新率（原 -v hz= 口径，单测用；生产路径不传）
# 结果放全局 cal（"<fps> <note> <hz>"），输入不合理时 cal 为空串（与 awk 无输出等价）：
#   - t 不在 400–CALC_MAX_MS（1 秒档 4000，2 秒档 7000）、d 非数字/负数、舍入后 fps>180 都算脏数据丢弃
#   - cb 非空时 hz 取"本窗口内有新增帧的最高刷新率"：帧数没变的高刷桶说明这段时间其实跑在低刷上
#   - 0–4 帧记 stall；fps>hz 时钳制到 hz 并记 clamp
# 用前缀 _cfd_ 的全局变量而不用 local：fpsd.sh 要满足 shellcheck -s sh（POSIX 无 local）。
calc_fps_delta() {
  cal=""
  _cfd_d=$1; _cfd_t=$2; _cfd_pb=$3; _cfd_cb=$4
  case "$_cfd_d" in ''|*[!0-9]*) return 0 ;; esac
  case "$_cfd_t" in ''|*[!0-9]*) return 0 ;; esac
  # 单测会把本函数抠出来在子 shell 里跑，CALC_MAX_MS 未定义时按 1 秒档默认值
  _cfd_max=${CALC_MAX_MS:-4000}
  [ "$_cfd_t" -ge 400 ] && [ "$_cfd_t" -le "$_cfd_max" ] || return 0
  [ "$_cfd_d" -ge 0 ] || return 0
  # 原 awk 的 int(d*1000/t + 0.5)，对非负整数等价于 (d*1000 + t/2)/t（t 奇偶都一致）
  _cfd_fps=$(( (_cfd_d * 1000 + _cfd_t / 2) / _cfd_t ))
  [ "$_cfd_fps" -le 180 ] || return 0
  _cfd_hz=${5:-0}
  case "$_cfd_hz" in ''|*[!0-9]*) _cfd_hz=0 ;; esac
  if [ -n "$_cfd_cb" ]; then
    _cfd_hz=0
    _cfd_rest=$_cfd_cb
    while [ -n "$_cfd_rest" ]; do
      _cfd_item=${_cfd_rest%%,*}
      case "$_cfd_rest" in *,*) _cfd_rest=${_cfd_rest#*,} ;; *) _cfd_rest="" ;; esac
      _cfd_k=${_cfd_item%%:*}; _cfd_v=${_cfd_item#*:}
      case "$_cfd_k" in ''|*[!0-9]*) continue ;; esac
      case "$_cfd_v" in ''|*[!0-9]*) continue ;; esac
      _cfd_old=0
      _cfd_p=$_cfd_pb
      while [ -n "$_cfd_p" ]; do
        _cfd_pi=${_cfd_p%%,*}
        case "$_cfd_p" in *,*) _cfd_p=${_cfd_p#*,} ;; *) _cfd_p="" ;; esac
        case "$_cfd_pi" in
          "$_cfd_k":*)
            _cfd_ov=${_cfd_pi#*:}
            case "$_cfd_ov" in ''|*[!0-9]*) _cfd_ov=0 ;; esac
            _cfd_old=$_cfd_ov
            break ;;
        esac
      done
      if [ "$_cfd_v" -gt "$_cfd_old" ] && [ "$_cfd_k" -gt "$_cfd_hz" ]; then _cfd_hz=$_cfd_k; fi
    done
  fi
  _cfd_note=ok
  [ "$_cfd_fps" -lt 5 ] && _cfd_note=stall
  if [ "$_cfd_hz" -gt 0 ] && [ "$_cfd_fps" -gt "$_cfd_hz" ]; then
    _cfd_fps=$_cfd_hz
    _cfd_note=clamp
  fi
  cal="$_cfd_fps $_cfd_note $_cfd_hz"
}

mkdir -p "$D" "$LOGDIR" "$HISTDIR" 2>/dev/null

# pidof 可用时，"查不到进程"就是"目标应用没在跑"，可以直接判不在前台、不必 dump activity。
PIDOF_OK=0
command -v pidof >/dev/null 2>&1 && PIDOF_OK=1

# 存量文件一次性放开权限：脚本是 shell（uid 2000）、App 是另一个 uid，而在 ColorOS /
# Android 17 上 /sdcard/Android/data 走 unix 权限（不看包名）。历史目录与文件若是 2770/660，
# App 进不去也读不了，历史页会一直空着（1.7.3 真机踩过）。新建的文件在 csv_ensure 里处理。
# 单独成函数是为了能在单测里直接喂一个"存量 2770/660"的目录（见 tests/shell）：
# 这段以前只出现在脚本顶层，除了整跑一遍模拟采集没有别的验证方法。
# 失败一律吞掉：权限改不动（只读挂载、FUSE 拒绝）时采集与镜像读数都必须照常，
# 那两条路径本来就不依赖这些文件。
perm_fix() {
  chmod 2775 "$HISTDIR" 2>/dev/null
  chmod 664 "$HISTDIR"/*.csv "$OUT" 2>/dev/null
  return 0
}
perm_fix
renice 10 $$ >/dev/null 2>&1

# 解析器缺失时直接退出，避免每秒钟静默空转
if [ ! -f "$AWK_TS" ] || [ ! -f "$AWK_ACT" ]; then
  echo "$(date +%T) missing awk parser: $AWK_TS / $AWK_ACT" >> "$SLOG"
  exit 1
fi

# 文件年龄（秒）；取不到 mtime 时输出空串。
# 时钟回拨时 mtime 可能落在"未来"，差值成负数会让"新鲜度"判断全部失真，按 0 算。
file_age() {
  mt=$(date -r "$1" +%s 2>/dev/null) || return 0
  [ -n "$mt" ] || return 0
  age=$(( $(date +%s) - mt ))
  [ "$age" -lt 0 ] && age=0
  echo "$age"
}

# 毫秒级时间：date +%s 只有秒精度，会把 120fps 算成 141fps。
# 用 shell 内建 read 直接读 /proc/uptime（第一列是 "秒.小数"），不 fork awk；
# 结果放全局 ms_now，调用方用 `now_ms; now=$ms_now`——`$(now_ms)` 这种命令替换本身也会 fork 一个子 shell（1.8.2 性能项）。
#
# 1.8.14：Android 的 sh（mksh）整数算术只有 32 位（有符号，上限 2147483647）。
# 旧实现直接算 `开机秒数 * 1000`：开机满 2147484 秒（约 24.85 天）后溢出成负数，
# 主循环里 [ "$prevt" -gt 0 ] 之类的判断恒假，fps.txt 与 CSV 一行读数都写不出来；
# 到 4294968 秒（约 49.7 天）回绕成"正常"正数，之后仍周期性复发。
# 因此 ms_now 只表示"相对脚本启动（最近一次换基点）的毫秒数"（从 10000 起算，0 留给未初始化哨兵），参与算术的永远是差值：
#   ms_now   = (当前 uptime 秒 - 基点秒) * 1000 + 小数部分差
#   mono_str = 绝对毫秒，字符串拼接（"秒" + "三位小数"），不进算术；CSV 的 mono_ms 仍写绝对值，App 不用改
# 连续运行接近上限时由主循环在空闲期调用 clock_rebase 换基点（见 REBASE_MS）。
up_base_s=""
up_base_f=0
ms_now=0
mono_str=""
now_ms() {
  # 注意别用 read 的退出码判失败：模拟时钟文件没有换行符，POSIX read 在 EOF 上返回非 0
  # 但变量已经读到了；/proc/uptime 正常有换行。按读到的值校验更稳。
  read -r _up _ < /proc/uptime 2>/dev/null
  case "${_up:-}" in ''|*[!0-9.]*|.*|*.) ms_now=0; mono_str="0"; return 0 ;; esac
  _s=${_up%.*}
  _f=${_up#*.}
  if [ "$_f" = "$_up" ]; then _f=000; fi
  # 小数位数不定（内核一般 2 位，测试时钟 3 位）：按毫秒补齐或截断到 3 位
  case ${#_f} in
    1) _f=${_f}00 ;;
    2) _f=${_f}0 ;;
    *) _f=${_f%"${_f#???}"} ;;
  esac
  if [ -z "$up_base_s" ]; then
    # 相对毫秒从 10000ms 起算（基点取 10 秒前），保留 0 给 st_at / *_at 这些"未初始化"哨兵；
    # 开机不足 10 秒时基点夹到 0（ms_now 就是 uptime 毫秒，仍 >0）
    _bs=$((_s - 10))
    [ "$_bs" -lt 0 ] && _bs=0
    up_base_s=$_bs
    up_base_f=$_f
  fi
  mono_str="$_s$_f"
  # 1$_f 避免 08 这类前导零被 shell 当八进制；(秒差) 由 REBASE_MS 保证在 32 位余量内
  ms_now=$(( (_s - up_base_s) * 1000 + 1$_f - 1$up_base_f ))
}

# 绝对 uptime 毫秒（timestats_select.awk 的 __end 标记给的是绝对值，可能是 3000000250 这类超出 32 位
# 的字符串）→ 相对同一基点的毫秒。拆字符串取"秒"与"后三位小数"再算差值，不直接拿绝对毫秒参与算术。
abs_ms_to_rel() {
  _m=$1
  case "$_m" in ''|*[!0-9]*) rel_ms=0; return 1 ;; esac
  while [ ${#_m} -lt 4 ]; do _m="0$_m"; done
  _as=${_m%???}
  _af=${_m#"$_as"}
  _as=${_as#0}; [ -n "$_as" ] || _as=0
  rel_ms=$(( (_as - up_base_s) * 1000 + 1$_af - 1$up_base_f ))
  # 标记早于基点（uptime 倒退、或拿到换基点前的旧标记）：按无效输入处理，调用方退回当前时刻，不把负数带进统计
  [ "$rel_ms" -lt 0 ] && { rel_ms=0; return 1; }
  return 0
}

# 空闲期换基点（1.8.14）：相对毫秒的 32 位上限约 24.85 天，这里在 11.57 天（1e9 ms）就先换，
# 留一半余量。只在空闲分支（没有读数/统计窗口在途）做；mono_ms 仍是绝对毫秒，CSV 无断档。
# 换完 now 从 10000 重新起算：所有"距上次检查过了多久"的节拍变量一并归零（0 视为未初始化、下一拍立即重查）。
# 需要重置的节拍变量清单（新增"存 now/ms_now 再拿 now 相减"的变量时同步加到这里）：
#   tick / fg_checked_at / collect_checked_at / pubfail_at / csv_fail_at / csv_sz_at / csv_sz_dl / csv_sz_hist
# 不需要重置的（已逐个核对）：
#   st_t0 / td0 / parse_end / pub_start —— 拍内临时量，跨拍不留值；
#   st_at / prevt —— 离开游戏时 stat_flush 已刷窗口、reset_baseline 已清 0，进入空闲分支时本就是 0；
#   stallprobe / just_resumed —— 布尔标志，不是时间戳；wall_* / last_stamp 来自 date，与 uptime 基点无关。
REBASE_MS=1000000000
clock_rebase() {
  up_base_s=""
  up_base_f=0
  now_ms
  tick=$ms_now
  fg_checked_at=0
  collect_checked_at=0
  pubfail_at=0
  csv_fail_at=0
  csv_sz_at=0
  csv_sz_dl=0
  csv_sz_hist=0
}

# 本拍的 wall clock：epoch 秒（心跳内容）/ HH:MM:SS（CSV 行首）/ YYYYMMDD（CSV 文件名）。
# 原来心跳、next_stamp、csv_path、hist_path 各调一次 date（每拍 4 次 fork）；1.8.2 起主循环每拍
# 只调一次 wall_now（一次 date fork），其余地方复用。
# 1.8.15：连这一次也去掉——mksh 有内建 $EPOCHREALTIME（形如 1798023573.789928），每 60 秒用
# date 校准一次拿本地时区偏移与日期；中间各拍用内建 epoch 秒 + 校准时记住的偏移算 HH:MM:SS，
# 跨本地日或墙钟跳变（Δ<0 或 >120 秒）时提前重校。没有 EPOCHREALTIME 的 shell（dash 等）照旧每拍 date。
WALLT=/data/local/tmp/fpsd-wall.tmp
wall_epoch=0
wall_hms=""
wall_day=""
wall_cal_rel=0      # 上次校准时的相对 uptime 毫秒
wall_cal_epoch=0    # 校准时的 epoch 秒（0 = 尚未校准）
wall_tz_off=0       # 本地时间相对 UTC 的秒偏移（带符号，由校准算出）
wall_cal_lday=0     # 校准时的本地日序号 ((epoch+off)/86400)
wall_cal_day=""
wall_hms_out=""
wall_hms_from_sec() {
  _wl_h=$(( $1 / 3600 )); _wl_m=$(( $1 / 60 % 60 )); _wl_s=$(( $1 % 60 ))
  [ "$_wl_h" -lt 10 ] && _wl_h="0$_wl_h"
  [ "$_wl_m" -lt 10 ] && _wl_m="0$_wl_m"
  [ "$_wl_s" -lt 10 ] && _wl_s="0$_wl_s"
  wall_hms_out="$_wl_h:$_wl_m:$_wl_s"
}
# 一次 date 拿齐三样（并记下时区偏移/日序号）；失败时保持原来的 wall_* 不变并返回 1
wall_calibrate() {
  if date '+%s %H:%M:%S %Y%m%d' > "$WALLT" 2>/dev/null &&
     read -r _wl_e _wl_h2 _wl_d < "$WALLT" 2>/dev/null &&
     [ -n "$_wl_e" ] && [ -n "$_wl_h2" ] && [ -n "$_wl_d" ]; then
    :
  else
    _wl_e=$(date +%s 2>/dev/null)
    _wl_h2=$(date +%T 2>/dev/null)
    _wl_d=$(date +%Y%m%d 2>/dev/null)
  fi
  case "$_wl_e" in ''|*[!0-9]*) return 1 ;; esac
  case "$_wl_h2" in [0-9][0-9]:[0-5][0-9]:[0-5][0-9]) ;; *) return 1 ;; esac
  case "$_wl_d" in [0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]) ;; *) return 1 ;; esac
  wall_epoch=$_wl_e
  wall_hms=$_wl_h2
  wall_day=$_wl_d
  _wl_hh=${_wl_h2%%:*}; _wl_r=${_wl_h2#*:}; _wl_mm=${_wl_r%%:*}; _wl_ss=${_wl_r#*:}
  _wl_hh=${_wl_hh#0}; _wl_mm=${_wl_mm#0}; _wl_ss=${_wl_ss#0}
  wall_tz_off=$(( _wl_hh * 3600 + _wl_mm * 60 + _wl_ss - (_wl_e % 86400) ))
  wall_cal_lday=$(( (_wl_e + wall_tz_off) / 86400 ))
  wall_cal_epoch=$_wl_e
  wall_cal_rel=${now:-0}
  wall_cal_day=$_wl_d
  return 0
}
wall_now() {
  # shellcheck disable=SC3028  # Android 的 sh（mksh）专有内建变量；没有它的 shell 走下面的 date 回退
  _wl_er=${EPOCHREALTIME:-}
  case "$_wl_er" in ''|*[!0-9.]*|.*|*.) _wl_er="" ;; esac
  if [ -n "$_wl_er" ]; then
    _wl_we=${_wl_er%.*}
    if [ "$wall_cal_epoch" != "0" ]; then
      _wl_age=$(( ${now:-0} - wall_cal_rel ))
      if [ "$_wl_age" -ge 0 ] && [ "$_wl_age" -lt 60000 ]; then
        _wl_ds=$(( _wl_we - wall_cal_epoch ))
        if [ "$_wl_ds" -ge 0 ] && [ "$_wl_ds" -le 120 ] &&
           [ $(( (_wl_we + wall_tz_off) / 86400 )) = "$wall_cal_lday" ]; then
          _wl_ls=$(( (( _wl_we % 86400 ) + wall_tz_off) % 86400 ))
          [ "$_wl_ls" -lt 0 ] && _wl_ls=$(( _wl_ls + 86400 ))
          wall_hms_from_sec "$_wl_ls"
          wall_epoch=$_wl_we
          wall_hms=$wall_hms_out
          wall_day=$wall_cal_day
          return 0
        fi
      fi
    fi
    # 到 60 秒校准点 / 跨本地日 / 墙钟跳变：一次 date 重校，本拍直接用校准值
    wall_calibrate || :
    return 0
  fi
  # 无 EPOCHREALTIME 的 shell：原路径，每拍一次 date（失败退回分三次取）
  if date '+%s %H:%M:%S %Y%m%d' > "$WALLT" 2>/dev/null &&
     read -r wall_epoch wall_hms wall_day < "$WALLT" 2>/dev/null &&
     [ -n "$wall_epoch" ] && [ -n "$wall_hms" ] && [ -n "$wall_day" ]; then
    return 0
  fi
  wall_epoch=$(date +%s 2>/dev/null)
  wall_hms=$(date +%T 2>/dev/null)
  wall_day=$(date +%Y%m%d 2>/dev/null)
  return 0
}

# 进程树累计 CPU 时间（jiffies）：/proc/<pid>/stat 的 utime + stime + cutime + cstime。
# cutime/cstime 是已回收子进程的时间，fpsd 每拍的 awk / dumpsys / date 都在里面；
# 用内建 read 与参数展开，不 fork。结果放全局 proc_ticks（成功为整数，失败为空串，返回 1）。
# /proc/<pid>/stat 第 2 字段 comm 可能带空格和右括号，所以从最后一个 ") " 之后切分。
proc_cpu_ticks() {
  proc_ticks=""
  _pstat=""
  # 模拟时钟/测试夹具里的文件可能没有换行，read 在 EOF 返回非 0 但值已读到，不靠退出码判断
  IFS= read -r _pstat < "$PROC_ROOT/$$/stat" 2>/dev/null || :
  case "$_pstat" in
    *") "*) ;;
    *) return 1 ;;
  esac
  _pstat=${_pstat##*) }
  set -- $_pstat
  # 切完从 state（第 3 字段）起数：utime 是第 12 项（字段 14 − 2），后面依次 stime/cutime/cstime
  [ "$#" -ge 15 ] || return 1
  shift 11
  proc_ticks=0
  for _v in "$1" "$2" "$3" "$4"; do
    case "$_v" in
      ''|*[!0-9]*) proc_ticks=""; return 1 ;;
    esac
    proc_ticks=$((proc_ticks + _v))
  done
  return 0
}

# 1.8.7-A 采集侧健康统计：把当前窗口（首个前台采样拍起）写一行进 fpsd.log，然后清零等下一窗。
# $1 = 窗口结束时刻（ms_now）。窗口不足 60 秒时只会在离开游戏时的残窗被调用。
# 字段含义见顶部说明；cpu 按单核百分比（USER_HZ=100，Android 固定）折算，读不到 /proc 写 "-"。
stat_flush() {
  _el=$(($1 - st_at)); [ "$_el" -gt 0 ] || _el=1
  proc_cpu_ticks; st_cpu1=$proc_ticks
  if [ -n "$st_cpu0" ] && [ -n "$st_cpu1" ] && [ "$st_cpu1" -ge "$st_cpu0" ]; then
    # 百分比 ×10：dticks 是 1/100 秒，毫秒窗口下 percent = dticks * 1000 / el
    _x10=$(( (st_cpu1 - st_cpu0) * 10000 / _el ))
    st_cpu="$((_x10 / 10)).$((_x10 % 10))%"
  else
    st_cpu="-"
  fi
  _sn=$st_n; [ "$_sn" -gt 0 ] || _sn=1
  _a=$((st_cyc_sum * 10 / _sn)); a_cyc="$((_a / 10)).$((_a % 10))"
  _a=$((st_dump_sum * 10 / _sn)); a_dump="$((_a / 10)).$((_a % 10))"
  _a=$((st_parse_sum * 10 / _sn)); a_parse="$((_a / 10)).$((_a % 10))"
  _a=$((st_calc_sum * 10 / _sn)); a_calc="$((_a / 10)).$((_a % 10))"
  _a=$((st_write_sum * 10 / _sn)); a_write="$((_a / 10)).$((_a % 10))"
  echo "$wall_hms stat ${_el}ms: n=$st_n exp=$st_exp valid=$st_valid pub_tmp_ok=$st_pub_tmp pub_ext_ok=$st_pub_ext pub_all_fail=$st_pub_allfail missed=$st_missed dump_to=$st_dumpto dump_err=$st_dumperr parse_err=$st_parseerr csv_err=$st_csv_err nolayer=$st_nolayer cycle_max=${st_cyc_max}ms cycle_avg=${a_cyc}ms dump_avg=${a_dump}ms parse_avg=${a_parse}ms calc_avg=${a_calc}ms write_avg=${a_write}ms cpu=$st_cpu" >> "$SLOG"
  st_at=0
}

# 温度：白名单节点只找一次（缓存路径），之后每拍最多读一个文件。
# 拿不到、或值不在 1–120℃ 时给 "-"：0℃ 与 -273℃（传感器未接的哨兵值）都是无效读数，
# 写成 0 会让浮层显示"0℃"，比不显示更误导。
TEMP_ZONE=""
TEMP_SCANNED=0
TEMP_VAL="-"
# 这一拍温度的来源：BAT（电池）/ SOC / CPU，读不到时是 "-"。
# 浮层拿它决定写"电池41℃"还是"SoC45℃"；老脚本发的五行读数没有这一列，App 按 BAT 处理。
TEMP_SRC="-"
# 命中的节点类别，与 TEMP_SRC 分开：TEMP_SRC 每拍都可能被置回 "-"，类别扫一次就定下来
TEMP_KIND=""
# 非电池节点（SoC / CPU）单独存：只有在"电池那几层都读不到"时才用它。
# 不能直接塞进 TEMP_ZONE —— 那会让 dumpsys battery 这条真电池温度被 SoC 抢先。
TEMP_OTHER_ZONE=""
TEMP_OTHER_KIND=""
# 电池 thermal 节点存在但读数无效的 ROM：dumpsys battery 也会失败。失败后缓存"电池不可用"，
# 退避这么多拍再重试（read_temp 每 TEMP_EVERY 拍调一次：1 秒档 5 拍 ≈ 5 秒/次，2 秒档 3 拍 ≈ 6 秒/次；120 次约 10–12 分钟）。
TEMP_DS_SKIP=0

# thermal 白名单一个都没命中时的兜底：问 battery service。
# dumpsys battery 的 temperature 单位是 0.1℃（Android 官方口径，跨机型统一），
# 279 → 27.9℃ → 截断 27，与 thermal 那条路径同一套取整。正常机型走 thermal，
# 不付这次 fork。
read_temp_dumpsys() {
  raw=$(timeout 2 dumpsys battery 2>/dev/null |
        awk -F': *' '/^[[:space:]]*temperature:/{ gsub(/[^0-9-]/, "", $2); print $2; exit }')
  case "$raw" in
    ''|*[!0-9-]*) return 1 ;;
  esac
  # 0.1℃ → 整度℃：与 thermal 那条路径同一套取整（向下取整，不做四舍五入，
  # 免得同一天里两条路径对同一个温度给出两个数）。10..1200 才是 1–120℃，
  # 其余（0 = 没这个传感器）当读不到
  t=$(awk -v v="$raw" 'BEGIN {
    if (v < 0) v = -v
    if (v >= 10 && v <= 1200) printf "%d", int(v / 10)
  }')
  [ -n "$t" ] || return 1
  TEMP_VAL=$t
  TEMP_SRC=BAT
  return 0
}

# thermal_zone*/type 等于白名单里某一项时，把 zone 路径与类别写进 TEMP_ZONE / TEMP_KIND。
# 参数：类别 白名单各项…（命中返回 0）
match_zone() {
  kind=$1
  shift
  # 内建 read 每个 zone 只读一次 type（不开子进程），再在 shell 内比较整个白名单，
  # 避免 100+ 个 zone × 每个白名单项都 cat 一次。
  for f in "$TEMP_ROOT"/thermal_zone*/type; do
    [ -r "$f" ] || continue
    IFS= read -r _zt < "$f" 2>/dev/null
    for want in "$@"; do
      if [ "$_zt" = "$want" ]; then
        TEMP_ZONE=${f%/type}
        TEMP_KIND=$kind
        return 0
      fi
    done
  done
  return 1
}

# 读一个 zone 的 temp，换算成 1–120℃ 的整数写进 TEMP_VAL。有效返回 0，无效返回 1。
# 内核 thermal 的 temp 就是 milli-degree：27900 → 27、8500 → 8、33500 → 33。
# 不按量级猜单位（旧版把 8.5℃ 猜成 85℃，比不显示更有害）；0 与 -273000（传感器未接）
# 越界后一律判"这个来源读不出"，把"节点存在"和"读数有效"分开。
zone_temp() {
  # 用内建 read + 整数算术替代 $(cat) 与 awk：5 拍一次的温度读取也不再起子进程
  _raw=""
  # 不靠 read 退出码判空：sysfs/测试夹具的 temp 文件常没有换行，POSIX read 在 EOF 返回非 0
  # 但变量已经读到；后面的格式校验会拦下空值。
  IFS= read -r _raw < "$1/temp" 2>/dev/null
  case "$_raw" in
    -*) _v=${_raw#-}; case "$_v" in ''|*[!0-9]*) return 1 ;; esac ;;
    ''|*[!0-9]*) return 1 ;;
    *) _v=$_raw ;;
  esac
  # 与 awk 版本同口径：v/1000 在 [1, 120] 内才算有效（绝对值，负值当传感器异常但保留原范围判断）
  if [ "$_v" -lt 1000 ] || [ "$_v" -gt 120000 ]; then return 1; fi
  TEMP_VAL=$((_v / 1000))
  return 0
}

read_temp() {
  # 只在第一次扫一遍目录（100+ 个 zone × cat 一次就够）：白名单一个都没命中的 ROM
  # 不该每 5 拍再扫一遍，那是每秒 20 个 fork 白烧。
  if [ "$TEMP_SCANNED" = "0" ]; then
    TEMP_SCANNED=1
    # 电池优先：白名单 → *batt* 兜底
    match_zone BAT $TEMP_TYPES || true
    if [ -z "$TEMP_ZONE" ]; then
      # 兜底：别的厂商可能把电池温度叫成 batt_therm / battery_temp / sec-battery 之类。
      # 只在白名单全空时才退到名字里带 batt 的第一个 zone，单位与范围仍走同一套过滤。
      for f in "$TEMP_ROOT"/thermal_zone*/type; do
        [ -r "$f" ] || continue
        IFS= read -r _zt < "$f" 2>/dev/null
        case "$_zt" in
          *[Bb][Aa][Tt][Tt]*) TEMP_ZONE=${f%/type}; TEMP_KIND=BAT; break ;;
        esac
      done
    fi
    # SoC / CPU 单独存一份，只在电池那几路都读不出值时才用（见下面的取值顺序）：
    # 直接占 TEMP_ZONE 会让 dumpsys battery 的真电池温度被 SoC 抢先。
    # 电池节点命中时也要找：节点可能在、读数却是 -273000（传感器未接），那时还得退到这里。
    # 先把命中的电池节点挪开，match_zone 才能借用 TEMP_ZONE 做临时变量。
    if [ -z "$TEMP_OTHER_ZONE" ]; then
      bat_zone=$TEMP_ZONE; bat_kind=$TEMP_KIND; TEMP_ZONE=""; TEMP_KIND=""
      if match_zone SOC $TEMP_SOC_TYPES || match_zone CPU $TEMP_CPU_TYPES; then
        TEMP_OTHER_ZONE=$TEMP_ZONE; TEMP_OTHER_KIND=$TEMP_KIND
      fi
      TEMP_ZONE=$bat_zone; TEMP_KIND=$bat_kind
    fi
    # 精确名还会漏：同一颗 SoC 在不同内核里叫 cpu-0-0-0 / cpu-1-2-2 / soc_max / SoC_therm1……
    # （PKG110 的 CPU 节点就是 cpu-0-0-0 这种四段写法）。精确名一个都没命中时，按名字里
    # 带 soc / cpu 再兜一层，标签照旧 SOC / CPU。
    if [ -z "$TEMP_OTHER_ZONE" ]; then
      for f in "$TEMP_ROOT"/thermal_zone*/type; do
        [ -r "$f" ] || continue
        IFS= read -r _zt < "$f" 2>/dev/null
        case "$_zt" in
          *[Ss][Oo][Cc]*) TEMP_OTHER_ZONE=${f%/type}; TEMP_OTHER_KIND=SOC; break ;;
        esac
      done
    fi
    if [ -z "$TEMP_OTHER_ZONE" ]; then
      for f in "$TEMP_ROOT"/thermal_zone*/type; do
        [ -r "$f" ] || continue
        IFS= read -r _zt < "$f" 2>/dev/null
        case "$_zt" in
          *[Cc][Pp][Uu]*) TEMP_OTHER_ZONE=${f%/type}; TEMP_OTHER_KIND=CPU; break ;;
        esac
      done
    fi
  fi
  # 取值顺序：电池 thermal → dumpsys battery → SoC / CPU → "-"。
  # "节点存在"和"读数有效"必须分开判：电池节点在、但读到空 / 0 / -273000（传感器未接）时
  # 还要继续往下试，否则 dumpsys battery 与 SoC 明明有可信读数，浮层却只显示 "-"
  # （1.7.10 复查修）。代价只有电池节点本身读不出值的 ROM：每 TEMP_EVERY 拍多一次
  # dumpsys battery；正常机型仍然只读一个文件。
  if [ -n "$TEMP_ZONE" ] && zone_temp "$TEMP_ZONE"; then
    TEMP_SRC=$TEMP_KIND
    return 0
  fi
  # 第二优先：dumpsys battery —— 它给的是真电池温度，比 SoC 温度更贴这一栏的本意
  # 电池 thermal 节点存在但读数无效的 ROM（传感器未接）会落到这里：dumpsys 同样失败的话，
  # 每次温度采样都白起 3 个 fork。失败后缓存"电池不可用"，退避约 60 秒再试。
  if [ "$TEMP_DS_SKIP" -le 0 ]; then
    if read_temp_dumpsys; then TEMP_DS_SKIP=0; return 0; fi
    TEMP_DS_SKIP=120
  else
    TEMP_DS_SKIP=$((TEMP_DS_SKIP - 1))
  fi
  # 第三优先：SoC / CPU 节点（带来源标签）
  if [ -n "$TEMP_OTHER_ZONE" ] && zone_temp "$TEMP_OTHER_ZONE"; then
    TEMP_SRC=$TEMP_OTHER_KIND
    return 0
  fi
  TEMP_VAL="-"; TEMP_SRC="-"
}

# 行首时间戳：节拍锚在 uptime 上，标签却取自 wall clock。系统校时把时钟往回拨一下，
# 同一秒就会落两行（2026-12-10 真机单进程也有，不是两个进程并存），而 02:03:50 那一秒
# 反而没有行——按时间戳做去重/对齐的下游会被这一点坑到。
# 记上一行的时间：小幅回拨（< 10 秒）顺延 1 秒；跨天、闲置跨午夜或大幅回拨按真实时间写，
# 此时时间列可能倒退或重复（App 端 normalize 钳成单调，串局问题由切局规则兜住）；结果放在 stamp_now，
# 不用命令替换是因为要在同一层 shell 里记住 last_stamp。
last_stamp=""
next_stamp() {
  # $1 可选：主循环已经用 wall_now 取到的 HH:MM:SS，复用省一次 date fork；
  # 不传（单测 / 闲置分支）仍按原样调 date。
  if [ -n "${1:-}" ]; then
    stamp_now=$1
  else
    stamp_now=$(date +%T)
  fi
  [ -n "$last_stamp" ] || { last_stamp=$stamp_now; return 0; }
  # 比大小不再 fork awk：换成秒数后用 shell 算术。先去前导 0，避免 08/09 被当八进制
  _sh=${stamp_now%%:*}; _sr=${stamp_now#*:}
  _sm=${_sr%%:*}; _ss=${_sr#*:}
  _ph=${last_stamp%%:*}; _pr=${last_stamp#*:}
  _pm=${_pr%%:*}; _ps=${_pr#*:}
  _sh=${_sh#0}; _sm=${_sm#0}; _ss=${_ss#0}
  _ph=${_ph#0}; _pm=${_pm#0}; _ps=${_ps#0}
  _cur=$((_sh * 3600 + _sm * 60 + _ss))
  _last=$((_ph * 3600 + _pm * 60 + _ps))
  # 只吸收小幅回拨；跨午夜、长时间挂起后 cur 会远小于 last，必须直接认真实时间
  if [ "$_cur" -le "$_last" ] && [ $((_last - _cur)) -lt 10 ]; then
    _cur=$((_last + 1))
  fi
  _sh=$((_cur / 3600 % 24)); _sm=$((_cur / 60 % 60)); _ss=$((_cur % 60))
  [ "$_sh" -lt 10 ] && _sh="0$_sh"
  [ "$_sm" -lt 10 ] && _sm="0$_sm"
  [ "$_ss" -lt 10 ] && _ss="0$_ss"
  stamp_now="$_sh:$_sm:$_ss"
  last_stamp=$stamp_now
}

# 进入/切换目标游戏时开启并清零 TimeStats。1.8.7-C：启动不再无条件 -enable，
# 只有这里（进入、A→B 切换、首轮探测失败回退）才开，空闲期保持关闭。
#
# 1.8.9：拆分状态，不再把“命令发出去了”当成成功——
#   ts_enable_ok  最近一次 -enable 返回 0（本进程确实把统计打开）
#   ts_clear_ok   最近一次 -clear 返回 0（累计记录清掉了）
#   ts_ready      = ts_enable_ok：本次统计确认已开启、可以用于计算（观察值，不拦截采样：
#                 有的 ROM 上 -enable 即使返回非 0，统计也可能本来就被别人开着）
#   ts_owned      持有状态（只增不减）：本进程成功开启过、还没关掉，离开/cleanup 才由本进程负责
#                 -disable；再次 stats_enable 时 -enable 失败也不清零（此前已开着，不能当作
#                 "没改变系统状态"），只有 stats_disable 成功才归零。
# 注意：SurfaceFlinger TimeStats 是系统级共享统计资源。ts_owned 与 PIDF 租约只能说明本进程
# 自己的采集生命周期，**不是系统资源独占锁**：别的 FPS 工具同时在跑时，本脚本的 -clear /
# -disable 仍可能影响它们，反之亦然。产品说明与排障文档都按这个事实写。
stats_enable() {
  exit_cleared=0
  idle_published=0
  ts_enable_ok=0
  ts_clear_ok=0
  ts_ready=0
  timeout 5 dumpsys SurfaceFlinger --timestats -enable >/dev/null 2>&1
  _ts_rc=$?
  if [ "$_ts_rc" = "0" ]; then ts_enable_ok=1; fi
  timeout 5 dumpsys SurfaceFlinger --timestats -clear >/dev/null 2>&1
  _ts_rc2=$?
  if [ "$_ts_rc2" = "0" ]; then ts_clear_ok=1; fi
  ts_ready=$ts_enable_ok
  # 归属只增不减：只有本次 -enable 成功才置 1；失败时保留旧值——上一局离开 -disable 失败、
  # 或 A→B 切换时二次 -enable 超时，统计其实还开着，清零后离开与 cleanup 都不会再 -disable。
  if [ "$ts_enable_ok" = "1" ]; then ts_owned=1; fi
  # 归属标记跟着"本进程持有统计"走：kill -9 时留给下次启动补 -disable
  [ "$ts_owned" = "1" ] && : > "$TSMARK" 2>/dev/null
  if [ "$ts_enable_ok" != "1" ] || [ "$ts_clear_ok" != "1" ]; then
    echo "$(date +%T) TimeStats 部分失败：-enable rc=$_ts_rc（ok=$ts_enable_ok） -clear rc=$_ts_rc2（ok=$ts_clear_ok）" >> "$SLOG"
  fi
  return 0
}

# 关闭 TimeStats（离开游戏 / collect=off / cleanup 共用）。成功返回 0 并把本地状态归零；
# 失败返回 1 且保留 ts_owned，让 cleanup 或下次进入时还有机会收尾。
stats_disable() {
  timeout 5 dumpsys SurfaceFlinger --timestats -disable >/dev/null 2>&1
  ts_disable_rc=$?
  if [ "$ts_disable_rc" = "0" ]; then
    ts_owned=0
    ts_enable_ok=0
    ts_clear_ok=0
    ts_ready=0
    rm -f "$TSMARK" 2>/dev/null
    return 0
  fi
  return 1
}

# 无图层 30 拍后的重试开启。成功同样记为本进程持有并补归属标记：进入那拍 -enable 可能失败
# 没建过标记，这里成功了却不建，kill -9 后下次启动就看不到标记、不会补 -disable。
ts_reenable() {
  timeout 5 dumpsys SurfaceFlinger --timestats -enable >/dev/null 2>&1
  _ts_rc=$?
  if [ "$_ts_rc" = "0" ]; then
    ts_enable_ok=1; ts_owned=1; ts_ready=1
    : > "$TSMARK" 2>/dev/null
  else
    echo "$(date +%T) 重新 -enable 失败 rc=$_ts_rc" >> "$SLOG"
  fi
  return 0
}

# 换到另一款目标游戏（A → B，中间没经过桌面）：这不是"切屏回来"，而是新的一局。
# 三件事缺一不可，否则历史会串、切换后第一拍读数也会串：
#   1) 写一行 switch 标记（只有时刻和包名，不带读数），历史侧据此切局；
#   2) 清差分基线：两局的累计帧数不是同一条曲线，直方图窗口也要一起清；
#   3) 清 TimeStats 累计记录，把上一款的旧图层丢掉——与进入游戏时同一条理由
#      （真机 dump 能到 1MB / 223 条，每拍解析 0.3s）。
switch_target() {
  echo "$(date +%T) 切换目标 $1 → $2，重置基线并清理 TimeStats（-clear）" >> "$SLOG"
  next_stamp "$wall_hms"
  csv_append "$stamp_now,,,,switch,,,,,$1"
  reset_baseline
  stats_enable
}

# 追加一行：表头跟着文件走。
# 新表头就是版本标记（v2 在原来五列后追加 dropped/jank/interval_p95/latency_p95，v3 追加 pkg，
# v4 追加 mono_ms/session），老读者按位置读前五列不会错，新读者按表头取列。
# 旧版只在启动和前台复检时 csv_init（最多 10 秒一次），跨午夜后的第一条数据早就
# 用 >> 写进新文件了，之后 csv_init 见文件已存在就不再补表头，那一整天都没有表头。
CSV_HEADER="time,fps,hz,sf_avg,note,dropped,jank,interval_p95,latency_p95,pkg,mono_ms,session"
# 单文件上限：一天重度 4 小时约 560KB，2MB 只是保险丝。撞上了就换号接着写，
# 别让单文件无限长大（App 解析和 Excel 打开都受不了）。
CSV_MAX=2097152
# 大小检查与表头核对的缓存（1.8.9：按目标分开，不再共用一份时间戳）。
#   csv_sz_dl / csv_sz_hist：Download / history 各自上一次大小检查（含表头复核）的 ms 时刻，
#       0 = 还没查过；启动后第一次必查，之后每目标每分钟一次（`wc -c` 是 fork，2MB 是保险丝
#       不是配额，晚一分钟只多写几 KB）。1.8.8 及以前两份共用一个 csv_sz_at：先进来的
#       Download 把时间戳刷新后，紧接着的 history 永远等不到 60 秒，它的 2MB 换号从未触发。
#   csv_hdr_dl / csv_hdr_hist：该目标已经核对过表头的文件路径（缓存）。表头只在启动、换日
#       （路径变了）、新建、轮转、迁移以及每分钟的大小检查这拍读首行核对；常规追加直接命中
#       缓存，不再每秒对两份 CSV 各 open+read 一次（FUSE 上这正是每拍写入开销的一部分）。
#   csv_sz_at：给没有目标的直接调用（单测）留的旧变量，语义与 1.8.7 相同。
csv_sz_at=0
csv_sz_dl=0
csv_sz_hist=0
csv_hdr_dl=""
csv_hdr_hist=""

# 给一个 CSV 目标做三件事：超 2MB 换号、老表头留档、缺表头补上。
# 可以写就把实际路径放进 csv_target 并返回 0；不能写（改名失败）返回 1，这一拍跳过它。
# 变量都带 csv_ 前缀：POSIX sh 没有 local，别把调用方的 f/h/n 冲掉。
csv_ensure() {
  csv_f=$1
  # 目录可能在某次系统清理 / 换签名重装之后不见了（files/ 由 App 重建，history/ 没人建）：
  # 写不进去就先补一层目录。补不出来照旧返回 1，由调用方跳过这一份，采集本身不受影响。
  csv_dir=${csv_f%/*}
  if [ ! -d "$csv_dir" ]; then
    if ! mkdir -p "$csv_dir" 2>/dev/null; then
      echo "$(date +%T) csv 目录不可建（$csv_dir），本拍不写" >> "$SLOG"
      return 1
    fi
  fi
  # 认领目标槽位：只有落在 LOGDIR / HISTDIR 下的路径才有独立缓存；直接调用（单测）保持旧行为。
  csv_slot=""
  if [ -n "${LOGDIR:-}" ]; then
    case "$csv_f" in "$LOGDIR"/*) csv_slot=dl ;; esac
  fi
  if [ -z "$csv_slot" ] && [ -n "${HISTDIR:-}" ]; then
    case "$csv_f" in "$HISTDIR"/*) csv_slot=hist ;; esac
  fi
  csv_chk_at=0
  csv_seen=""
  case "$csv_slot" in
    dl) csv_chk_at=${csv_sz_dl:-0}; csv_seen=${csv_hdr_dl:-} ;;
    hist) csv_chk_at=${csv_sz_hist:-0}; csv_seen=${csv_hdr_hist:-} ;;
    *) csv_chk_at=${csv_sz_at:-0} ;;
  esac
  # 大小检查：启动后第一次 + 之后每目标每分钟一次。
  # 独立调用（没有主循环的 now）时不缓存，每次都查，免得测试里拿到过期的判断。
  csv_now=${now:-0}
  csv_due=0
  if [ -s "$csv_f" ] && { [ "$csv_chk_at" = "0" ] || [ "$csv_now" = "0" ] ||
      [ $((csv_now - csv_chk_at)) -ge 60000 ]; }; then
    csv_due=1
    csv_sz=$(wc -c < "$csv_f" 2>/dev/null)
    case "$csv_sz" in ''|*[!0-9]*) csv_sz=0 ;; esac
    if [ "$csv_sz" -ge "$CSV_MAX" ] && ! csv_rotate; then
      echo "$(date +%T) csv 轮转失败（$csv_f），本拍不写" >> "$SLOG"
      return 1
    fi
    [ "$csv_now" != "0" ] && csv_chk_at=$csv_now
  fi
  if [ -s "$csv_f" ]; then
    # 升到 1.5 的第一天：文件里还是九列表头。直接在后面追加十列的行，同一个文件就出现
    # 两种宽度，Excel/pandas 会错位。把旧文件改名留档（-v1.csv），新文件从头写十列。
    # 表头读不出来（FUSE 偶发读失败）时不能动：否则会把当天正常的数据当成老格式搬走。
    # 1.8.9：常规拍凭缓存跳过这次读；只有缓存对不上（首次/换日/轮转/迁移后）或到了每分钟
    # 大小检查这拍才真读首行——读不出来（空）就清掉缓存，下一拍重核，绝不凭猜测迁移。
    if [ "$csv_seen" != "$csv_f" ] || [ "$csv_due" = "1" ]; then
      csv_h=""
      IFS= read -r csv_h < "$csv_f" 2>/dev/null || :
      if [ -n "$csv_h" ] && [ "$csv_h" != "$CSV_HEADER" ]; then
        # 同一天可能迁移不止一次（中途跑过老脚本、文件被恢复），留档名被占用时顺延，
        # 不能 mv -f 直接覆盖——那份是当天更早一段唯一的数据。
        csv_arch="${csv_f%.csv}-v1.csv"
        csv_n=2
        while [ -e "$csv_arch" ]; do
          csv_arch="${csv_f%.csv}-v1-$csv_n.csv"
          csv_n=$((csv_n + 1))
        done
        # 改名失败就什么都别做：接着写会让两种宽度混进同一个文件，而写表头会截断旧数据
        if ! mv -f "$csv_f" "$csv_arch" 2>/dev/null; then
          echo "$(date +%T) csv 迁移失败（$csv_arch），本拍不写" >> "$SLOG"
          return 1
        fi
        csv_seen=""
      elif [ -n "$csv_h" ]; then
        csv_seen=$csv_f
      else
        csv_seen=""
      fi
    fi
  fi
  if [ ! -s "$csv_f" ]; then
    echo "$CSV_HEADER" > "$csv_f" 2>/dev/null || return 1
    # 权限放开给 other：脚本是 shell（uid 2000）、App 是另一个 uid，缺了这两行 App 就
    # 进不去 history/、也读不了 CSV，历史页永远显示"还没有历史数据"（真机 1.7.3 踩过）。
    # 只在新建时做一次，日常追加不改权限，不占每拍的时间。
    chmod 2775 "$csv_dir" 2>/dev/null
    chmod 664 "$csv_f" 2>/dev/null
    csv_seen=$csv_f
    # 刚写出来的文件只有一行表头，不必下一拍立刻再 wc；把大小检查计时的起点挪到现在。
    [ "$csv_now" != "0" ] && csv_chk_at=$csv_now
  fi
  # 回写本目标的缓存（别的目标不受影响）
  case "$csv_slot" in
    dl) csv_sz_dl=$csv_chk_at; csv_hdr_dl=$csv_seen ;;
    hist) csv_sz_hist=$csv_chk_at; csv_hdr_hist=$csv_seen ;;
    *) csv_sz_at=$csv_chk_at ;;
  esac
  csv_target=$csv_f
  return 0
}

# 超限文件换号成 fps-YYYYMMDD-<n>.csv（n 从 2 起，占用则顺延）。
csv_rotate() {
  csv_base=${csv_f%.csv}
  csv_n=2
  while [ -e "$csv_base-$csv_n.csv" ]; do
    csv_n=$((csv_n + 1))
  done
  mv -f "$csv_f" "$csv_base-$csv_n.csv" 2>/dev/null &&
    csv_f="$csv_base.csv"
}

# 只负责往一个 CSV 追加一行：成功返回 0；失败（多半 ENOSPC）先补一个换行把可能写了一半的
# 残行封口，否则下一行会粘在残行后面，整段错列、连表头都对不上。1.8.12 起抽出来单独可测。
csv_append_line() {
  if echo "$2" >> "$1" 2>/dev/null; then
    return 0
  fi
  echo >> "$1" 2>/dev/null
  return 1
}

# 写失败一分钟只记一条，别把 fpsd.log 灌满
csv_fail_at=0
csv_write_fail() {
  csv_t=$(date +%s)
  [ $((csv_t - csv_fail_at)) -ge 60 ] || return 0
  csv_fail_at=$csv_t
  echo "$(date +%T) csv 写入失败（$1），下拍重试" >> "$SLOG"
}

# 双写：Download（人看）与 history（App 看）各写一次，互不阻塞。
# 一边写不了（只读挂载、空间满、目录还没就绪）只影响那一边，采集本身永远不受影响。
# 1.8.7：失败次数累加进当前统计窗口的 st_csv_err（可能在窗口之外被 leave/exit_game 调用，按 0 起算）。
# 1.8.9：两份 CSV 的表头核对缓存、大小检查时刻各自独立（见 csv_ensure 上方的说明），
# 调用顺序不再影响后一份的 2MB 轮转检查。
csv_append() {
  # v4：末尾两列统一由这里追加，调用方只传前 10 列（含 leave/exit_game/switch 边界行），
  # 保证所有数据行都是 12 列：
  #   mono_ms = 本拍单调毫秒（绝对 uptime 毫秒串，不受系统改时影响）
  #   session = 采集进程会话标识（启动时生成，进程存活期间不变；重启/换脚本就换新值）
  # 1.8.14：mono_ms 用 now_ms 拼好的绝对毫秒串（不参与 32 位算术）；直接调用（单测）没跑 now_ms 时退回 now
  _line="$1,${mono_str:-${now:-0}},${SESSION_ID:-}"
  # 日期复用本拍 wall_now 的 wall_day（原来 csv_path/hist_path 各调一次 date + 命令替换）
  if csv_ensure "$LOGDIR/fps-$wall_day.csv"; then
    csv_append_line "$csv_target" "$_line" || { csv_write_fail "Download"; st_csv_err=$(( ${st_csv_err:-0} + 1 )); }
  else
    st_csv_err=$(( ${st_csv_err:-0} + 1 ))
  fi
  if csv_ensure "$HISTDIR/fps-$wall_day.csv"; then
    csv_append_line "$csv_target" "$_line" || { csv_write_fail "history"; st_csv_err=$(( ${st_csv_err:-0} + 1 )); }
  else
    st_csv_err=$(( ${st_csv_err:-0} + 1 ))
  fi
  return 0
}

# 前台判断按包名边界匹配。子串匹配会让 com.example.game 命中 com.example.game.beta：
# 同机装了相似包名的应用时，可能误采别的 SurfaceView，也可能把别的应用当前台。
# 多包名时逐个试，命中的那个记进 fg_pkg（CSV 的 pkg 列、日志都用它）。
is_target_fg() {
  for p in $TARGET_PKG; do
    case "$1" in
      "$p"/*|*[!A-Za-z0-9_.]"$p"/*) fg_pkg=$p; return 0 ;;
    esac
  done
  return 1
}

# 前台判断（返回 0 = 判断成功，fg 已更新；1 = 探不到，调用方保持上一次判断）。
# 优先读 /proc/<pid>/oom_score_adj：一次文件读，不碰 AM/WM 的锁。真机实测（PKG110 / Android 17）：
# 对局中游戏进程 = 0，后台的 com.tencent.mm = 455，TOP 应用恒为 0。
# 进程查到但读不到 oom_score_adj（ROM 限制 /proc）时回退 dumpsys activity；
# 进程根本没起（pidof 一条都没给）时直接判"不在游戏"，不再 dump——否则游戏没开的整段时间
# 会每 10 秒 dump 一次 activity，和文档里"不在桌面空转"相反（1.7.9 修）。
probe_fg() {
  any=""
  top=""
  found=""
  proc_found=""
  for p in $TARGET_PKG; do
    pids=$(pidof "$p" 2>/dev/null)
    [ -n "$pids" ] || continue
    found=1
    proc_found=1
    # pidof 可能一次给出多个 pid（多进程 / 双开 / 厂商壳进程）：逐个看，只要有一个在前台
    # 就判定这个包在前台。只读第一个时，恰好第一个是后台进程（:push、副实例）就会把正在
    # 玩的游戏判成"不在前台"，那一整段不采样（1.7.10 复查修）。
    for pid in $pids; do
      # 内建 read 代替 $(tr -d ... < file)：10 秒一次的探针也少 fork 两个进程
      adj=""
      IFS= read -r adj < "$PROC_ROOT/$pid/oom_score_adj" 2>/dev/null || adj=""
      case "$adj" in
        ''|*[!0-9-]*) continue ;;
      esac
      any=1
      # 0 = 前台 TOP。负值是系统进程/持久化白名单，同样算在前台
      if [ "$adj" -le 0 ]; then top=$p; break; fi
    done
    [ -n "$top" ] && break
  done
  if [ -z "$any" ] && [ -z "$found" ] && [ "$PIDOF_OK" = "1" ]; then
    # 还没看到目标进程时顺手确认 /proc 下 oom_score_adj 是否可读（读自己的）：
    # 可读说明这台机器能用 /proc 快路径，空闲探测即可从启动起就保持 2s，而不必等第一次进游戏后才提速。
    if [ "$proc_probe_ok" = "0" ]; then
      _sadj=""
      IFS= read -r _sadj < "$PROC_ROOT/self/oom_score_adj" 2>/dev/null || _sadj=""
      case "$_sadj" in ''|*[!0-9-]*) ;; *) proc_probe_ok=1 ;; esac
    fi
    [ -n "$fg_pkg" ] && last_pkg=$fg_pkg; fg=0; fg_pkg=""
    fg_checked_at=$now
    return 0
  fi
  if [ -n "$any" ]; then
    # 至少读到一个数字型 oom_score_adj：/proc 快路径确认可用，空闲探测可以提速到 2s。
    proc_probe_ok=1
    if [ -n "$top" ]; then fg=1; fg_pkg=$top
    else [ -n "$fg_pkg" ] && last_pkg=$fg_pkg; fg=0; fg_pkg=""
    fi
    fg_checked_at=$now
    return 0
  fi
  # 回退 dumpsys activity：/proc 不可用（读不到 adj），空闲探测必须保持 10s，避免频繁拿 AM/WM 锁。
  proc_probe_ok=0
  act=$(timeout 5 dumpsys activity activities 2>/dev/null | awk -f "$AWK_ACT")
  [ -n "$act" ] || return 1
  if is_target_fg "$act"; then fg=1
  else [ -n "$fg_pkg" ] && last_pkg=$fg_pkg; fg=0; fg_pkg=""
  fi
  fg_checked_at=$now
  return 0
}

# 这一拍写进 CSV / 日志的目标包名直接用 ${fg_pkg:-$PKG_DEFAULT}（免 fork）：
# 多包名时命中谁就是谁，还没命中过就是第一个。

prevt=0
tick=0
# 拍数计数：温度按 TEMP_EVERY 抽一次（见 read_temp）
tickn=0
need_clear=0
# 本次退出游戏是否已经关过 TimeStats（每次进出游戏只关一次）
exit_cleared=0
# 本进程是否持有已开启的 TimeStats（1.8.7-C）：启动不无条件开启，进入/回退时置 1，
# 离开/停止/cleanup 关闭后置 0；cleanup 还要求 PIDF 仍指向本进程，避免接管场景误关新进程的统计。
# 1.8.9 起 ts_owned / ts_ready 由 stats_enable 的 -enable 返回码决定，不再是“执行过就置 1”。
ts_owned=0
ts_enable_ok=0
ts_clear_ok=0
ts_ready=0
ts_disable_rc=0
# /proc/<pid>/oom_score_adj 快路径是否确认可读（probe_fg 读到数字型 adj 时置 1）。
# 仅它为 1 且 PIDOF_OK=1 时，空闲探测才从 10s 提速到 2s；回退 dumpsys activity 时保持 10s。
proc_probe_ok=0
# 退出游戏后那行 "-- 0" 是否已经写出去过。退出后这一支每 2 秒跑一次，重复写同一份内容
# 只是白刷 mtime：App 只看份新鲜度和内容，读到 "--" 就隐藏，慢半拍不会有肉眼差别。
idle_published=0
fg_checked_at=0
# 上次看 collect.txt 的时刻（0 = 首拍就看）
collect_checked_at=0
fg=-1
zeros=0
previd=""
# 直方图窗口里记的是哪个图层（用来判断换层，见下面 P95 那段）
hist_id=""
# 这一段 stall 是否已经补探过前台（见下面的零帧判断）
stallprobe=0
# 最近一次在游戏里采到过读数（只当"这一局有没有出过数"的标志，值本身不用）。
# last_pkg 单独留一份：fg_pkg 在判到"不在前台"时会被清空，leave 那一行还要写包名。
last_fps=""; last_pkg=""
# 当前这一局采的是哪个目标包。fg_pkg 变它就变，两者不同就是"从 A 直接切到 B"
# （前台判断一直是"在游戏里"，不会走进入/退出分支，也就没有 leave / exit_game）。
cur_pkg=""
# 刚从别的应用/后台切回游戏：下一拍标 resume。那一拍的帧差跨了整个离开时间，
# 算出来必然是假的低帧率和大卡顿，帧间隔与卡顿两项一律写 "-"（不知道 ≠ 没卡）。
just_resumed=0
# 上一次记 publish failed 的时刻（毫秒），用来限流日志
pubfail_at=0
# 1.8.7-A 采集统计窗口：st_at=0 表示当前没有打开的窗口；首个前台采样拍初始化，
# 循环顶（满 60 秒或已离开游戏）由 stat_flush 落一行并清零，空闲期不产生日志。
st_at=0
st_n=0; st_exp=0; st_valid=0; st_pub_tmp=0; st_pub_ext=0; st_pub_allfail=0; st_missed=0; st_dumpto=0; st_dumperr=0; st_parseerr=0; st_csv_err=0; st_nolayer=0
st_cyc_max=0; st_cyc_sum=0; st_dump_sum=0; st_parse_sum=0; st_calc_sum=0; st_write_sum=0
st_cpu0=""

# 单实例自检：guard 去重偶尔会慢半拍（真机 2026-12-10 出现过两个进程并存半小时、
# CSV 里 139 个重复时间戳）。pid 文件里的实例还活着且心跳在 10 秒内，说明它循环正常，
# 本实例直接让位；心跳过期或进程已死才接管——旧进程可能挂在 D/T 状态收不到 TERM。
if [ -f "$PIDF" ]; then
  old=$(cat "$PIDF" 2>/dev/null)
  old_ok=""
  if [ -n "$old" ] && [ "$old" != "$$" ] && kill -0 "$old" 2>/dev/null; then
    # pid 会被系统复用，而 pid 文件在 /data/local/tmp 里能跨重启活下来：重启后同一个 pid
    # 很可能是别的进程（guard 自己、adb shell 的部署命令）。不核对命令行就 kill，
    # 杀的是无关进程；更糟的是心跳文件缺失/过期时会被当成"旧采集进程"直接接管。
    cb=$(tr '\0' ' ' < "/proc/$old/cmdline" 2>/dev/null)
    case "$cb" in
      "sh $0 "*) old_ok=1 ;;
      *)
        echo "$(date +%T) pid 文件里的 $old 不是采集进程（${cb:-读不到命令行}），当作过期残留，接管" >> "$SLOG"
        ;;
    esac
  fi
  if [ -n "$old_ok" ]; then
    age=$(file_age "$BEAT")
    if [ -z "$age" ] || [ "$age" -le 10 ]; then
      echo "$(date +%T) 已有采集进程 pid=$old（心跳 ${age:-未知}s），本实例退出" >> "$SLOG"
      exit 0
    fi
    echo "$(date +%T) 旧采集进程 pid=$old 心跳 ${age}s 已过期，接管" >> "$SLOG"
    kill -CONT "$old" 2>/dev/null
    kill "$old" 2>/dev/null
    sleep 1
    kill -0 "$old" 2>/dev/null && kill -9 "$old" 2>/dev/null
  fi
fi
echo $$ > "$PIDF" 2>/dev/null
# 1.8.15：上次进程被 kill -9（或系统直接杀掉）时 cleanup 没跑，TimeStats 会一直开着——
# 那之后 SurfaceFlinger 每一帧都在记，直接影响日常使用。归属标记还在就说明有没收的尾：
# 先补一次 -disable 再删标记；失败则保留标记，下次启动再试。
if [ -f "$TSMARK" ]; then
  if timeout 5 dumpsys SurfaceFlinger --timestats -disable >/dev/null 2>&1; then
    rm -f "$TSMARK" 2>/dev/null
    echo "$(date +%T) 发现上次残留的 TimeStats 归属标记，已补 -disable 并清理标记" >> "$SLOG"
  else
    echo "$(date +%T) 发现上次残留的 TimeStats 归属标记，-disable 失败，保留标记待下次再试" >> "$SLOG"
  fi
fi
# 正常退出时删掉自己的 pid 文件；被 KILL 掉时留着也无妨——下次启动见到 pid 已死会直接接管。
# 注意 TERM 必须显式 exit：设了 trap 之后信号只会触发处理函数，脚本会接着往下跑，
# guard 的 kill 就杀不掉了。
cleanup() {
  # 只有 pid 文件仍指向本进程（租约还属于自己）才关 TimeStats。
  # 接管/重启场景下新进程可能已改写 PIDF 并开启统计，旧进程收到 TERM 时不能代为 -disable。
  if [ "$(cat "$PIDF" 2>/dev/null)" = "$$" ]; then
    if [ "$ts_owned" = "1" ]; then
      # 1.8.9：-disable 失败时保留 ts_owned（进程反正要退了），并留一条日志便于排障。
      if ! stats_disable; then
        echo "$(date +%T) TimeStats -disable 失败（cleanup, rc=$ts_disable_rc）" >> "$SLOG"
      fi
    fi
    rm -f "$PIDF" 2>/dev/null
  fi
}
trap cleanup EXIT
trap 'exit 0' INT TERM HUP

echo "$(date +%T) daemon start pid=$$" >> "$SLOG"
# 1.8.7-C CSV v4 会话标识：启动 Unix 秒-pid；同一采集进程所有行一致，重启用新值。
# 配合 mono_ms（/proc/uptime 毫秒）可区分正常连续、进程重启、设备重启、系统改时与真实中断。
SESSION_ID="$(date +%s 2>/dev/null || echo 0)-$$"
# 脚本版本落盘：在确认自己是唯一采集进程之后才写（前面单实例自检退出的老进程不动它）
echo "$SCRIPT_VER" > "$VER" 2>/dev/null
chmod 644 "$VER" 2>/dev/null
# 1.8.7-C：启动不再无条件 -enable。空闲期（没进过游戏）TimeStats 保持关闭，
# 只有确认进入目标游戏（或首轮探测失败回退试采样）时才在 stats_enable 里开启并清零。
nolayer=0
# 1.8.20 采样周期：启动读一次 rate.txt（2 = 2 秒省电档，其余一律 1 秒），运行中在 5 秒检查点热切换
case "$(tr -d '\r' < "$RATEFILE" 2>/dev/null)" in
  2) RATE=2 ;;
  *) RATE=1 ;;
esac
apply_rate
now_ms; tick=$ms_now
# 1.8.21 复审：`dumpsys -t` 限时选项在较老的 Android 上不存在——旧 dumpsys 会把 `-t` / `1`
# 当成服务名跳过（stderr 打 "Can't find service"，退出码仍 0），等于完全失去超时保护；
# 有的版本直接报未知选项非 0 退出，则每拍都被判 dump_err 而不出数。启动时用无副作用的
# `dumpsys -t 1 -l` 探测一次，不支持就回退外层 `timeout 5`（1.8.20 之前的写法）。
DUMP_T=1
_dp=$(timeout 5 dumpsys -t 1 -l 2>&1)
case "$_dp" in
  *"Can't find service"*|*"Unknown option"*|*"unknown option"*|*"Usage:"*|*"usage:"*|"") DUMP_T=0 ;;
esac
if [ "$DUMP_T" = "0" ]; then
  echo "$(date +%T) 当前 ROM 不支持 dumpsys -t，主 dump 回退 timeout 5" >> "$SLOG"
fi
# 上一轮留下的快照不能当基线：进程刚重启，计数与时间都对不上
rm -f "$SNAP"

while true; do
  now_ms; now=$ms_now
  wall_now

  # 1.8.7-A 统计窗口结算：满 60 秒滚动输出一行；离开游戏（fg 不再是 1）时把不足 60 秒的
  # 残窗也结算掉，不让上一局的计数拖到下一局。wall_hms 用来标日志行首时间。
  if [ "$st_at" != "0" ] && { [ $((now - st_at)) -ge 60000 ] || [ "$fg" != "1" ]; }; then
    stat_flush "$now"
  fi

  # 心跳先写：这一拍活着的证据，与发布成败无关（内容复用 wall_now 的 epoch 秒，不再单独 fork date；
  # 1.8.10：mksh 内建 echo，不 fork printf）
  echo "$wall_epoch" > "$BEAT" 2>/dev/null

  # 用户点了「停止采集」（App 设置页写 collect.txt=off）：先发布一次 "-- 0" 让浮层隐藏，
  # 关掉 TimeStats 再退出；守护脚本看到 off 也不会再拉起。5 秒看一次，不每秒 fork 一次 cat。
  if [ $((now - collect_checked_at)) -ge 5000 ]; then
    collect_checked_at=$now
    # tr -d '\r'：用户在 Windows 侧改过这张开关文件、或 adb push 带了 CRLF 时，值会是 "off\r"，直接比较认不出来
    _co=""
    { IFS= read -r _co < "$COLLECT"; } 2>/dev/null
    if [ "${_co%"$CR"}" = "off" ]; then
      publish "-- 0"
      # 1.8.9：-disable 也要看返回码；失败时保留 ts_owned，下面的 exit 会走 cleanup 再试一次。
      if stats_disable; then
        echo "$(date +%T) collect=off，停止采集并关闭 TimeStats" >> "$SLOG"
      else
        echo "$(date +%T) collect=off，停止采集；TimeStats -disable 失败 rc=$ts_disable_rc（cleanup 再试一次）" >> "$SLOG"
      fi
      exit 0
    fi
    # 1.8.20 省电档热切换：与 collect.txt 共用 5 秒检查点。rate.txt 只认 "2"，其余（含缺失/非法）按 1 秒。
    _rt=""
    { IFS= read -r _rt < "$RATEFILE"; } 2>/dev/null
    case "${_rt%"$CR"}" in 2) _rt=2 ;; *) _rt=1 ;; esac
    if [ "$_rt" != "$RATE" ]; then
      RATE=$_rt
      apply_rate
      # 切换时保留 SNAP/prevt 基线（下一拍按实际经过时间继续算，正常 1→2 为 1 秒、2→1 为 2 秒，
      # 都在放宽后的范围内，不会丢样本）；直方图窗口混着两种节拍会污染 P95/卡顿基线，和连续零帧
      # 计数一起清掉；锚点从当前时刻重排，否则会按旧周期连追若干拍。
      rm -f "$HIST" "$HISTT" 2>/dev/null
      hist_id=""
      zeros=0
      tick=$now
      echo "$(date +%T) 采样周期切换为 ${RATE} 秒（rate.txt）" >> "$SLOG"
    fi
  fi

  # 前台判断：正常最多 10 秒一次，且只 dump 一次（每次 dumpsys activity 都要拿 AM/WM 的锁，
  # 3 秒一轮、还带一次补偿调用，在 120fps 游戏里会变成周期性卡顿）。
  # 1.8.7-C：空闲且 /proc 快路径确认可用（PIDOF_OK=1 且读到过数字型 oom_score_adj）时
  # 降到 2s，把再次进入游戏的首个读数从最坏 ~12s 压到 ~3–4s；走 dumpsys 回退时保持 10s。
  # 各 ROM/版本输出标签不同：topResumedActivity= / mResumedActivity: / ResumedActivity:，
  # 优先 topResumedActivity，其余写法只在没有 top 时回退（见 scripts/top_activity.awk）
  probe_every=10000
  if [ "$fg" = "0" ] && [ "$PIDOF_OK" = "1" ] && [ "$proc_probe_ok" = "1" ]; then
    probe_every=2000
  fi
  if [ "$fg" = "-1" ] || [ $((now - fg_checked_at)) -ge "$probe_every" ]; then
    was=$fg
    if probe_fg; then
      if [ "$fg" = "1" ] && [ "$was" != "1" ]; then
        # was=0 是从别的应用/后台切回来（was=-1 是刚启动）：只有前者要标 resume
        [ "$was" = "0" ] && just_resumed=1
        # 进入游戏（或进程刚起来就已在游戏里）：先清一次累计记录，把对局期间要解析的记录集
        # 压到"这一局自己碰过的图层"。进入时基线本来就要重建（prevt=0），清不丢读数。
        # 温度只在游戏内读，tickn 在空闲期不递增；这里归零让本拍（tickn=1）立即重读，
        # 避免长时空闲后先显示上一局/几小时前的旧温度。
        tickn=0
        cur_pkg=${fg_pkg:-$PKG_DEFAULT}
        stats_enable
        if [ "$ts_ready" = "1" ]; then
          echo "$(date +%T) 进入 ${fg_pkg:-$PKG_DEFAULT}，开启并清理 TimeStats 累计记录（-enable/-clear）" >> "$SLOG"
        else
          echo "$(date +%T) 进入 ${fg_pkg:-$PKG_DEFAULT}，TimeStats 未就绪（-enable 失败，详见上一行），仍按前台试采样" >> "$SLOG"
        fi
      elif [ "$fg" = "1" ] && [ "$cur_pkg" != "${fg_pkg:-$PKG_DEFAULT}" ]; then
        # A → B 直接切换（两个都是目标包名）：前台一直是"在游戏里"，走不到上面的进入分支。
        # 不处理的话，历史侧只按 exit_game / 断档切局，两款游戏会被合成一局、包名记成先玩的那个。
        # cur_pkg 为空只出现在"首轮探测失败、按前台试采样"之后，直接认下来，不算切换。
        if [ -z "$cur_pkg" ]; then
          cur_pkg=${fg_pkg:-$PKG_DEFAULT}
        else
          switch_old=$cur_pkg
          cur_pkg=${fg_pkg:-$PKG_DEFAULT}
          switch_target "$switch_old" "$cur_pkg"
        fi
      fi
    else
      # 探不到（dumpsys 被限流 / 超时，或 pid/adj 读不到）：不能当成"退到后台"——那会让浮层
      # 白藏 10 秒。保持上一次判断，3 秒后再试；首轮就拿不到输出时先按前台试采样。
      if [ "$fg" = "-1" ]; then
        fg=1
        # 启动已不再无条件 -enable，这里必须显式开启+清零，否则首轮空转、要等 30 拍 nolayer 才重开。
        # cur_pkg 保持为空：之后探测恢复时直接认下真实包名，不误记成一次 A→B 切换。
        stats_enable
        if [ "$ts_ready" = "1" ]; then
          echo "$(date +%T) 首轮前台探测失败，按前台试采样并开启 TimeStats（-enable/-clear）" >> "$SLOG"
        else
          echo "$(date +%T) 首轮前台探测失败，按前台试采样；TimeStats 未就绪（-enable 失败，详见上一行）" >> "$SLOG"
        fi
      fi
      fg_checked_at=$((now - 7000))
    fi
  fi

  # 不在前台：写 "-- 0"，清掉基线；离开对局那一刻记一次 leave + exit_game（不再每分钟重复写空行）
  if [ "$fg" = "0" ]; then
    if [ "$idle_published" = "0" ]; then
      idle_published=1
      publish "-- 0"
      # 离开游戏（退出或切到别的应用）那一刻补一条 leave：只标记时刻与包名，不带读数——
      # 带上一拍的 fps 会让历史统计把同一拍算两遍；"走的时候多少帧"看它上面那一行就行。
      if [ -n "$last_fps" ]; then
        next_stamp "$wall_hms"
        csv_append "$stamp_now,,,,leave,,,,,${last_pkg:-$PKG_DEFAULT}"
      fi
      # 切局标记：旧版 idle 期间每分钟写一条 exit_game，实测几小时就堆出几千行无意义记录；
      # HistoryStore 用 exit_game / switch 收尾，离开时一条就够，后续空行不会再产生任何新局。
      next_stamp "$wall_hms"
      csv_append "$stamp_now,,,,exit_game,,,,,"
      # 基线只需在离开游戏那一拍清一次；空闲期每拍清会反复 fork rm，纯属空转
      reset_baseline
    fi
    # 1.8.7-C：离开游戏只 -disable（AOSP 的 disable 不清累计计数），而且只关一次。
    # 不再像旧版那样在退出时 -enable + -clear：那会让 TimeStats 在空闲期又开着。
    # 也不在这里 -clear：无法确认机器上没有别的工具共用 TimeStats，清零留到下次进入时做。
    if [ "$exit_cleared" = "0" ]; then
      exit_cleared=1
      if [ "$ts_owned" = "1" ]; then
        # 1.8.9：-disable 失败时保留 ts_owned（退出后由 cleanup 或下次进入收尾），并记日志。
        if stats_disable; then
          echo "$(date +%T) 已退出 ${last_pkg:-${fg_pkg:-$PKG_DEFAULT}}，关闭 TimeStats（-disable；累计记录留到下次进入再清）" >> "$SLOG"
        else
          echo "$(date +%T) 已退出 ${last_pkg:-${fg_pkg:-$PKG_DEFAULT}}，TimeStats -disable 失败 rc=$ts_disable_rc（留到 cleanup 再试）" >> "$SLOG"
        fi
      fi
    fi
    # 1.8.14：连续运行到 REBASE_MS（约 11.57 天）后，趁空闲把毫秒时钟基点换到当前 uptime，
    # 避免相对毫秒在 32 位 mksh 上溢出（上限约 24.85 天）。空闲期没有读数/统计窗口在途，
    # mono_ms 仍是绝对毫秒串，CSV 与 App 都不受影响。
    if [ "$now" -ge "$REBASE_MS" ]; then
      # 若退出游戏那一拍还留着未关闭的统计窗口（见 1.8.7-A），先按当前时刻结掉，
      # 否则换基点后下一拍 stat_flush 会算出 now-旧基点 的负/巨大窗口（脏 stat 行）。
      if [ "$st_at" -ne 0 ]; then stat_flush "$now"; fi
      echo "$(date +%T) 空闲期时钟换基点：已连续运行 ${now}ms（uptime ${_s:-?}s）" >> "$SLOG"
      clock_rebase
    fi
    # 游戏进程都不存在时放慢到 5 秒（启动游戏本身远超 5 秒）；进程在后台仍 2 秒，保证切回不迟钝。
    # proc_found 是 probe_fg 每拍入口清空、命中目标包时置 1 的显式输出（不直接用内部变量 found）。
    if [ "$PIDOF_OK" = "1" ] && [ "$proc_probe_ok" = "1" ] && [ -z "$proc_found" ]; then
      sleep 5
    else
      sleep 2
    fi
    now_ms; tick=$ms_now
    continue
  fi

  # 温度是慢变量：每 TEMP_EVERY 拍读一次，其余拍沿用上一次的值；空闲期不读，进入游戏时由
  # 上面的 tickn=0 保证首拍就读
  tickn=$((tickn + 1))
  if [ $((tickn % TEMP_EVERY)) -eq 1 ]; then read_temp; fi

  # 计数器冻结的自愈：只在"连续零帧"标记需要时重建基线。
  # 早期版本每 110 秒无条件 -clear 一次，实测每轮会丢掉 3–4 秒样本（clear + 立即 dump 拿不到增量），
  # 一局 20 分钟掉十几次，看起来就是"偶尔卡一下、数字断一下"。
  if [ "$need_clear" = "1" ]; then
    echo "$(date +%T) need_clear：连续零帧，重建基线" >> "$SLOG"
    # 统计此刻由本进程持有且处于开启状态，只需清零累计计数（无需再 -enable）。
    # 1.8.9：检查 -clear 的返回状态；失败也照样重置基线（下一拍按累计值重建，不会负差分）。
    timeout 5 dumpsys SurfaceFlinger --timestats -clear >/dev/null 2>&1
    _ts_rc=$?
    if [ "$_ts_rc" = "0" ]; then
      ts_clear_ok=1
    else
      ts_clear_ok=0
      echo "$(date +%T) need_clear：TimeStats -clear 失败 rc=$_ts_rc，仍重建基线" >> "$SLOG"
    fi
    need_clear=0
    reset_baseline
  fi

  # 只取带 SurfaceView 的图层：窗口层只在 UI 变化时出帧，会把数字拉得很低。
  # timestats_select.awk 报出本拍候选图层，并用上一拍快照的差值挑出
  # 这一秒还在出帧的那个：累计帧数最多的图层可能是已经停止出帧的旧实例（Activity 重建、
  # ROM 保留旧统计），按总量挑会一直锁死在它上面。
  #
  # 1.8.7-A 统计窗口起点：进入前台采样路径的第一个拍开窗（记拍数、CPU 基线、各阶段耗时）。
  if [ "$st_at" = "0" ]; then
    st_at=$now
    st_n=0; st_exp=0; st_valid=0; st_pub_tmp=0; st_pub_ext=0; st_pub_allfail=0; st_missed=0; st_dumpto=0; st_dumperr=0; st_parseerr=0; st_csv_err=0; st_nolayer=0
    st_cyc_max=0; st_cyc_sum=0; st_dump_sum=0; st_parse_sum=0; st_calc_sum=0; st_write_sum=0
    proc_cpu_ticks; st_cpu0=$proc_ticks
  fi
  st_n=$((st_n + 1))
  st_t0=$now
  [ "$prevt" -gt 0 ] && st_exp=$((st_exp + 1))

  # 1.8.10：不落盘，dumpsys 输出直接进 awk 管道（不再每秒往 /data 写约 1MB dump）。
  # 1.8.20 P2：用 dumpsys 自带的 `-t 5`（秒）代替外层的 `timeout 5`，每拍少 fork 一个进程；
  # 1.8.21 复审：启动探测不认 `-t` 的老 ROM 走 dump_main 里的 timeout 5 回退，口径不变。
  # 坑：AOSP dumpsys.cpp 到点后只打印 `*** SERVICE 'SurfaceFlinger' DUMP TIMEOUT (5000ms) EXPIRED ***`
  # 仍以 0 退出，所以由 timestats_select.awk 在预过滤前识别哨兵行并把 end_rc 改写成 124，
  # 下游口径与 timeout 的 124 完全一致（计入 dump_to，P0 门禁整拍跳过）。
  # dumpsys 的退出码与结束时刻由 dump_main 拼成 `__end <rc> <uptime秒>` 标记行，
  # 由 timestats_select.awk 原样带到 stdout；先 echo 一个空行，dumpsys 输出停在没有换行的
  # 半行时标记仍从行首开始。awk 侧第一道预过滤放行 '_' 开头的标记行与含 DUMP TIMEOUT 的超时哨兵，
  # 再按规则识别标记（见 timestats_select.awk）。
  now_ms; td0=$ms_now
  prev_arg=""
  [ -f "$SNAP" ] && prev_arg=$SNAP
  : > "$SNAPT" 2>/dev/null
  res=$(dump_main |
        awk -v pkg="$TARGET_PKG" -v prev="$prev_arg" -v last="$previd" -v snapout="$SNAPT" \
            -v hist="$HIST" -v histtmp="$HISTT" -v histmax="$HIST_MAX" -v histid="$hist_id" -f "$AWK_TS")
  prc=$?
  drc=""
  dump_raw=""
  dump_at=""
  if [ -n "$res" ]; then
    # shellcheck disable=SC2086  # 故意按空格分词：前三个字段是 __end 标记
    set -- $res
    if [ "${1:-}" = "__end" ] && [ $# -ge 3 ]; then
      drc=$2; dump_raw=$3
      shift 3
      res="$*"
    fi
  fi
  # 1.8.7 的退出码归因：有标记行才按 drc 分超时（124）与 dump 失败；标记行丢了（awk 自己
  # 非 0 退出、管道早断）时只计 parse_err，不能把 awk 崩溃误记成 dump_err。
  if [ -n "$drc" ]; then
    if [ "$drc" = "124" ]; then st_dumpto=$((st_dumpto + 1))
    elif [ "$drc" != "0" ]; then st_dumperr=$((st_dumperr + 1))
    fi
  elif [ "$prc" = "0" ]; then
    st_dumperr=$((st_dumperr + 1))
  fi
  # 1.8.20 P0：只有干净的一拍才允许进入选层/算帧差/发布/提交基线。判据三条同时成立：
  # 带 __end 标记（drc 非空）、drc=0（dumpsys -t 超时由 awk 哨兵改写成 124）、awk 退出码 0。
  # 超时被杀时 dumpsys 只吐出前半段，残缺快照若被当成基线提交（mvf SNAPT SNAP + 更新 prevt），
  # 下一拍帧差会凭空多出被截掉的帧——读数虚高或被钳成 clamp；若残缺差值仍是正的，这一拍
  # 还会直接拿它出数。截断在目标图层块之前时 SNAPT 为空，若不拦住会落进"无图层"分支
  # reset_baseline 并累加 nolayer。所以坏拍整拍跳过：不选层、不出数、不提交 SNAP/HIST，
  # 也不走无图层分支；只记统计并清 zeros 连续计数，下一拍拿原来的基线按实际经过时间继续算。
  dump_ok=0
  if [ -n "$drc" ] && [ "$drc" = "0" ] && [ "$prc" = "0" ]; then dump_ok=1; fi
  # 差分用"取完快照"的时刻，而不是这一拍的起点：dump 本身要 150–300ms，
  # 用起点算出来的窗口比帧数实际覆盖的窗口短，会系统性把读数算高（clamp 的主因）。
  # 标记行里的 uptime 就是 dumpsys 结束时刻；没有标记（awk 提前退出 / 老解析器）时退回当前时刻。
  # 1.8.14：标记给的是绝对毫秒（可能超出 32 位），必须转成与 now_ms 同一基点的相对毫秒再参与算术。
  if [ -n "$dump_raw" ] && abs_ms_to_rel "$dump_raw"; then
    dump_at=$rel_ms
  else
    now_ms; dump_at=$ms_now
  fi
  # 1.8.7-B：解析与选层合并成一次 awk（timestats_select.awk）——
  # 它读本拍 dump 与上一拍快照，直接输出选中的图层行，并把本拍候选快照写进 SNAPT。
  # 是否有候选图层看 SNAPT 是否非空（等价于旧流程 timestats 输出非空）。
  if [ "$prc" != "0" ]; then st_parseerr=$((st_parseerr + 1)); fi
  now_ms; parse_end=$ms_now
  st_dump_sum=$((st_dump_sum + dump_at - td0))
  st_parse_sum=$((st_parse_sum + parse_end - dump_at))
  pub_start=0

  # id / 总帧数 / 刷新率分桶 / 合并 averageFPS / droppedFrames / 与上一拍的帧差 /
  # 该图层上一拍的分桶 / 该图层上一拍的 dropped / 本拍两条直方图
  # （第 5 列只进 CSV 不进计算；第 6 列为 - 表示上一拍没有这个图层，基线待建）
  id=""; bk=""; avg=""; df=""; pb=""
  dropped=""; pdropped=""; cp2p=""
  hip=""; hlp=""; hjank=""
  snap_has=""
  if [ "$dump_ok" = "1" ]; then
  [ -s "$SNAPT" ] && snap_has=1
  if [ -n "$snap_has" ] && [ -n "$res" ]; then
    # shellcheck disable=SC2086  # 故意按空格分词
    set -- $res
    id=$1; bk=$3; avg=$4; dropped=$5; df=$6; pb=$7
    # 两位数位置参数必须带花括号：$10 在 sh 里是"$1 后面跟 0"
    pdropped=$8; cp2p=$9
    # 1.8.16：第 11–13 列起是随本拍一起算好的直方图统计（P95 ×2 / 卡顿帧）
    hip=${11:-}; hlp=${12:-}; hjank=${13:-}
  fi

  # 基线按图层各取各的（第 7 列就是这个图层上一拍的分桶），所以换图层那一拍也能直接
  # 出读数；只有这一拍才冒出来的图层（Activity 重建出的新实例）才没有基线，下一拍再说。
  # 连续零帧计数（zeros）的输入只有合法帧差才算：必须在下面的基线分支里给 zarg 赋值，
  # 并在分支外喂给 update_zeros——没选出图层 / df 为 "-" / 还没基线这些无效采样走不到分支内部，
  # 以前把 update_zeros 写在分支里，0,0,无效,0 仍会拼成 3 秒（1.8.2 只改了函数体、调用没挪出来，
  # 1.8.5 复审发现）。zarg 默认空串，交给 update_zeros 清零连续计数。
  zarg=""
  if [ -n "$id" ] && [ "$df" != "-" ] && [ -n "$pb" ] && [ "$pb" != "-" ] && [ "$prevt" -gt 0 ]; then
    zarg=$df
    t=$((dump_at - prevt))
    # 合法性与钳制都在 calc_fps_delta 里，非法样本 cal 为空
    calc_fps_delta "$df" "$t" "$pb" "$bk"
    if [ -n "$cal" ]; then
      # shellcheck disable=SC2086  # 同上
      set -- $cal
      fpsv=$1; note=$2; hzv=$3
      # 零帧有两种来源，数值上分不开：真的卡住，或者"已经离开游戏、TimeStats 还留着这层的
      # 累计计数"——后者的帧差永远是 0，会被当成连续零帧。所以 stall 时补探一次前台：
      # 不在游戏里就切到"不在游戏"状态、这一拍不记；否则退到桌面后的几秒会变成假的
      # 0/stall 行（浮层先红一下 0，CSV 多出几行假记录，最后还会进导出汇总）。
      # 每段 stall 的第一拍一定探，确认真卡顿之后退到 2 秒一次：卡顿时整秒一次
      # dumpsys activity 会把 AM/WM 的锁占得更死，反而加重卡顿。
      if [ "$note" = "stall" ] && { [ "$stallprobe" = "0" ] || [ $((now - fg_checked_at)) -ge 2000 ]; }; then
        stallprobe=1
        if probe_fg; then
          if [ "$fg" != "1" ]; then
            # 不在游戏里：不记这一拍，状态切到"不在游戏"，下一拍走正常的 "-- 0" 分支
            # 统一发布、记 leave/exit_game 并清基线（1.8.13 起基线只在空闲首拍清一次，
            # 这里不再抢先 reset_baseline，避免离开时多 fork 一次 rm）
            zeros=0
            stallprobe=0
            continue
          fi
        fi
      fi
      # 丢帧：timestats 给的是自统计起的累计值，这里与上一拍同图层相减。
      # 取不到上一拍（换层、-clear、老 ROM 没这个字段）就留空，不能写 0——
      # 0 是"这一秒确实没丢帧"，和"不知道"是两回事。卡顿帧不在这里算（见下面的直方图差）。
      dcol=""; jcol=""
      if [ -n "$pdropped" ] && [ "$pdropped" != "-" ] && [ -n "$dropped" ]; then
        dcol=$((dropped - pdropped)); [ "$dcol" -lt 0 ] && dcol=0
      fi

      # 帧间隔 / 上屏延迟的 P95：维护最近 10 拍的直方图窗口，首末两拍差分。
      # 窗口不足 3 拍（刚启动/刚换层）或图层变了，hist_stats 会输出 - -。
      # 换图层时先把窗口清掉：剩下的是上一条累计曲线，P95 因为首末图层不同
      # 会一直给 -，等窗口自然滚完要 10 秒（Activity 重建后每次都要白等一轮）。
      # 判断用"窗口里记的图层"而不是 previd：previd 在换层那一拍就更新了，比窗口早一拍。
      if [ -n "$id" ] && [ "$id" != "$hist_id" ]; then
        rm -f "$HIST" 2>/dev/null
        hist_id=$id
        # 换图层通常意味着换了前台（另一款游戏、或 Activity 重建）：下一拍立刻复检前台，
        # 别等 10 秒的周期——否则最多 10 秒的样本会挂在"上一个包名"上，切局点跟着偏。
        fg_checked_at=0
      fi
      ip95="-"; lp95="-"
      if [ -n "$cp2p" ] && [ "$cp2p" != "-" ]; then
        # 1.8.16：P95 / 卡顿帧 / 窗口裁剪已经并进 timestats_select.awk 同一次调用
        # （单独再起一个 awk 每拍约 25ms，其中约 22ms 只是进程启动）。结果就在第 11–13 列；
        # 裁剪后的新窗口（HISTT）只有这一拍出了合法读数才提交回 HIST——无效拍不进窗口，
        # 与旧流程"进了 if 才追加"完全一致。
        [ -n "$hip" ] && ip95=$hip
        [ -n "$hlp" ] && lp95=$hlp
        [ -n "$hjank" ] && [ "$hjank" != "-" ] && jcol=$hjank
        mvf "$HISTT" "$HIST" 2>/dev/null
      fi

      # 卡顿占比：这一秒新增的卡顿帧 / 这一秒新增的总帧数（jcol / df）。
      # 取不到上一拍（换层、-clear）时 jcol 为空，这里给 "-" 而不是 0：0 是"这一秒真没卡"。
      jpct="-"
      if [ -n "$jcol" ] && [ -n "$df" ]; then
        case "$df" in
          ''|*[!0-9]*) ;;
          *) case "$jcol" in
               ''|*[!0-9]*) ;;
               *) if [ "$df" -gt 0 ]; then
                    # 整数四舍五入到 0.1%，替代每次 fork 一个 awk（公式与 awk 的 %.1f 同口径）
                    _j10=$(( (1000 * jcol + df / 2) / df ))
                    jpct="$((_j10 / 10)).$((_j10 % 10))"
                  fi ;;
             esac ;;
        esac
      fi

      # 切回来的第一份读数：帧差跨了整个离开时间，帧间隔与卡顿都不可信，两项一律写 "-"，
      # note 记 resume——事后统计卡顿率时按 note 滤掉这一拍（0 是"确实没卡"，不能拿来顶）。
      # 除了"探到过一次不在前台"，间隔本身超过 RESUME_MS（1 秒档 3 秒 / 2 秒档 5 秒）也算：
      # 探针每 10 秒才 dump 一次，短切屏
      # 可能整段落在两次探针之间，那时帧差同样跨了空档。stall 不在此列——那是"确实在前台
      # 却不出帧"，是真凭据，不能被冒充成一次切屏。
      csv_note=$note
      if [ "$just_resumed" = "1" ] || { [ "$t" -gt "${RESUME_MS:-3000}" ] && [ "$note" != stall ]; }; then
        csv_note=resume; ip95="-"; jpct="-"; jcol=""
      fi
      # 落盘放在 P95 之后：读数是 "<fps> <hz> <帧间隔P95> <卡顿%> <温度℃> <温度来源>"。
      # 第 3–5 列算不出来时写 "-"，App 只把那一项收起来，照常显示 FPS；
      # 老版本 App 只读前三列，多出来的列会被忽略。
      # 第 6 列是温度来源（BAT / SOC / CPU / -）：没有电池节点的 ROM 上退到 SoC 节点时，
      # 少了这一列浮层就会把 SoC 温度写成电池温度。老脚本只有五列，App 缺列按 BAT 处理，
      # 老 App 读新脚本则直接忽略第 6 列，两个方向都不崩。
      # 不能用 1000/fps 代替 P95：那是"平均帧时间"，卡顿会被平均值抹平。
      now_ms; pub_start=$ms_now
      publish "$fpsv $hzv $ip95 $jpct $TEMP_VAL $TEMP_SRC"
      # 1.8.9：valid 只表示“采样/计算有效”；两条发布路径的成败分别计数，不再出现
      # “两份读数都没发出去，valid 却照涨”的虚高指标。
      st_valid=$((st_valid + 1))
      if [ "$pub_tmp_ok" = "1" ]; then st_pub_tmp=$((st_pub_tmp + 1)); fi
      if [ "$pub_ext_ok" = "1" ]; then st_pub_ext=$((st_pub_ext + 1)); fi
      if [ "$pub_tmp_ok" != "1" ] && [ "$pub_ext_ok" != "1" ]; then
        st_pub_allfail=$((st_pub_allfail + 1))
      fi

      next_stamp "$wall_hms"
      csv_append "$stamp_now,$fpsv,$hzv,$avg,$csv_note,$dcol,$jcol,$ip95,$lp95,${fg_pkg:-$PKG_DEFAULT}"
      # 记住这一局出过数（leave 只在出过数之后才写）
      last_fps=$fpsv
      # 出了 stall 就清标志：下一段 stall 的第一拍重新立刻探
      [ "$note" = "stall" ] || stallprobe=0
      just_resumed=0
    fi
  fi
  # 合法帧差（分支内）原样传 df；无效采样（没选出图层、df 为 "-"、还没基线）zarg 为空串，
  # update_zeros 会把连续零帧计数清零。[ "" -eq 0 ] 会报 illegal number，所以函数里按
  # 字符串字面量 "0" 判，不拿它做算术比较。
  update_zeros "$zarg"

  # 本拍快照留档给下一拍算帧差；没有匹配到图层就清掉，避免下一拍拿旧基线乱减
  if [ -n "$snap_has" ]; then
    mvf "$SNAPT" "$SNAP" 2>/dev/null
    previd=$id; prevt=$dump_at
    nolayer=0
  else
    reset_baseline
    # 前台是游戏却一个候选图层都没有：TimeStats 被关、包名不对、或游戏换了渲染方式。
    # 以前这里完全静默，浮层只是"不显示"，看不出卡在哪。30 拍记一条并顺手再开一次。
    nolayer=$((nolayer + 1))
    st_nolayer=$((st_nolayer + 1))
    if [ $((nolayer % ${NOLAYER_LIMIT:-30})) -eq 0 ]; then
      echo "$(date +%T) 前台是 ${fg_pkg:-$PKG_DEFAULT} 但 timestats 里没有它的 SurfaceView（已连续 ${nolayer} 拍），重新 -enable" >> "$SLOG"
      ts_reenable
    fi
  fi

  # 连续零帧存疑：可能锁在不出帧的图层上，或计数器冻结，下一轮重建基线（1 秒档 3 拍 ≈ 3 秒，2 秒档 2 拍 ≈ 4 秒）
  if [ "$zeros" -ge "${ZEROS_LIMIT:-3}" ]; then need_clear=1; zeros=0; fi
  else
    # 坏拍（超时/失败/截断）：与无效采样同口径清连续零帧计数，SNAP/HIST/prevt/previd 基线原样保留
    update_zeros ""
  fi

  # 1.8.7-A 本拍耗时结算：tick 从循环顶到这里的总耗时，以及与上一拍间隔跳过的锚点数。
  # calc = 解析结束到发布前（选层/帧差/P95/卡顿），write = 发布 + CSV + 收尾。
  now_ms; tick_end=$ms_now
  if [ "$pub_start" = "0" ]; then
    st_calc_sum=$((st_calc_sum + tick_end - parse_end))
  else
    st_calc_sum=$((st_calc_sum + pub_start - parse_end))
    st_write_sum=$((st_write_sum + tick_end - pub_start))
  fi
  _cyc=$((tick_end - st_t0))
  [ "$_cyc" -gt "$st_cyc_max" ] && st_cyc_max=$_cyc
  st_cyc_sum=$((st_cyc_sum + _cyc))

  # 固定周期（1 秒档 1000ms、2 秒档 2000ms）节拍用绝对锚点推进，而不是"每轮补差额"：补差额会把每轮的 fork/sleep
  # 开销（约 50–60ms）累加进去，实测 1 秒档周期变成 1.06 秒，约 18 秒就越过一个整秒，
  # CSV 里表现为规律性缺一条、时间戳也不再逐秒连续。锚点法不受单轮开销影响，落过的周期直接跳过、不补拍。
  tick=$((tick + PERIOD_MS))
  now_ms; cur=$ms_now
  while [ "$tick" -le "$cur" ]; do tick=$((tick + PERIOD_MS)); st_missed=$((st_missed + 1)); done
  # 睡眠秒数用整数算术算到 0.01 秒，不再每拍 fork 一个 awk
  _d=$((tick - cur))
  _cs=$(( (_d + 5) / 10 ))
  _ws=$((_cs / 100)); _wf=$((_cs % 100))
  [ "$_wf" -lt 10 ] && _wf="0$_wf"
  wait_s="$_ws.$_wf"
  sleep "$wait_s"
done
