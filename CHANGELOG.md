# 变更记录

只记面向使用者的变化。实现细节看 `git log`，踩坑过程看 `docs/troubleshooting.md`。

## 1.8.21（2026-12-27）

**性能与减负（P2 `dumpsys -t`、外审补丁、守护脚本）**

- **`dumpsys -t 5` 代替 `timeout`（P2）**：主 dump 用 dumpsys 自带的 `-t 5` 限时，每拍少起一个 `timeout` 进程。AOSP `dumpsys -t` 到点后只打印 `*** SERVICE 'SurfaceFlinger' DUMP TIMEOUT (5000ms) EXPIRED ***`、退出码仍为 0，`timestats_select.awk` 在预过滤前识别哨兵行并把 `end_rc` 改写成 124，下游 `dump_to` 计数与 P0 整拍跳过口径不变。真机同场景对照（PKG110 / DFM 前台 / 1 秒档）：`dump_avg` 60–63ms → 36–39ms、`cycle_avg` 133–136ms → 87–92ms、`cpu` 16.1–16.5% → 10.8–12.3%、`n=60/60s` 稳定，有明确收益；收益主要来自每拍少 fork 一次 `timeout`。
- **外审性能补丁（解析器预过滤前置 / 浮层读线程对齐 / 开关文件内建 read）**：① `timestats_select.awk` 的非图层行预过滤前置到所有规则最前并放行 `_` / `*`（`__end` 标记与 dumpsys 超时哨兵），非图层行不再先跑两次正则和一次 `sub` 才被丢掉；44 组夹具/CRLF/哨兵/混合尾行输入新旧输出逐字节一致，x86 容器 original-awk 实测 233 层 / 338KB dump 21.0 → 12.1ms（gawk 7.0 → 6.6ms；真机 `parse_avg` 里约 22ms 是 awk 进程启动不变，每拍净省几毫秒）。② 浮层读线程活跃时不再固定睡 1000ms，改按本次样本的文件年龄对齐到下一份读数写出后约 150ms（`Reading.alignedIntervalMs`，151–1150ms，平均仍 1 秒一读；2 秒档同样对齐，空闲与 `age<0` 退回固定间隔），显示延迟不再在 0–1 秒间漂移、也不再整拍漏读（按逻辑推算 + 300 秒读写时间线模拟，未真机实测）。③ `fpsd.sh` 的 `collect.txt` / `rate.txt` 5 秒检查点改 mksh 内建 `read` + 去 `\r`，每 5 秒少 fork 两个 `tr`。
- **守护脚本减负**：`fpsd_guard.sh` 每 20 秒一轮的 `/proc` 读取不再起 awk——`list_daemons` 原每个候选 pid 两次 awk（ppid `$4`、starttime `$22`）+ 尾部 awk 取 pid，全改内建 `read` 读一次 stat、剥到最后一个 `") "` 再 `set --` 切词（comm 带空格/括号不再错位，旧 awk 本来就会错），`kill_dups` 的残留状态取同一套切词的 `$1`；`is_frozen` 的 `Uid:` 改 `while read` 扫 status、`cgroup.freeze` 改 `read` 代替 `cat`；`collect.txt` 的 `tr -d '\r'` 与 `pos.txt` 的 `cat` 也改内建 `read`（与采集侧同一写法）。有 App 进程的空闲一轮少 7 次 fork（4 awk + 1 tr + 2 cat），20 秒一轮折合每小时约 1260 次、全天约 3 万次；去重/starttime 排序/冻结判定口径不变（假 awk 用例 0 次调用、comm 带空格排序、collect CRLF 仍 off）。
- **测试与文档**：shell 390 / Pester 117 / Java 577 / 文档一致性 57 条全绿；`docs/architecture.md`、`docs/testing.md` 同步 1.8.21 三段改动（文档一致性新增第 56、57 条钉住形态），README / testing 的版本标签与 Manifest / `SCRIPT_VER` 对齐 1.8.21。
- **真机验收（2026-12-27，PKG110 / Android 17，发布签名 1.8.21 覆盖安装）**：`verify-device.ps1` 全量 9/9 通过；DFM 前台大厅 1 秒档同场景 `stat` 对照（旧 v1.8.20 脚本 3 个 60s 窗口 vs 1.8.21 新脚本 5 个窗口）：`cycle_avg` 99.5 → 73.6ms、`dump_avg` 57.2 → 34.8ms、`cpu` 10.8% → 9.0%、`n=60/60s`、`missed=0`、`valid=exp`、各错误计数均为 0，收益主要来自 P2 `dumpsys -t 5`；`parse_avg` 15.2 → 18.6ms 无改善（大厅 dump 仅 24KB / 279 行，机内 100 次直接对比 old 4001ms vs new 4000ms，≈40ms/次全被 awk 进程启动吃掉，预过滤在小 dump 下无可测收益，真实对局大 dump 未测）；浮层对齐只验证到每窗 `missed=0`、折线不缺拍，150ms 延迟未仪器化测量。

## 1.8.20（2026-12-25）

**Code Review 剩余 Should 修复（不抢焦点解冻 / 更新与历史收口）**

- **解冻入口改为 `WakeActivity`**：`MainActivity` 退化为纯 launcher 入口，不再接受 `--ez silent true` 或 `--es pos`；新增挂 `DUMP` 权限的透明 `WakeActivity` 供 adb shell/root 无焦点解冻，guard、`start-mobile.ps1`、`verify-device.ps1`、`install-apk.ps1` 全改走它。真正低于 1.8.20 的旧 APK 需先升级，不含该入口。
- **应用内更新与历史页**：检查失败后不再用旧缓存版本拦截新版本；历史导出与统计移后台线程只读快照，切换筛选后状态条「N 局」即时同步；会话页处理加载错误与不完整样本；`TimeStats` 持有只增不减，nolayer 重试成功补归属标记（详见 1.8.17）。
- **超时/残缺 dump 不再污染读数（P0）**：`dumpsys` 被 `timeout` 杀掉时输出可能截在两个刷新率块之间，以前残缺快照会被当成正常基线提交，下一拍帧差凭空多出漏掉的帧（虚高或被钳成 `clamp`），差值仍为正时当拍就会拿残缺值出数；截断在图层块之前还会被当成"没有图层"清掉基线。现在只有带 `__end` 标记、退出码 0、解析退出码 0 的完整 dump 才允许出数/提交基线，坏拍整拍跳过并保留上一份基线（`dump_to`/`dump_err`/`parse_err` 照常计数，`nolayer` 不涨）。
- **`overlay.state` 状态文件写入 2 秒 → 10 秒**：心跳文件以前每 2 秒覆盖写一次（写 tmp + `PosFile.replace` 三次改名），现在 `STATE_EVERY_MS = 10000`，写与改名次数约减少 80%；`attached` / `pos` / `retry` 变化时由 `markStateDirty()` 在读线程下一拍立即写一份，不等心跳，guard 的 `SERVICE_STALE = 30` 秒阈值仍留 3 个周期余量。`verify-device.ps1` 的心跳断言与 `docs/testing.md` 的验收条目同步改为 15 秒内。
- **2 秒省电档（P1）**：设置页「采样间隔」新增「1 秒 / 2 秒省电」开关，写 `files/rate.txt`（`2` = 省电档，其余一律 1 秒）；`fpsd.sh` 启动读一次、运行中与 `collect.txt` 共用 5 秒检查点热切换（保留 `SNAP`/`prevt` 基线、清直方图窗口与连续零帧计数），不用重启采集。dump / 解析次数减半（真机 DFM 前台实测 1 秒档 `cpu` 约 13%、`n=60/min`，切 2 秒档后 `cpu` 约 7–8%、`n=30/min`，`dump_avg` 约 66ms → 52ms；非严格同场景对照），代价是浮层刷新慢一倍、短时掉帧会被平均掉一部分。所有按 1 秒写死的阈值改由 `apply_rate` 按周期重算（`CALC_MAX_MS` 4000/7000、`RESUME_MS` 3000/5000、`HIST_MAX` 10/5、`ZEROS_LIMIT` 3/2、`NOLAYER_LIMIT` 30/15、`TEMP_EVERY` 5/3）；App 侧 `CHART_GAP_MS` 3000→5000、`HistoryAnalyzer` 用 `mono_ms` 差值中位数推断周期并按周期加权完整率 / 卡顿 / 大厅 / 低帧段（CSV 格式不变）。
- **测试与文档**：shell 382 / Pester 117 / Java 565 / 文档一致性 55 条全绿；`docs/architecture.md`、`docs/testing.md`、`docs/troubleshooting.md` 与部署清单同步为 4 个设备端文件（2 sh + 2 awk），版本标签与 Manifest / `SCRIPT_VER` 一致。
- **真机验收（2026-12-25，PKG110 / Android 17 / 发布签名包）**：`verify-device.ps1` 全量 **9 项全过**（设备在线 / App 已安装 / `overlay.state` 可读 / 15 秒内心跳推进 / `attached=1` / 读数合法 / 关闭后 `stopping=1` 且 35 秒不复活 / 恢复后心跳继续 / 位置写回）；对局中设置页 1 秒档 →「2 秒省电」热切换生效（`rate.txt=2`，日志「采样周期切换为 2 秒（rate.txt）」，无需重启采集），`stat` 从 `n=60/min、cpu≈13%` 变为 `n=30/min、cpu≈7%`。

## 1.8.17（2026-12-24）

**Code Review 修复（导出健壮性 / 历史页状态条 / TimeStats 归属）**

- **导出不再静默失败**：历史页导出的后台线程改为只读 `shown` 的快照（此前把主线程 `render()` 会 clear+重填的列表直接交给后台线程，迭代中途可能抛 `ConcurrentModificationException` 把线程打死，用户点了导出既不弹文件选择器也不弹提示）；拼 CSV 阶段抛异常也统一收口成「写入暂存失败」提示。
- **切换筛选后状态条同步**：点「只看低帧」或切换游戏筛选后，状态条里的「N 局」立即与列表一致（此前只在整页加载完时刷新）。
- **TimeStats 持有只增不减、重试开启补归属标记**：再次 `-enable` 失败不再清掉此前已开着（还没关掉）的 `ts_owned`；无图层 30 拍重试 `-enable` 成功（`ts_reenable`）同样写 `/data/local/tmp/fpsd.ts_owned`，被 `kill -9` 后下次启动仍能补 `-disable`。
- **测试**：shell 345 → 348 条（已持有时 `-enable` 失败保留 `ts_owned`/标记、`ts_reenable` 成功补标记与失败只记日志），文档一致性 47 → 50 条（导出快照与 `make()` 收口、`render()` 重设状态条、`ts_owned` 只增不减与重试建标记）；Java 518 / Pester 108 不变。
- **文档同步**：README / `docs/build.md` / `docs/testing.md` / `docs/architecture.md` / `tools/verify-uptime-sim.ps1` 的「5 个设备端文件（2 sh + 3 awk）」改为「4 个（2 sh + 2 awk）」（1.8.16 已删除 `hist_stats.awk`）；文档一致性第 21 条的说明与 `tests/docs/check.ps1` 实际断言对齐（薄包装转调 `start-mobile.ps1`、不自带设备逻辑）。

## 1.8.16（2026-12-23）

**直方图统计并进同一次 awk 调用（采样节拍、CSV 与读数口径不变）**

- **每拍少起一个 awk**：真机把 `hist_stats.awk` 的每次调用拆开量——一次约 25ms 实时，其中约 22ms 只是 one-true-awk 进程启动（裸 `awk 'BEGIN{print 1}'` 也要约 22ms），P95/卡顿/窗口裁剪算法只占约 3.8ms。现在算法原样并进 `timestats_select.awk`（解析选层后同一次调用输出 P95/卡顿五列并把裁剪后的新窗口写进 `fpsd-hist.tmp`），`fpsd.sh` 只在出了合法读数且 p2p 有效时才用内建 `rename` 提交回 `fpsd-hist.txt`——无效拍不进窗口，与旧流程完全一致；换层时 awk 丢弃旧窗口行重起，等价于旧的先删再追加。
- **`hist_stats.awk` 删除**：scripts 少一个文件，部署清单（`start-mobile.ps1` / `verify-uptime-sim.ps1` / `ShizukuBridge`）从 3 个 awk 减到 2 个，`fpsd.sh` 启动检查相应简化。
- **测试**：旧 `hist_stats.awk` 的 P95/卡顿/窗口裁剪断言全部保留，改为通过合并后的 `timestats_select.awk` 跑（造最小 dump + 上一拍快照，期望值逐条不变）；mksh 稳态模拟每拍外部进程上限从 ≤7（实测 6.3）改为 ≤4.5（实测约 4.1）；`hist_stats.awk` 移出换行/文件清单少 1 条检查，shell 346 → 345 条。`CHANGELOG.md` / `docs/architecture.md` / `docs/data-format.md` / `docs/testing.md` / `docs/troubleshooting.md` / `README.md` 同步；Java 518 / Pester 108 / docs 47 条不变（App 只改注释与随包脚本清单）。
- **版本与真机**：`versionName` / `SCRIPT_VER` 1.8.15 → 1.8.16、`versionCode` 51 → 52；真机部署与 `stat` 对比记录见 `docs/testing.md`。

## 1.8.15（2026-12-23）

**给采集与守护减负，并清理被强杀后残留的 TimeStats（采样节拍、CSV 与读数口径不变）**

- **每秒不再 fork `date`**：`fpsd.sh` 原来每拍一次 `date '+%s %H:%M:%S %Y%m%d'`（真机实测约 28ms/次），而 `dumpsys` 之前的这段耗时在 `stat` 里没有分项，正是"整拍 128ms 里约 34ms 没归账"的大头。现在改用 Android `sh`（mksh）内建 `$EPOCHREALTIME`（实测 0.03ms，不 fork），每 60 秒只用一次 `date` 校准本地时区偏移与日期；跨本地午夜、系统校时（与校准值差 <0 或 >120 秒）时立即重校；校准失败沿用上一拍的值，不会把空串写进 CSV 时间列/文件名。没有 `EPOCHREALTIME` 的 shell 照旧每拍一次 `date`（行为不变）。
- **TimeStats 残留清理**：进程被 `kill -9` / 系统直接杀掉时 `cleanup()` 来不及跑，SurfaceFlinger 的 TimeStats 会一直开着。现在 `-enable` 成功时写归属标记 `/data/local/tmp/fpsd.ts_owned`，`-disable` 成功时删除；下次启动若发现标记还在，说明上次没收到尾，先补一次 `-disable`（成功删标记并写日志，失败保留待下次）。标记不是独占锁（设备重启后补一次 `-disable` 无害）。
- **守护脚本少 fork**：`fpsd_guard.sh` 的 `state_field()` 原来 `tr | tr | sed | head` 每调一次 4 个外部进程（一轮健康巡检最多 4 次），改成内建 `read` + 参数展开切词，0 fork；取值规则不变（单行多字段、CRLF 去 `\r`、缺字段输出空）。
- **版本与测试**：`versionName` / `SCRIPT_VER` 1.8.14 → 1.8.15、`versionCode` 50 → 51；未改动采样格式与 App 代码，Java 单测 518 条、Pester 108 条、文档一致性 47 条不变；shell 单测 329 → 346 条（新增：墙钟 60 秒内用内建值推算/到点才校准、跨午夜立即重校、校时回拨重校、无 `EPOCHREALTIME` 回退、校准失败保留上拍值；TimeStats 归属标记建删与启动补 `-disable`/失败保留；`state_field` 多字段/CRLF/重复键/通配符/缺文件与函数体不调外部进程），`docs/architecture.md` / `docs/testing.md` 同步（`docs/data-format.md` 列定义未变）。本地：shell 346 全绿、Java 518 全绿、docs 47 全绿、Pester 108 全绿；CI 全绿。真机（PKG110 / Android 17 / mksh R59）：1.8.15 debug 包覆盖安装 + `start-mobile.ps1` 推脚本，App/脚本 1.8.15、`verify-device.ps1 -SkipLifecycle` 6/6；同晚对局 `stat` n=60 `cycle_avg` 110–141ms（1.8.14 同晚 141–158ms，非同一局对照）；游戏内归属标记存在、退出 `-disable` 后消失，手工造标记 + `kill -9` 采集进程后 guard 拉起的新实例日志记「发现上次残留的 TimeStats 归属标记，已补 -disable 并清理标记」且标记被删（详见 `docs/testing.md`）。

## 1.8.14（2026-12-23）

**修复手机连续开机超过约 24.8 天后采集一行读数都写不出来（1.8.13 外审发现）**

- **开机满 24.85 天后不出数**：Android 的 `sh`（mksh）整数算术只有 32 位，`fpsd.sh` 旧实现算"开机秒数 × 1000"，开机满 2147484 秒（约 24.85 天）后溢出成负数，采样条件 `prevt > 0` 恒假——`fps.txt` 与 CSV 全空（约 49.7 天回绕后暂时恢复，之后周期性复发）。现在毫秒时钟只算"相对脚本启动（或最近一次换基点）的毫秒差"（从 10 秒起算，0 留给未初始化哨兵），`--timestats -dump` 结束时刻的绝对毫秒也换算到同一基点（早于基点的标记钳到 0，不进负数统计）；CSV 的 `mono_ms` 改为字符串拼接出的绝对毫秒，值不变、App 不用改。
- **连续运行约 11.57 天在空闲期换基点**：门槛 `REBASE_MS = 1e9`（32 位上限的一半）；离开游戏后的空闲拍到达门槛就把基点换到当前 uptime 并写一条「空闲期时钟换基点」日志，`mono_ms` 仍是绝对值，CSV 无断档。一直停在游戏前台超过约 24.8 天仍会溢出（需重启采集或重开机）。
- **版本与测试**：`versionName` 1.8.13 → 1.8.14、`versionCode` 49 → 50、`SCRIPT_VER` 同步 1.8.14；Java 单测 518 条、Pester 108 条、文档一致性 47 条不变，shell 单测 319 → 329 条（新增：24.85 天边界上 `now_ms` 按相对基点算、`abs_ms_to_rel` 换算/钳 0/拒绝非数字、开机 30 天模拟出数与 `mono_ms` 绝对毫秒、空闲期换基点触发一次且切回游戏后照常出数），`docs/architecture.md` / `docs/data-format.md` / `docs/testing.md` 同步；新增真机复验脚本 `tools/verify-uptime-sim.ps1`（设备端 `tests/shell/device-uptime-sim.sh`，先探 `$((2147483647+1))` 必须是 `-2147483648` 再跑），在手机 mksh 上对比 1000s 与 3000000s 时钟（CI 是 64 位 shell 复现不了溢出）；`start-mobile.ps1` 重启采集前等旧进程退干净（最多 3 秒）再起新实例，避免偶发自检报「采集进程：未运行」要等守护 20 秒才恢复。本地：shell 329 全绿、Java 518 全绿、docs 47 全绿、Pester 108 全绿、`build-apk.ps1` 出包；真机（PKG110 / Android 17 / mksh R59）上 `tools/verify-uptime-sim.ps1` 的 1000s 与 3000000s 两档均通过；已部署到手机并回归（App 与脚本 1.8.14、`verify-device.ps1 -SkipLifecycle` 6/6、对局 CSV 十二列且 `mono_ms` 为绝对毫秒、退出后 `-disable`；对局中实测 `-dump -maxlayers 8` 与全量 dump 耗时无差别（约 32ms 对 32–35ms），未采用）。

## 1.8.13（2026-12-23）

**空闲期减负 + 浮层减少重复重绘（不改采样率、CSV 与读数语义；来自 1.8.12 外审补丁与复核）**

- **空闲期不再每拍清基线**：`reset_baseline` 原来在退到后台的每一拍都执行，每 2 秒多 fork 一次 `rm`；现在只在离开游戏的首个空闲拍清一次（离开路径不再提前重复清）。`SNAP` / `HIST` 在空闲期本来就不会重建，清理时机没有损失。
- **游戏进程没启动时空闲探测放慢到 5 秒**：`pidof` 查不到目标包时按 5 秒探测（进程存在但不在前台仍保持 2 秒，切回游戏不迟钝）；冷启动后开始采集最多晚约 3 秒，发现游戏进程最坏约 5 秒。`/proc` 回退路径仍保持 10 秒。
- **温度只在游戏内读**：空闲期不再读温度（没有电池温度节点、走 `dumpsys battery` 兜底的机型，空闲时不再每 10 秒 fork 3 个进程）；进入/切回游戏时把温度计数归零，首拍立即重读，不沿用上一局的旧温度。
- **浮层文本相同就跳过 `setText`**：`OverlayService` 原来只要卡顿或温度字段变化就会重设主行文本（极简档也会）；现在 `tvFps` / `tvMeta` 内容与当前文本相同就跳过，减少不必要的 relayout / 重绘。meta 真正变化、以及图表档推点仍按原逻辑重绘。
- **版本与测试**：`versionName` 1.8.12 → 1.8.13、`versionCode` 48 → 49、`SCRIPT_VER` 同步 1.8.13；Java 单测 518 条不变，shell 单测 313 → 319 条（新增：后台进程保持 2 秒节拍、进程不存在 5 秒节拍、第 1006 秒启动最坏 1010 秒发现、空闲期 `rm` 不再每拍、长时空闲后首拍重读温度、启动空闲期 5 秒节拍），Pester 108 条、文档一致性 47 条不变；`docs/architecture.md` / `docs/testing.md` 同步。本地：shell 319 全绿、Java 518 全绿、docs 47 全绿、Pester 108 全绿、`build-apk.ps1` 出包；真机尚未验证（待 1.8.12 验证后单独上机）。

## 1.8.12（2026-12-23）

**外审报告 Must / Should 项修复（10 项，不改采样与显示语义）**

- **更新缺校验就拒绝安装（Must #1）**：`tools/update.ps1` 以前在 `gh release download` 没拉到 `app.apk.sha256` 时会跳过校验直接装包——GH 对不存在的 `--pattern` 既不报错也不下载，等于把未校验的 APK 装进手机。现在缺校验文件直接 `throw`，发布侧至少要同时上传 `app.apk` 与 `app.apk.sha256`。
- **发布缺校验就拒绝上传（Should #6）**：`tools/publish-lanzou.ps1` 以前对没有 `.sha256` 的资产只 `Write-Warn` 然后照传；现在只要资产数多于校验文件数就整体拒绝上传，避免别人下到无法校验的包。
- **导出不再卡界面（Must #2）**：历史/汇总 CSV 的拼串与落盘原来在 UI 线程做（大历史能卡住整个界面），现在整段挪到后台线程，界面只拿快照；导出期间列表照常可滚动。
- **历史页与当日页互不打断（Must #3）**：`HistorySource` 原来全进程共用一个"当前代次"，历史页与当日页交替打开会互相取消对方的读取，现象是永远停在"读取中…"。现在按调用方分 lane 记代次（`LoadGate`：每 lane 自增、新请求取消同 lane 旧任务），两条线各读各的；仍复用同一条单线程执行器串行读盘。
- **采集侧写失败不再留半行 / 负年龄不再吓人 / 开关带 CRLF 也认（Should #4/#8/#9）**：`fpsd.sh` 的 CSV 追加在 `echo >>` 失败时会补换行，避免下一条记录粘在半行后面；文件年龄遇到未来时间戳（时钟回拨）钳到 0，不再输出负数；`collect.txt` 用 `tr -d '\r'` 剥掉 CRLF，Windows 侧改文件不再让采集开关失效。
- **守护判定服务启动失败更准（Should #5）**：`fpsd_guard.sh` 原来只看 `am` 退出码，`am` 在 `Not found` / `Permission Denial` / `Requires permission` / 空输出这些情况下仍可能返回 0，被当成启动成功。新增 `service_start_failed()` 兼看退出码与输出关键字（与 `docs/contracts/runtime-protocol.md` 的失败清单一致）。
- **卸载重装备份清单只有一处（Should #10 上半）**：`tools/install-apk.ps1` 的六项文件清单抽成 `Get-ApkBackupList()`，备份循环改用函数；漏一个文件就等于用户升一次包丢一个设置。
- **守护关键路径补用例（Should #10 下半）**：`tests/shell/run.sh` 新增 `overlay.state` 权限不可读（读不出时按"未知"处理、不误判已死、不反复拉服务）用例；冻结 / 心跳过期 / 历史清理原有用例保持。

**版本与测试**：`versionName` 1.8.11 → 1.8.12、`versionCode` 47 → 48、`SCRIPT_VER` 同步 1.8.12（本轮只改 App 与脚本行为，采样格式未变）；Java 单测 513 → 518 条（新增 `LoadGate` 5 条）；shell 单测 308 → 313 条；文档一致性 43 → 47 条（新增 4 条钉住更新/发布拒绝、导出后台线程、备份清单单点）；`docs/architecture.md` / `docs/testing.md` 同步。本地实测：Java 518 全绿、docs 47 全绿、shell 313 全绿、Pester 108 全绿、`build-apk.ps1` 出包。

## 1.8.11（2026-12-22）

**性能专项第六批（1.8.9 外审报告复核 P1-5 + P3：浮层文字定宽、guard 小项）**

- **浮层两行文字固定最小宽度（P1-5）**：窗口仍是 `WRAP_CONTENT`，但 `OverlayWindowController.applyMode()` 按显示档位给 `tvFps` / `tvMeta` 设 `setMinWidth(dp)`——极简档主行 24dp（只装帧率数字），标准/图表档主行 64dp（`120 120Hz` 上界）、第二行 140dp（与折线固定 140dp 一致，覆盖 `帧P95 120.0ms · 卡9.9% · 电池39℃`）；文案上界由纯函数 `Reading.fpsMinWidthDp` / `metaMinWidthDp` 给出，切档时在 `applyModeUi` 里重设。消除 `120↔60`、`卡0.0%↔卡10.0%`、P95/温度数值变化引起的每秒 relayout 与 surface 尺寸抖动；更长文案（卡顿/温度出现 3 位数）仍会撑宽作为兜底。
- **第二行占位高度**：标准/图表档 `metaText` 为空时由 `GONE` 改为 `INVISIBLE`（仍按 minWidth 140dp 占位），避免 P95 / 温度首次出现或全部缺失时窗口高度跳一次；极简档仍在 `applyModeUi` / `showReading` 里保持 `GONE`。
- **guard 小项（P3）**：`list_daemons` 里两处外部 `printf`（mksh 下每次 fork `/system/bin/printf`）改为内建循环拼串与 `echo`；主循环健康轮一轮只取一次 `list_daemons` 快照，计数与去重日志的 pid 串用 shell 内建循环（不再 fork `wc` / `tr`），`kill_dups` 内部仍重新回读真实进程。
- **版本与测试**：`versionName` / `SCRIPT_VER` 1.8.11、`versionCode` 47；Java 单测 505 → 513 条（新增 `overlayMinWidth` 8 条：三档与 null 的 `fpsMinWidthDp` / `metaMinWidthDp`）；shell 单测 308 条、Pester 108 条不变，文档一致性 42 → 43 条（新增第 43 条钉住 1.8.11 形态）；`docs/architecture.md` / `docs/testing.md` 同步。

## 1.8.10（2026-12-22）

**性能专项第五批（1.8.9 外审报告复核 P0 1–3：采集热路径去 fork 与去 `/data` 写入，不改采样语义）**

- **mksh 内建 `echo` / `rename` 替代外部 `printf` / `mv`**：Android `/system/bin/sh` 是 mksh，没有内建 `printf`（`echo` / `rename` / `read` 才是内建），旧 `publish()`、CSV 追加与心跳每拍实际 fork 5 个 `/system/bin/printf`；现改用内建 `echo`，`mv` 改用 `mvf()`（mksh 下内建 `rename` 原子覆盖，其它 sh 回退 `mv -f`）；显式 `umask 022` 去掉每拍 2 次 `chmod`（新建即 0644）；external `fps.txt` 改为原地覆盖、仅新建时 `chmod 664`（截断窗口由 `OverlayReader` 空行/非法行回退到先写好的 tmpfs 镜像兜底）。`echo` 会解释反斜杠，脚本注明这些行只写数字、逗号、包名与 `--`。
- **awk 预过滤**：`timestats_select.awk` 加 `!in_layer && !/^[ld]/ { next }`，非图层块只保留 `displayRefreshRate` / `layerName` 两行；合成 1.19MB / 233 层 dump 解析 45 → 29ms（original-awk），全部 fixture 输出逐字节一致。
- **dump 直进管道**：`/data/local/tmp` 在 `/data`（f2fs）上不是 tmpfs，旧版每秒写约 1MB dump；改为 `dumpsys ... -dump` 直接进 `timestats_select.awk` 管道，`timeout` / `dumpsys` 退出码与结束时刻用内建命令拼成 `__end <rc> <uptime秒>` 标记行、由 awk 先于预过滤识别并原样带回（`dump_to` / `dump_err` / `parse_err` 归因保持不变：有标记才按退出码分 124/失败；awk 提前退出、标记丢失时只计 `parse_err`）；删除 `DUMPT=/data/local/tmp/fpsd-dump.tmp`。
- **效果（本地 mksh R59 模拟，非真机）**：稳态每拍外部进程 16.3 → 6.3（含 `sleep`；printf 5→0、chmod 2→0、mv 3→0），`/data` 每秒约 1MB 写入归零；真机 `stat` 行 `cycle_avg` / `write_avg` / `dump_avg` / `parse_avg` / `cpu` 待部署后复采对比（1.8.7/1.8.8 基线 `write_avg` 195–217ms）。
- **测试与文档**：新增管道 `__end` 标记、dump 失败归因、`publish()` 权限/原地覆盖用例；CI 安装 `mksh` / `original-awk`，shell 单测新增 mksh 稳态每拍外部进程 ≤ 7、稳态无外部 printf/mv/chmod、不生成 `fpsd-dump.tmp` 等 6 条；`tests/docs/check.ps1` 第 5 条改为检查 `publish` 列数，新增第 42 条钉住 1.8.10 形态；shell 单测 296 → 308 条，Java 505、Pester 108 不变，文档一致性 41 → 42 条；`docs/architecture.md` / `docs/data-format.md` / `docs/testing.md` 同步。不含 P1（TimeStats dump 锁的 Perfetto 验证、浮层 minWidth）与 `TaskFpsCallback` 数据源试验。

## 1.8.9（2026-12-21）

**性能专项第四批（1.8.8 外审复核 M1：不改采样语义的采集侧减负与观测修正）**

- **CSV 表头核对缓存**：常规拍不再每秒对两份 CSV 各 `open`+`read` 一次首行；只在启动、换日/换路径、新建、轮转、迁移以及每分钟的大小检查这拍核对，读不出来时清掉缓存、下一拍重核，绝不凭猜测迁移。
- **两份 CSV 的大小检查各自独立**：修掉 1.8.8 里 Download 与 history 共用 `csv_sz_at`、先写的 Download 刷新时间戳后 history 永远等不到 60 秒的缺陷（history 的 2MB 换号此前从未触发）；改为 `csv_sz_dl` / `csv_sz_hist` 与 `csv_hdr_dl` / `csv_hdr_hist` 各管各的。
- **发布计数拆分**：`stat` 行的 `valid` 只表示采样/计算有效；`publish()` 分别记录两条读数路径的成败，`stat` 行新增 `pub_tmp_ok` / `pub_ext_ok` / `pub_all_fail`，不再出现"两份读数都没发出去，valid 照涨"。
- **TimeStats 状态按返回码记账**：`stats_enable` 拆分 `ts_enable_ok` / `ts_clear_ok` / `ts_ready`，`ts_owned` 只在本进程真的 `-enable` 成功时为 1；新增 `stats_disable` 并检查 `-disable` 返回码（失败保留持有、由 cleanup 再试一次并记日志）；`need_clear` 与 nolayer 30 拍回退重试同样检查返回码。文档明确 TimeStats 是系统级共享资源，`ts_owned` 与 PID 租约不是独占锁。
- **读数选择去掉每拍分配（M3 的读取微优化）**：`OverlayReader` 构造时缓存 `fps.txt` / `pos.txt` / `mode.txt` 的 `File` 对象，`sample()` 直接比较两份 `fps.txt` 的 mtime 决定先试顺序，不再每秒 `new File[]` + `Comparator` + `Arrays.sort`；平局仍 `/data/local/tmp` 优先，行为由读数选择跨端契约 12 例覆盖。
- **未改动**：FPS 算法、1 秒采样节拍、CSV v4 字段与业务口径；双写与两条发布路径保持原样（取消 Download 实时双写、批量落盘、心跳放宽与低功耗采样等 M2/M4 事项另行评估，见外审复核文档）。
- **版本与测试**：`versionName` / `SCRIPT_VER` 1.8.9、`versionCode` 45；shell 单测 275 → 296 条（新增表头缓存、history 独立换号、两路发布都失败计数、TimeStats `-enable` / `-clear` / `-disable` 失败分支），Java 505 条、Pester 108 条不变，文档一致性 40 → 41 条；`docs/data-format.md` / `docs/architecture.md` / `docs/testing.md` 同步。

## 1.8.8（2026-12-21）

**标准 / 图表档显示（功能单列，不混性能批）**

- **主行带当拍刷新率**：标准与图表档的主行从单独的帧率数字改为 `118 120Hz`（帧率 + 当拍刷新率），不用翻日志就能区分屏幕档位；极简档仍只有一个数字，`hz` 读不到（`0`/负数）时标准/图表也只显示数字，不拼 `0Hz`。
- **第二行标 `帧P95`**：第二行前缀由 `帧` 改为 `帧P95 `，例如 `帧P95 16.7ms · 卡0.0% · 电池33℃`，与网络延时区分更明确；不加无定义的状态行，浮层仍保持两行小体积。
- **版本与测试**：`versionName` / `SCRIPT_VER` 1.8.8、`versionCode` 44（脚本行为未变，仅版本对齐）；主行/第二行文案抽成纯函数 `Reading.mainText` / `Reading.metaText`，Java 单测 496 → 505 条，文档一致性 39 → 40 条；`README.md` / `docs/architecture.md` / `docs/testing.md` 与设置页说明同步。

## 1.8.7（2026-12-21）

**性能专项第三批（1.8.7-C：TimeStats 生命周期、CSV v4 与历史完整率、历史加载单线程）**

- **TimeStats 生命周期状态机**：启动不再无条件 `-enable`，空闲期保持关闭；进入游戏、A→B 切换、首轮前台探测失败回退（`fg=-1→1`）时统一走 `stats_enable`（`-enable` + `-clear`）；离开游戏只 `-disable` 一次（AOSP disable 不清累计计数，不在离开时 `-clear`，清零留到下次进入）；`collect=off` 显式 `-disable` 恰好一次且 `cleanup()` 不重复；`cleanup()` 仅在仍持有统计且 `fpsd.pid` 仍指向本进程时才关，接管/重启场景旧进程被 TERM 不会误关新进程刚开启的统计。空闲探测在 `/proc` 快路径确认可读（`PIDOF_OK=1` 且 `oom_score_adj` 可读）时从 10s 提速到 2s，再次进入游戏首个读数最坏约 12s → 3–4s；`dumpsys activity` 回退保持 10s。
- **CSV v4：`mono_ms` 与 `session`**：表头十二列 `...,pkg,mono_ms,session`，`mono_ms` 为采样时 `/proc/uptime` 毫秒（64 位），`session` 为采集进程启动 Unix 秒-pid；所有数据行（含 leave/exit_game/switch）由 `csv_append` 统一补齐。`HistoryParser` / `HistoryStore` / `HistoryExporter` / `tools/lib/HistoryCsv.ps1` 按表头读取并兼容 v1–v3 老文件；明细导出把旧行补空列到 12 列。
- **历史页采集完整率**：每局展示完整率（有有效样本的秒数 / 局时长）、有效样本 `frames/durationSec`、缺失秒数，以及采集异常（`stall` 零帧秒数、`resume` 切屏恢复次数、`session` 变化且 mono 未倒退的采集进程重启、`mono_ms` 倒退的设备重启、同 session 内墙上时间与 mono 偏差 >5s 的改时）；列表直接给出低帧区间（最多两段），局详情列全部异常与完整率。`HistorySource` 改为单线程执行器串行加载，新请求取消旧任务并用请求代号丢弃过期结果。
- **测试与文档**：shell 256 → 275 条（TimeStats 生命周期 / 首轮探测失败回退 / 空闲 2s 探测 / 接管不误关 cleanup / CSV v4 列），Java 468 → 496 条（v4 解析长整型、完整率与缺失秒、进程重启/设备重启/改时区分、异常与低帧区间文案、导出补列），Pester 107 → 108 条（v4 字段），文档一致性 38 → 39 条；`docs/architecture.md` / `docs/testing.md` / `docs/data-format.md` / `docs/troubleshooting.md` / `README.md` 同步。

**性能专项第二批（1.8.7-B：等价合并解析器、减少每拍 fork；读数、CSV 列与判定逻辑不变）**

- **五个 awk 合并成两个 + 速率计算内联**：`timestats.awk` + `select_layer.awk` → `timestats_select.awk`（解析完直接按上一拍快照选层，同时写出本拍候选快照，省 2 次 fork 与快照落盘再读回）；`frame_pct.awk` + `jank_delta.awk` + 每拍窗口维护（`tail -n 10` / `mv`）→ `hist_stats.awk`（一次输出 P95 与卡顿五列并原地裁剪窗口，省 3 次 fork）；`fps_delta.awk` 的整数逻辑内联为 `fpsd.sh` 的 `calc_fps_delta`（省 1 次 fork）。每拍合计少 5 次 fork 和一次中间文件读写；部署文件从 8 个减到 5 个（2 sh + 3 awk），`start-mobile.ps1`、`pc-overlay` 启动脚本、`ShizukuBridge` 随包清单与文档同步。改前用旧实现对 82 组解析/选层夹具、1200 组速率数值、21 组窗口 P95/卡顿/裁剪做逐字段 golden 对比，结果完全一致后才删旧实现。
- **测试与文档**：shell 251 → 256 条（选层快照写出、合并后 P95/卡顿五列、窗口裁剪、分桶推 hz），Java 468 条、Pester 107 条、文档一致性 38 条；`docs/architecture.md` / `docs/testing.md` / `docs/data-format.md` / `docs/troubleshooting.md` / `README.md` 同步，并补上 Windows 本地 shell 单测优先用 WSL 的说明。

**性能专项第一批（1.8.7-A：采集侧观测与轮询节奏；读数、CSV 列与判定逻辑不变）**

- **采集脚本每 60 秒记一行健康统计**：`fpsd.log` 新增 `HH:MM:SS stat <窗口>ms: n=… exp=… valid=… missed=… dump_to=… dump_err=… parse_err=… csv_err=… nolayer=… cycle_max=…ms cycle_avg=…ms dump_avg=…ms parse_avg=…ms calc_avg=…ms write_avg=…ms cpu=…%`（离开游戏时不足 60 秒的残窗也结算一条；空闲期不写）。`dumpsys SurfaceFlinger --timestats -dump` 改为先落 tmpfs（`/data/local/tmp/fpsd-dump.tmp`）再解析，按退出码区分超时（124 → `dump_to`）、dump 自身失败（`dump_err`）与解析器非 0 退出（`parse_err`）；两份 CSV 写失败计入 `csv_err`；`missed` 数锚点跳过的槽位。`cpu` 取 `/proc/<pid>/stat` 的 utime+stime+cutime+cstime（含已回收子进程）折算单核百分比，读不到写 `-`。口径说明：`dumpsys cpuinfo` 不计每拍的短命子进程，1.8.5 基线复算里 fpsd 父进程列均值 3.055%、awk 子进程列 40/40 为 0.0%，只能当父进程近似值；`stat` 行的 `cpu` 与 1.8.2 真机 jiffies 测量同口径。
- **App 读线程活跃轮询 500ms → 1000ms，刷新改为样本驱动**：与采集脚本 1 秒一拍对齐，活跃时 FUSE 读次数减半；主线程健康 tick 也从 500ms 放宽到 1000ms，只做过期检查、窗口几何退避重试与心跳日志（每 60 秒一条）。读线程读到新的一拍（读数文件 mtime 变）或展示内容变化时立即 `post` 给主线程刷新，读数上屏延迟仍约 1 拍；空闲原因文案里的 `age` 变化不算新事件，空闲期不重复唤醒（`OverlaySample.isNewerThan`）。窗口几何失败重试仍按 500ms 起翻倍，由 1 秒健康 tick 触发（实际重试粒度 1 秒）。`Reading.readIntervalMs` 活跃档改为 `1000`，`overlay.state` 仍每 2 秒写一次。
- **测试与文档**：shell 241 → 251 条、Java 462 → 468 条（新增 `OverlaySample.isNewerThan` 与 1 秒活跃间隔用例）、Pester 107 条、文档一致性 38 条；`docs/architecture.md` / `docs/testing.md` / `docs/data-format.md` / `README.md` 同步。

## 1.8.6（2026-12-21）

**大厅口径与对局切分（同日真机反馈）**

- **大厅 / 结算统一算「大厅」，判据收紧到局首 / 局尾**：界面与文档里混用的「场外 / 大厅 / 结算」统一改称「大厅」（列表「（大厅 Ns）」、局详情「大厅时长 N 秒（局首 / 局尾，含结算）」；导出列名 `off_seconds` 沿用兼容）。只认**紧贴局首或局尾**、连续 ≥5 秒（缺一拍不算断）、`fps ≤ 本局基准 × 0.5` 且 `hz ≤ 本局基准 × 0.75` 的段为大厅；对局中间 5–18 秒的 60Hz/30fps 短掉档不再算大厅，照常计入对局均 / 最低并参与低帧段判定（2026-12-21 真机一局被旧规则藏掉 56 秒掉档，改后 4 局大厅均为 0 秒、局 1 最低 29→27、均值 117.1→114.6）。`docs/data-format.md` 切局 / 低帧 / 统计口径与 `docs/testing.md` 同步，Java 单测 452 → 462。
- **同一款游戏连打几局不再被并成一局**：中间只回大厅 / 结算时游戏进程一直在前台，没有 `exit_game`、断档或换包名，旧规则把整晚 91 分钟并成一局（2026-12-21 真机 02:10–03:41 实际 4 局只显示 1 局）。现在一段连续前台会话内，按大厅候选判据标出局间大厅；相邻候选块之间 ≤ 30 秒的短回升并入同一段，**合并后跨度 ≥ 30 秒**即切成新的一局，边界行不归属任何一局（原始 CSV 保留全部行）。每局按自己的 P90 重算局首/局尾大厅、低帧线与双口径统计。Java 单测 436 → 452。

**发布后复审补修（同日）**

- **连续零帧的"无效采样清零"真正接线**：1.8.2 只给 `update_zeros()` 加了清零逻辑，调用点仍留在"有上一拍基线"的合法分支里，没选出图层 / 新图层没基线等无效采样根本走不到它，`0,0,无效,0` 仍会拼成连续 3 秒并触发 `need_clear`（白做一次 `-clear`、丢 3–4 秒样本）。现在 `zarg` 只在合法分支内赋 `df`、在分支外喂给 `update_zeros`；shell 单测新增真实主循环模拟（冻结帧数—丢图层—重建基线—再零帧），旧脚本在该用例下确实触发 `need_clear`。
- **读数解析拒绝 `NaN`**：`Reading.frameTime` / `jankPercent` 对 `Float.parseFloat("NaN")` 的比较全为 false，会把坏行显示成「帧NaNms / 卡NaN%」；现在与 `tempC` 一样拒绝 NaN / Infinity。
- **换签名重装补回 `collect.txt` / `target.txt`**：`install-apk.ps1` 备份恢复清单加入这两个配置，避免用户点过「停止采集」或设过自定义包名后，换签名卸载重装被静默重置成默认值；`docs/build.md` 同步。
- **清掉重构后遗留的过时注释与引用**：`docs/testing.md` 与 `fpsd_guard.sh` 里的 `OverlayService.makeSample()` 改为 `OverlayReader.sample()` 并补全读数选择规则说明；改正「日志不轮转」「空闲每分钟补 exit_game」「PosFile 失败删了改名」等已过时的描述。

## 1.8.5（2026-12-21）

**结构治理（外审 P1/P2/P3 backlog，用户可见行为不变）**

- **跨端读数契约统一**：App 的 `Reading` / `OverlayReader` 与 `fpsd_guard.sh` 的 `reading_active()` 对首 token 三态（精确 `--` 空闲 / 纯十进制非负数有效 / 其它非法跳过并试下一份）、6 秒新鲜度、候选顺序（mtime 从新到旧，平局 `/data/local/tmp/fps.txt` 优先）保持一致；修正 Java 端把 `.5` 当有效数字的边界。新增共享夹具 `tests/contracts/reading_selection.tsv`，Java 与 shell 单测跑同一组用例；规则写入 `docs/contracts/runtime-protocol.md`。
- **服务拆分**：`OverlayService` 收敛为协调者，读数读取与样本解析拆到 `OverlayReader` / `OverlaySample`，`overlay.state` 写入拆到 `OverlayStateStore`，add 重试/停止与 guard 恢复策略矩阵抽到纯类 `OverlayLifecycle`（新增 Java 生命周期测试），窗口 View/LayoutParams 与几何同步拆到 `OverlayWindowController`。
- **历史与设置拆分**：`HistoryStore` 保留常量、模型与兼容委托入口；解析 / 统计 / 导出分别拆到 `HistoryParser` / `HistoryAnalyzer` / `HistoryExporter`，日期命名拆到 `HistoryNaming`。`SettingsActivity` 接入纯类 `UpdateCoordinator`（更新状态与迁移决策）与 `SettingsRepository`（设置/状态文件读写），并补充对应 Java 单测。
- **PowerShell 纯函数拆分**：`tools/lib/Common.ps1` 改为兼容加载入口，按主题拆成 `BuildEnvironment.ps1` / `AndroidDevice.ps1` / `HistoryCsv.ps1` / `ReleaseSecurity.ps1` / `ShizukuDependencies.ps1`；`start-mobile.ps1` 的前台服务启动失败分类收敛到 `Resolve-OverlayServiceStart`，新增 Pester 覆盖。
- **采集脚本注释（P3）**：`fpsd.sh` / `fpsd_guard.sh` 只补顶部状态转换速查、关键行为与故障日志说明，不拆运行脚本、不改采集逻辑。
- **测试**：Java 436 条、Pester 107 条、shell 241 条、文档一致性 38 条；`tests/docs/check.ps1` 适配拆分后的源码位置与契约断言。

## 1.8.4（2026-12-20）

**修复**

- **对局中不再被看护脚本拉起界面抢焦点**：1.8.3 及以前 `fpsd_guard.sh` 在浮层进程被系统冻结、进程缺失或服务心跳过期时发唤醒广播，2 秒内解不开就退回 `am start MainActivity --ez silent true`。真机日志显示每次进对局约 5–20 秒就触发一次：Activity 把整个 App 任务（历史页/设置页）拉到前台，游戏失焦，`fpsd.sh` 下一拍误判「已退出」、清 TimeStats，过十几秒再「进入」，一局被切段还留下约 20 秒数据空窗。这次从两头一起改：
  - **不再把隐藏当成窗口 `GONE`**：`OverlayService` 无读数时改为保留一个 1×1 透明、不可聚焦不可触摸的可见窗口占位，有读数再恢复气泡尺寸（`pos=off` 或服务停止时窗口照常移除）。真机实测退到别的应用后 `cgroup.freeze` 持续为 0、心跳每 2 秒前进，不再被 ColorOS 按"后台无可见窗口"冻住。
  - **看护的无焦点拉起**：`OverlayService` 以 `android:permission="android.permission.DUMP"` 导出（只有 shell/root 能调），`fpsd_guard.sh` 在进程缺失或服务心跳过期时改用 `am start-foreground-service -n com.libai4hao.fpsoverlay/.OverlayService`；真机实测 `am force-stop` 后也能直接拉起服务，不创建 Activity、前台应用不变。若进程已经被冻在 freezer，ColorOS 会拒绝后台起服务（`Not found; no service started`），guard 只按 120 秒间隔无焦点重试并记日志，**对局中绝不 `am start`**；只有游戏不在前台（读数是 `--`）且旧版本服务未导出时，才退回原来的静默 Activity 启动。
- **空闲时不再每分钟写 `exit_game`**：CSV 的 `exit_game` 只在离开对局那一刻写一条，不再在桌面/后台空窗期每分钟重复追加空行（此前跑一晚堆出几千行无意义记录）。`leave` 与切局语义不变。
- **浮层位置更新失败可重试（外审复核）**：以前位置（`applyPos`）和紧凑/展开（`setCompactWindow`）各走一条 `updateViewLayout`，位置更新失败时 `curPos` 已改成新值，后续同位置样本被相等判断挡掉，窗口会停在旧位置；紧凑/展开那次瞬时失败也依赖另一个 `layoutSynced` 单独兜底。现在窗口几何（位置 + 紧凑/展开）统一到纯状态类 `OverlayLayout`，由 `OverlayService.syncWindowLayout()` 一次同步：成功标记已同步，同状态不重复调用；失败保留期望几何，按 500ms→4s 退避由每拍 tick 重试直到生效（未挂载时只更新 `lp`，等 `addView` 用最新参数挂载）。新增 Java 单测模拟位置/紧凑更新失败一次后恢复，确认新位置最终生效。
- **部署与自检脚本优先走前台服务**：`tools/start-mobile.ps1`（失败先无焦点重试一次）、`tools/verify-device.ps1` 拉起浮层时先 `am start-foreground-service`；`start-mobile.ps1` 只有失败信息表明旧版本服务未导出时才退回静默 Activity，锁屏 Doze/进程冻结等其它失败只报告原因、不拉起界面；`verify-device.ps1` 在旧版本未导出或需要解冻冻结进程时才走静默 Activity，且把前台服务失败后 `Invoke-Shell` 重试返回的空输出也视为失败（冻结态 `am` 报 `Error: Not found; no service started.` 并非 0 退出），修掉真机复验「关闭后重新拉起」一步因进程仍冻结、后续 WAKE 广播送不达而超时的问题。

## 1.8.3（2026-12-20）

**修复**

- **授权返回后更新提示即时刷新**：从「安装未知应用」系统设置页允许安装后返回设置页，已下载状态的说明文字立刻恢复为「已下载 X（sha256 校验通过），点下面安装」，不再停留在「请先允许…返回后再点安装」直到再点一次安装（1.8.2 真机验收发现）。纯逻辑抽到 `UpdatePolicy.grantedResumeMsg`，补 4 条单测。

## 1.8.2（2026-12-20）

**外审报告复核与处理：收口 1.8.0 新增的自更新 / Shizuku 脚本投递信任边界，加固发布流水线，修掉几处会误伤日常使用的交互。**

**安全 / 加固**

- **Shizuku 投递脚本不再经 external files 中转**：1.8.0–1.8.1 先把随包脚本释放到 `files/scripts/` 再由 shell `cp` 到 `/data/local/tmp`；minSdk 26，在 Android 10 及以下任何持存储权限的应用都能写别的应用的 `Android/data/<pkg>/`，在释放与复制之间换掉脚本就能借本 App 的 Shizuku 授权以 shell 身份执行代码。现在每个脚本由 App 经 Shizuku `newProcess` 的 stdin 管道直接送进 `cat > /data/local/tmp/<name>.new && chmod … && mv -f`，字节不经过其他应用可写的目录。启动命令、等待上限与心跳判活不变。
- **发布流水线拆 job + 锁版本**：`release.yml` 拆成 `target` / `test` / `release` 三个 job——shellcheck、shell 单测、Pester、Java 单测与文档一致性全部在 `test` job，拿不到写权限；keystore 只在 `release` job 的独立 runner 上还原，结束时无论成败都清理。工作流默认权限收到 `contents: read`，只有 `release` 提权。所有第三方 actions 固定到 40 位 commit SHA（checkout v7 / setup-java v6 / upload-artifact v7，均为 node24 版本线），Pester 锁 `6.2.0`。`release.yml` 补上此前漏掉的 `tests/docs/check.ps1`。
- **WakeReceiver 的 `pos` 加白名单**：只认六个位置与 `off`（与设置页、`install-apk.ps1` 同一套），其余值只记一条警告、不写 `pos.txt`。
- **通知栏「关闭浮层」不再被误触**：常驻通知本体以前和「关闭浮层」按钮共用同一个 `pos=off` 的 PendingIntent，游戏中下拉通知栏点到通知条就会把浮层关掉（守护脚本此后也不再拉起）。现在点本体打开历史页，只有按钮关浮层。
- **应用内更新写死官方发布证书指纹**：`UpdatePolicy.RELEASE_CERT_SHA256`（发布 keystore 证书 DER 的 SHA-256）作为第一道校验，要求下载包恰好只有一张签名证书且等于该指纹，再比对本机已装包签名——本机装的是别人签的包时"同签名"失去基准的问题被补上；多签名也拒绝。换发布 keystore 必须同步改常量并出新版（旧版无法应用内升级到新钥匙签的包）。

**修复**

- **历史页大幅时钟回拨不再串局（M5）**：同一天的文件改为各自按写入行序解析，文件内 `time` 倒退（>10 秒回拨）时有效秒顺延到上一有效秒 +1、显示时间同步改成顺延后的 `HH:MM:SS`，不再按 `tod` 全局排序把回拨后的行插进更早的对局；同日多文件（`-2` / `-v1` / `-import`）再按有效秒稳定合并。`HistorySource` 改为把每个文件的原始行传给 `HistoryStore.parseDay`。
- **浮层适配刘海 / 挖孔屏**：API 28+ 给悬浮窗设置 `layoutInDisplayCutoutMode = SHORT_EDGES`，横屏时不再被部分 ROM 从刘海一侧整体挤开，`top_left` 能贴住屏幕真实左上角（目标机 PKG110 为居中打孔，横屏挖孔在短边中间，不挡角落读数）。
- **签名被拦是终态**：应用内更新里签名不一致 / 读不出签名时进入 `UPD_BLOCKED`，离开设置页再回来不会被缓存里的包覆盖成「已下载可安装」，只有点「重新检查」才会清掉。
- **`version.txt` 写失败不再留裸包**：`AppUpdate.download()` 检查 `PosFile.save` 返回值，写失败就把已改名的 `app.apk` 一起删掉并报错。
- **GitHub 限额给一句人话**：HTTP 403 / 429 直接提示可能是未登录访问限额（60 次/小时/IP），建议稍后重试或走电脑端 `tools/update.ps1`。
- **浮层帧率数字改按满帧比例着色**：`fps ÷ 当拍刷新率` ≥90% 绿、70–90% 黄、<70% 红，与图表档折线同一套阈值（`hz` 读不到时回退原来的 110 / 80 绝对阈值）。此前 60Hz 或锁 60 帧的游戏满帧也会显示黄 / 红。
- **汇总导出文件名带上筛选**：按游戏筛选或「只看低帧」导出的汇总 CSV 以前与全量导出同名（`fps-summary-日期.csv`），会互相覆盖；现在跟明细导出同一套 `fps-summary-<游戏|all>-<日期范围>[-low].csv`。
- 通知用 `new Handler(Looper.getMainLooper())` 替换已弃用的无参构造。
- **状态自检行长文案限宽换行**：右值超过屏宽 66% 时自动换行，不再把左侧的项目名（如「采集脚本」）挤成 0 宽（真机验证 1.8.2 时发现）。
- **设置页「浮层服务」不再误报「未运行」**：`overlay.state` 实际是单行空格分隔（`beat=… attached=1 retry=0 stopping=0 pos=…`），设置页解析心跳时按整行取 `beat=` 后的数字，被后面的 ` attached=1…` 噎住、异常被吞导致恒为「未运行」；改走 `Reading.overlayBeat` 只取 `beat=` 后紧跟的数字并补 8 条单测（真机验证 1.8.2 时发现）。

**性能（先量后改）**

- **采集循环降 fork（#5）**：`fpsd.sh` 热路径原来每拍约 35 个子进程（含命令替换的子 shell），现降到约 19 个——`now_ms` 改用 shell 内建 `read` 读 `/proc/uptime`（不再每拍 3 次 fork awk，结果写全局 `ms_now`）；wall clock 每拍只调一次 `date '+%s %H:%M:%S %Y%m%d'`，心跳 / `next_stamp` / 两份 CSV 文件名都复用它；`next_stamp` 的单调比较、卡顿占比、睡眠秒数改纯 shell 整数算术；`publish` 用内建 `printf` 直接写 tmpfs 再 `chmod/mv`（不再 `cp $TMP`）；温度 `zone_temp` 与前台 `oom_score_adj` 读取也改内建 `read`。真机 PKG110 实测：游戏内 `fpsd` 112 → 86 jiffies/30s（约 3.7% → 2.9% 单核），桌面空闲约 1.6% → 0.5%；CSV 逐秒连续、心跳/读数正常。剩余开销主要是 `dumpsys SurfaceFlinger --timestats -dump` 与 5 个 awk 解析器，**没有**改常驻 awk——当前收益不够抵消大改风险（常驻 awk 合并差分/P95/卡顿如需再做，先量剩余占比）。
- **读线程空闲退避（#6）**：`OverlayService` 的 `fps-reader` 线程原来固定 500ms 读 4 个文件；现在有读数时保持 500ms，空闲（`--` / 读数过期 / 两份都不可用）退避到 2000ms，与采集脚本闲置分支同拍。`overlay.state` 心跳仍每 2 秒写一次（不受退避影响）；从桌面切回游戏最多多等约 2 秒出数。真机空闲态 App 整进程 CPU 约 0.8% → 0.25%。
- **设置页刷新不再在主线程读 FUSE（M6）**：`SettingsActivity.refresh()` 以前在 `onResume` 主线程直接读 `pos.txt` / `collect.txt` / `mode.txt` / `overlay.state` / `fpsd.beat` / `fpsd.ver`、逐个 `listFiles/length/lastModified` 统计历史目录；现在整套挪到后台线程 `gather()` 产出不可变快照，回主线程只按快照渲染一次，并用 `refreshSeq` 丢弃迟到的旧结果；`collect` 按钮点击复用快照里的开关状态，不在主线程再读 `collect.txt`。真机验证设置页状态自检（浮层服务运行中 / 脚本 1.8.2 / 日志 3 行 / Shizuku）显示正常。

**新增**

- **采集脚本版本对齐**：`fpsd.sh` 新增 `SCRIPT_VER`（与 App `versionName` 相同），起守护时写 `/data/local/tmp/fpsd.ver`（0644）。设置页「状态自检 → 采集脚本」显示脚本版本，与 App 版本不一致或老脚本没有 `.ver` 文件时提示「采集脚本需重新部署」——应用内更新只换 APK，`/data/local/tmp` 里的脚本要另行部署（Shizuku 启动采集或电脑端 `start-mobile`）。
- **设置页展示采集脚本日志**：状态自检里新增「采集脚本日志（fpsd.log 末尾 3 行）」，后台线程从文件尾部读 4KB，没接电脑也能判断卡在哪（缺 awk、publish 失败、nolayer 重新 `-enable`）。
- **应用内更新标为「实验性」**：设置页区块标题与说明、README、build.md、troubleshooting.md 同步标注；文档写明信任模型——`app.apk.sha256` 与安装包同源、只防传输损坏，防篡改靠写死的官方发布证书指纹、同签名比对与系统安装器自己的同签名检查。
- 文档口径修正：`data-format.md` 里时钟回拨的解析口径改为文件内行序顺延 + 跨文件有效秒合并、"没跑满"当前不进 UI 标注与摘要；`build.md` 修正过时的签名方案故障行并说明 v2/v3 均已启用、补发布证书指纹与换钥说明；发版 checklist 补「`tools/verify-device.ps1` 结果与日期」；`docs/testing.md` 的 Java 条数同步为 252，文档一致性检查增至 30 条（新增证书指纹/回拨解析护栏）。

**外审复核补丁（1.8.1 方案与代码 Review，2026-12-20）**

- **历史统计拆两套口径**：单局详情始终显示「对局平均 / 最低帧率」（排除已识别的大厅 / 结算等场外样本）与「场外时长」，有场外样本时追加「前台平均 / 最低帧率」（含整段前台）；历史列表的「对局均 / 最低」、低帧段与最低帧率告警色都按对局口径，结算锁 30 帧不再让「低帧段 0 段」的一局亮警告色。场外时长改按时间跨度累计（末秒 − 首秒 + 1，缺拍的空秒也计入），不再拿样本条数当秒数；汇总导出表头由 12 列扩为 16 列（新增 `game_frames,fg_avg_fps,fg_min_fps,off_seconds`），明细 CSV 原始行不变。
- **连续零帧判断不被无效采样拼接**：`fpsd.sh` 抽出 `update_zeros`，空串 / `-` / 非数字帧差与正数一样清零连续计数（`0,0,unknown,0` 不再凑成"连续 3 秒零帧"触发基线重建），补 shell 单测覆盖 `0,0,unknown,0` 不触发与 `0,0,0` 触发。
- **配置原子覆盖失败不丢旧值**：`PosFile` 覆盖已有目标失败时先把旧文件挪到 `.bak` 再换入 `.tmp`，换入失败挪回 `.bak`（挪不回内容也还在 `.bak`）；`OverlayService.writeState` 复用 `PosFile.replace`，不再"改名失败先删旧文件"；新增可注入失败原语的单测覆盖 `pos.txt` / `mode.txt` / `collect.txt`。
- **更新包校验补包名与版本**：`UpdatePolicy.packageProblem` 在签名校验前核对包名 = 本应用、versionName = 本次 Release 声明（`version.txt`）、versionCode 严格大于本机已装；`AppUpdate.signatureProblem` 接入，错误包名 / 错误版本 / 降级包不再进入系统安装器。
- **Android 17 Shizuku 降级提示**：新增纯函数 `ShizukuPolicy`（SDK ≥ 37 且未就绪时状态行标注「当前系统不支持授权」，点击不再反复弹授权 / 打开 Shizuku，而是提示走电脑端 `tools/start-mobile`）；已就绪（如 root 起服务）照常可用；Shizuku 相关迭代暂停，等上游或系统权限机制变化后再恢复验收。
- **依赖可离线还原**：新增 `tools/restore-deps.ps1`（从 Maven Central 取四个 Shizuku AAR，校验 AAR 与 `classes.jar` 的 SHA-256 后落到 `libs/`）；`tools/build-apk.ps1` 开头核对依赖，缺失或哈希不符直接停止并提示恢复，不再拖到 `javac` 才报"找不到符号"；`libs/README.md` 标明源码归档包可能不含 `libs/*.jar` 及还原命令。
- **能力边界写进文档**：明确本工具只测渲染侧（FPS / 刷新率 / 帧间隔 / 卡顿 / 温度），不采集触摸、陀螺仪、网络，不能单凭 FPS 日志判断角色漂移根因；短期不扩展采集模块。
- 测试与护栏计数同步：Java 314 条、Pester 101 条、shell 216 条、文档一致性 37 条（新增双口径 / 零帧 / 原子覆盖 / 更新包身份 / Shizuku 降级 / 依赖还原 / 能力边界 7 条护栏）。

## 1.8.1（2026-12-17）

**1.8.0 复查收口：修一键安装的误报失败、设置页更新状态两处边界，文档步骤对齐。**

**修复 / 加固**

- **一键安装不再误报部署失败**：`tools/start-mobile.ps1` 成功路径补显式 `exit 0`——被 `tools/install.ps1` 用 `&` 调用时，不再因为里面最后一条 adb 探测返回非 0 而留下非零的 `$LASTEXITCODE`，把成功的部署报成「部署/自检失败」。
- **装完核对版本**：`tools/install.ps1` 在 aapt2 读得出包版本时，比对手机上的 `versionName` 与安装包一致，对不上直接报错（防「装包命令返回 0 但其实没换成」）。
- **设置页「应用更新」状态边界**：检查发现更新版本（「下载并安装 X」）时，切后台再回来不会再被缓存里的旧包盖成「安装旧版本」；已下载后点「重新检查」若断网、或最新发布不比本机新，仍保留已下载包的「安装」入口并在提示里附上原因；后台比签名期间不接受新的检查/下载。
- `UpdateProvider` 只认 `content://com.libai4hao.fpsoverlay.update/app.apk` 单段路径，多余路径段一律拒绝。
- `docs/build.md` 一键安装的五步说明与控制台 1/5 – 5/5 对齐。

## 1.8.0（2026-12-17）

**升级不用再连电脑：手机 App 里能自己检查、下载并安装新版；电脑端也多了新手机的一键安装入口。**

**新增**

- **应用内更新（设置 → 应用更新）**：点「检查更新」才会联网（只在手动触发时访问 GitHub API，平时不联网、不后台上报）→ 取最新 Release → 有比当前 `versionName` 新的版本时显示「下载并安装」→ 下载 `app.apk` 到 `cache/update/` 并核对 `app.apk.sha256`（流式 SHA-256，对不上就丢弃半成品）→ 比对安装包与本机签名一致 → 交给系统安装器覆盖安装。首次安装会跳转「安装未知应用」授权页（`REQUEST_INSTALL_PACKAGES`），允许后返回再点一次即可；系统安装器仍会再让用户确认一次。覆盖安装保留悬浮窗权限、位置与历史；装完由 `MY_PACKAGE_REPLACED` 照旧自动拉起浮层。
- **`tools/install.ps1`（双击 `tools/install.cmd`）一键安装**：新手机 / 重装一步到位——不需要 `gh` CLI，直接用 HTTPS 直链取最新 Release 的 `app.apk` 与 `app.apk.sha256` 并核对 SHA-256 → 调 `install-apk.ps1` 保数据装包（换签名自动备份/恢复位置与历史）→ 悬浮窗权限没开就跳到手机设置页并轮询等你打开（默认等 90 秒）→ 调 `start-mobile.ps1` 推送 8 个设备端文件、打开采集、拉起浮层并自检。支持 `-Apk`（本地包）、`-Tag`（指定版本）、`-Serial`、`-Package`、`-Force`、`-PermissionWaitSeconds` 等。
- **权限与隐私边界更新**：设置页「应用更新」说明文案与隐私说明同步更新——应用现在申请 `INTERNET`（仅用于手动检查更新）与 `REQUEST_INSTALL_PACKAGES`；`UpdateProvider` 以 `exported=false` + `grantUriPermissions=true` 只读地把自己缓存里的 `app.apk` 临时授权给系统安装器，不改动其他导出入口。

**修复 / 加固**

- 应用内安装前先比签名：本地调试签名或改过的包会被提前拦下并提示改用电脑端 `tools/install.ps1`，不用等系统安装器报 `INSTALL_FAILED_UPDATE_INCOMPATIBLE`。
- 更新状态改为进程级并加单飞锁：下载中退出设置页再进来能看到实时进度（不会再冒出一个空闲的「下载并安装」和原线程抢同一个 `app.apk.part`）；已下载好新版时保留「重新检查」，期间要是又发了更新的 Release 不用先装旧的。点「安装」后的签名比对也挪到后台线程，不卡主线程，连点不会拉起两次系统安装器。
- 下载只允许 https，重定向逐跳校验协议（最多 5 跳）；`sha256` 校验和解析失败即拒装；进度/取消不会在缓存里留下"可安装"的半成品。
- `tools/update.ps1` 的 `sha256` 解析与悬浮窗授权判断改用 `Common.ps1` 的同名纯函数（与一键安装共用一份口径）。

**测试**：Java 164 → 190（`UpdatePolicy`：标签规范化、数值段版本比较边界、`sha256Hex` 已知值、侧车文本解析、大小格式）。Pester 86 → 96（GitHub 发布直链、sha256 文本解析、`appops` 悬浮窗输出判定）。Shell 211 不变。docs 23 → 25（应用内更新清单/只读 provider/HTTPS+sha256 护栏；一键安装脚本串接与文档护栏）。真机侧应用内更新与一键安装的端到端点按未执行（本机只连着一台离线模拟器），见「升级说明」。

**升级说明**：本版新增联网与"安装未知应用"两项能力，均只在手动操作应用内更新时用到。装了 1.7.x 的手机：可用 `tools/update.ps1`、手机内点「应用更新」或电脑端 `tools/install.ps1` 覆盖升级，三种路径都保留数据与悬浮窗授权；装载调试签名包（或从源码自建）的手机不能走应用内覆盖，请用电脑端 `tools/install.ps1`（换签名会自动备份/恢复位置与历史）。

## 1.7.11（2026-12-13）

**针对性修复，不动架构。** 1.7.10 复查确认的问题逐个收口：温度回退不完整、前台只看第一个 pid、历史页异步加载会被旧结果覆盖、历史文件读失败被静默吞掉、导出失败会把暂存文件一起删掉、`MainActivity` 把位置命令开放给了任意应用。

**修复**

- **温度的三路回退真的能回退。** 以前"找到电池 thermal 节点"就直接读，读到 `0` / `-273000`（传感器未接）/ 空文件就写 `-` 收摊，明明 `dumpsys battery` 或 SoC 节点还有可信读数。现在"节点存在"和"读数有效"分开判：电池节点无效就继续试 `dumpsys battery`，再不行退 SoC / CPU 并如实标来源。代价只有电池节点本身读不出值的 ROM：每 5 拍（约 10 秒）多一次 `dumpsys battery`。
- **前台判断看全部 pid。** `pidof` 一次给出多个 pid 时以前只读第一个，副实例（双开 / `:push`）排在前面就会把正在玩的游戏判成后台，那一整段不采样。现在逐个检查，任一进程的 `oom_score_adj ≤ 0` 就算在前台；全部读不到才回退 `dumpsys activity`。
- **导出失败不再删内容。** `copy()` 的 `finally` 以前无条件删 `export.pending.csv`，写目标文件失败（存储满、Uri 失效、目标没权限）时刚整理好的导出内容一起没了，界面还只说"取消导出"。现在结果分成功 / 用户取消 / 失败三态：只有成功与用户主动取消才清暂存，失败时保留文件并在提示里给出路径。
- **历史页异步加载加了请求序号。** 快速连点日期时，先发的请求可能后回来，把新区间的结果覆盖成旧区间的。现在每次加载带自增序号 + 区间校验 + Activity 生命周期校验，过期结果直接丢弃。
- **历史文件读失败不再静默。** 单个 CSV 读不出来以前只写日志，界面照常显示"这一天就这几局"。现在区分完整 / 部分 / 完全失败：部分失败时弹提示说明哪些文件没读出来，状态条常驻"· 有文件读取失败"；一个文件都读不出来时按"读取失败"报，而不是"部分没读出来"。
- **位置命令收口到 `WakeReceiver`。** `MainActivity` 是 `exported` 的 launcher 入口，任何应用都能显式启动它；它以前又接受 `--es pos`，于是第三方应用传一个 `pos=off` 就能关掉浮层、改掉位置。现在命令只走 `WakeReceiver`（manifest 上挂 `android.permission.DUMP`，只有 shell/root 发得进），`pos.txt` 的落盘也挪到了接收器与服务里；通知栏「关闭浮层」改用 `PendingIntent.getForegroundService`，不再绕 Activity。
- **Shell 测试在 Windows 检出下不再假失败。** 夹具被 `core.autocrlf` 转成 CRLF 后，`sed 's/^totalFrames = 180$/…/'` 这类锚点失效，图层切换 5 条用例假失败（1.7.10 复核实测：195 通过、5 失败）。现在 `.gitattributes` 把 `tests/fixtures/**` 标成 `-text`，测试也先归一化复制到临时目录再读。

**升级说明**：位置/关闭命令的通道变了，APK 与 `tools/` 脚本要一起更新。旧脚本继续 `am start --es pos` 不会改坏任何东西，但也**不会生效**（App 只记一条日志）；要手动发命令用"先唤醒、再广播"两条：

```
adb shell am start -n com.libai4hao.fpsoverlay/.WakeActivity
adb shell am broadcast -f 0x20 -n com.libai4hao.fpsoverlay/.WakeReceiver -a com.libai4hao.fpsoverlay.WAKE --es pos off
```

只发广播是不够的：targetSdk 34 起广播投递给后台进程会被延后，真机（PKG110 / ColorOS）实测 App 没有可见窗口时单独发广播整条不投递（`am broadcast` 仍打印 `Broadcast completed: result=0`）。`install-apk.ps1` 与 `verify-device.ps1` 都已按"先 `am start --ez silent`、再广播"的顺序发。

**发布前最后一轮修复（1.7.11 复查补）**

- **跨天不再把今早写进昨晚。** `next_stamp` 以前只要新时间不大于上一行就写"上一行 + 1 秒"，分不清小幅回拨与跨天：昨晚 23:00 停手、今早 10:00 开打，会被记成 23:00:01、23:00:02……连打约一小时才回到真实时间；闲置跨午夜时，新一天的行停在 23:59:3x，历史页的开局时间、时长与切局跟着错。现在只在回拨小于 10 秒时顺延，其余一律认真实时间。**已经写坏的历史数据不会自己修好**，用 `docs/data-format.md`"快速分析"一节附近的体检命令（awk 检查时间戳非递增/重复）扫一遍导出的 CSV。
- **丢拍的低帧段不再被算成抖动。** 低帧段的连续性原来是"相邻样本差 ≤1 秒"，而采样约 1.06 秒一拍，`dumpsys` 慢的那一拍整段就判不出来：持续 60 秒 40fps 的段，每秒一拍报 1 段，每 3 秒丢 1 拍或 2 秒一拍时全变成"短时抖动"、0 段。场外段在 1.7.10 已放宽到 2 秒，这次低帧段对齐成 ≤2 秒。
- **用 Shizuku 重启采集不再误报失败。** 以前 `pkill` 之后立刻起守护，旧 `fpsd` 还没退出，guard 首轮看到它就跳过启动、20 秒后才补上，而 App 只等 6 秒心跳，于是一次次报"没心跳"。现在命令先等旧进程退出（最多 3 秒，`pkill -9` 兜底，兜底后再花至多 1 秒确认它真的消失）再起守护。

**测试**：shell 200 → 211（"电池节点无效继续回退"三条、"多 pid 前台"三条，另两条旧用例改成"没有其他来源"的前提；时间戳 4 条：同一秒顺延 / 小幅回拨顺延 / 次日上午不沿用昨晚 / 闲置跨午夜；换行检查补 `jank_delta.awk` 一条）。Java 162 → 164（新增 `historyLowWithDroppedBeats`：缺拍仍成 1 段、且不产生"短时抖动"）。Pester 86 不变，docs 18 → 23（新增"architecture.md 的单测条数与用例数一致"、"Shizuku 启动命令 TERM→KILL→确认 的顺序与等待上限"——后者是这轮漏删 `pkill -9` 逼出来的；再加"PC 端浮窗启动脚本推齐 8 个设备端文件、锚定匹配"、"所有 .ps1 以 UTF-8 BOM 开头"、"README 与 tools/pc-overlay 脚本清单双向一致"——2026-12-16 复查补）。真机侧 2026-12-13 做了命令级验证（Shizuku 重启 6/6、历史 CSV 体检、CI 两批全绿；该验证先于复查补的最后一段等待——"兜底后再确认 1 秒"，发布前请随 `tools/verify-device.ps1` 一并复跑）；端到端点按钮没做成——Android 17 收回了 shell 的 `GRANT_RUNTIME_PERMISSIONS`，Shizuku 两条启动路径都堵（见 `docs/architecture.md` 7.5），发布前仍请跑一遍 `tools/verify-device.ps1`。

**电脑端工具（2026-12-15 并入，12-16 复查修补）**：`tools/pc-overlay/` 并进一套不装 App、只用 adb 读 `timestats` 的脚本——PC 置顶浮窗 `dfm-fps-overlay.ps1`、旧版监视器 `dfm-fps-monitor.ps1`、一键部署 `手机帧率显示_启动.ps1`（说明见 README「PC 端替代方案」）。复查修掉启动脚本三处问题：**只推 2 个 shell 脚本、漏推 6 个 awk 解析器**（干净设备上 `fpsd.sh` 启动自检直接退出）；**`pkill -f` 未锚定**，命中执行命令的 `sh -c` 自己、后面的清理与等待不执行；**自检用 `ps | grep` 把自己数成采集进程**，永远报"运行中"。另外三个脚本的 adb 查找统一为 `-Adb` → `ADB_PATH` → `PATH` → 常见安装位置，去掉残留的本机 `D:\dev` 路径；启动前恢复 `collect.txt=on`（与 `start-mobile.ps1` 一致）；浮窗默认 CSV 的"按天写"补成真的跨午夜换新文件（以前路径只在启动时算一次）。**同日再收口**：`dfm-fps-monitor.ps1` 与浮窗功能重叠、各带一份解析逻辑，已把它的抖动%、大核频率并进 `dfm-fps-overlay.ps1`（抖动% = 这一拍 jankyFrames 增量 / 新增帧数；大核频率不再写死 `policy7`，取全部 cpufreq 策略当前频率的最大值），旧监视器删除，PC 端只保留一套；`tests/docs/check.ps1` 与 `tools/migrate-history.ps1` 补上 UTF-8 BOM，Windows PowerShell 5.1 下也能正常解析运行（之前只在 pwsh 7 下能跑）。

## 1.7.10（2026-12-12）

**低帧口径按"对局段"重算：大厅和结算不再被当成低帧，对局里掉一半也终于标得出来。**

两个方向都错的旧口径：一局"前台时间"里混着大厅和结算，120 帧的局低帧线算到 89，结算界面锁 30 帧、屏幕回 60Hz，整段就被标成低帧；反过来对局里从 120 掉到 50（刷新率没降），因为判决线被 45 的上限压着，一帧都不标。

**修复**

- **先摘场外段。** 连续 ≥5 秒、帧率 ≤ 本局基准帧率的一半、**且**刷新率 ≤ 本局基准刷新率的 75%（基准都取 P90），整段记为"场外"：不算低帧、不标"没跑满"，也不参与低帧线的基准；但照旧计入局时长与平均帧率，局详情写"含场外 N 秒（大厅/结算）"。要两个信号一起用才分得开——结算必然伴随系统把刷新率切回去。
- **低帧线去掉上限。** `lowTh = max(20, round(0.75 × 对局段 P90))`：锁 30 帧的局仍是 23，120 帧的局是 89，掉到 50 就算低帧。
- **已知取舍**：对局中系统临时切 60Hz 的段实测 2–6 秒，阈值定在 5 秒并把幅度压到"帧率腰斩 + 刷新率降档"，6 秒左右的这种段仍可能被误判成场外——宁可多报几条低帧，也不藏起真实的 30 帧对局段。

- **场外段缺一拍不算断。** 采样大约 1.2 秒一拍，`dumpsys` 慢的那一秒会整拍丢掉；按"差 ≤1 才连续"会把一段 90 秒的结算切成 3–4 秒的碎片，碎片过不了 5 秒门槛，反过来又被当成低帧段。真机数据里一局 195 秒被切成 10 个假低帧段，改后为 0。
- **已知边界**：判据假设结算时系统会把刷新率切回去。真机数据里也有 30fps 而刷新率仍停在 120Hz 的长段（同一局里与 120fps 交替），这种段分辨不出来、照旧算低帧。

**测试**：Java 151 → 162（新增结算段、缺一拍、对局掉帧、短切刷新率四组）。shell 200 / Pester 86 / docs 17 不变。

## 1.7.9（2026-12-12）

**一次以"数据可信"和"真的能停"为目标的复核。** 没有新功能，修的是上一版留下的四处问题：卡顿率会凭空跳变、关掉浮层后采集还在跑、游戏没开时仍在反复 `dumpsys`、用 Shizuku 启动不会更新采集脚本。

**修复**

- **卡顿率不再凭空跳变。** 以前是"累计直方图套一个由累计 `averageFPS` 推出来的阈值，再两拍相减"——阈值本身每拍都在漂，一旦跨过某个桶的边界，那个桶里整局的历史帧会在这一拍一次性被算进来或踢出去。30fps 锁帧、每秒只新增 30 个正常帧的场景，会报出"这一拍卡顿 133%"，实际一帧没卡；局打得越久跳得越大。现在先对相邻两拍的直方图**求差**，再对"这一秒新增的帧"套阈值，基准取这一秒自己的加权中位数（帧数太少时退回 10 秒窗口）。**1.7.6–1.7.8 记下的 `jank` 数据不要拿来下结论。**
- **「关闭浮层」和「停止采集」分成两个开关。** 以前只有 `pos.txt`：点了「关闭浮层」，浮层是藏了，采集进程照样每秒 dump、每秒写两份 CSV，守护脚本还继续保活，手机上没有别的出口。现在设置页多一个「停止采集」：写 `files/collect.txt=off`，采集侧 5 秒内把浮层显示清成 `--`、关掉 TimeStats 再退出，守护脚本也不再拉起；「恢复采集」写回 `on`，20 秒内自己回来。`pos.txt` 仍然只管"藏不藏"。
- **游戏没开时不再反复 dump。** `pidof` 能用、却一个进程都没查到，说明游戏确实没跑，直接判"不在游戏"；以前这种情况会回退到 `dumpsys activity`，于是手机醒着的整段时间每 10 秒 dump 一次。只有"查到进程但读不到 `oom_score_adj`"才回退。
- **用 Shizuku 启动会真正换上新脚本。** 以前只杀旧守护、不杀旧采集进程，新守护见它还在就不重启，于是脚本更新了却仍按老代码采样，界面还因为旧进程的心跳显示"已启动"。现在两条都杀掉再起。包名也从脚本里挪到 `files/target.txt`：电脑端用 `-Package` 设的包名不会再被包内的默认脚本冲掉。

**测试**：shell 186 → 200。`jank_delta.awk` 单测覆盖了上面那个跳变复现场景，采集模拟新增"停止采集首拍收摊""游戏没起不 dump activity"与"卡顿帧端到端非 0"三组。Java 151 / Pester 86 / docs 17 不变。

## 1.7.8（2026-12-12）

**温度来源这一列再补一层兜底。** 1.7.7 只认几个精确节点名（`socd` / `soc_therm` / `cpuss-0` / `cpu-0-0`），可同一颗 SoC 在不同内核里叫法五花八门：PKG110 自己的 CPU 节点就是 `cpu-0-0-0` 这种四段写法，厂商还有 `SoC_therm1` 之类。结果是"没有电池节点、只有 CPU 节点"的机器上温度仍然 `-`。

**修复**

- 精确名一个都没命中时，再按名字里带 `soc` / `cpu` 兜一层（大小写都认），标签照旧 `SOC` / `CPU`，优先级不变：电池 thermal 节点 → `dumpsys battery` → SoC / CPU。仍然只在电池那几层全读不到时才用，不会盖掉真电池温度；皮肤温度 `skin-msm-therm` 依旧不认。

**测试**：shell 184 → 186（`cpu-0-0-0` → `45 CPU`、`SoC_therm1` → `47 SOC`）。Java 151 / Pester 86 不变。

## 1.7.7（2026-12-12）

**两处数据问题**：多游戏连着玩时历史会混局，换签名卸载装包会丢历史与显示形态。都不加新功能，只把已有的东西修对。

**修复**

- **多游戏历史混局**：`TARGET_PKG` 写了多个包、A 玩着直接切到 B 时，前台判断一直报"在游戏里"，既没有 `leave` 也没有 `exit_game`；而历史侧只按 `exit_game` 与 30 秒断档切局，于是这一段被合成一局、包名取段里第一个非空的（= A），B 的数据全挂到 A 名下——历史页按游戏筛选、局详情、导出汇总全都跟着错。现在两层各修一半：采集侧用 `cur_pkg` 记"这一局采的是谁"，一变就写一条 `switch` 标记、清差分基线与 TimeStats 累计记录（换游戏就是换了一条累计曲线，接着上一条算会得到假的低帧率与大卡顿）；历史侧同时按 `switch` 与 `pkg` 列变化切局，老文件没有 `pkg` 列（空串）不参与判断，不会被切碎。切换时如果换图层还探不到前台，下一拍会主动复检一次，不干等 10 秒的周期。
- **换签名装包会丢历史与显示形态**：`install-apk.ps1` 走"卸载重装"时只备份 `pos.txt`，`files/history/`（App 历史页唯一的数据源，`Download/DFM-FPS/` 那份不会被 App 自动找回来）与 `mode.txt`（显示形态）随卸载一起没了。1.7.3 换过一次发布签名，所以这条路是常规路径而不是偶发情况。现在备份/恢复三样：`pos.txt`（让 App 自己写回）、`history/`（整个目录 push 回去，权限补到 `2775` / `664`）、`mode.txt`（push 回去）；`overlay.state` / `fps.txt` 仍是过程文件，只留档不恢复。`-UninstallLegacy` 卸载旧包前会先数一下旧包还剩几个历史 CSV 并提示先跑迁移（旧包目录随卸载一起删，删了就只读不到了）。
- **温度来源误标**：浮层第 5 列写的是电池温度，但白名单里带着 `socd` / `cpuss-0` / `skin-msm-therm`——在只有 SoC / CPU / 皮肤节点的 ROM 上，45℃ 的 SoC 温度会被当成电池温度显示，比写 `-` 更误导。现在读数多了第 6 列**温度来源**（`BAT` / `SOC` / `CPU` / `-`），取值顺序是：电池 thermal 节点（`battery` / `battery_therm` / `mtktsbattery`，再退 `*batt*`）→ `dumpsys battery` 的 `temperature` → 只剩 SoC / CPU 节点时才用它们并标 `SOC` / `CPU`。浮层相应写成 `电池41℃` / `SoC45℃` / `CPU45℃`（电池是这一栏的默认含义，但仍加前缀，与前两项 `帧` / `卡` 一致）；皮肤温度 `skin-msm-therm` 既不是电池也不是 SoC/CPU，三层都不认，写 `-`。老脚本只有五列，App 缺列时按 `BAT` 显示；老 App 读新脚本忽略第 6 列，两个方向都不用同时升级。
- **历史页「昨天」把今天也算进去了**：日期筛选的区间是 `[今天-1, 今天]`，选「昨天」看到的局数等于昨天加今天（真机上是 6 + 16 = 22 局）。区间改成闭区间两端的偏移分别是 `(-1, -1)`、`(0, 0)`、`(-6, 0)`，三个选项各归各位。

**新增**

- **`tools/migrate-history.ps1`：把历史搬回 App**。换包名、换签名卸载重装之后 `files/history/` 从零开始，但数据没丢——采集脚本一直双写到 `Download/DFM-FPS/`。工具把那份（默认源，`-IncludeLegacy` 再加上旧包目录）按"同一拍"去重后写成 `files/history/fps-YYYYMMDD-import.csv`，不碰采集侧正在写的 `fps-YYYYMMDD.csv`，也不占用它的 `-v1` / `-2` 后缀。去重 key 是前五列，九列老文件与十列新文件的同一拍得到同一个 key，所以两个目录重叠的那段时间不会写两遍、重复跑不会越导越多。`-DryRun` 先出计划，`-Source` 换源目录。真机实测（PKG110 / Android 17，1.7.6）：4 天 6 个文件 23546 行导入后，历史页「近 7 天」16 → 53 局，最早补到 12-08 00:04。

**测试**：shell 167 → 184（新增 A→B 直接切换一组 6 条：`switch` 标记唯一、标记里的包名、切前标旧包切后标新包、切换时清 TimeStats、切换后重建基线照常出数、切换写日志；温度那一组从 5 条扩到 12 条：来源标签、电池节点优先于 SoC、`dumpsys battery` 优先于 SoC、只剩 SoC / CPU 时如实标来源、皮肤温度不认、读数仍六列；权限补 2 条"存量 2770/660 在启动时修成 2775/664"、"权限改不动时静默返回成功"）；Java 133 → 151（新增切局 9 条：`pkg` 变化切局、A→B→A 切三段、`switch` 标记切局、老文件无 `pkg` 不切碎；新增温度来源 9 条：三种标签、大小写与空白、五列老格式、`-`、认不出的标签）；Pester 73 → 86（迁移工具 5 个纯函数：日期识别、导入名顺延、按文件名排计划、九/十列同一 key、跨目录与文件内去重）。Windows 的 Git Bash 把 `chmod` 退化成只读位，权限类断言在那里改成 `SKIP`（仍然计数），不再假失败——CI（Linux）与真机照旧真跑。

**文档**：`docs/data-format.md` 补 `switch` 标记与「切局」的第三条规则、温度白名单改成"只认电池"；`docs/architecture.md` 第 5 节补换游戏这条边界、第 7 节的多游戏一行同步；`docs/build.md` 把装包备份清单列成表，并写明 1.7.3 换签名 + 1.7.5 换包名的迁移影响（含"别再换第三次签名"）。

## 1.7.6（2026-12-12）

**口径修正：低帧不再按固定 45 判，历史页也不再满屏告警。**

**修复**

- **“低帧段”在锁帧的局里整局误报**：原来判决线是固定的 `fps < 45`。60Hz 屏幕上游戏自己锁 30 帧时（半帧，画面完全正常），整局每一秒都低于 45，历史页每一条都挂 `⚠ N 段低帧`——2026-12-12 真机就是这样：当天 120Hz 的局一帧没掉，观感却是“低帧变多了”。现在按每局自己的水平取线 `lowTh = clamp(round(0.75 × 本局 P90), 20, 45)`：锁 30 帧的局线落在 23，真掉到 22 以下才算；120Hz 的局 P90≈115，仍落回 45，与以前一致。局详情里的“低帧段（连续 ≥3 秒 < N fps）”会显示这一局实际的 N。
- **“卡顿”一直是 0，因为没有数据源**：ColorOS + Vulkan 的游戏 SurfaceView 层，SurfaceFlinger 的 `jankyFrames` 恒为 0（`totalTimelineFrames = 0`），三天 13940 行 CSV 里 `dropped`/`jank` 全是 0，浮层的“卡 0.0%”和历史页的“卡顿 0”都是死值。现在卡顿帧由 `present2present` 直方图自算：间隔超过 1.5 × 该图层**实际帧周期**的帧数，再按拍差分。基准取实际帧率而不是屏幕刷新率——60Hz 屏上锁 30 帧时每帧都是 33ms，按刷新率算会把整局判成卡顿。

**测试**：shell 167 条不变（3 条期望值按新口径更新，新增“卡顿帧按直方图自算而不是恒 0”）；Java 129 → 133（新增锁 30 帧局不告警、`lowTh` 取值两组）。

**文档**：`docs/data-format.md` 的「低帧口径」整节重写（含为什么不用固定 45）、`jank` 列与「帧时间与丢帧是怎么来的」同步成自算口径。

## 1.7.5（2026-12-12）

**换了包名**：`com.doubao.fpsoverlay` → `com.libai4hao.fpsoverlay`，应用名不变。

对使用者只有一件事要注意：**这是另一个 App，装之前必须先卸载旧版**。新旧两版共用 `/data/local/tmp` 下的 `fpsd.sh`、`fpsd.pid`、`fps.txt`，两份采集进程会互相覆盖——新的拉起时会以为守护已经在跑，浮层的读数也会串。卸载后 `pos.txt`、悬浮窗权限、后台白名单照例清零，需要重新摆位置、重新授权；旧版写下的历史 CSV 在新版里看不到（数据目录跟着包名走）。

`install-apk.ps1` 现在会先探一次旧包：装着就明确提示，要连带卸载加 `-UninstallLegacy`（默认不替用户卸，旧版里可能还有没导出的历史）。

**修复**

- **历史页打完一局回来还是空的**：这一页只在打开时读一次，从设置页 / 浮层回到它时不会刷新。现在 `onResume` 比对 CSV 的变更戳（文件名 + 大小 + 修改时间），变了才重读；没变不动，免得去设置页看一眼回来列表被弹回顶部。
- **设备整体卡 4 秒的那一拍不再冒充真卡顿**：`resume` 原来只认"探到过一次不在前台"，而前台探针 10 秒才 dump 一次，短切屏能整段漏掉。现在间隔超过 3 秒的读数同样按 `resume` 处理（`stall` 除外——那是"在前台却不出帧"的真凭据），帧间隔与卡顿都不进统计。
- **CSV 每拍的 fork 从 4 次降到 0 次**：表头检查改用 shell 内建的 `read`（原来每拍两次 `head -n 1`），2MB 上限改成启动后查一次、之后每分钟一次。2MB 是保险丝不是配额，换号最多晚一分钟。
- **校时回拨不再冻住浮层**：样本先后与陈旧判断改用单调时钟（`elapsedRealtime`），只有跟文件 mtime 比新鲜度、以及写给人看的时间戳才用墙钟。原来手动改时间或 NTP 回拨之后 `s.at < cmdAt` 恒成立，浮层会停在原地再也不刷。
- **没给悬浮窗权限时不再“每两分钟自停自起”**：服务原地留着、每 30 秒重看一次权限，不再重试满 40 次就 `stopSelf()` 让 guard 反复唤醒（通知反复闪、日志每轮刷一遍）。
- **`verify-device.ps1` 的 `attached=1` 降为 WARN**：重装 / 换包名之后悬浮窗权限一定被收回，`attached=0` 是"等人去点一次授权"，不该算回归失败；退出码只看其余几条。

**测试**：shell 163 → 167（新增"脚本挂住 4 秒要记 resume"一组）。

**工程**：文档一致性检查 16 → 17 条，新增"包名在清单 / 采集脚本 / 守护脚本 / 两个 tools 脚本 / 源码目录之间必须一致，且 `app` `scripts` `tools` `tests` `.github` 里不许再有旧包名残留"。这条防的就是这次换名的同款事故——漏改一处不会报错，只会让历史页一直空着。

**构建**：`build-apk.ps1` 的 d8 输入改走 `@argfile`。build-tools 36 的 `d8.bat` 在 Windows 上会撞 cmd 的 8191 字符命令行上限（72 个 `.class` 约 7.7KB），本地构建立刻失败；CI 在 Linux 上没有这个限制，所以只有本机会踩。

**文档**：快速开始的安装步骤与 `docs/build.md` 都补上了"从 1.7.4 及更早升级必须先卸载"（`build.md` 里原本同一段签名提醒重复了两份，已合并成两条一次性注意）；`fpsd.sh` 头注释从九列改成十列，并补上 `files/history/` 这条双写路径；`data-format.md` / `architecture.md` / `testing.md` 同步了 `resume` 的 3 秒判据与 2MB 检查频率。

## 1.7.4（2026-12-12）

**修复**

- **历史页一直是空的**：采集脚本写出的 `history/` 目录与 CSV 是 shell 的 `2770` / `660`，App 是另一个 uid，而 ColorOS / Android 17 上 `/sdcard/Android/data` 走 unix 权限而不是包名白名单——App 进不去目录也读不了文件。浮层因为有 `/data/local/tmp/fps.txt`（644）照常出数，所以看起来"一切正常，只是没有历史"。现在新建的目录与文件直接给到 `2775` / `664`，存量的在采集进程启动时补一次，`fps.txt` 同样放开到 664。

**测试**：shell 162 → 163（新增权限用例）。

## 1.7.3（2026-12-12）

**换了一次发布签名**：旧 keystore 的口令确认找不回来了（`keytool` 直接报 `keystore password was incorrect`），发布签名换成新生成的一把。装这一版之前必须先卸载旧版——`pos.txt`、悬浮窗权限、后台白名单都会清零，需要重新摆一次位置、重新授权。

**修复**

- **对局中切出去再切回来，不再被记成一次卡顿**：切回游戏的第一份读数，帧差跨了整个离开时间，会算出 4fps 之类的假掉帧并直接进卡顿率。现在离开那一刻补一条 `leave` 标记（只有时刻和包名，不带读数），切回后的第一拍 `note` 记 `resume`、帧间隔写 `-`、`jank` 留空，统计卡顿率时按 note 排除。图表本来就是"3 拍没有新点就断开"，切屏的空窗不会连成一条直线。

**测试**：shell 156 → 162（离开标记、切屏回来两组用例）。

**升级**：签名变了，`install-apk.ps1` 覆盖安装会报 `INSTALL_FAILED_UPDATE_INCOMPATIBLE`，先 `adb uninstall com.libai4hao.fpsoverlay` 再装。

## 1.7.2（2026-12-11）

1.7.1 发出去之后在真机上暴露的两个"目录被清掉就静默失效"的问题，都只动采集脚本。

**修复**

- **历史 CSV 不再静默丢失**：`files/history/` 被清掉（换签名重装、系统清理）之后，脚本以前每一拍都写失败，只在 `fpsd.out` 里刷一屏 `No such file or directory`，App 的历史页一直是空的。现在写之前先把目录补出来，补不出来才跳过这一份，采集本身不受影响。
- **external 那份写不进去时，浮层不再彻底没有读数**：旧顺序是"先把这一拍写进 external 的临时文件，再复制成 `/data/local/tmp` 的镜像"，第一步失败会连带把镜像一起断掉，而日志里只看得到 CSV 的报错，看不出读数已经停了。现在两份互相独立，临时文件写不出来时用同一行内容直接写镜像。

**测试**

- shell 补 2 条：CSV 目录被删后自动重建并写表头、external 不可写时镜像仍供数（154 → 156）。设备冒烟脚本读读数时也改成与 App 相同顺序（先 `/data/local/tmp` 再 external），不再在"files/ 被重建过"的机器上误报红。

## 1.7.1（2026-12-11）

1.7.0 之后的补丁：修四处"看得见的错"，都不改接口，也不动默认行为。

**修复**

- **折线会把两局连成一条线**：退出游戏再进来（或中间切出去一阵），上一局最后几拍会和这一局的头几拍接在一起，看着像"这局从头到尾都在跑"。现在相邻两拍隔了 3 秒以上就断开重画，只清点、不动纵轴。
- **对局中切 60Hz 时折线整段变红**：一加的场景策略会把屏幕切到 60Hz 跑 2–6 秒，旧版按"当前刷新率"给所有点着色，那几拍全被涂成红色，切回 120Hz 之后旧点又集体变色。现在每个点按自己那一拍的刷新率着色，历史不会被后来的档位改写。
- **用 Shizuku 启动失败也把浮层拉起来**：采集根本没起来时，屏幕上会出现上一局的残留数字，看着像成功了。现在只有心跳确认前进才拉浮层，失败就只弹一句原因。
- **温度写成小数就整行没有温度**：`27.5` 这种写法以前被当成非法值丢掉（脚本自己给的是整数，但改过脚本、或手工往 `fps.txt` 写值的场景会碰上）。现在按向下取整收下，`0.9` 取整成 0 仍然拒绝。

**改善**

- **设置页不再被 Shizuku 卡住**：读 Shizuku 状态要过 binder 与它的 provider，以前在 UI 线程同步做，那服务卡住时整页跟着顿。现在先用上一轮的状态画，后台再校准；点「用 Shizuku 启动采集」时取状态也挪到了后台。
- **装包不再卡在增量安装**：`install-apk.ps1` 一律带 `--no-incremental`（Android 17 上卸载后紧接装会卡在 `Performing Incremental Install` 不返回），覆盖安装与换签名重装两条路都生效。
- **脚本释放后权限更稳**：Shizuku 释放的脚本内容没变时，也重新保证一次可读位（以前跳过写文件会把可读位一起跳过，权限被改坏时报的是"执行失败（退出码 2）"，看不出原因）。

**测试**

- Java 补 2 条温度用例（小数向下取整、`0.9` 取整后拒绝），并把原来断言"小数返回 null"的那条改成新口径；文档一致性检查补到 16 条（新增截图引用与孤儿图）。

## 1.7.0（2026-12-11）

**新增**

- **显示形态分三档**：极简（默认，角上只有一个帧率数字）/ 标准（多一行帧间隔 · 卡顿 · 温度）/ 图表（标准 + 最近 40 拍折线）。设置页「浮层显示」三个按钮切换，写在 `mode.txt`，浮层 500ms 内自己切。
- 默认改成**极简**：大多数人只要一个帧率。1.6.x 的 `compact` 自动折成 `standard`，升级不会突然丢掉第二行。

**修复**

- **第二行的 `ms` 被误读成延时**：原来是裸的 `16.7ms`，与游戏 HUD 里的网络延时量级接近、位置也近，容易被当成"延时不准"。现在加前缀：`帧16.7ms`（帧间隔 P95，与网络无关）、`卡0.0%`（这一秒的卡顿帧占比）、`33℃`。

**测试**

- Java 补 9 条 `Reading.displayMode`：三个合法值、大小写/空白、`compact` 折成 `standard`、空串/`null`/垃圾值退到 `minimal`。

**版本**：独立发版（默认行为变了，升 minor 而不是补丁）。

## 1.6.3（2026-12-11）

收官审查后修的三处"看得见的错"，都不改接口。

**修复**

- **图表折线的时间轴会冻住**：折线原来挂在"读数内容变了"这条路径上，满帧且卡顿恒为 0、温度 5 拍才变时内容一直相等，线停在原地、等某个数动了才跳一格。现在按读数文件的 mtime 推进——一份文件 = 一拍，稳定时也是每秒一点。
- **电池温度在低温下放大 10 倍**：旧版按量级猜单位（`1000 ≤ v < 10000` 当百分之一度），电池真实温度 1–12℃ 时整屏 50–120℃ 假高温。thermal 的 `temp` 现在一律按毫摄氏度解释，÷1000 后只认 1–120℃，越界写 `-`，不再猜。
- **温度多一个兜底源**：白名单与 `*batt*` 都没命中的 ROM（精简、部分模拟器）以前温度永远是 `-`，现在退到 `dumpsys battery` 的 `temperature`（0.1℃ 口径，`279` → 27℃，与 thermal 同一套向下取整）。
- **`fpsd.sh` 少一条每拍刷屏的报错**：`df` 为空或 `-` 时 `[ "$df" -eq 0 ]` 会报 `illegal number`，错误一直写进 guard 的重定向文件。现在先验数字再比较。
- **Shizuku 启动的判活更准**：以前只看"心跳新鲜"，旧守护还在跑时会把失败报成成功；现在要求心跳**前进**（修改时刻晚于启动前），启动前没有心跳文件时才退化成"出现新鲜心跳"。

**测试**

- shell 补 3 条：低温 8500 → 8（钉住"不按量级猜"）、4185 越界写 `-`、无 thermal 节点时退 `dumpsys battery`（279 → 28）与它给 0 时写 `-`；假 `dumpsys` 新增 `battery` 子命令。

**版本**：脚本与应用都变了，APK 需重打包（assets 里的 `fpsd.sh` 变了）。

## 1.6.2（2026-12-11）

一台机器上玩两个游戏，不用再每次换包名重新部署。

**新增**

- **多目标包名**：`TARGET_PKG` 支持空格分隔写多个（`tools\start-mobile.ps1 -Package "com.a.game com.b.game"`）。前台判定逐个试 `oom_score_adj`，回退路径认 `topResumedActivity`；`timestats.awk` 把多个包名拼成一条边界正则，同一时刻只有前台那个在出帧，后台游戏的旧图层被帧差筛掉。
- **CSV 的 `pkg` 列跟着走**：单包时与旧版完全相同（就是那个包）；多包时写这一拍**前台命中的那个**——按游戏分组统计时不会把两个游戏的数据混在一列。`exit_game` 行的这一列仍然留空（旧版行为）。

**修复 / 加固**

- `start-mobile.ps1` 写 `TARGET_PKG=` 时统一加双引号：多包名不加引号会被 `sh` 拆成"赋值 + 执行后一个包名"。
- 多包名的每个包名都过一遍校验（非法就整体拒掉），防注入的口径没变。

**测试**

- shell 补 5 条：多包名命中（解析层）、相似包名仍不算（解析层）、前台是列表里的第二个包时 pkg 列写它、多包名照常出读数、前台是列表外的应用时不采样。

**版本**：脚本变化，APK 需重打包（assets）。

## 1.6.1（2026-12-11）

换台手机、换个游戏，不该先踩到"这一列显示 0℃"或者"自检莫名报红"。

**修复**（工具侧 + 脚本侧，APK 需重打包，assets 里的脚本变了）

- **设备冒烟会假红**：「收到 off 后 stopping=1」原来等 12 秒。进程被 ROM 冻住时，首发 `am start ... --es pos off` 会整条丢掉，于是明明 App 没问题却报失败。现在发命令前先确认已解冻，20 秒没落盘就唤醒重发一次再等 15 秒（2026-12-11 实测一次假红）。
- **旧的 cgroup 布局读不到冻结状态**：`verify-device` 原来只看 `apps/uid_<uid>/pid_<pid>/cgroup.freeze`（Android 14+ 的布局），更早的系统是 `uid_<uid>/pid_<pid>`，读不到就被当成"这台机器没有冻结"。现在两种都试，与 `fpsd_guard.sh` 同一口径。

**改进**

- **温度节点认得更宽**：白名单补上 `mtktsbattery`（MTK）与 `battery_therm`；一个都没命中时退一步取 type 里带 `batt` 的 zone——不同厂商给电池温度起名不一样。单位归一与 1–120℃ 的过滤不变，所以错取到 mV 之类的节点只会是 `-`，不会打出 0℃。
- **`TEMP_ROOT` 可覆盖 thermal 根目录**，单测用假 sysfs 注入：新增 6 条用例（毫摄氏度 / 百分之一度 / `*batt*` 兜底 / `0` / `-273000` / 没有节点），此前这块没有测试。
- **补「换游戏」用例**：把 `TARGET_PKG` 换成别的包名后照常出读数、CSV 的 `pkg` 列跟着换，证明脚本里除部署时那一行，没有第二处认某款游戏。
- **`architecture.md` 新增 §7.6「换机型、换游戏」**：机型差异对照表（thermal 命名、cgroup 布局、`pidof` 不可用、FUSE 挡读）、换游戏只需改哪一行、多包同时采为什么还没做。

**版本**：这一版只有脚本与工具变化，App 侧没有代码改动；但 APK 里带着脚本（assets），要重新打包才能让"免电脑启动"下发到新脚本。

## 1.6.0（2026-12-11）

终于可以不带电脑。手机上装了 Shizuku 就能自己把采集拉起来；浮层也多两个数字和一条折线。

**新增**（App 侧 + 脚本侧，需要同时更新 APK 与设备端脚本）

- **免电脑启动（Shizuku）**：设置页新增「免电脑启动」，状态分四档（未安装 / 未运行 / 未授权 / 已就绪），点一下把随包的 7 个脚本释放到 `files/scripts/`、由 shell 复制到 `/data/local/tmp` 并起守护，判活看 `fpsd.beat` 而不是退出码。没装或没授权时完全照旧，仍用电脑端 `start-mobile`。用的是 `IShizukuService#newProcess`（13.1.5 已删掉 `Shizuku.newProcess`），依赖是四个从 AAR 里取出的 `classes.jar`（`libs/`，来源与 sha256 见说明）。
- **读数多两列**：`<fps> <hz> <帧间隔P95> <卡顿%> <电池℃>`。第 4 列是**这一秒**的卡顿帧占比（本拍 `jankyFrames` 增量 ÷ 新增帧数），第 5 列是电池温度（白名单 thermal 节点，只认 1–120℃）。算不出来写 `-`，老 App 只读前三列，老脚本只写前三列，两个方向都不用同时升级。
- **图表模式**：设置页「浮层显示」多一档，切到图表后读数下面挂一条 140×36dp 的折线（最近 40 拍，按段着色，顶部虚线是目标刷新率）。开关写 `files/mode.txt`，**浮层仍然 `FLAG_NOT_TOUCHABLE`**——不做点按手势，否则会吃掉悬浮窗区域的游戏触摸。
- **第二行合并显示**：`16.0ms · 1.2% · 41℃`，能算出哪项显示哪项，都没有就整行收起。

**已知边界**

- 无 root 时 Shizuku 每次重启都要重新启动一次，所以这是「免电脑启动 / 恢复」，不是「开机自启」；重启后仍可用电脑端 `start-mobile` 或手机上的 Shizuku 点一次。
- **Android 16+ 上 Shizuku 自己授不了权**：系统收走了 shell 的 `GRANT_RUNTIME_PERMISSIONS`，`pm grant` 与 Shizuku 的授权页都会报 `SecurityException` / 「adb 权限受限」（2026-12-11 在 PKG110 / Android 17 / Shizuku 13.1.5 上实测）。这类机器上免电脑启动暂时用不了，仍走电脑端；降级路径（未授权提示、不崩）已验证。
- APK 从 209KB 涨到 298KB（Shizuku 的类约 70KB + 7 个脚本压缩后约 27KB）。

## 1.5.3（2026-12-11）

设置页自检里还有一处会自己打自己脸。

**修复**（App 侧，需要更新 APK）

- **「最近一次采集」停在上一局**：这一行读的是 `files/fps.txt` 的 mtime，而它只在游戏前台每 2 秒覆盖写——在桌面上打开设置页，上一行「采集脚本」明明写着运行中，这一行却是几十分钟前。改成「最新数据」，取 `files/history/` 里最新的历史文件 mtime（闲置时脚本约每分钟补一条 `exit_game`，所以它一直在动）。

## 1.5.2（2026-12-11）

采集状态会误报"未运行"，设置页那一行还名不副实。

**修复**（App 侧，需要更新 APK）

- **不在游戏里时历史页显示"采集未运行"**：判断只看 `files/fps.txt` 的更新时间，而它只在游戏前台每 2 秒覆盖写——在桌面待着就永远是"未运行"，其实脚本每分钟还在补一条 `exit_game`。现在三档从可信到兜底：`/data/local/tmp/fpsd.beat`（脚本每拍写的心跳，闲置也跳，文件 0666 可读）→ 今天的历史文件 150 秒内被写过 → `fps.txt` 15 秒内被写过。1.4.8 修过 `start-mobile.ps1` 里同一类假失败，这次是 App 侧。
- **设置页把「采集」拆成两行**：「浮层服务」（读 `overlay.state` 的 `beat`，≤30 秒算运行中，点一下能拉起服务）与「采集脚本」（`fpsd.sh`，点一下只解释去电脑端重跑）。原来合在「采集」一行里，点了还会去起服务，说的和做的不是一件事。

## 1.5.1（2026-12-11）

1.5.0 装机后发现的三处观感问题，只动界面，数据与命令行入口不变。

**修复**（App 侧，需要更新 APK）

- **标题重复**：三个页面都带着系统默认标题栏（`android:label`），页内又有大标题，顶部横着两条一样的字。现在在 `setContentView` 之前 `requestWindowFeature(FEATURE_NO_TITLE)` 去掉系统那条，状态栏与导航栏底色也改成页面底色，不再有一条不同色的横杠。
- **状态行折成两行**：历史页顶部那句「今天 · N 局 · 采集未运行（打开电脑端 start-mobile 后才有新数据）」在竖屏要折两行，把筛选条挤下去。现在只留「今天 · N 局 · 采集未运行」，单行超长省略，细节留给设置页的自检。
- **设置页「关闭浮层」贴着屏幕底边**：滚动区补了底部内边距，按钮不再被裁掉一半。

## 1.5.0（2026-12-11）

App 从"选位置的小卡片"变成能看历史的工具：打开就是历史页，按时间 / 游戏 / 低帧筛，点一局看低帧段，明细和汇总都能导出成 CSV。**需要同时更新 APK 与电脑端脚本**（历史数据由采集脚本写，App 只读）。

**新增**（App 侧，需要更新 APK）

- **历史页（主界面默认）**：读 App 自己的 `files/history/`，不申请任何存储权限、不需要 `FileProvider`。按时间（今天 / 昨天 / 近 7 天 / 任选一天）、游戏（有两个以上包名才出现这一档）、低帧（只看有低帧段的局）三档筛。每张卡就是一句摘要：时段、均 / 最低帧率、卡顿、最大帧间隔 P95、低帧段数。数据只保留 30 天，解析与切局在 `HistoryStore`（纯 Java，91 条单测）。
- **对局详情**：一局的完整摘要 + 低帧段列表（起止时刻、持续秒数、段内最低帧率），可以只导出这一局。
- **导出**：明细（逐秒，跟着当前筛选走，低帧开关会收窄到段内）和汇总（一局一行、12 列）两个按钮，走系统文件选择器 `ACTION_CREATE_DOCUMENT` 落盘——零权限，也不碰分区存储。文件选择器被取消就什么都不留；没有选择器的 ROM 退回 `files/exports/` 并给出路径。
- **设置页**：六个位置（当前生效的带 ✓）、关闭浮层，以及状态自检——悬浮窗权限、通知权限、采集是否在跑（点一下能重新拉起）、最近一次采集时间、历史文件数与体积。浮层不显示或历史是空的，先看这一页。
- **入口语义不变**：`MainActivity` 仍是 `--es pos <位置>` / `--ez silent true` 的分发入口（看护脚本与 `WakeReceiver` 依赖它），普通打开才转进历史页。

**数据侧**（采集脚本，`start-mobile.ps1` 重推即生效）

- **CSV 第十列 `pkg`**：一次对局一条包名，历史页因此能按游戏分档。老九列文件不改写，解析时把 `pkg` 当空串（显示为 `unknown`）。
- **`files/history/` 双写**：同一行同时追加到 `Download/DFM-FPS/` 和 App 私有目录，两条写入各自容错——一边不可写不影响另一条，也不中断采集。单文件 2MB 换号 `-2.csv`，老表头留档 `-v1.csv`；跨文件续写仍是同一局（合并后按时间排序再切局，不按文件硬切）。
- **30 天自动清理**：`fpsd_guard.sh` 每小时按 mtime 清一次两侧的 `fps-*.csv*`，删不掉只告警不阻塞。

**口径**（写进 `docs/data-format.md`，UI、汇总、导出三处一致）

- 真低 = `fps < 45`（`stall` 的 0–4 帧天然在内）；"没跑满"= `hz > 0` 且 `45 ≤ fps < 0.75 × hz`，只标注、不切段。
- 低帧段 = 连续 ≥ 3 秒的真低；1–2 秒算短时抖动，只进摘要不成段。
- 切局：`exit_game` 收尾，或相邻有效样本差 > 30 秒；一局不跨日（文件按天命名，午夜在文件边界处切开）。
- 汇总里的 `max_interval_p95` 是局内各秒的最大值，不是重算的分位数。

## 1.4.9（2026-12-11）

三件事：给 App 装上图标、通知栏多一个「关闭浮层」按钮、前台判断给只有焦点字段的 ROM 补一条兜底。**同样需要同时更新 APK 与电脑端脚本**（前两项在 APK 里，第三项在 `top_activity.awk`）。

**新增**（App 侧，需要更新 APK）

- **App 图标**：manifest 之前没有 `android:icon`，装完是系统默认的小机器人。现在是自适应图标（`app/res/mipmap-anydpi-v26/`，8.0+ 由启动器按自己的形状裁：圆形 / 方圆 / 水滴都行）＋五档 legacy PNG（48–192）。前景把画面缩到 108dp 画布的 94%、四周补同色底，圆角遮罩不会啃掉原图卡片的一角。构建脚本因此多一步 `aapt2 compile --dir app\res`，link 时把 `res.zip` 一起传进去；**字节可复现仍然成立**（同机重复构建 sha256 一致，`resources.arsc` 与各条目时间戳仍是 zip 纪元）。前景用 WebP(q95)：同样的图用 PNG 会让包体从 29KB 涨到 481KB，现在 165KB。
- **通知栏「关闭浮层」**：常驻通知点本体或点按钮，效果与菜单里那个「关闭浮层」完全一致——走 `MainActivity --es pos off`，先写 `pos.txt` 再送命令。没做成"通知里直接 `stopSelf()`"：那样 `pos.txt` 还在旧位置，看护脚本 20 秒内就会把浮层重新拉起来。

**修复**（采集侧，`start-mobile.ps1` 重推脚本即生效）

- **只有窗口焦点字段的 ROM 上，前台判断恒为"探不到"**：`top_activity.awk` 只认 `topResumedActivity` / `mResumedActivity:` / `ResumedActivity:`，个别精简或魔改 ROM 的 `dumpsys activity activities` 里一条都没有，只给 `mCurrentFocus` / `mFocusedApp`，于是回退路径永远判不出前台、整条采集链路对这类 ROM 静默。现在这两类字段作第三档兜底，且**只在没有 resumed 行时生效**——输入法、权限弹窗都会抢焦点，让它抢优先级会把"弹了个系统对话框"误判成"游戏退到后台"。补 3 条 shell 用例（共 128 条）。

**复核结论**（同一份 Review 里其余几条，代码里已处理，未改动）

- 悬浮窗 `removeView` 在 `onDestroy()` 与 `shutdown()` 里都有 try-catch；UI 只在主线程的 500ms tick 里更新，读 `fps.txt` / `pos.txt` 全在专属读线程，工作线程不碰 View，也就不存在 `CalledFromWrongThreadException`，也没有额外做节流的必要。
- 前台服务已声明 `foregroundServiceType="specialUse"` + `FOREGROUND_SERVICE_SPECIAL_USE` 权限，34+ 走三参 `startForeground`；`BOOT_COMPLETED` / `MY_PACKAGE_REPLACED` 在后台启动豁免清单里，`BootReceiver` 用的是 `startForegroundService`。
- 采样窗口合法性在 `fps_delta.awk`：`400ms ≤ t ≤ 4000ms`、>180fps 丢弃、按"本窗口内有新增帧的最高刷新率"钳制；时间戳取自 `/proc/uptime` 毫秒，不做"拿上上次快照减本次"这类会飙高的算法。
- `fps.txt` 两侧都是临时文件 + 改名后发布，`pos.txt` 是 fsync + 改名（`PosFile`），Java 侧读不到整行就换下一份，不会因为半截写入崩。
- **不采纳**"提取不到刷新率就默认 60Hz"：主流机器是 LTPO 120Hz，回退 60 会把 120fps 的读数硬钳成 60。现在提取不到时 `hz=0`，等于不钳制，CSV 里也留得下"这次没拿到 Hz"。

## 1.4.8（2026-12-11）

真机回归（OnePlus PKG110 / Android 17）暴露两件事：设备侧冒烟的"关闭 / 恢复"命令其实从来没到过服务；"心跳必须前进"这条断言把 ROM 的系统冻结当成了 App 故障。**需要同时更新 APK 与电脑端脚本**。

**修复**（App 侧，需要更新 APK）

- **给脚本用的命令入口**：`MainActivity` 支持 `--es pos`（`off` / `top_left` / …），效果与用户点一下按钮完全一致——先写 `pos.txt`，再把命令显式送给服务。此前设备侧只能 `am start-foreground-service`，而 `OverlayService` 是 `exported=false`，adb shell（uid 2000）会被直接拒（`Error: Requires permission not exported from uid 2000`），命令根本到不了服务。没有选择导出 Service：那等于允许任意应用启停浮层。
- `WakeReceiver` 同样支持 `--es pos`，仍是 shell 专属（manifest 上挂 `android.permission.DUMP`），带上位置就是一条命令、不带就只是唤醒。

**修复**（`tools\verify-device.ps1`）

- **心跳断言改成"先唤醒再采样"**：ColorOS 会把后台的浮层进程按 pid 冻进 cgroup freezer（`/sys/fs/cgroup/apps/uid_<uid>/pid_<pid>/cgroup.freeze=1`），冻结期间心跳必然不动；`am start` 只解开约 6 秒。旧脚本先读一次、睡 3 秒再读，读到的必然是同一个 `beat`，于是把 ROM 行为报成"Service 停了"。
- 关闭 / 恢复命令改走 `MainActivity --es pos`（同时完成解冻）；判定窗口从 10 秒放宽到 12 秒，输出里带上冻结状态，方便一眼区分"App 没跑"和"系统把它冻住了"。

**修复**（`tools\start-mobile.ps1` 的自检）

- **不在游戏时自检必然假失败**：读数是 `-- 0`（游戏不在前台）时，采集侧按设计只写这一拍就不再加新（`fpsd.sh` 的 idle 分支），文件 mtime 永远停在那一秒。自检却仍用 6 秒新鲜度卡它，于是"部署完、还没进游戏"的第一次自检就报"读数已 7 秒没更新"，把正常状态判成失败。现在 `--` 不参与新鲜度判定（探针取不到时间时仍算 Unknown），有数字的读数照旧按 6 秒判；补 1 条 Pester（共 63 条）。

**说明**

- 冻结本身不是 App 的缺陷：`fpsd_guard.sh` 早就有解冻逻辑（读数新鲜且游戏在前台时先发唤醒广播，2 秒后还冻着才退回 `am start`）。这次只是让回归脚本按同样的前提去断言。

## 1.4.7（2026-12-11）

一次针对 Code Review 的修复版：主要是"状态判断"类的缺陷——进程在不在、读数是新的还是旧的、去重该留哪一个，以及一处 P95 数据正确性问题。**需要同时更新 APK 与设备端脚本**。

**修复**（采集侧，`start-mobile.ps1` 重推脚本即生效）

- **P95 把"整桶消失"当成正常增量**：直方图是稀疏编码，计数器被 `-clear` 重置后首拍有的桶可能一条都不剩，末拍里根本不出现这个键。旧实现只遍历末拍的键，于是"旧桶消失"被当成没发生，新桶的累计值被当成整段增量——首拍 16/33ms 各上百帧、末拍只剩 50ms 桶时会给出 `50`，而这段窗口其实无效。现在按两份直方图键的并集差分，任何桶（含"首拍有、末拍没有"）出现负增量就判整个窗口无效，输出 `- -`。
- **实时帧时间显示**：读数协议从 `<fps> <hz>` 扩成 `<fps> <hz> <帧间隔P95>`，浮层在帧率下面多一行 `16ms`（桶是 1ms 精度，所以是整数毫秒）。P95 取自 10 秒窗口，窗口还没算出来（刚启动、换层、计数器重置）时这一行收起，FPS 照常显示。没有用 `1000/fps` 冒充：那是平均值，会把卡顿抹平。

**修复**（看护，推 `fpsd_guard.sh` 即生效）

- **守护可能永远唤醒不了真正需要恢复的浮层**：`reading_active()` 固定先看 external 的 `fps.txt`，见到第一份是 `--` 就直接判"游戏不在前台"；App 却是按 mtime 择优。两份内容不一致时（第一份还是 5 秒内的旧 `--`、另一份已经更新成当前 FPS），App 显示正常、guard 认为游戏没开，被冻结的进程就一直等不到唤醒。现在两边同一条规则：按 mtime 从新到旧，第一份新鲜且非空的读数说了算。
- **只按 `pidof` 判活，管不到 Service 已经停了**：`OverlayService` 在 `addView` 重试到上限（约两分钟，用户还没来得及开悬浮窗权限）后会 `stopSelf()`——进程还在、服务已经停了，guard 认为"已恢复"，之后只能手动重开 App。现在服务每 2 秒写一份 `files/overlay.state`（心跳 / 窗口是否挂载 / 重试次数 / 是否用户关闭），guard 分别判断"App 进程在不在"和"Service 心跳新不新"，心跳超过 30 秒才判失联，先发唤醒广播、2 秒后还没心跳才退回 `am start`。状态文件不存在时按"未知"处理（老版本 App 不写），只记一条、不拉起。
- **恢复动作会每 20 秒闪一次选择器**：悬浮窗权限没给时，服务两分钟后就自停，旧版无论怎样都会重新拉起。现在两道闸：`appops` 读到权限是 `deny` 就不拉；游戏不在前台（读数 `--` 或过期）也不拉，等进游戏那一拍再恢复；两次尝试之间至少隔 120 秒。
- **去重按字符串排序挑"最新"**：`pgrep … | sort -u` 是字符串排序，`10000 9999` 的最后一行是 `9999`，去重正好杀错新进程；pid 还会复用，大 pid 也不等于后启动。现在按 `/proc/<pid>/stat` 第 22 列（`starttime`）数值排序，并且优先保留 `fpsd.pid` 里那个命令行对得上、心跳新鲜的实例。

**修复**（App 侧，需要更新 APK）

- **位置/关闭状态写失败被静默吞掉**：`MainActivity.writePos()` 在 `getExternalFilesDir()` 返回 null 时直接退出，写异常也完全忽略——服务按命令关掉了，磁盘上还是旧位置，guard 之后可能按旧状态把浮层重新拉起来。现在与 `OverlayService` 共用同一个目录解析，写临时文件后原子改名，返回明确的成功/失败；失败时弹一条 Toast 告知"这次选择重启后可能失效"。
- 与服务心跳、帧时间显示配套的 UI 改动（多一行帧时间）。

**修复**（电脑端 `tools\keepalive.ps1`）

- **把"无法确认"当成"进程不存在"**：`adb shell` 失败、输出为空或解析不了时都返回 `$null`，旧逻辑一律当成"0 个采集进程"并立刻拉起——设备一忙就会不断堆出新进程。现在探测结果分三态（`Running` / `Missing` / `Unknown`，见 `ConvertFrom-DaemonProbe`），只有明确数到 0 才拉起，Unknown 只记录原因、等下一轮。
- **没有单实例锁**：两个看门狗会同时发现"少一个"、同时各拉起一份。现在启动时抢一个文件锁，拿不到就退出；去重规则与设备端统一（starttime + `fpsd.pid`）。

**修复**（部署自检 `start-mobile.ps1` / `Common.ps1`）

- **自检可能用旧文件的内容配新文件的时间**：旧实现取两份里较新的 mtime，内容却允许退回较旧的那份，于是"旧文件的有效 FPS + 新文件的 mtime"也能通过；`AgeSec=-1`（没测到时间）时还默认判新鲜。现在先在设备侧挑好文件，再从同一份文件同时取 mtime 与首行；时间取不到时判 `FreshKnown=false`、自检不通过，并明确打印"新鲜度无法确认"。

**测试**

- 新增：P95 桶整体消失 / 窗口内新增分桶、双读数按 mtime 择优唤醒、Service 状态文件缺失 / 过期 / 新鲜 / `pos=off` 四种情形、去重按启动时间与 `fpsd.pid` 选实例、看护三态探测、自检 Unknown。
- 新增 `tests/docs/check.ps1`（8 条文档一致性：版本号、三列协议、`overlay.state` 字段、阈值数字、README 引用的文档是否存在），`tests/run-tests.ps1 -Only Docs` 与 CI 都会跑——这次就是这么发现"文档写着 `16.0ms`、代码其实是整数毫秒"的。
- 新增 Java 纯函数单测（27 条，`tests/java/`）：把 `MainActivity.writePos()` 的原子写抽成 `PosFile`、把帧时间列解析与目录回退抽成 `Reading`，两者都不 import `android.*`，用普通 `javac` / `java` 就能跑，不需要 `android.jar`、不需要设备、不引入 Gradle。覆盖帧时间列的每个边界（两列、`-`、0、负数、1000 边界、非数字）和 `pos.txt` 的全部失败路径（目录建不出来、改名失败不留 `.tmp`、临时文件写不出来），这几处以前只能靠真机或翻日志。发布门禁（`release.yml`）与 CI 使用同一组参数重跑。
- 新增设备侧回归冒烟 `tools/verify-device.ps1`（+`.cmd`）：不重新部署，只断言设备上只有跑起来才能验证的 6 项——设备与安装、`overlay.state` 可读、心跳 3 秒内前进、`attached=1`、`pos=off` 后 10 秒内 `stopping=1` 且心跳停止、再等 35 秒不复活、`top_left` 后 12 秒内恢复。`overlay.state` 的解析抽成 `ConvertFrom-OverlayState`，补 6 条 Pester（共 62 条）；断言只看状态文件与进程数，不解析 `dumpsys` 文案。
- 全量：`bash tests/shell/run.sh`、`pwsh tests/run-tests.ps1 -Only Pester` 与 `-Only Java` 均通过。

## 1.4.6（2026-12-11）

**修复**（App 侧，需要更新 APK）

- **选好的位置会自己跳回去**：位置有两条来源——菜单点选的显式命令、读线程每 500ms 读 `pos.txt` 的兜底。命令生效后，主线程可能才消费到"命令之前读出来的"那份样本，里面的 `pos` 是旧值，`usePos()` 照它 `updateViewLayout`，刚设好的位置就被切回去了（真机上是"点了右下角，一秒后自己跳回左上角"）。现在命令到达时记 `cmdAt`，主线程丢弃比它更早产出的样本——只丢一份，下一份读到的就是新值。

**优化**（采集侧，`start-mobile.ps1` 重推脚本即生效）

- **退到后台之后不再每 2 秒重写同一份 `-- 0`**：内容不变，重复 `cp/chmod/mv` 只是白刷 mtime；App 读到 `--` 就隐藏，慢半拍不会有肉眼差别。现在每次退出只写一次（回到游戏时复位标记），这一支剩下的开销只有心跳。

## 1.4.5（2026-12-10）

**修复**（采集侧，`start-mobile.ps1` 重推脚本即生效）

- **同一刷新率被拆成多块时 hz 判错**：TimeStats 的图层记录按 `displayRefreshRate` × `renderRate` 分块，120Hz 下游戏只跑 60 帧时会多出一块 120Hz 的记录。旧实现把每块原样拼成 `120:1588,60:108,120:30`，`fps_delta.awk` 按刷新率建索引时后块覆盖前块——只有 60Hz 块在涨也会被判成 120Hz，README 里"fps≈30 / hz=60 → 切了 60Hz"那条诊断会被直接带偏。现在先按刷新率合并再输出。老 ROM 缺 `displayRefreshRate` 时刷新率记 0，不再拼出空 key 的分桶。
- **TimeStats 处于关闭状态时整条链路永久静默**：dump 里一个图层都没有 → 快照恒空 → "连续零帧"永远不成立 → 旧版唯一那条 `-enable`（在 `need_clear` 分支里）永远走不到，表现是浮层不显示、CSV 没数据、日志里什么都没有。现在启动时无条件 `-enable` 一次（已开启时 AOSP 的 `enable()` 直接返回，不清计数），并在"前台是游戏却连续 30 拍没有候选图层"时记一条日志再重开一次。
- **每拍 dump 是 1MB、光解析就占 20% 一个核**：真机（PKG110 / Android 17，开机 18 小时）实测 dump 1,007,876 字节 / 223 条记录，单次 90ms，连解析整拍 0.32s —— 每秒一次就是常驻 20% 一个核，全程还持有 TimeStats 锁。体积不是游戏撑起来的：一局里游戏自己只有 33 条切片、散在 11 个旧 Activity 实例 id 上，涨上去的是历次启动留下的旧图层。现在**进入和退出游戏时各 `-clear` 一次**（两处都是基线本来就要重建的时刻，不丢样本，对局中途绝不清）；局中手动清一次后实测从 1,007,880 字节 / 223 条降到 **10,064 字节 / 2 条**，整拍从 0.32s 降到 **0.03s**。正常退出后 `fpsd.log` 会各留一行"进入 / 已退出 … 清理 TimeStats 累计记录"。
- **前台判断改读 `/proc/<pid>/oom_score_adj`**：旧版每 10 秒一次 `dumpsys activity activities`，要拿 ActivityManager / WindowManager 的锁。对局中游戏进程的 adj 恒为 `0`（后台应用如微信是 `455`），一次文件读即可判前台；`pidof` 或 `/proc` 读不到时才回退 dumpsys，行为与旧版一致。

**改进**（App 侧，需要更新 APK）

- **对局中不再被 `am start` 抢焦点**：旧版守卫在"浮层进程不见了 / 被系统冻住"时用 `am start --ez silent true` 拉起 App。即便带 silent，Activity 也会被推到前台——对局中屏幕上闪一下选择器，部分 ROM 还会因此抖一下。现在新增 `WakeReceiver`，manifest 上挂 `android:permission="android.permission.DUMP"`（signature|privileged，只有 shell/root 持有），**冻结**时改发显式广播 `am broadcast -n <pkg>/.WakeReceiver -a com.libai4hao.fpsoverlay.WAKE` 把前台服务唤醒，不抢焦点；广播没能解开冻结才退回 `am start`。**进程不存在**时仍用 `am start`：真机实测（PKG110 / Android 17）从广播里 `startForegroundService` 会被后台启动限制直接拒（`ForegroundServiceStartNotAllowedException`），进程起来了服务却不跑，而 `pidof` 非空会让判活误以为已恢复。
  这条要**同时**更新 APK 和 `fpsd_guard.sh`：只推脚本时老 APK 没有接收器，广播落空、行为退回旧版（会多花 2 秒再 `am start`）；只装新 APK 而脚本是旧的，则仍然走 `am start`。

**修复**（看护，推 `fpsd_guard.sh` 即生效）

- **`fpsd.log` 无限增长**：`pos=off` 时守卫每 20 秒写一行"不拉起浮层"，一天 4300 行，而采集与守卫两边都没有轮转，跑几天就能把 `/data/local/tmp` 顶满。现在同一状态只在翻转时记一次，日志超过 1MB 就挪成 `fpsd.log.1`（只留一份）。

**调整**（电脑端 `tools\keepalive.ps1`）

- **每轮两条 adb shell 降到一条**：采集与守卫的计数合成一次 `adb shell` 取回（原来两条各扫一遍设备上的 `/proc`），默认巡检间隔从 5 秒放到 15 秒——设备端守卫每 20 秒还有一次兜底。要更密用 `-IntervalSec` 显式指定。

**修复**（构建）

- **签名口令出现在进程参数里**：`apksigner --ks-pass "pass:…"` 与 `keytool -storepass` 会把明文写在 argv 里，本机任何进程都能从进程列表读到。改用两者的 `env:NAME` 修饰符，口令只存在于构建进程的环境变量中，签完立即删除。

## 1.4.4（2026-12-10）

**修复**（App 侧，需要更新 APK）

- **没给悬浮窗权限时设的位置不生效**：`onStartCommand` 收到位置命令后，只在浮层已挂载时才更新窗口参数，没权限时只记了"想要的位置"。之后用户去打开开关、脚本每 3 秒重试成功挂载，用的是建视图时的默认位置（左上角）；而 `pos.txt` 里写的正是用户设的那个值，位置判定的相等比较恒成立，浮层就一直待在左上角，直到位置再变一次。现在不管挂没挂载都把参数写进去。
- 读数目录只解析一次并缓存：读线程每 500ms 会用到好几回 `getExternalFilesDir`，每次都是一次 binder 往返。

**修复**（构建脚本）

- **干净检出 + 自定义 `-OutDir` 时构建直接失败**：调试 keystore 1.4.3 起固定放 `build\debug.jks`，而脚本只在创建 `-OutDir` 时建了目录，漏了 keystore 的父目录。`-OutDir` 指到仓库外时 `keytool` 报 `java.io.FileNotFoundException`，随后 `keytool 生成 keystore 失败`。现在生成前先补建父目录。

## 1.4.3（2026-12-10）

**修复**（脚本侧，`start-mobile.ps1` 重推即生效）

- **`interval_p95` / `latency_p95` 一直是 `-`**：同一图层会按刷新率切块（120Hz 一块、60Hz 一块），直方图也是每块一份。旧实现逐块解析时用后一块覆盖前一块，真机上最后一块往往是个几乎不出帧的 60Hz 块（累计 4 帧），覆盖上去就成了一串永不变化的桶，差分恒为 0 → 帧数不够 20 → `- -`。现在按桶累加，和帧数的累加口径一致。
- **CSV 时间列偶发同一秒两行、相邻一秒缺行**：节拍锚在 uptime 上，标签取自 wall clock，系统校时把时钟往回拨一下就会这样（真机 2026-12-10 单进程也出现过，不一定是两个采集进程并存）。现在记上一行的时间，不比上一行大就顺延 1 秒，保证时间列唯一且递增，跨零点正常进位。
- **单实例自检可能误杀无关进程**：`fpsd.pid` 落在 `/data/local/tmp`，能跨重启活下来；重启后同一个 pid 很可能是别的进程（guard 自己、部署用的 adb shell）。旧实现只看 `kill -0` 就把它当旧采集进程 `TERM`/`KILL`，心跳缺失时还会当成"已有实例"直接让位退出、一个采集进程都不剩。现在先核对 `/proc/<pid>/cmdline` 是不是 `sh <本脚本>`，对不上就按过期残留处理：不杀、不让位、自己接管。
- **表头迁移可能覆盖当天留档**：同一天迁移两次（中途跑过老脚本、或文件被恢复）时，`mv -f` 会直接把上一份 `fps-YYYYMMDD-v1.csv` 覆盖掉；`head` 偶发读失败还会把正常的九列文件当成老格式搬走。现在只在"读到了表头且确实不匹配"时迁移，留档名被占用就顺延成 `-v1-2.csv`；改名失败则不写（既不加宽数据行，也不截断旧文件），下拍重试。
- **`pos=off` 时每 20 秒被拉起一次**：用户点过"关闭浮层"后进程还挂在后台，被 freezer 冻住时 guard 仍会 `am start` 解冻，服务起来读到 `off` 立刻自停，如此空转。解冻分支现在同样尊重 `pos=off`。
- **读数文件刚被截断时误判"游戏在前台"**：`publish` 用 `>` 重写 `fps.txt` 的瞬间文件是空的，旧判断把"读不到内容"当成非 `--`，于是在游戏没开时也叫醒进程。现在空内容按"这个文件不可用"跳过。
- **guard 把采集进程自己的子 shell 当成第二个采集进程**：sh 跑管道时会 fork 一个 **argv 与父进程完全相同**的子进程（`$(printf … | awk …)` 这类），而 `fpsd.sh` 每拍都有一两个。于是 `pgrep -f '^sh …/fpsd\.sh$'` 会间歇地数到 2 个——真机 2026-12-10 实测 guard 每 6–7 分钟记一次"发现 2 个 fpsd（只有一个 pid）"、每轮多睡 1 秒，偶尔还刷一条"TERM 未生效，残留 未知"。更危险的是 `kill_dups`/`keepalive` 保留的是"pid 最大的"，那正好是刚 fork 出来的子 shell，反过来会杀掉真进程。现在按 `ppid` 过滤：父进程也在候选里就是子 shell。`fpsd_guard.sh` 与 `tools/keepalive.ps1` 同一口径。
  - 附带说明：早前"两个采集进程并存半小时、139 个重复时间戳"那次的日志里，"发现 2 个 fpsd"有一部分就是这种假象，不能当作"确实有两个进程"的证据；真重复仍由心跳/CSV 时间戳判定。
- **`tools\keepalive.ps1` 的多行 adb 命令在 Windows 上一条都没生效**：脚本文件是 CRLF，多行字符串原样发给设备时每行末尾都带 `\r`，`sh` 报 `syntax error: unexpected 'do\r'`（退出码 1）。`Invoke-Dev` 见非零退出码就返回 `$null`，看门狗把它当成"采集进程不存在"，于是每轮都重新 `setsid` 拉起一个（新实例会被单实例自检挡掉，但日志和进程表都被搅乱），去重分支同样从来没真正跑过。现在发之前统一把 `\r\n` 换成 `\n`。

**修复**（App 侧，从这一版起需要更新 APK）

- **读数读取不再占主线程**：`OverlayService` 每 500ms 要读两份 `fps.txt` 和 `pos.txt`，这些读原先都在主线程的 `tick` 里做。`/sdcard` 走 FUSE，个别 ROM 上单次 `open` 能卡几百毫秒甚至更久——卡住时 `tick` 不再回调，浮层定在最后一帧、日志也停摆，而且任务越积越多。现在读文件、比更新时间、解析都挪到一个专属读线程里，每 500ms 产出一份不可变样本（`at` / 来源 / 新鲜度 / fps 或隐藏原因），主线程只按样本刷字。读线程一旦停摆超过 6 秒（`STALE_MS`），主线程按"样本过期"把浮层隐藏，不会再跟着一起卡死；线程恢复后自动重新显示。`pos.txt` 读到 `off`、`stopSelf()` 都会让读线程退出。

**优化**

- 换图层（Activity 重建）时清掉 P95 的直方图窗口：不清的话窗口里是上一条累计曲线，`frame_pct.awk` 因为首末图层不同会一直给 `-`，要等 10 秒窗口自然滚完；现在 3 拍内就出数。
- 直方图窗口裁剪不再先 `wc -l` 数行数，直接 `tail -n 10` 重写：每秒一次的热路径少一次 fork。

**构建**

- **同一个 tag 的包现在逐字节可复现**：以前同一份源码构建两次 sha 必定不同。差异有三个来源——`classes.dex` 与 `META-INF` 条目的时间戳取构建时刻、`classes.dex` 走 zlib 压缩（Windows 与 Linux 的实现不同）、v1 签名在 `META-INF/FPS.RSA` 里写 `signingTime`。现在 `classes.dex` 改成 stored 并固定 `1980-01-01`，`apksigner` 只签 v2/v3，调试 keystore 固定放 `build/debug.jks` 不再跟着 `-OutDir` 走，构建结束打印产物 `sha256`。
- 代价：包体从 20.4KB 涨到 28.2KB（dex 不压）。`apksigner verify` 通过（v1 false / v2 true / v3 true）；minSdk 26 只签 v2/v3 理论无兼容问题，但这次发版时设备掉线，真机覆盖安装没能当场验证。
- 验证范围：同 tag 重跑发布（1.4.3 的 tag 触发与 `workflow_dispatch` 补跑）资产 sha 完全一致；跨平台还没对齐——本地 Windows 出的 `classes.dex` 比 ubuntu CI 的少 12 字节（`javac`/`d8` 版本差异），Manifest 与 `resources.arsc` 完全一致。

**文档**

- README 补了「发版与补发」：打 tag 触发发布，以及用 `gh workflow run release.yml -f tag=…` 对同一个 tag 重发；补发后拿 `app.apk.sha256` 和上一次逐字比对，顺带验证可复现。
- `docs/build.md` 补了字节可复现的四条前提与已知边界（跨平台未逐字验证）。

## 1.4.2（2026-12-10）

**修复**

- **浮层在游戏切后台再切回来之后不再出现**：`pidof` 说进程还在、服务也 `isForeground=true`，但进程被 ROM 的 freezer 冻住了（`/sys/fs/cgroup/.../cgroup.freeze=1`），`tick` 不再回调，视图停在隐藏状态。guard 现在除了判"进程在不在"，还读冻结位：冻结且读数新鲜（游戏在前台）时，静默拉一次 Activity 把它解冻——解冻后 tick 恢复，浮层按读数自己显示出来。游戏不在前台（读数是 `--`）时不叫醒，避免空转。
- 只在脚本侧，APK 逻辑没变；`start-mobile.ps1` 重推即可生效。

## 1.4.1（2026-12-10）

**修复**

- **升级当天的 CSV 表头与数据宽度不一致**：1.4.0 起 CSV 是九列，但当天文件还是五列表头，直接往后追加就会出现"表头五列、数据九列"，Excel/pandas 会错位。现在追加前比对表头，不匹配就把旧文件改名成 `fps-YYYYMMDD-v1.csv` 留档，新文件从九列表头重新开始；历史文件不删不改。
- 补了对应的单测（老表头迁移、旧文件留档、迁移后每行九列）。

## 1.4.0（2026-12-10）

三件事：CSV 增加帧时间/丢帧分布、targetSdk 30 → 34、去重加固。前五列与读数口径不变，**可覆盖安装 1.3.1**。

**新增**

- **丢帧与卡顿写进 CSV**：`dropped` / `jank` 两列，取 `timestats` 的 `droppedFrames`、`jankyFrames`，每秒与同一图层的上一拍差分（累计值，不差分等于从开机算起）。配合 `fps` 能直接看出"这一秒丢了 3 帧、卡了 1 次"。
- **帧间隔 / 上屏延迟的 P95**：新增 `interval_p95` / `latency_p95` 两列。数据源是 `present2present` / `desired2present` 两条 1ms 分桶累计直方图，`fpsd.sh` 维护最近 10 拍的窗口（`/data/local/tmp/fpsd-hist.txt`），新脚本 `frame_pct.awk` 首末两拍相减后取 P95。10 秒窗口是因为 1 秒只有几十帧、百分位会随一帧抖动换桶；代价是数值慢 10 秒左右。老 ROM 缺直方图、刚换层、窗口不足 3 拍时写 `-`，不写 0。
- **CSV 表头即版本**：九列 `time,fps,hz,sf_avg,note,dropped,jank,interval_p95,latency_p95`。`export-logs` 改成按表头取列，1.3 及更早的五列文件仍能汇总，只是不参与丢帧/P95 统计（汇总里会注明）。
- **targetSdk 30 → 34**：Android 14 起前台服务必须声明类型。`OverlayService` 声明 `specialUse` 并补 `FOREGROUND_SERVICE_SPECIAL_USE` 权限与用途说明；34+ 走三参 `startForeground`，以下走两参（由系统沿用 Manifest 类型）。
- **通知权限**：Android 13+ 首次打开申请 `POST_NOTIFICATIONS`。拒绝只影响通知栏条目，前台服务与浮层照常，不会因此停服务。

**修复**

- **去重可能没生效**：真机上出现过 `TERM` 发出去不退出、guard 连续 7 拍记"发现 2 个 fpsd，保留最新"却始终两个进程并存，约半小时里 CSV 写了 139 个重复时间戳。现在去重后重新 `pgrep` 确认，仍有残留就记 `pid(状态)` 并补 `KILL`；`fpsd.sh` 启动时还会检查 `fpsd.pid`，已有实例且心跳新鲜就让位，避免部署与 guard 同时拉起。
- `fpsd.sh` 的 `TERM` 处理改成显式 `exit`：设了 trap 之后信号只触发处理函数、脚本会继续跑，guard 的 `kill` 就杀不掉（本轮加 pid 文件时发现）。
- 心跳超时重启的路径也补了"确认旧进程清干净再拉起"，避免新旧并存又要多走一轮去重。

**验证**

- shell 单测 76 条、Pester 51 条、shellcheck 0 告警；新增直方图解析、窗口差分/不足 3 拍/换层/计数器重置、九列宽度、`TERM` 不生效时补 `KILL` 等用例。
- 真机（OnePlus PKG110 / Android 17）：CSV 九列宽度稳定、P95 随卡顿抬升、`fpsd-hist.txt` 不超过 10 行、去重与启动自检按预期工作。31–33 的系统行为只能靠规则推导，手上没有对应设备。

## 1.3.1（2026-12-10）

第二至五轮代码复查的修复，偏向可靠性与发布安全，读数口径不变。可直接覆盖安装 1.3。

**修复**

- **旧读数冒充新读数**：`fpsd.sh` 落盘时先替换 external 的 `fps.txt`，再把它复制成 `/data/local/tmp` 那份备用；替换失败时复制过去的是上一轮的内容，还刷新了 mtime —— App 按新鲜度挑文件，于是把旧 FPS 当成这一秒的读数一直显示。现在两份都从本拍刚生成的临时文件各自发布、各自判失败，失败只写 `publish failed` 日志，不再动旧文件的时间戳。
- **守护脚本判活不一致**：`fpsd_guard.sh` 只看 external 那份 `fps.txt`，而 App 读的是两份里 mtime 更新的那份（更早的版本只读 `/data/local/tmp`）。现在 `fpsd.sh` 每拍写一个不经过发布链路的采集心跳 `fpsd.beat`，guard 以心跳（超过 120 秒未更新）作为重启依据；只更新 guard、没重推采集脚本时自动退回看两份输出里较新的那份。判活同时移出了"去重"分支之外，留着一个杀不掉的旧进程也不会让心跳检查停摆。
- **挂起的进程杀不掉**：被 `SIGSTOP` / 系统 freezer 挂住的采集进程收不到 `TERM`，去重与重启时都先 `CONT` 再 `TERM`，否则它会一直留在进程表里、让 pid 计数长期为 2。
- **部署时把自己杀掉**：守护原来用 `pgrep/pkill -f "sh /data/local/tmp/fpsd.sh"` 找采集进程，而部署命令自己的命令行里也带着这串路径（`setsid sh /data/local/tmp/fpsd.sh ...`）。guard 一启动就把正在部署的 shell 当成"多出来的采集进程"杀掉，`start-mobile.ps1` 于是报 `启动采集与看护 失败（adb 退出码 143）`。guard、`keepalive.ps1`、部署脚本的自检都改成锚定匹配 `^sh /data/local/tmp/fpsd\.sh$`，只认采集进程本身。
- **Release 没有测试门禁**：`release.yml` 以前只依赖 CI 的结论，而 CI 是并行跑的另一个工作流——单测全挂、只要 APK 能构建，标签照样能发出去。现在发布前重跑 shellcheck、awk 单测、Pester，失败即停。
- **启动自检可能误报成功**：三项检查只判"进程/窗口/读数非空"，上一轮留下的 `fps.txt` 能让自检在采集已卡死时照样打印"完成"。现在还要读数格式合法（`<fps> <hz>` 或 `-- 0`）、6 秒内更新过，并补检守护进程；失败时指出卡在哪一项。
- **包名按子串匹配**：目标 `com.example.game` 会命中 `com.example.game.beta` / `com.example.game2`，同机装了相似包名的应用时可能采错 SurfaceView，或把别的应用当前台。图层匹配与前台判断都改成包名边界匹配。
- **跨午夜 CSV 缺表头**：表头只在启动和前台复检（最多 10 秒一次）时写，00:00 之后的第一条数据早就用 `>>` 进了新文件，那一整天都没有表头。现在追加前确认文件非空，缺表头就先补一行。
- `tools\keepalive.cmd` 与另两个包装器统一：优先 `pwsh`，没有就退回 Windows PowerShell 5.1，并透传退出码；`keepalive.ps1` 的 `IntervalSec` 加 `[ValidateRange(1, 3600)]`，挡住 `0` 导致的无间隔轮询。
- **退出游戏后的假卡顿**：前台判断每 10 秒才更新一次，而 `TimeStats` 在游戏退出后仍保留该图层的累计计数，帧差恒为 0 —— 退到桌面后的几秒被当成"零帧"，浮层先闪一下红色的 `0`，CSV 多出几行假 `stall`，这些假记录还会进导出汇总、拉低均值。现在读到 `stall` 时补探一次前台，不在游戏里就切到"不在游戏"状态、这一拍不记；仍在游戏前台的卡顿照常记录。
- **去重留下旧进程**：`pgrep` 按 pid 升序输出，`awk 'NR>1'` 跳过的是第一个（最旧的）、杀掉所有更新的，于是重新部署后旧脚本一直留着、新脚本反而被杀。`fpsd_guard.sh` 与 `tools\keepalive.ps1` 都改成只保留 pid 最大的那个。
- `tools\keepalive.ps1` 补 UTF-8 BOM：它是仓库里唯一没有 BOM 的 `.ps1`，中文注释和提示在 Windows PowerShell 5.1 下会乱码（经 `pwsh` 调用时不受影响）。
- **图层选择改按帧差**：同包存在多个 SurfaceView 时（Activity 重建、旧实例残留、ROM 保留已销毁图层的统计），旧实现按"累计帧数最多"选，会一直锁死在已经不出帧的旧图层上，读到 0 再触发重建基线、来回抖。现在 `timestats.awk` 报出所有候选图层，`select_layer.awk` 用上一拍快照的帧差挑"这一秒还在出帧"的那个；切层那一拍只重建基线、不出读数。
- **手动发布按标签检出源码**：`release.yml` 的 `workflow_dispatch` 以前只校验 `versionName` 与输入的 tag 相同，但 `checkout` 没指定 `ref`，构建的可能是触发时所在分支——同版本号的分支代码能通过校验。现在按输入的 tag 检出，并比对 `HEAD` 与 `refs/tags/<tag>` 的 SHA。
- **浮层按新鲜度读文件**：以前只判 `/data/local/tmp/fps.txt` 是否存在、可读，镜像写失败时它停在旧内容，external files 明明在更新，浮层却被判过期隐藏。现在两份候选按 `lastModified` 择优，新鲜的里读到 `--` 就隐藏，一份读不到再试另一份，并记录实际来源路径。
- **前台判断固定优先级**：`dumpsys activity` 的输出改由 `top_activity.awk` 解析，先取 `topResumedActivity`，为 `null` 或缺失时才退回 `mResumedActivity:` / `ResumedActivity:`，避免 `grep -m1` 命中别的 Display 的 resumed 行。
- **部署脚本 fail-fast**：`adb push` / `chmod` / 起进程 / `am start` 逐个检查退出码，失败立即抛出并停止；临时目录清理放进 `finally`。
- **包名校验**：`-Package` 在写入设备端脚本前按 `^标识符(\.标识符)+$` 校验，挡住分号、换行、`$()` 这类能拼出额外命令的输入。
- **日志导出检查 `adb pull`**：拉取失败不再打印"已导出"，也只把本次成功的文件计入汇总；跨天趋势用新增的 `-AllDays` 显式打开。
- `BootReceiver` 加 Action 白名单，拉起失败写 logcat（以前所有异常静默吞掉）。

**文档**

- `docs/architecture.md` 的图层匹配、数据传递、前台判断三节按实际实现重写，并补了「前台服务与 target SDK」：target 30 是刻意停的版本，升 31/34 前要先定前台服务类型与权限。

## 1.3 — 2026-12-08

真机实测驱动的一轮：解析口径、浮层可靠性、采集存活三块。

**修复**

- 帧数按刷新率分桶累加、只在同一图层之间做差分。旧解析器一旦出现 60Hz 桶就只盯着它，回到 120Hz 后帧数不再增长，读数会停住；120Hz 的值还会从状态栏图层串过来。
- 浮层在没权限时不再自杀式退出；授权后每 3 秒重试挂载，最多 40 次。
- 点「关闭浮层」后重启服务 / 重启 App 都不再复活（位置写 `off`，守护脚本也跳过拉起）。
- 位置与关闭命令改走 `onStartCommand` 显式下发，不再靠轮询文件（旧实现轮询一次读失败就永久停摆）。
- 浮层改读 `/data/local/tmp/fps.txt`（0644）。部分 ROM 的 SELinux/FUSE 会挡住 App 读取自己的 external files 目录，这正是「已授权但不显示」的原因。
- 去掉每 110 秒无条件 `-clear`：它每轮都会丢 3–4 秒样本，表现为周期性卡一下。现在只在连续 3 秒零帧时重建基线。
- 采样节拍改绝对锚点。旧实现按「每轮补差额」排节拍，单轮 fork/sleep 开销会累加，实测周期 1.06 秒、约 18 秒缺一条。
- 帧数差分窗口改用「两次 dump 各自完成的时刻」。用这一拍起点算窗口比帧数实际覆盖的短，读数系统性偏高，`clamp` 占 12%。
- 发布包改用固定 keystore 签名。CI 当场生成 debug 签名的做法会让每次证书不同，覆盖安装必撞 `INSTALL_FAILED_UPDATE_INCOMPATIBLE`。
- 部署脚本 `pkill` 模式改字符类写法，避免杀掉自己、以及自检误报把正常进程数成 0。

**新增**

- `tools/keepalive.ps1 / .cmd`：电脑侧看门狗。游戏启动、负载高时设备端的采集与守护进程会被 ROM 一起清掉，设备端看护救不了自己，改由电脑每 5 秒经 adb 补齐。
- `fpsd_guard.sh` 与 `keepalive.ps1` 发现重复采集进程时只保留最新的一个（两个进程会同时写 CSV，产生重复行）。
- `build-apk.ps1` 支持 `-Release / -KeystorePath / -KeyAlias / -KeyPass`，构建结束打印证书 DN 与 SHA-256；`release.yml` 从 secret 还原 keystore，缺 secret 直接失败。
- 0–4 帧记为 `stall` 并计入导出汇总；低帧列表按帧率从低到高排。

**口径**

- 颜色分档：≥110 绿、80–109 黄、<80 红（文档此前误写为「绿色字」）。
- `hz` 是采样窗口内出现过新增帧的最高刷新率，整窗口零帧记 `0`。
- 结算界面游戏锁 30fps、屏幕跑 60Hz，这段不算对局数据。
- 对局中偶发的 30 帧段来自 ColorOS 的 VRR 场景策略切 60Hz，不是采集丢样本，判断方法见 `docs/troubleshooting.md`。

## 1.2 — 2026-12-08

- 抽出可单测的解析器与公共函数，补 shell / Pester 单测和 CI。
- CI 的 actions 升到最新主版本。

## 1.1 — 2026-12-08

- 首个可用版本：无 root 读 SurfaceFlinger timestats，悬浮窗显示每秒实际出帧数，CSV 逐秒落盘。
