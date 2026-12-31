# 测试

原则：**能在没有手机的情况下验证的，全部做成单测**。真机只保留"部署一次、看一眼数字"这一层，避免把核心逻辑的回归都押在一台设备上。

## 分层

| 层 | 位置 | 依赖 | 覆盖内容 |
| --- | --- | --- | --- |
| awk/sh 单测 | `tests/shell/run.sh` | awk、sh | 图层匹配与选层、帧差、过滤与钳制、窗口 P95 与卡顿（1.8.7-B 合并后）、前台 Activity 解析、采集主循环（假 dumpsys/假时钟：退出游戏、发布失败、跨午夜）、守护判活（假 pgrep）、读数选择跨端契约（与 Java 共用 TSV）、脚本语法与换行 |
| Pester 单测 | `tests/powershell/Common.Tests.ps1` | PowerShell + Pester 5/6 | 设备列表解析与选择、日志行解析、统计口径、SDK/JDK 探测、GitHub 发布直链 / sha256 文本 / 悬浮窗 appops 输出（1.8.0）、Shizuku 依赖清单与 libs/README 对照 / 缺件与哈希自检（1.8.2 外审复核）、`Resolve-OverlayServiceStart` 启动失败分类（1.8.5） |
| Java 单测 | `tests/java/` | JDK（不需要 `android.jar`） | 帧时间/卡顿/温度列的解析边界（1.8.5 补首 token 三态）、颜色分档（1.8.2）、主行 Hz / 第二行 `帧P95` 文案（1.8.8）、共享目录回退、pos.txt 与 mode.txt 原子写（含可注入失败：覆盖失败不丢旧值，1.8.2 外审复核）、pos 白名单（1.8.2）、读线程轮询间隔（活跃 1000ms / 空闲 2000ms，1.8.2 引入、1.8.7 调活跃档；1.8.21 起活跃改 `alignedIntervalMs` 对齐写出节拍：写出后约 150ms 读，间隔落在 151–1150ms）、样本驱动刷新判定 `OverlaySample.isNewerThan`（1.8.7）、读数选择 TSV 契约与 `OverlayLifecycle`（1.8.5）、历史切局 / 对局与前台双口径 / 大厅时长按时间跨度 / 导出文件名（含汇总文件名的筛选后缀，1.8.2）、应用内更新的版本比较 / sha256 / 大小格式（1.8.0）/ 包名与版本核对（1.8.2 外审复核）/ 状态机 `UpdateCoordinator`（1.8.5）、Android 17 Shizuku 降级文案与点击提示（1.8.2 外审复核）、窗口几何统一同步与失败退避重试（1.8.4 外审复核）、`SettingsRepository` 读写（1.8.5） |
| 真机冒烟 | `tools/start-mobile.ps1` 第 5 步、`tools/verify-device.ps1` | 一台手机 | 部署自检（进程、守护、窗口、读数新鲜度 ≤6 秒；读数是 `--` 时按设计不刷新，不判新鲜度）；回归冒烟（心跳前进、`attached`、关闭不复活、恢复） |
| 真机 32 位复验 | `tools/verify-uptime-sim.ps1`（设备端 `tests/shell/device-uptime-sim.sh`） | 一台手机 | 先探 `$((2147483647+1))` 必须为 `-2147483648`（设备 sh 不是 32 位整数就退出 2），再在手机自带的 mksh 上用假时钟跑真实 `fpsd.sh`：开机 1000s 与 3000000s（约 34.7 天）各 12 拍都要出读数、浮层正常、CSV 十二列——CI 是 64 位 shell 复现不了 32 位溢出，这一层只能真机跑（1.8.14 起） |

Java 侧只测"纯函数"：`Reading`（帧时间 / 卡顿占比 / 温度列、主行 Hz 与第二行 `帧P95` 文案、颜色分档、目录回退、首 token 三态与严格数字解析）、`OverlayLayout`（窗口几何与失败退避重试，1.8.4；1.8.5 由 `OverlayWindowController` 调用）、`OverlayReader` / `OverlaySample`（读数文件选择与新鲜度，1.8.5；1.8.9 起 `OverlayReader.sample()` 缓存固定路径的 `File` 对象并直接比较两份 mtime，不再每拍分配数组与 `Comparator`，行为仍由跨端契约 12 例覆盖）、`OverlayLifecycle`（add 重试/停止与 guard 恢复策略矩阵，1.8.5）、`OverlayStateStore`（`overlay.state` 格式与原子写，1.8.5）、`PosFile`（原子写 pos.txt 与 mode.txt、可恢复替换、`isValidPos` 白名单）、`HistoryParser` / `HistoryAnalyzer` / `HistoryExporter` / `HistoryStore`（解析 / 切局 / 低帧 / 双口径统计 / 导出文件名，1.8.5 拆分）、`UpdatePolicy`（1.8.0：版本比较 / sha256 校验和 / 大小格式；1.8.2：发布证书指纹、包名与版本核对）、`UpdateCoordinator`（应用内更新状态迁移，1.8.5）、`SettingsRepository`（设置与状态文件读写，1.8.5）与 `ShizukuPolicy`（1.8.2：Android 17 降级文案与点击提示）不 import 任何 `android.*`，单独用 `javac` 编这些文件就能跑，所以既不需要 Gradle，也不需要设备。Activity/Service 里的窗口、线程、生命周期仍由真机冒烟覆盖——用 Robolectric 去模拟 WindowManager 与 ROM 冻结行为，投入大、得到的还是近似结果。

## 解析器的契约

1.8.7-B 把原来的五个 awk 合并成两个，并把速率计算内联进 `fpsd.sh` 的 `calc_fps_delta`；下面的输出契约保持不变，单测仍按契约逐字段断言。

`scripts/timestats_select.awk` 一次完成"按包名解析 timestats 快照 + 挑出这一拍出帧的图层"（原 `timestats.awk` + `select_layer.awk`）。用法：

```
awk -v pkg=<目标包名，可空格分隔多个> [-v prev=<上一拍快照文件>] [-v last=<上次选中的图层id>] \
    [-v snapout=<本拍快照写出文件>] -f timestats_select.awk < dump 文件>
```

它把**每个匹配图层**的计数与直方图写到 `snapout`（每层一行，给下一拍当 `prev`；没有候选图层时文件为空）：

```
<图层id> <总帧数> <刷新率:帧数,...> <合并 averageFPS> <droppedFrames> <p2p 直方图|-> <d2p 直方图|->
```

同一图层在 dump 里会按刷新率切成多块（120Hz / 60Hz），解析器逐块累加，并给出去重后的分桶串（如 `120:1588,60:48`）供下一步判断"这段时间到底跑在几 Hz"。

stdout 是选中的图层一行（十列）：

```
<图层id> <总帧数> <刷新率:帧数,...> <合并 averageFPS> <droppedFrames> <帧差|-> <所选图层上一拍的分桶|->
<上一拍 dropped|-> <p2p 直方图|-> <d2p 直方图|->
```

选层规则：帧差 > 0 的 > 上一拍没有的（新图层）> 帧差为 0 的；同档比帧差、累计帧数，最后回退上次选中的图层。帧差为 `-` 表示基线待建（新图层或计数器被 `-clear` 重置），调用方只记基线、不出读数，此时第 7、8 列也是 `-`。第 7 列存在的意义是：换图层那一拍，调用方需要的基线是**同一图层**上一次的分桶，而不是上一拍选中的那个图层的，这样切层不丢样本；第 8 列同理，给同一图层上一拍的累计丢帧，用来算这一秒的增量。最后两列是选中图层本拍的直方图，原样透传给滑动窗口，不参与选层。1.8.16 起带上 `-v hist= -v histtmp= -v histmax= -v histid=` 时，选中图层行后面再附五列直方图统计（原 `hist_stats.awk`：读窗口、追加本拍 `<图层id> <p2p> <d2p>`、算出 P95 与本秒卡顿帧、把裁剪到 `histmax` 行的新窗口写进 `histtmp`）：

```
<帧间隔P95|-> <上屏延迟P95|-> <卡顿帧|-> <本秒新增帧|-> <基准ms|->
```

不传 `hist` 时输出仍是十列，旧夹具用例不变。P95 规则：窗口不足 3 拍、窗口内换过图层、直方图缺失、计数器被重置（任一份直方图出现负增量，包括首拍有、末拍整桶消失）或窗口内帧数 < 20 时对应列输出 `-`。卡顿规则：

- 少于 2 行、末两行图层 id 不同（换过层）、增量为负（计数器被 `-clear` 重置）：后三列全是 `-`
- 先对末尾两行**求差**，再对"这一秒的增量"套阈值：基准 = 这一秒的加权中位数，`thr = 1.5 × 基准`
- 这一秒帧数 < 3（估不出中位数）时，退回窗口里剩余帧的中位数

`histid` 与选中图层不同（换层）时 awk 丢弃旧窗口行重新起窗（等价于旧流程先 `rm` 再追加）；是否把 `histtmp` 提交回 `fpsd-hist.txt` 由 `fpsd.sh` 决定——只有这一拍出了合法读数且 p2p 有效才用内建 `rename` 提交，无效拍不进窗口（与旧流程的追加时机一致）。

`fpsd.sh` 的 `calc_fps_delta d t pb cb [hz]`（原 `fps_delta.awk` 内联，每拍少一次 fork）把结果写到全局 `cal`（`<fps> <note> <hz>`），输入不合理时 `cal` 为空串（等价于 awk 什么都不吐）。参数含义：`d = 帧差`、`t = 毫秒`、`pb` / `cb` = 前后两次分桶串（给了 `cb` 时 `hz` 取本窗口内有新增帧的最高刷新率；没给 `cb` 时用可选的第五个参数 `hz`，供单测直喂）。丢弃与钳制规则：

- `t` 不在 400–4000ms
- 帧差为负、非纯数字（awk 会把字母当 0 记成 stall，内联版直接丢弃更保守），或算出的 fps 超过 180
- fps 超过 `hz` 时钳到 `hz`，`note` 标成 `clamp`
- 只有 0–4 帧时 `note` 为 `stall`（照常输出，计入汇总）

`scripts/top_activity.awk` 吃 `dumpsys activity activities` 的输出，吐**一行**前台 Activity 记录：优先 `topResumedActivity`，为 `null` 或不存在时退回 `mResumedActivity:` / `ResumedActivity:` 等写法，都没有则不输出。

这些契约是测试的锚点：只要输出格式不变，内部实现怎么改都不会惊到调用方（`fpsd.sh` 用 `set -- $res` / `set -- $hr` 取值）。

## 覆盖的用例

本地跑 shell 单测（Windows）优先用 WSL：`wsl.exe -e bash -lc 'cd /mnt/d/.../android-fps-overlay && bash tests/shell/run.sh'`，约 35 秒全绿；Git Bash 下 `chmod`/`stat` 会退化（权限类断言打 SKIP），且整轮约 180 秒、在旧版里只跑到 88 条就退出，不能当本地通过依据。

shell 侧（390 条，全部不需要网络；其中 6 条 mksh 稳态进程数用例只在装了 mksh 的环境执行——WSL 本地与 CI 都装了）：

- 真机样本（120Hz 1588 帧 + 60Hz 48 帧）解析成 `5564 1636 120:1588,60:48 111.8 0 - -`；包名不匹配、空输入时无输出
- fixture 换成带 CRLF 的输入也能解析（dump 经 adb 转发时常带 `\r`）；夹具本身在跑测试前先归一化复制到临时目录，仓库检出的换行方式（Windows 的 `core.autocrlf`）不影响结果——1.7.10 复查里，CRLF 夹具让 `sed 's/^totalFrames = 180$/…/'` 这类锚点失效，切层 5 条用例假失败
- 直方图：`present2present` / `desired2present` 压成只含非零桶的稀疏串，**原样透传**（卡顿帧不在解析器里算，1.7.9 起）；图层没有直方图时两列为 `-`
- 同一刷新率因 `renderRate` 不同拆成多块（`120/1588 + 60/108 + 120/30`）时按刷新率合并成 `120:1618,60:108`，只有 60Hz 块在涨时 `calc_fps_delta` 必须判成 60（由前后分桶推 hz）；老 ROM 缺 `displayRefreshRate` 时刷新率记 0，列数不能少
- 双图层：旧实例累计 50000、已停止出帧，当前实例累计 180 → 选当前实例；窗口层（不带 SurfaceView）不进候选
- 新图层未出现在上一拍 → 选中它且帧差为 `-`、第 7 列也是 `-`；首拍无基线 → 退回累计帧数最多的图层
- 上一拍 `dropped` 随选中图层带出（算增量用）；老格式快照缺 `dropped` 列时输出 `-` 而不是 0
- 卡顿帧（1.8.16 起在 `timestats_select.awk` 里）：30fps 锁帧、`averageFPS` 从 29.9 漂到 30.1 的两拍 → 这一秒 0 帧卡顿（旧实现的复现场景，会报 40 帧 / 133%）；120fps 正常出帧 → 0；30 个 8ms 帧里 5 帧掉到 100ms → 5；只有一拍、两拍图层不同、计数被重置 → `-`；这一秒只有 2 帧时退回窗口中位数
- 合并后的解析器（1.8.7-B / 1.8.16）：一次 `timestats_select.awk` 调用同时给出选中图层行并写出本拍候选快照（双图层 2 行；包名不匹配时快照为空）；带 `hist` 参数时同一次调用同时返回 P95 与卡顿五列（`33 10 190 1090 16.0`），12 行输入被裁剪成最近 10 行且裁掉最旧两行；端到端模拟里换层后窗口只剩新图层拍、连续 30 拍后窗口恰 10 行按生产路径（`fpsd-hist.tmp` 提交回 `fpsd-hist.txt`）验证；`calc_fps_delta` 由分桶推 hz 的两条用例（仅低刷在涨按 60、高刷在涨钳到 120、空分桶不钳制）
- 计数器被重置（帧差为负）→ 帧差记 `-`，不出读数
- 三拍端到端：冷启动建基线 → 图层切换（帧差 120，第 7 列给出 `120:60`，这一拍直接出读数）→ 同图层出读数 `120 ok 120`
- P95 窗口：首末两拍差分把 P95 落在正确桶（33ms / 20ms）；不足 3 拍、窗口内换层、计数器重置、帧数太少、缺直方图都输出 `-`；首拍有、末拍整桶消失的计数器重置必须判窗口无效（旧版只遍历末拍存在的桶，会把它当成正常增量算出错的 P95），末拍新出现的桶不算负增量
- 钳制（130 → 120 `clamp`）、刷新率未知时不钳制
- 区间过滤：`t=100`、`t=5000`、`d=190` 均无输出；`t=400` 边界保留；`d=0` 输出 `0 stall`
- 四舍五入（117.5 → 118、118.75 → 119）
- 前台解析：`topResumedActivity` 优先于更早出现的 `ResumedActivity`；无 top 时回退；top 为 `null` 时回退；完全没有时不输出
- 前台解析的焦点兜底：一条 resumed 行都没有、只有 `mCurrentFocus` 或 `mFocusedApp` 时必须取到（精简 / 魔改 ROM）；两者与 `topResumedActivity` 同时存在时，焦点**不得**抢优先级（否则输入法、系统弹窗一出现就判成"游戏退到后台"）
- 采集主循环：把 `fpsd.sh` 拷进临时目录、路径与毫秒时钟改成临时文件、`sleep` 换成"改时钟"、`dumpsys` 换成假实现，30 秒模拟时间毫秒级跑完。离开游戏后计数冻结（`TimeStats` 保留已离开图层的累计值）→ 不得出现 `stall` 行、`fps.txt` 读到 `--`；同样冻结但一直停在游戏前台 → 真卡顿照常记 `stall`
- 离开与切回：离开那一刻写且只写一条 `leave`（不带读数，只有 `pkg`），并写一条 `exit_game` 切局标记；长时间空闲（模拟 3 分钟）不再每分钟重复写 `exit_game`；切回游戏后的第一份读数 `note` 为 `resume`、`jank` 留空、`interval_p95` 写 `-`（帧差跨了整个离开时间，不可信），之后恢复正常 `ok`，全程不出现假 `stall`
- 探针看不到的短切屏：让采集循环自己被挂住 4 秒（`SLOW_AT` 让假 `sleep` 多走 4 秒，前台一直报游戏）——不得写 `leave`，但那一拍照样记 `resume`、`interval_p95` 写 `-`（4 秒里攒的帧数除出来的低帧率不能进卡顿率），其余拍照常 `ok`
- CSV 十二列（v4）：跨午夜新建文件第一行是新表头，所有数据行（含 `exit_game`）宽度都是 12、第十列是目标包名、第十一列是单调毫秒数字、第十二列是同一进程一致的 `session`；模拟时钟下 `mono_ms` 随样本单调不减；窗口满 3 拍后 `interval_p95`/`latency_p95` 出数；`dropped` 按同图层累计值差分；`jank` 缺字段时留空；连续 30 拍后 `fpsd-hist.txt` 只有 10 行
- 文件权限：在 `umask 077` 下新建的 `history/` 与 CSV 仍是 `2775` / `664`——App 与脚本不是同一个 uid，`660` 会让 App 读不到历史（真机 1.7.3 的实际表现是浮层正常、历史页永远空）；**存量** `2770` / `660` 的目录与 CSV 在启动时被 `perm_fix()` 修成 `2775` / `664`（这段逻辑以前只在脚本顶层，除了整跑一遍模拟采集没法单独验证）；权限改不动（目录不存在、只读挂载）时静默返回成功，采集与镜像读数不受影响。Windows 的 Git Bash 把 `chmod` 退化成只读位、`stat` 永远反出 `700` / `600`，这两条在那里打 `SKIP`（仍计入通过数），CI（Linux）与真机照旧真跑
- 历史双写（`files/history/`）：与 Download 同表头、行宽十二列、第十列是当前 `TARGET_PKG`；`history` 目录建不出来时 Download 照常出数、采集不停（两路各自判失败）
- 单文件 2MB 换号：超限文件（保留当前表头）被改名成 `-2.csv`，新文件从十二列表头重新开始；1.8.9 起两份 CSV 的大小检查时刻独立，Download 与 history 同时超限时**两份都**换号（1.8.8 共用 `csv_sz_at` 时 history 永远不会触发）
- 相似包名：`com.example.game.beta` / `com.example.game2` 不得命中 `com.example.game`（图层解析与前台判断各一条）；前台被相似包名占住时不采样、浮层读到 `--`
- 换游戏：部署时把 `TARGET_PKG=` 换成 `com.example.other`（`start-mobile.ps1 -Package` 做的就是这一行替换），采集照常出读数、CSV 第十列跟着换；换图层时前台探针会被提前到下一拍（`fg_checked_at=0`），不用等 10 秒的周期
- 多包名（1.6.2）：`TARGET_PKG` 写成两个包时，第二个包名在解析层也能命中、相似包名（`...dfm.beta`）仍不算；前台是列表里的第二个包时照常出读数且 CSV 的 `pkg` 列写它；前台换成列表外的应用（桌面）时不采样
- 换游戏的第二种形态（1.7.7）：A 玩着直接切到 B（假 `dumpsys` 在 `SWITCH_PKG_AT` 之后改报第二个包、图层 id 也换）——`switch` 标记恰好一条、标记里的 `pkg` 是离开的那个包、标记之前的 `ok` 行标旧包而之后标新包、切换时 `-clear` 一次（加上进入那一次共 2 次）、切换后基线重建并照常出数、日志里有"切换目标"一行
- 温度列（第 5 列）与来源（第 6 列）：白名单命中 `battery`（27900 → 27，来源 `BAT`）、低温不放大（8500 → 8，旧版会算成 85）、白名单全没命中时退到 `batt_therm`（31500 → 31，仍是 `BAT`）、**有电池节点时 `socd` 不抢**（同机有 `battery` 与 `socd` 时取电池的 27）、**电池节点缺席但 `dumpsys battery` 读得到时用电池温度而不是 CPU 节点**（`31 BAT`）、**电池节点在但读数无效（`-273000` / `0` / 空文件）时继续回退**——`dumpsys battery` 有值就用它（`31 BAT`），它也没有才退 SoC / CPU（`45 CPU`；1.7.11 修）、电池什么都读不到才退 SoC / CPU 并如实标来源（`socd` → `46 SOC`、`cpuss-0` → `45 CPU`）、只有皮肤温度 `skin-msm-therm` 时写 `- -`（不当成任何来源）、精确名没命中时按名字兜底（`cpu-0-0-0` → `45 CPU`、`SoC_therm1` → `47 SOC`）、`0` 与 `-273000` 且没有其他来源时写 `-`；一个 thermal 节点都没有时退 `dumpsys battery`（279 → 27）、它给 0 时写 `-` 且读数仍是六列。假 sysfs 通过 `TEMP_ROOT` 注入，假 `dumpsys battery` 通过 `batt_temp` 文件设值，假 `/proc` 通过 `PROC_ROOT` 注入，都不依赖跑测试那台机器
- TimeStats 生命周期（1.8.7-C）：假 `dumpsys` 默认 TimeStats 关闭，只有 `-enable` 后才吐图层、`-disable` 后立即停（没开统计就采样的回归会直接 dump 为空）。离开游戏的一次运行：进入时 `-enable`/`-clear` 各一次，退出 `-disable` 恰好一次、之后保持关闭；全程停在游戏前台、结束发 TERM 时 `cleanup` 再关一次；切屏离开再切回：`-disable` 一次，切回重新 `-enable`/`-clear`（共 `-enable`/`-clear` 各 2 次）；`collect=off` 首拍就收摊、`-enable` 0 次、`-disable` 恰好一次；首轮 `dumpsys activity` 被限流/超时（`NO_ACTIVITY`）回退 `fg=-1→1` 时显式 `-enable`/`-clear` 各一次且照常出读数；`/proc` 快路径可用（假 `pidof` + 可读 `oom_score_adj`）时游戏从后台切回，2s 空闲探测在 8 秒模拟时间内首次 dump（10s 节拍会晚到 11s 之后）；启动时游戏未起、第 5 秒才出现且 `PROC_ROOT/self/oom_score_adj` 可读（符号链接到真实 `/proc/self`）时同样在 8 秒内首次 dump；抽出 `cleanup()` 验证自身 PID+持有时 `-disable` 一次并删 pid、PID 被新进程接管时不误关也不动 pid、未持有时只删自己 pid 不关统计
- 1.8.13 空闲减负：游戏进程在后台时保持 2 秒节拍、进程不存在时连续按 5 秒节拍（第 1006 秒启动的游戏最坏在 1010 秒这一拍被发现）；空闲期 `reset_baseline` 不再每拍 `rm`（启动与离开共 2 次）；长时空闲期间电池节点升温后重新进入游戏，首拍立即重读新温度（不会沿用空闲前的 27℃）。`OverlayService` 的 `setTextIfChanged` 由编译/真机验收覆盖，不进 JVM 单测
- 1.8.14 时钟溢出（Android mksh 只有 32 位整数）：抽出 `now_ms` 在假时钟上分别取 `2147483.750` 与 `2147484.250`——相对毫秒从 10000 起算、跨过 2147484 秒后是 `10500`（不是溢出成负数的 `秒数*1000`），`mono_str` 仍是绝对毫秒 `2147484250`；`abs_ms_to_rel` 把 `__end` 标记的绝对毫秒拆串换算到同一基点（基线 `3000000.500` 下 `3000000750` → 250、`3000001500` → 1000），早于基点的标记（uptime 倒退/旧标记）钳到 0 并按无效返回 1、非数字拒绝；模拟时钟从 `3000000.000` 秒（开机约 34.7 天）起跑 12 拍：照常出读数、浮层读数正常、CSV 十二列、`mono_ms` 仍是 3000 秒段的绝对毫秒且单调；`REBASE_MS` 降到 19 秒时离开游戏后的空闲拍（1010s，相对 20000ms）触发一次「空闲期时钟换基点」，切回游戏后照常出读数、`mono_ms` 绝对毫秒全程单调不回退（原版脚本的边界用例与换基点用例会失败；「开机 30 天」端到端在 64 位 shell 上旧代码也能过，是给真机/CI 留的路径覆盖）
- 1.8.15 每拍去 `date` + TimeStats 残留 + guard 读字段：抽出 `wall_hms_from_sec` / `wall_calibrate` / `wall_now`，在 dash 里把 `EPOCHREALTIME` 当普通变量注入、`date` 用函数替身计数——60 秒内各拍用内建 epoch + 校准偏移推算（`21:40:00→21:41:05`、`date` 只调 1 次），到 60 秒校准点才再调 1 次 `date`（`21:42:10`）；跨本地午夜（`(epoch+偏移)/86400` 变化）立即重校拿到新日期；墙钟回拨 >120 秒立即重校；`EPOCHREALTIME` 为空（dash 等旧 shell）退回每拍 `date`；`date` 校准整体失败时保留上一拍的值（不写空串），下一拍重试。TimeStats 归属标记：`stats_enable` 成功建 `fpsd.ts_owned`（失败不建）、`stats_disable` 成功删；`-disable` 两次都失败（含 cleanup 重试）标记保留；启动时见到残留标记，第一条 `dumpsys` 就是补 `-disable`、成功写日志并删标记，之后进入/离开照常。guard `state_field`：单行多字段/缺字段、CRLF 的 `\r` 不进值、重复键取第一个、通配符不展开、文件缺失为空，且函数体内不再出现 `tr`/`sed`/`head`
- 1.8.7-B 等价性验证：改前用旧五个 awk 对新脚本做过逐字段 golden 对比（82 组 timestats/选层夹具、1200 组 `fps_delta` 数值与分桶组合、21 组窗口 P95/卡顿/裁剪，覆盖 CRLF、空输入、多包名、重置与混合图层），全部一致后才删除旧实现
- 停止采集（1.7.9）：`collect.txt` 写 `off` 后，采集侧第一拍就把 `fps.txt` 清成 `-- 0`、`SurfaceFlinger --timestats -disable` 恰好一次、一拍 `-dump` 都没有、日志留一条 `collect=off`，并且**首拍就退出**（不是跑满 30 拍）；文件不存在或写成别的值时照常采集
- 游戏没起不再空转（1.7.9）：`pidof` 能用但一个 pid 都不给时，全程不出现 `dumpsys activity activities`，浮层仍是 `--`（以前每 10 秒 dump 一次）；`pidof` 查到进程但读不到 `oom_score_adj` 时照旧回退 dumpsys（模拟里走的就是这条）
- 多 pid 前台（1.7.11）：`pidof` 给两个 pid、第一个 `oom_score_adj=455`、第二个 `0` 时必须判在前台（不出 dumpsys activity、照常出读数）；两个 pid 都读不到 `oom_score_adj` 时仍回退 dumpsys
- 发布失败（1.8.10 起 external 改为原地覆盖，失败用"目标路径是目录"模拟 EISDIR，root 也写不进去）：备用文件必须拿到本拍读数而不是上一轮的旧值，`publish failed` 写进日志；1.8.9 起 `stat` 行 `valid` 仍记采样/计算有效（7），`pub_tmp_ok=7 / pub_ext_ok=0 / pub_all_fail=0` 如实分路径计数；两条发布路径都失败（external `fps.txt` 是目录，且 `/data/local/tmp` 的 `fps.txt.tmp` 建成目录让 `echo > TMP2` 直接失败——`mv -f 文件 已存在目录` 返回 0，而 mksh 内建 `rename()` 报 EISDIR，所以不再用假 `mv` 模拟）时 `valid=7` 但 `pub_tmp_ok=0 / pub_ext_ok=0 / pub_all_fail=7`
- 跨午夜（假 `date` 按模拟时钟出日期）：00:00 之后新建的 CSV 第一行必须是表头
- 守护脚本（假 `pgrep` / `pidof` / `sleep`，`pgrep` 按真实存活情况输出）：心跳新鲜、两份输出都旧 → 不重启；心跳超过 120 秒 → 重启；被 `SIGSTOP` 挂住的重复进程要先 `CONT` 才能杀掉；忽略 `TERM` 的旧进程必须被回读发现、记 `TERM 未生效`、补 `KILL`，最后只剩日志里那个保留实例；找采集进程用锚定匹配，部署命令那种命令行里带同一路径的进程不算采集进程
- 双读数一致性：两份 `fps.txt` 内容相反、mtime 不同时，guard 必须挑出与 App `OverlayReader.sample()` 相同的那份（新的那份有效就照样唤醒；旧的 `--` 不能挡住新的帧率）
- Service 健康：`overlay.state` 心跳过期且 `stopping=0` → 直接 `am start-foreground-service` 拉起浮层服务，2 秒后心跳没恢复也只记日志、**不** `am start`；心跳新鲜 → 不动；`stopping=1`（用户关闭）→ 不拉起；状态文件缺失 → 只记一条"未知"，不拉起
- 实例选择：`/proc/PID/stat` 的 starttime 排序（不是 pid 字符串大小）决定保留哪个；`fpsd.pid` 里命令行对得上、心跳在 10 秒内的实例优先；guard 与 `tools/keepalive.ps1` 的去重都必须是 starttime 排序
- 表头迁移的边界：同一天第二次迁移不覆盖已有 `-v1.csv`（顺延成 `-v1-2.csv`）；改名失败时原文件原样保留、只记日志
- 历史保留：`files/history/` 与 `Download/DFM-FPS/` 里 31 天前的 `fps-*.csv` 被清掉，29 天的留着（两侧都清）
- 单实例自检：`fpsd.pid` 指向无关进程（pid 复用）时既不杀它，也不让位，自己接管继续出读数
- 换图层后 `fpsd-hist.txt` 只剩新图层的拍（旧窗口被清掉，P95 不用等 10 秒）
- 冻结解冻：读数新鲜且游戏在前台时直接 `am start-foreground-service` 拉起浮层服务；假 `am` 收到服务启动就把冻结位改成 0（模拟系统解冻），断言有服务启动、**没有** `MainActivity`；服务拉起后仍冻结（假冻结位一直是 1）时按 `SERVICE_RETRY_GAP` 只尝试一次、绝不 `am start` 抢焦点，并留下"仍被冻结"日志
- 进程缺失：对局中 `pidof` 为空（无冻结位可读）时直接 `am start-foreground-service`、不 `am start`；不在对局且服务未导出/权限拒绝（假 `am` 报 not exported）时才退回 `.WakeActivity`（带 `android.permission.DUMP`、不抢焦点，1.8.20+ 才有该入口）
- 冻结/缺失的三个"不该动"：读数是 `--`、读数文件是空的、`pos.txt` 是 `off`，都不唤醒也不 `am start`
- 子 shell 假象：造一个"父进程 + 它 fork 的子进程"都在匹配列表里（真的父子关系），guard 不得记"发现 2 个"，也不得杀掉父进程
- 读数选择跨端契约（1.8.5）：`tests/shell/run.sh` 抽出 `fpsd_guard.sh` 的 `file_mtime` / `file_age` / `reading_active`，逐行跑 `tests/contracts/reading_selection.tsv`（12 个用例，夹具行数单独断言），与 Java `OverlayReader` 用同一份夹具；覆盖最新文件过期/为空/非法行时回退旧文件、精确 `--` 立即空闲、mtime 平局 tmp 优先、前导点/负数/双点等非法 token
- 采集健康统计（1.8.7-A，1.8.9 补发布计数）：抽出 `proc_cpu_ticks()` 用假 `/proc/<pid>/stat` 验证 utime+stime+cutime+cstime 累加（comm 里带 `) ` 也能从最后一个 `) ` 之后切分）、读不到文件或字段非数字时判失败（日志 `cpu=-`）；62 拍模拟只落一个 60 秒窗口且 `stat` 行字段/计数完整（`n=60 exp=59 valid=59 pub_tmp_ok=59 pub_ext_ok=59 pub_all_fail=0`，模拟时钟只在 sleep 前进所以各段耗时 0ms）；假 timeout 返回 124 计入 `dump_to` 而不算 `dump_err`、不误记 `nolayer`（1.8.20 P0 起坏拍整拍跳过，不再落进无图层分支）；`timestats_select.awk` 非 0 退出计入 `parse_err`、同样不误记 `nolayer`；CSV 两路不可写各计一次 `csv_err`；脚本被挂住 4 秒后锚点跳槽计入 `missed`；离开游戏时不足 60 秒的残窗也结算一条 `stat`（`stat 8000ms: n=9 exp=8 valid=7`）
- 1.8.20 2 秒省电档（`rate.txt=2`）与热切换：`calc_fps_delta` 上限 1 秒档 `t=4001` 丢弃、2 秒档（`CALC_MAX_MS=7000`）`4001` 接受 / `7001` 丢弃；全程 2 秒档模拟 10 拍：帧差按 2 秒折算 55fps、相邻样本 `mono_ms` 间隔都是 2000ms、不误标 `resume`/`clamp`；热切换（`rate.txt` 初始 1，第 4 秒改 2，5 秒检查点生效）：日志记一次「采样周期切换为 2 秒」、切换前仍 110fps、切换后 55fps 且间隔 2000ms、保留基线不出现 `resume`（无需重启采集）
- 1.8.20 P2 `dumpsys -t 5` 代替 `timeout`（已合入 `main`，真机对照见下方 1.8.20 真机验收）：`timestats_select.awk` 按子串识别 `SERVICE .*DUMP TIMEOUT` 哨兵行（不锚行首：哨兵接在被截断半行后面时预过滤按 `DUMP TIMEOUT` 放行，仍有 shell 用例覆盖）并在 END 把 `end_rc` 改写为 124（无图层与残缺图层两种输入首行都是 `__end 124 ...`，哨兵行不进选区输出）；模拟假 dumpsys 按 AOSP 行为打哨兵行、退出码 0，P0 的超时截断 / 截断到无图层 / dump 超时计数用例改走这条路径；断言主 dump 每拍调用参数都是 `-t 5 SurfaceFlinger --timestats -dump`；1.8.21 复审补老 ROM 回退：启动用无副作用的 `dumpsys -t 1 -l` 探测一次，不认 `-t`（报 `Can't find service` / 未知选项 / 空输出）就置 `DUMP_T=0`、主 dump（`dump_main`）回退外层 `timeout 5 dumpsys SurfaceFlinger --timestats -dump`，假 dumpsys 的 `old_dumpsys` 场景断言回退后不再带 `-t 5`、写一条回退日志并照常出读数
- 1.8.21 外审性能补丁（解析器预过滤前置 / 浮层读线程对齐 / 开关文件内建 read）：`timestats_select.awk` 把非图层行预过滤挪到所有规则最前并放行 `_` / `*`（`__end` 标记与 dumpsys 超时哨兵）——44 组夹具（含 CRLF、哨兵、只有标记、混合尾行、带 prev/hist）新旧实现 stdout/stderr/snapout/histtmp 逐字节一致；合成 233 层 / 338KB dump（仅 1 层命中目标包）original-awk 单次 21.0ms → 12.1ms，gawk 下 7.0ms → 6.6ms，夹具与合成 dump 输出一致；`fpsd.sh` 的 collect.txt / rate.txt 5 秒检查点改内建 `read` + `${_co%"$CR"}` 去 CRLF（不再每 5 秒 fork 两个 `tr`），用例含 `rate.txt` 带 CRLF 仍按 2 秒档折算（55fps、相邻样本间隔 2000ms）与既有 `collect.txt` 带 CRLF 按 off 退出；Java `alignedInterval()` 覆盖活跃对齐（age 0→1150ms、150→1000ms、999→151ms、1150 / 2150→1000ms、1900→250ms、负 age 回退 1000ms）、空闲 2000ms 与 0–4999ms 全范围落在 [151, 1150]；用真实 `Reading` 源码做 300 秒读/写时间线模拟（脚本按周期写出、读线程按返回间隔推进）：写周期 1000ms 旧固定间隔平均年龄 900ms、对齐后 153ms；写周期 1005 / 1010ms 旧逻辑 300 秒漏 1 / 3 拍（连续两次读到同一份文件），对齐后 0 漏拍、平均年龄 143–148ms；2 秒档对齐后仍是 149 个文件 / 299 次读（每份读两次，与原来一致，平均年龄 1400→654ms）
- 1.8.21 守护脚本减负（`fpsd_guard.sh`）：`list_daemons` 的 ppid / starttime 不再各起一次 awk 读 `/proc/$p/stat`（改内建 `read` + 剥到最后一个 `") "` 再 `set --` 切词，尾部取 pid 的 awk 换 `read` 循环），`kill_dups` 的残留状态、`is_frozen` 的 `Uid:` 与 `cgroup.freeze`、`collect.txt` 的 `tr -d '\r'`、`pos.txt` 的 `cat` 也全部换内建 `read`；shell 用例：假 awk 放进 PATH 最前记录调用，`guard_setup noawk` 跑两轮调用数 0 且活着的采集进程不被误重启；`comm` 带空格（把 sleep 复制成 `a b` 运行）仍按真实 starttime 选保留实例；`collect.txt` 带 CRLF 仍记 `collect=off` 且不拉起采集；既有 `is_frozen` / 权限 / TERM 残留 / 子 shell 排重用例全过
- 1.8.20 P0 超时/残缺 dump 整拍跳过（先于 2 秒档提交）：截断夹具 `timestats_trunc.txt`（`timestats_a.txt` 截在 120Hz 块之后、丢了 60Hz 块）解析出残缺帧数 `5564 1588 120:1588 121.3 0 - -`，对上拍 1500 帧仍算出正帧差 88（说明不能只看帧差是否为负）；模拟 `timeout 124` 且 dump 只吐出部分新帧（少 30 帧）：那一拍不出读数、不发残差值 80，不提交残缺基线，恢复拍按原基线算出 110fps 且与上一拍 `mono_ms` 间隔 2000ms，无 `clamp`/`resume` 误标；截断在目标图层块之前（dump 空输出 + 124）：不走无图层分支（不 `reset_baseline`、不丢下一拍、不记 nolayer 日志）
- 1.8.9 采集侧减负与观测修正：`csv_ensure` 表头核对缓存（首次/换日新路径新建或核对，常规拍命中缓存不读首行，外部改成老表头要等分钟级大小检查复核后才留档重建）；TimeStats 状态按返回码记账（抽出 `stats_enable` 验证 enable/clear 都成功才全 1、`-enable` 失败不算持有/就绪、`-clear` 失败仍就绪；主循环里 `-enable` 失败写"部分失败"日志且离开与 cleanup 都不 `-disable`、nolayer 30 拍回退重试失败也记日志；`-clear` 失败照常出读数、离开正常 `-disable`；`-disable` 失败保留持有、cleanup 再试一次并写日志）
- 1.8.10 采集热路径减负：`publish()` 改用内建 `echo` + `mvf`（mksh 下内建 `rename`，其它 sh 回退 `mv -f`）+ `umask 022`，external 原地覆盖仅新建时 `chmod 664`——单测直接验证新建后 tmp `644` / external `664`、二次发布原地覆盖权限不变且无 `.tmp` 残留；管道标记（`timestats_select.awk` 先于预过滤识别 `__end <rc> <uptime秒>` 并输出毫秒，带标记与文件输入的选中图层/候选快照逐字节一致，只有标记、`!in_layer` 时也认得出）；`timeout` 非 0（非 124）计入 `dump_err` 而不计 `parse_err`；mksh 稳态进程数（纯内建假环境 40 拍、窗口第 10–34 拍）：读数 `120 120 16 0.0 27 BAT`、每拍外部进程均值 6.32 ≤ 7（1.8.9 基线 16.3）、窗口内 0 次外部 `printf` / `mv` / `chmod`、不生成 `fpsd-dump.tmp`、权限与 CSV 正常
- 1.8.11 浮层文字定宽与 guard 小项：Java `overlayMinWidth` 断言三档与 `null` 的 `Reading.fpsMinWidthDp`（极简 24 / 标准与图表 64）与 `metaMinWidthDp`（极简 0 / 标准与图表 140）；`OverlayWindowController.applyMode()` 设置两个 `setMinWidth(dp(...))`，`OverlayService.applyModeUi` 切档时调用，标准/图表档第二行无内容时 `INVISIBLE` 占位；guard 既有用例（含去重、TERM 未生效补 KILL、列进程）继续覆盖 `list_daemons` 改内建 `echo` 与主循环单次快照后的行为
- 1.8.17 TimeStats 持有与重试标记（code review 修复）：`stats_enable` 抽出用例补「调用前已持有（`OWNED0=1`）且本次 `-enable` 失败」→ `ts_owned` 仍为 1、`TSMARK` 仍在（旧实现会被清成 0）；nolayer 30 拍重试开启抽成 `ts_reenable` 单独验证：`-enable` 返回 0 时 `ts_enable_ok/ts_ready/ts_owned` 全 1 且补建 `TSMARK`，返回非 0 时不持有、不建标记、日志记「重新 -enable 失败 rc=…」
- `sh -n` 语法检查；四个设备端文件不得含 CRLF

Pester 侧（117 条）：

- `adb devices` 输出解析：表头、守护进程日志、`offline` / `unauthorized` 都要正确处理
- 设备选择：唯一在线、指定序列号、指定了离线设备、无设备、多台在线（后三种必须报错）
- CSV 解析：跳过表头、`exit_game` 行、`--` 行、截断行；v1 五列、v2 九列与 v4 十二列都能按表头取列，v2 的空字段保留为 `$null`（不是 0）；v4 的 `MonoMs`/`Session` 原样带出（含超过 int 的毫秒值），老文件这两列为空
- 统计：均值/极值/占比正确，0 值样本被排除（`stall` 行反过来必须计入），空输入不除零，`Top` 生效，低帧列表按帧率升序；v2 的丢帧/卡顿合计与 P95 中位正确，v1 文件这些汇总为 `$null`
- 路径探测：build-tools 取最高版本、android.jar 优先 34 且能回退、非 SDK 目录与缺 javac 的 JDK 必须报错
- JDK 版本：`javac 1.8.0_221` / `17.0.21` / `21` 三种写法都要解析成主版本，解析失败返回 0（由探测逻辑判为不达标）
- 启动自检：进程/窗口/守护/读数四项判空与计数为 0 的失败路径；读数格式（`119 120`、带第三列帧时间的 `119 120 12.3`、第三列为 `-` 都合法，缺 `hz` 或半截写入非法，fps > 180 非法）；新鲜度 6 秒边界（7 秒判过期、6 秒通过）；读数是 `--` 时只要求探针取得到时间（采集侧按设计不刷新）；探针没取到时间时是 Unknown（`FreshOk` 为 `$false`），不再默认通过
- ADB 探测三态：进程数、`adb` 失败、输出不可解析必须区分成 Running / Missing / Unknown，只有 Missing 允许自动拉起
- 包名校验：常见包名通过；单段、数字开头、空串，以及带 `;`、`&&`、换行、`$()` 的注入尝试全部拒绝
- 签名配置：默认调试签名；`-Release` 缺 keystore、缺口令、路径不存在都必须报错；keypass 默认跟随 storepass
- `overlay.state` 解析（`ConvertFrom-OverlayState`）：完整五行；关闭中（`stopping=1`、`attached=0`、`retry=7`）；末尾换行、缺 `pos` 时 `Pos` 为空串；缺 `beat` 或 `beat` 非整数时返回 `$null`（那是"没有状态"，不能当成心跳 0 去比较）
- 历史迁移的五个纯函数：日期识别只认 `fps-` + 8 位数字 + `.csv`（`fps-2026.csv`、`fps-2026121.csv`、`notes-fps-…` 一律 `$null`，不靠名字猜日期）；导入名 `-import` / `-import-2` 顺延且不占用采集侧的 `-v1` / `-2`；每天的源文件排成一个计划、跳过非历史文件、目标里已有的名字不重用；前五列拼 key 让九列与十列文件的同一拍相等（表头、空行、列数不够返回 `$null`）；按目标目录已有行与源内自比去重，重复跑返回 0 行、坏行计入丢弃
- `Resolve-OverlayServiceStart`（1.8.5）：正常启动 → `none`；`not exported` / `Permission Denial` / `SecurityException` / `Requires permission` → `silent_activity` 且标记 `OldService`；`Not found; no service started`、空输出、非零退出、普通 Error/Exception → `fail`（不拉界面）；多行输出压成单行 `Trimmed`
- 应用内更新 / 一键安装的纯函数（1.8.0）：GitHub 发布直链（`latest` 与指定标签两种形态；仓库名带 `..`、不是 `owner/repo`、标签或资产名想拼路径都抛错）；sha256 侧车文本取首 token、大写转小写，太短 / 非十六进制 / 空 / `$null` 一律空串（调用方据此拒装）；`appops get … SYSTEM_ALERT_WINDOW` 输出只认 `allow`（`deny` / `ignore` / `No operations.` / 空 都不算授权）

Java 侧（581 条，不需要设备与 `android.jar`）：

- 读数首 token 与选择契约（1.8.5）：`Reading.readingTokenState` 区分有效（整数/小数/前后空白与 Tab）、空闲（精确 `--`）与非法（空/文本/`--foo`/负数/`.5`/`5.`/`1.2.3`/`NaN`）；`OverlayReader` 读取 `tests/contracts/reading_selection.tsv` 全部 12 个用例并与 guard 结果一致
- `OverlayLifecycle`（1.8.5）：无权限时持续等待、可重试时返回 RETRY、达到上限返回 STOP_SELF；`pos=off` 关闭而正常位置不关闭；guard 恢复矩阵覆盖服务健康/状态未知/用户停止/权限拒绝/不在对局/退避窗口/无焦点拉起/进程缺失/进程冻结与 `pos=off`
- `OverlayStateStore`（1.8.5）：`format` 输出 `beat/attached/retry/stopping/pos` 五字段并走 `PosFile.replace` 原子替换；`HistoryNaming.dateOf` 只认 `fps-YYYYMMDD*.csv`
- `SettingsRepository`（1.8.5）：pos/mode/collect/scriptver/overlay.beat/日志末尾/历史统计读写与缺失走默认值；`UpdateCoordinator`（1.8.5）：点击语义（检查/取消/下载/安装/忙时无动作）、检查成功/失败迁移、缓存同步保留 FOUND 与 BLOCKED 终态、授权返回刷新提示
- `OverlayLayout`（1.8.4 外审复核）：六档位置的 gravity / dp 偏移与旧 `applyPos` 一致（未知值退 `top_left`）；同位置 / 同紧凑态重复设置不触发同步；位置更新失败保留期望几何，按 500ms→1000→2000→4000 封顶退避重试，恢复后新位置最终生效；新位置到来立即重置退避；紧凑/展开更新失败同样保留期望态并重试
- `Reading.mainText` / `Reading.metaText`（1.8.8）：主行极简档 `118` 不拼 Hz、标准/图表档 `118 120Hz` / `120 120Hz`，`hz` 为 0 或负数时不拼 `0Hz`；第二行完整文案 `帧P95 16.7ms · 卡0.0% · 电池33℃`，SoC / CPU 来源分别带 `SoC` / `CPU` 前缀，缺项自动跳过，三项都无输出空串
- `Reading.readIntervalMs`（1.8.2 引入、1.8.7 性能项调活跃档）：有读数（`fps ≥ 0`，含 `0` 卡死读数）返回 1000ms，空闲（`fps = -1`，即 `--` / 读数过期 / 无文件）返回 2000ms——读线程据此退避；`overlay.state` 心跳自 1.8.20 起每 10 秒（`STATE_EVERY_MS`）写一次，`attached` / `pos` / `retry` 变化时立即写，不等心跳（`Reading.readIntervalMs` 与心跳节拍无关）
- `OverlaySample.isNewerThan`（1.8.7 样本驱动刷新）：首份样本、读数文件 mtime（`stamp`）变化、fps 等展示字段变化、活跃 ↔ 空闲切换都算新事件（图表档靠新 `stamp` 推点，只比 `sameAs` 会把折线冻住）；空闲原因文案里带 `age`（如 `已 7100ms` → `已 8100ms`）且其它字段不变时不算新事件，避免空闲期每拍白唤醒主线程
- `Reading.overlayBeat`（1.8.2）：overlay.state 实际是单行空格分隔 `beat=… attached=… retry=… stopping=… pos=…`，单行 / 只有 `beat=N` / 前导空白都能取到；缺 `beat=`、`xbeat=99`（非整 token）、`beat=` 空值、`beat=abc`、`null` 一律返回 -1。真机验证发现旧实现按整行 `substring(5)` 解析会被 ` attached=1…` 噎住，设置页「浮层服务」永远显示未运行

- `Reading.fpsColor`（1.8.2）：按 `fps ÷ hz` 分档——60Hz 满帧 60 是绿、54 是 90% 绿、53 是黄、42（70%）是黄、41 是红；120Hz 满帧绿、108（90%）绿、107 黄、90 黄（不是绿）、84（70%）黄、83 红；90Hz 的 81 是绿；`hz ≤ 0` 时回退绝对阈值 110 / 80 / 79
- `PosFile.isValidPos`（1.8.2）：六个位置与 `off` 全部接受；`null`、空串、大小写变体（`TOP_LEFT` / `OFF`）、带空白、未知值（`center`）、路径穿越、带换行的多行内容、超长串全部拒绝

- `Reading.frameTime` 的边界：三列正常值四舍五入到一位（`16.06` → `16.1`）、整数 `16` → `16.0`；两列（`-- 0`，游戏不在前台）、第三列 `-` / 空串 / `null` / `0` / 负数一律不显示；`1000` 保留、`1000.4` 拒绝；非数字返回 `null`；多余列被忽略
- `Reading.displayMode`（1.7.0）：`minimal` / `standard` / `chart` 三个合法值原样返回、大小写与首尾空白都能认、1.6.x 的 `compact` 折成 `standard`；空串 / `null` / 认不出来的值一律退到 `minimal`（默认档不能因为文件写坏变成"什么都不显示"）
- `Reading.jankPercent`（1.6.0）：一位小数、`0` 与 `0.0` 都是有效值（这一秒没卡）、`100` 保留、`100.4` / 负数 / `-` / 空串 / 非数字 / 只有三列（老脚本）一律 `null`、多余列忽略
- `Reading.tempC`（1.6.0）：`1`–`120` 保留、`0` 与 `-273`（传感器未接的哨兵值）拒绝、`121` 拒绝、`-` / 缺列 → `null`、小数按向下取整收下（`41.5` → `41`；`0.9` 取整成 0 后照样拒绝）、`NaN` → `null`、前后空格能 trim
- `Reading.tempSource`（1.7.7）：`BAT` / `SOC` / `CPU` 原样（大小写都能认、首尾空白 trim）、只有五列（老脚本）→ `null`（调用方按电池显示）、`-` 与 `null` → `null`、认不出来的标签（如 `SKIN`）→ `null`
- `Reading.dirOr`：`getExternalFilesDir()` 有值就用它，返回 `null` 时退回 `/sdcard/Android/data/<包名>/files`（App 与服务必须落到同一个目录）
- `PosFile.save`：目录不存在时自动创建、内容原样写入（不带换行）、不残留 `.tmp`；覆盖已存在的 `pos.txt`；父路径被普通文件占住 → `DIR_UNUSABLE`；目标被非空目录占住 → `RENAME_FAILED`，且 `tmp` 被清掉、原目录不动；`pos.txt.tmp` 这个位置被目录占住 → `WRITE_FAILED` 且不生成 `pos.txt`；带文件名重载（`mode.txt`）走同一套流程、不碰 `pos.txt`；**可恢复替换（1.8.2 外审复核）**：注入的 `Ops` 模拟"rename 不能覆盖已存在目标 + 换入 tmp 失败一次"时，`pos.txt` / `mode.txt` / `collect.txt` 的旧内容原样保留且不留 `.tmp` / `.bak`；FUSE 两步都成功时新内容到位、`.bak` 清掉；换入与恢复都失败时旧内容仍在 `.bak`，下一次正常写入接回并清掉 `.bak`；正常覆盖后清掉上次崩溃残留的 `.bak`
- `HistoryStore.parse` / `parseDay`（1.8.2 M5；1.8.7-C 升 v4 十二列）：v4 表头按列名定位（不是硬编码下标），`mono_ms` 解析为 long（超 int 的 3000000000 也能读）、缺列默认 -1，`session` 原样保留、缺列默认空串；九列老文件把 `pkg` 当空串、`exit_game` 行留名不留帧、坏行（列不够 / 时间非法 / 既无 fps 又不是 exit_game）跳过；单个文件按写入行序，`time` 倒退（回拨）时有效秒顺延为上一有效秒 +1、显示时间同步改成顺延后的 `HH:MM:SS`（原始 `tod` 保留），相邻重复行只留一条；同日多文件 `parseDay` 每个文件各自顺延，再按有效秒稳定合并（同秒保持输入文件顺序），不再按原始 `tod` 全局排序
- 采集完整率与异常（1.8.7-C）：5 秒局缺 1 秒 → `missingSec=1`、完整率 80%，`stall` 秒数 1、`resume` 次数 1，文案「零帧 1s · 切屏恢复 1 次」；低帧区间摘要「10:00:01–10:00:03」；同 session 且 `mono_ms` 前进只换 `session` → 采集重启 1 次；`mono_ms` 倒退 >1s → 设备重启 1 次且不重复记采集重启；同 session 内墙上时间差 10s 而 mono 只走 1s → 改时 1 次、缺失 9 秒；无异常时完整率 100%、异常文案「无」；明细导出旧行补空列到 12 列
- 2 秒省电档（1.8.20）：`SettingsRepository.readRate/writeRate`（缺失/非法按 1、写 2 读 2、写 1 读 1）；`HistoryAnalyzer` 用 `mono_ms` 差值中位数 + 下四分位推断周期（1 秒档 5 个间隔里 3 个 2 秒时仍按 1 秒档：时长 9 / 缺 3 / 完整率 67%）——2 秒档整局完整率 100%、`stall` 按 2 秒加权（文案「零帧 2s」）；缺一拍（间隔 4 秒）按周期计缺 2 秒、完整率 80%；局尾 3 拍 30fps/60Hz 跨 6 秒算大厅（`offSeconds=6`、`durationSec=12`）；1 秒档既有断言不变
- `HistoryStore.sessions`：`exit_game` 收尾、相邻样本差 &gt; 30 秒断局、正好 30 秒不断、只有 exit_game 的空片段不生成局、`-2.csv` 与 `-v1.csv` 合并后同一局不被切开；**`pkg` 变化切局**（A→B 两局、A→B→A 三局）、`switch` 标记切局、老文件 `pkg` 为空串时不参与判断（一整天只有一局）；**局间大厅切局**（2026-12-21）：连续前台会话内局间大厅 / 结算（候选段合并后跨度 ≥ 30 秒）切成多局，候选块之间 ≤ 30 秒的短回升并入边界丢弃、原始 CSV 行不丢，对局内 18 秒的 60Hz/30fps 掉档不切、不算大厅，照常算 1 段 18 秒低帧并计入对局口径（`avgFps == fgAvgFps`）；局首大厅 / 局尾结算（6 秒 + 7 秒，紧贴会话首尾）仍计 13 秒大厅并从对局口径排除，拆出的各局分别重算自己的均值/大厅/低帧线
- `HistoryStore.build` / 低帧口径与双口径统计（1.8.2 外审复核改，1.8.6 大厅判据收紧）：大厅与结算统一算「大厅」，只把**紧贴局首 / 局尾**的候选段（连续 ≥5 秒（缺一拍不算断）、`fps ≤ 基准帧率一半` 且 `hz ≤ 基准刷新率 75%`）标为大厅（`off`），再取 `lowTh = max(20, round(0.75 × 对局段 P90))`，**没有上限**（锁 30 帧的局线落在 23；120 局落在 89–90，掉到 50 才叫低帧）；大厅秒不算低帧、不标没跑满、不进低帧线基准。**对局口径**（`avgFps` / `minFps`）排除局首/局尾大厅样本，**前台口径**（`fgAvgFps` / `fgMinFps`）包含整段前台；**大厅时长**（`offSeconds`）按时间跨度累计（每段末秒 − 首秒 + 1，缺拍的空秒也算；局首与局尾分开累加），不再是样本条数；`durationSec = end − start + 1`，`frames` / `gameFrames` 分别是前台 / 对局有效样本条数；对局中间两块 5 秒掉档与 4 秒 60Hz 段都不算大厅、照常算低帧并计入对局口径；`isLow` 是 `fps &lt; lowTh`（`stall` 的 0–4 帧天然在内）、`isSubTarget` 要求 `hz &gt; 0` 且 `fps ≥ lowTh`；连续 3 秒才算低帧段、2 秒算短时抖动、段内 `min_fps` / `jank` 累加、`max_interval_p95` 取局内最大值（没有数据是 -1 而不是 0）、`shortPkg` 取包名末段
- 导出：明细只出有效帧行（不含 `exit_game`）、`lowOnly` 收窄到段内、汇总每局一行且表头 16 列（`frames,game_frames,avg_fps,min_fps,fg_avg_fps,fg_min_fps,off_seconds` 双口径字段）、文件名带日期 / 包名短名 / `-low` 后缀；汇总文件名（1.8.2）同样带游戏标签与 `-low`（同日 `fps-summary-all-20261211.csv`、跨日带短包名、低帧带 `-low`），不同筛选导出不再同名互盖
- `UpdatePolicy`（1.8.0）：标签 `v1.8.0` / ` 1.8 ` / `V2.0.0` 规范化；`v` 单独、带后缀（`v1.8.0-rc1`）、空段（`v1..8`）返回空串；`isNewer` 按数字段比较（`1.8.0 > 1.7.11`、`1.10.0 > 1.9.0`、`1.8 == 1.8.0`、超长数字段不溢出），比不出来（空 / `dev`）不算新；`sha256Hex("abc")` 与已知值一致；`parseSha256` 认 `sha256sum` 格式并转小写，太短 / 非十六进制 / 空 / `$null` 返回空串；`formatSize` 的 B / KB / MB 与负数边界；`releaseSignerProblem`（1.8.2）：官方发布证书指纹单签名通过（大小写不敏感），调试证书、空列表、`$null`、多签名（官方 + 另一张）全部拒绝；**`packageProblem`（1.8.2 外审复核）**：包名 / versionName 与发布声明一致 / versionCode 严格大于本机才通过，错包名、空包名、错版本、空声明版本、空 APK 版本、同号重装、降级版本号全部拒绝；`grantedResumeMsg`（1.8.3）：已允许安装且当前提示仍是「请先允许…」时返回常规已下载提示，未授权 / 其他文案 / 空文案保持原样返回 `null`
- `ShizukuPolicy`（1.8.2 外审复核）：`authBlocked(36)=false`、`authBlocked(37/38)=true`；未就绪（未授权 / 未运行 / 未安装）时 `stateText` 追加「（当前系统不支持授权）」，已就绪或未受堵系统保持原文案；`clickHint` 只在 blocked 且未就绪时给出（含 `start-mobile` 指引），已就绪 / 未受堵返回 `null`

## 本地运行

```powershell
pwsh -File tests\run-tests.ps1               # 四组
pwsh -File tests\run-tests.ps1 -Only Shell   # 只 awk/sh
pwsh -File tests\run-tests.ps1 -Only Pester  # 只 Pester
pwsh -File tests\run-tests.ps1 -Only Java    # 只 Java 纯函数
pwsh -File tests\run-tests.ps1 -Only Docs    # 只文档一致性
```

- Windows 上 `-Only Shell` 先通过 `wsl.exe` 跑 WSL 里的同一份 `run.sh`（自动用 `wslpath` 转路径，避免 Git Bash 的 `chmod`/`stat` 退化与慢速）；WSL 不可用或路径转换失败时才退回 Git Bash（本地 Git / `C:\Program Files\Git\bin\bash.exe`）；两者都没有时标记 Shell 未执行并返回非零
- `-Only Java` 依次找 `JAVA_HOME`、PATH 里的 `javac`、常见安装位置（`C:\Program Files\Java`、Eclipse Adoptium、`/usr/lib/jvm` 等）；编译只用 `-source 8 -target 8`，JDK 8 也能跑（不需要 11+，那是 `build-apk.ps1` 的要求）
- 没有 Pester 时该组标记为"未执行"并返回非零，不会假装通过

## 设备冒烟（`tools/verify-device.ps1`）

`start-mobile.ps1` 负责部署与"东西在不在"；`verify-device.ps1` 只做回归、不重新部署，专门断言只有真机才能看出来的状态迁移：

1. 设备在线、App 已安装、`files/overlay.state` 可读（顺带打印 `cgroup.freeze` 冻结状态）
2. 唤醒 App 后 `beat` 在 15 秒内前进（Service 没停、没死；1.8.20 起状态心跳 10 秒一次，原为 2 秒）
3. `attached=1`（为 0 且 `retry>0` 时提示悬浮窗权限）。**这条只给 WARN，不算失败**：重装、换包名、清数据之后悬浮窗权限一定会被收回，那时 `attached=0` 是"等人去点一次授权"，不是回归。退出码只看其余几条，`WARN` 单独计数。
4. 发 `pos=off`（先唤醒、再 `am broadcast -n <pkg>/.WakeReceiver --es pos off`）后 20 秒内 `stopping=1`，且心跳停止；没落盘就唤醒重发一次再等 15 秒（冻结的进程会丢首发的 intent）
5. 再等 35 秒（比 guard 的 30 秒失联阈值多 5 秒），心跳仍不变——用户关了就不许自己复活
6. 发 `pos=top_left`（同样是广播）后 12 秒内 `stopping` 归零、心跳恢复

两条真机前提（脚本已按它们设计，别当成 App 的 bug）：

- **唤醒优先直接起服务，位置命令仍走广播**：1.8.4 起 `OverlayService` 导出并挂 `android.permission="android.permission.DUMP"`（只有 shell/root 持有），`start-mobile.ps1` 先 `am start-foreground-service -n <pkg>/.OverlayService` 无焦点拉起；只有失败信息表明服务未导出或权限拒绝（`not exported` / `Permission Denial` / `Requires permission`）时才退回 `am start -n <pkg>/.WakeActivity`（1.8.21 起才有该入口，`MainActivity` 不再接受 `--ez silent true`；真正旧版 APK 需先升级），锁屏 Doze 冻结等其它失败只报告原因、不退回界面。`verify-device.ps1` 的 `Wake-App` 在服务未导出/权限拒绝或进程冻结需解冻时退回 `.WakeActivity`（验证脚本会主动造冻结态，不在对局中使用）。位置/关闭命令仍走 `am broadcast -n <pkg>/.WakeReceiver -a com.libai4hao.fpsoverlay.WAKE --es pos <位置>`，不往 Service 塞 `pos`；1.7.11 起 `MainActivity` 也不再接受 `--es pos`——它是 exported 的 launcher 入口，兼作命令通道等于把"关浮层 / 改位置"开放给第三方。
- **广播前必须先唤醒**：targetSdk 34 会延后投递给后台进程的广播，本机（PKG110 / ColorOS）实测 App 无可见窗口时单独发的广播**整条丢弃**（`am broadcast` 仍打印 `result=0`，接收器没有日志）。所以命令要两条一起发——先 `Wake-App` 把进程拉成前台服务（服务未导出/权限拒绝时退回 `.WakeActivity`，1.8.20+ 才有该入口），再广播；`verify-device.ps1` 的 `Invoke-OverlayCommand` 与 `install-apk.ps1` 的恢复位置都按这个顺序。
- **心跳不是连续在跳**：ColorOS / HyperOS 一类 ROM 会把后台的浮层进程按 pid 冻进 cgroup freezer（`cgroup.freeze=1`），冻结期间心跳停、`pos.txt` 没人读。所以心跳类断言必须先唤醒再采样，写状态前也要先确认已经解冻（`apps/uid_<uid>/pid_<pid>` 与 `uid_<uid>/pid_<pid>` 两种布局都试）。

```powershell
pwsh -File tools\verify-device.ps1                  # 全跑（会短暂关掉浮层再拉起）
pwsh -File tools\verify-device.ps1 -SkipLifecycle   # 只看状态与心跳，不打断正在用的浮层
```

退出码 0 全过、1 有失败。断言只用 `overlay.state` 与进程数，不解析 `dumpsys` 文案（ROM 之间文案不一样，匹配行尾 `}` 那种写法在真机上经常对不上）。游戏内帧率、冻结后被广播唤醒、120/60Hz 切换这三类仍然要人看一眼，脚本代替不了。它不进 CI：托管 runner 没有设备。

真机实测记一笔（PKG110 / ColorOS，2026-12-13）：冻结的进程靠**广播解不开**，`fpsd_guard.log` 里是 `浮层进程被冻结，先发唤醒广播` → 3 秒后 `广播没解开冻结，退回 am start`，`am start` 之后立刻恢复心跳。同一台机器上，App 处于后台（无可见窗口）时单独发的 `am broadcast` 连接收器都进不去——所以位置命令一律"先唤醒、再广播"，见下面「命令入口」那一段。

1.8.4 真机复测（同上 PKG110 / Android 17，2026-12-20）：
- 1×1 透明可见占位生效：亮屏状态下退到别的应用后连续观察 30+ 秒（以及强制停止恢复后再观察 3 分钟），`cgroup.freeze` 始终为 `0`，`overlay.state` 的 `beat` 每 2 秒前进；`dumpsys window` 里窗口 `mViewVisibility=0x0`、`isVisible=true`、`mAttrs=(18,9)(1x1)`；写入一份新鲜 `60 120` 读数后窗口展开成 `wrapxwrap`，读数回 `--` 后收回 `1x1`。熄屏进入 Dozing 后 `cgroup.freeze` 变回 `1`（此时 `am start-foreground-service` 也报 `Not found`），点亮屏幕回到 Awake 后自动回到 `0`，亮屏对局不受影响。
- 导出的 `OverlayService`：`am force-stop` 后 guard 一轮内执行 `am start-foreground-service` 直接恢复进程与服务，`topResumedActivity` 保持原应用、没有 Activity 被拉起；但进程**已冻结**时本机 `am start-foreground-service` 返回 `Error: Not found; no service started.`，`am broadcast`（含 `--receiver-foreground`）和 `am unfreeze` 都不能把 `cgroup.freeze` 从 1 变成 0——这就是 1.8.4 改为"可见窗口占位防冻结 + guard 对局中绝不 am start"的原因。

1.8.14 真机验收（同上 PKG110 / Android 17 / mksh R59，2026-12-23）：
- `tools/verify-uptime-sim.ps1`：假时钟 1000s 与 3000000s 各 11 条 ok 读数、CSV 十二列、读数 `110 120 16 0.0 27 BAT`、`mono_ms` 3000001000 起，临时目录已清理。
- 部署（debug 包原地覆盖安装 + `start-mobile.ps1` 推 1.8.14 脚本）：App `versionName=1.8.14`、`fpsd.ver=1.8.14`，`verify-device.ps1 -SkipLifecycle` 6/6 通过（熄屏 Dozing 时进程被冻，唤醒后心跳正常前进）。
- 真机对局回归（启动游戏约 20 秒，期间停在锁屏）：CSV 12 列共 18 行（resume / ok / clamp / stall / leave / exit_game），`mono_ms` 为 239xxx000 绝对毫秒且单调，退出后日志记「已退出…关闭 TimeStats（-disable）」；锁屏无 SurfaceView 的前 60 拍照常出现「没有它的 SurfaceView，重新 -enable」后恢复。
- 顺手量级（亮屏停在锁屏、非对局）：`date '+%T %s'` 约 28.4ms/fork（20 次 568ms），内建 `$EPOCHREALTIME` 0.03ms/次；`hist_stats.awk` 10 行窗口约 27ms 实时 / 24ms CPU（20 次 0.54s real、0.48s CPU）。1.8.16 复核拆开量（同机、`/system/bin/awk` 为 one-true-awk，合成 10 行窗口各约 23 桶）：`hr=$(awk -f hist_stats.awk …)` 25.0ms/次实时，其中**只跑 `awk 'BEGIN{print 1}'` 也要 21.9ms**（`toybox time` 100 次：hist 用户+系统 17.3ms CPU/次、裸 awk 13.8ms CPU/次），即算法本身约 3.8ms 实时 / 3.5ms CPU，其余是第二个 awk 进程的启动与命令替换子 shell；guard 一轮外部进程动态计数（WSL mksh，包装 PATH 记录每次 exec，健康稳态 2 轮）：1.8.14 48 次/2 轮 → 1.8.15 41 次/2 轮（24→20.5 次/轮，连启动时取 `CR` 的一次 `tr`；稳态每轮省 4 次，对应 `state_field` 的 `tr|tr|sed|head`）。
- 对局中 `-maxlayers 8` 实测（2026-12-23 晚，游戏在局，TimeStats 共 22 个图层）：`-dump -maxlayers 8` 保留 8 个图层，游戏 `SurfaceView[com.tencent.tmgp.dfm]...#22925` 排第一、没被截掉；同一套 `timestats_select.awk` 分别喂 full 与 trunc 选中同一个层 id（22925），游戏图层块 80 行（数字归一化后）逐行一致，直方图键集合相同（两份相隔一拍，帧计数差 4 帧属时间差）；体积 80,337 → 52,273 字节，但 dump 耗时 **5 轮 full 32ms / maxlayers 33ms，反序 6 轮 full 35ms / maxlayers 32ms，差 ≤3ms 属噪声**——正常对局只有约 22 个图层（进游戏已 `-clear`），这把"直接作用于 SurfaceFlinger 持锁"的收益不成立，结论：不做。
- 同一时段 1.8.14 真实对局 `stat`：n=60 / exp=60 / valid=60 / nolayer=0，`cycle_avg` 158–174ms、`dump_avg` 61–65ms、`calc_avg` 28ms、`cpu` 16.6–18.3%。

1.8.15 真机验收（同上 PKG110 / Android 17 / mksh R59，2026-12-23 晚，端口 `<手机IP>:<端口>`）：
- 部署（debug 包原地覆盖安装 + `start-mobile.ps1` 推 1.8.15 脚本）：App `versionName=1.8.15`、`fpsd.ver=1.8.15`，`verify-device.ps1 -SkipLifecycle` 6/6 通过；采集 pid 14120、guard 14360 各一，CSV 仍十二列。
- 墙钟路径：新进程运行期间 CSV 行首时间与日志 `date` 时间一致（22:10:29 进入 → `stat 60030ms` → 22:11:59 行）；`stat` 同时段 n=60：`cycle_avg` 110–141ms（22:12:38 那条 110.1ms：dump 51.8 / parse 11.1 / calc 25.3 / write 7.6，cpu 11.5%），对比 1.8.14 同晚 141–158ms —— 不是同一局对照，但少掉每拍 `date`（约 28ms）的量级对得上。
- TimeStats 归属标记：游戏内 `/data/local/tmp/fpsd.ts_owned` 存在，22:12:53 退出游戏 `-disable` 后消失；随后手工 `: > fpsd.ts_owned` 并 `kill -9` 采集进程，guard 于 22:13:55 拉起新实例（pid 18374），日志写「发现上次残留的 TimeStats 归属标记，已补 -disable 并清理标记」，标记被删，浮层进程仍在（1 个）。

1.8.16 真机验收（同上 PKG110 / Android 17 / mksh R59，2026-12-23 晚，端口 `<手机IP>:<端口>`）：
- 部署（debug 包原地覆盖安装 + `start-mobile.ps1` 推 1.8.16 脚本，清单只剩 2 个 awk）：App `versionName=1.8.16` / `versionCode=52`、`fpsd.ver=1.8.16`，采集 pid 16296、guard 16326；旧 `/data/local/tmp/hist_stats.awk` 已从设备清掉，未运行也未见 `fpsd-hist.tmp` 残留；`verify-device.ps1 -SkipLifecycle` 6/6 通过。
- 真实对局 `stat`（22:42:39，60,010ms，n=60 / exp=58 / valid=58 / missed=0 / nolayer=1）：`cycle_avg` **100.0ms**（之前 1.8.15 同晚 110–141ms），`dump_avg` 54.1ms、`parse_avg` 18.0ms、`calc_avg` **5.8ms**、`write_avg` 5.3ms、cpu 11.0%。对比 1.8.15（parse 11–25 / calc 22–28ms）：第二个 awk 的算法并进解析器后 parse 涨约 4–6ms，calc 从 22–28ms 降到 5.8ms，两项合计约 40–43 → 23.8ms，每拍省约 16–19ms；整拍 100ms 与量级对得上（不是同一局对照）。
- 直方图窗口与 CSV：对局中 `/data/local/tmp/fpsd-hist.txt` 恰好 10 行、无 `.tmp` 残留；CSV 仍 12 列，P95 与卡顿列随拍刷新（如 `22:43:20,31,60,28.8,ok,0,0,50,33,...`）；`fps.txt` 读数合法（`30 60 33 0.0 33 BAT`），日志无新错误。
- 单测：1.8.15 的 TimeStats 归属标记与 `state_field` 0 fork 用例并入 1.8.16 基线（见 `tests/shell/run.sh`「1.8.15」段）；1.8.16 直方图统计并入解析器——旧 `hist_stats.awk` 的全部 P95/卡顿/窗口裁剪断言改为通过 `timestats_select.awk`（造最小 dump 与上一拍快照）跑，断言逐条未改；端到端模拟里换层后窗口只剩新图层拍、连续 30 拍后窗口恰 10 行按生产路径（`fpsd-hist.tmp` 提交回 `fpsd-hist.txt`）验证；mksh 稳态模拟每拍外部进程上限从 6.3 收到 4.5（实测约 4.1），CRLF/换行检查随 `hist_stats.awk` 删除少 1 条脚本，总数 346 → 345；Java 518 / Pester 108 / docs 47 未减少。

1.8.17 真机验收（同上 PKG110 / Android 17 / mksh R59，2026-12-24，端口 `<手机IP>:<端口>`）：
- 部署（debug 包覆盖安装 + `start-mobile.ps1` 推 1.8.17 脚本）：App `versionName=1.8.17` / `versionCode=53`、`fpsd.ver=1.8.17`，采集 pid 17669、guard 17705；`overlay.state` 为 `beat=1798045680 attached=1 retry=0 stopping=0 pos=top_left`；`verify-device.ps1 -SkipLifecycle` 6/6 通过（设备在线 / App 已安装 / overlay.state 可读 / 唤醒后心跳前进 / 浮层已挂载 / 读数格式合法）。
- 两条 `fpsd.sh` TimeStats 修复（`ts_owned` 只增不减、`ts_reenable` 补建 `TSMARK`）当晚做了真机注入验证（无线端口 `<手机IP>:<端口>`）：临时把 `dumpsys` 替换为 PATH 前置 shim（记录每次 `--timestats -enable/-clear/-disable` 调用，并用 `inject-fail-enable` / `inject-empty-dump` 两个开关让 `-enable` 返回 1、`-dump` 输出空），验证后删除 shim 与开关：
  - 场景 A（已持有 + 再次 `-enable` 失败）：临时把 `target.txt` 写成两个包名（DFM + 抖音极速版）→ 进入 DFM 时 `-enable/-clear` 成功并建 `fpsd.ts_owned`（17:51:30）→ 放失败开关后切到抖音极速版，`switch_target` 触发的 `-enable` 返回 1，日志「切换目标 com.tencent.tmgp.dfm → com.ss.android.yumme.video…」「TimeStats 部分失败：-enable rc=1（ok=0） -clear rc=0（ok=1）」（17:52:13），`fpsd.ts_owned` 仍在（旧实现会把 `ts_owned` 清成 0）→ 回桌面日志「已退出 com.ss.android.yumme.video，关闭 TimeStats（-disable…）」（17:52:34），shim 记录 `disable` 一次、标记已删（旧实现不会再补 `-disable`）。
  - 场景 B（nolayer 重试 `ts_reenable` 补建标记）：放失败开关 + 空 dump 开关进 DFM，进入那拍 `-enable` 失败（「进入 com.tencent.tmgp.dfm，TimeStats 未就绪…」）不建标记；每拍 `-dump` 为空累计 nolayer，第 30 拍（17:52:51，开关仍在）「重新 -enable 失败 rc=1」、仍无标记；撤掉失败开关后第 60 拍（17:53:21）`ts_reenable` 成功（shim `enable ok`）并补建 `fpsd.ts_owned` → `kill -9` 该进程后启动 guard，新实例（20827）启动自检日志「发现上次残留的 TimeStats 归属标记，已补 -disable 并清理标记」（17:53:49），随后按仍在前台的 DFM 正常重新进入。
  - 收尾：`target.txt` 恢复单包名 `com.tencent.tmgp.dfm`、回桌面、杀临时 guard/fpsd、删 `inject-*`；`start-mobile.ps1 -Serial … -Package com.tencent.tmgp.dfm` 恢复后采集 pid 21960 / guard 21986（正常 PATH，无 `inject-bin`），`fpsd.ts_owned` 不存在，浮层自检运行中、读数 `-- 0`。

1.8.20 真机验收（同上 PKG110 / Android 17 / mksh R59，2026-12-25，USB 串口 `3d3426d2`）：
- 部署（debug 包原地覆盖安装 + `start-mobile.ps1` 推 1.8.20 脚本）：App `versionName=1.8.20` / `versionCode=54`、`fpsd.ver=1.8.20`，最终采集 pid 31114、guard 31139；`overlay.state` 为 `beat=1798188320 attached=1 retry=0 stopping=0 pos=top_left`；`verify-device.ps1 -SkipLifecycle` 6/6 通过（设备在线 / App 已安装 / overlay.state 可读 / 唤醒后心跳前进 / 浮层已挂载 / 读数格式合法）。
- 无焦点解冻链路实测：`am force-stop com.libai4hao.fpsoverlay` 后 `pidof` 为空，guard 在下一轮按 `guard: start overlay service` 拉起服务（pid 30363），`topResumedActivity` 前后均为 `com.android.launcher/.Launcher`、`overlay.state` 心跳继续前进；单独执行 `am start-foreground-service -n com.libai4hao.fpsoverlay/.OverlayService` 同样直接起服务、不创建 Activity；`am start -n com.libai4hao.fpsoverlay/.WakeActivity` 从 shell（uid 2000，持 `DUMP`）成功且 `topResumedActivity` 不变，证实透明入口不抢焦点，普通应用无 `DUMP` 权限进不来。
- 发布签名 1.8.20 验收（2026-12-25，同一台 PKG110 / Android 17，发布签名 `build/app.apk` 换签安装、恢复 pos/mode/collect/target/history，重开悬浮窗权限）：`verify-device.ps1` 全量 9/9 通过；DFM 前台 1 秒档 `stat` 连续 4 分钟 `n=60/60.9s`、`valid=exp`、`cpu=12.7–13.3%`、`dump_avg≈66ms`、`parse_avg≈30ms`；在设置页点「2 秒省电」后 `rate.txt=2`，5 秒检查点日志「采样周期切换为 2 秒（rate.txt）」热生效，回到游戏后 `stat` 为 `n=30/60s`、`valid=exp`、`cpu=7.2–8.2%`、`dump_avg≈52ms`、`parse_avg≈33ms`，`fps.txt` 正常刷新。
- 发布签名 1.8.21 验收（2026-12-27，PKG110 / Android 17，`tools\update.ps1 -Tag v1.8.21` 覆盖安装、sha256 `2dc9db98…` 一致，权限与 `pos.txt` 保留；`start-mobile.ps1` 推 4 个脚本 + target）：`verify-device.ps1` 全量 **9/9 通过**；DFM 前台大厅 1 秒档同场景 `stat` 对照（临时 `git show v1.8.20:` 推旧 `fpsd.sh` + `timestats_select.awk`，旧 3 个 60s 窗口 vs 1.8.21 新脚本 5 个窗口）：`cycle_avg` 99.5 → 73.6ms（稳定后 3 窗 70.9ms）、`dump_avg` 57.2 → 34.8ms、`cpu` 10.8% → 9.0%（稳定后 8.7%）、`n=60/60s`、`missed=0`、`valid=exp`、`dump_to/dump_err/parse_err/csv_err=0`，收益主要来自 P2 `dumpsys -t 5`；`parse_avg` 旧 15.2ms vs 新 18.6ms 无改善——该场景大厅 dump 只有 24KB / 279 行，机内同份 dump 各 100 次直接对比 old 4001ms vs new 4000ms（≈40ms/次全被 awk 进程启动吃掉），预过滤在小 dump 下无可测收益，大 dump 对局场景未测；浮层对齐只验证到每窗 `missed=0`、折线不缺拍，150ms 延迟未仪器化测量。收尾：单一 `fpsd.sh`(23151) + `fpsd_guard.sh`(23204)、`fpsd.ver=1.8.21`、`attached=1`、日志无异常（测试临时文件已清）
- P2 `dumpsys -t 5` 真机对照（2026-12-25 晚，PKG110 / Android 17，1 秒档，DFM 前台，`main` 脚本与 `p2-dumpsys-t` 脚本先后部署、各采集 2 个完整 60s `stat` 窗口）：`main`（`timeout 5 dumpsys`）`dump_avg=59.8–63.1ms`、`parse_avg=41.0–46.3ms`、`cycle_avg=132.8–136.1ms`、`cpu=16.1–16.5%`、`n=60/60s`；P2（`dumpsys -t 5`）`dump_avg=36.6–39.3ms`、`parse_avg=21.0–24.1ms`、`cycle_avg=87.0–92.1ms`、`cpu=10.8–12.3%`、`n=60/60s`，`dump_to/dump_err/parse_err` 均为 0。收益明确，P2 已合入 `main`。

Shizuku 启动链路也没有进 `verify-device.ps1`：授权是 Shizuku 自己画的系统弹窗，脚本点不了，点完才会有 `moe.shizuku.manager.permission.API_V23` 的授权状态。所以这一条走人工验收（三态降级 / 6 秒内有心跳 / 杀进程 20 秒自恢复 / 关 Shizuku 不崩），口径见 [architecture.md](architecture.md#75-免电脑启动shizuku160)。

## 文档一致性（`tests/docs/check.ps1`）

只查机械可判、人工容易漏的地方，共 57 条（编号顺序与脚本里的 `Check` 调用一致）：

1. `AndroidManifest.xml` 的 `versionName` 必须等于 `CHANGELOG.md` 顶部那一段的版本号
2. `versionCode` 是正整数
3. README 与 `docs/` 里出现 `<fps> <hz>` 时，后面必须跟第三列（只写两列说明文档没跟上）
4. README 与 `docs/data-format.md` 都必须写全 `<fps> <hz> <帧间隔P95>`
5. `publish` 调用里的列数必须与文档一致：1.7.7 起是 6 列（1.8.10 起读数由 `publish "$fpsv …"` 直接发布，不再经 `printf --` 中间文件），且 `data-format.md` 写了 `<卡顿%>`、`<温度℃>` 与 `<温度来源>`（一边加列、另一边忘改，浮层就会把温度读成卡顿）
6. 温度节点的挑法必须两边一致：脚本优先白名单节点、越界或没有白名单时退 `dumpsys battery`，文档必须写清这两条路径与单位换算
7. `overlay.state` 的字段说明必须与 `OverlayStateStore` 实际写的一致（`beat` / `attached` / `retry` / `stopping` / `pos`）
8. README 里链接的 `docs/*.md` 必须存在
9. README 与 `docs/` 里引用的 `docs/images/*.png` 必须都存在，且该目录不许有没人引用的图（截图改名、文档忘改，或者塞了一张没用上的图，都在这里红）
10. 守护脚本的阈值必须与 `docs/architecture.md` 的数字一致（服务失联 30s、恢复退避 120s、状态心跳 10s、读数过期 6s）
11. `docs/testing.md` 必须写明 shell、Pester 与 Java 三组的条数；Java 那一条会与 `Tests.java` 里的用例数静态比对（脚本里是逐条字面量，数得准）
12. `fpsd.sh` 的 `CSV_HEADER` 必须是十二列、以 `,pkg,mono_ms,session` 结尾，且 `docs/data-format.md` 里逐字出现过这一行
13. App 侧 `HistoryStore.HEADER` 必须与脚本的 `CSV_HEADER` 逐字相同——两边各存一份字符串是刻意的（App 不读 shell 变量），但也最容易一边加列、另一边忘掉，列名差一个字符 App 就按错的列取 `fps`
14. `HistoryStore` 的 `LOW_MIN_FPS` / `OFF_MIN_SEC` / `OFF_FPS_RATIO` / `OFF_HZ_RATIO` / `OFF_SPLIT_SEC` / `GAP_SEC` / `SEG_MIN_SEC` 必须与 `data-format.md` 写的 20（下限线，"0.75 × 本局对局段 P90"）/ 5 秒（局首/局尾大厅）/ 0.5 与 0.75（大厅阈值）/ 30 秒（局间大厅切局）/ 30 秒（断档）/ 3 秒对得上，且文档里要有 `fps < lowTh` 与 `≥ 30 秒` 这一句（UI、汇总表、`-low` 导出共用这套口径，改一处忘一处就会各算各的）
15. 汇总表头必须是 16 列（依次为 `date,start,end,pkg,frames,game_frames,avg_fps,min_fps,fg_avg_fps,fg_min_fps,off_seconds,jank,dropped,low_segments,low_seconds,max_interval_p95`）、以 `max_interval_p95` 结尾，且文档逐字出现该表头（`max_` 前缀就是为了不让人误读成重算的全局分位数；后加的 `game_frames` / `fg_*` / `off_seconds` 是 1.8.2 对局与前台双口径）
16. Shizuku 的清单四件套（provider / `V3_SUPPORT` meta-data / `API_V23` 权限 / `<queries>` 包名）与 `libs/` 里那两个必需的 jar 必须都在——没有 Gradle 的清单合并，少任何一条都能编过，但装机后 `pingBinder` 永远 false，现象只是"Shizuku 未运行"
17. 包名必须在五处一致：`AndroidManifest.xml` 的 `package`、`fpsd.sh` 与 `fpsd_guard.sh` 的 `APP_PKG`、`install-apk.ps1` 与 `verify-device.ps1` 的 `$appPkg`；源码目录必须正好是 `app/src/<包名转路径>`；`OverlayService` 里那条 `/sdcard/Android/data/<pkg>/files` 回退路径也得跟包名一致。另外 `app/` `scripts/` `tools/` `tests/` `.github/` 里不许再出现旧包名 `com.doubao.*`——1.7.5 换包名时加的这一条，漏改任何一处都不会报错，只会让历史页一直空着。两个文件合法例外：`check.ps1` 自己的正则里有旧名、`install-apk.ps1` 的 `-LegacyPkg` 默认值和帮助文本要拿旧名去探手机；`docs/` 与 `CHANGELOG.md` 不在扫描范围，它们本来就要讲这段迁移
18. 位置命令只走 `WakeReceiver`：`MainActivity` 不许再往服务里塞 `pos`（它是 exported 的 launcher 入口，任何应用都能启动，兼作命令通道等于把"关浮层 / 改位置"开放给第三方），`WakeReceiver` 必须既 `PosFile.save` 落盘、又把 `pos` 转给服务——1.7.10 复查发现、1.7.11 收口，这条防它回潮
19. `docs/architecture.md` 数据链路那一节写的"N 条单测"必须等于 `tests/java` 的实际用例数——这个数字长期没人回头改，读的人却会拿它当覆盖率依据
20. `ShizukuBridge` 里那条启动命令的顺序必须保留：`pkill`(TERM) → 等旧 `fpsd` 退出 ≤3 秒（`[ $n -lt 15 ]`）→ `pkill -9` 兜底 → 再确认 ≤1 秒（`[ $m -lt 5 ]`）→ `setsid` 起守护；两个等待上限还得与 `architecture.md` 7.5 的"15 × 0.2 秒""1 秒确认"对得上。这条是 1.7.11 复审的教训：`pkill -9` 被顺手删掉后编译照过、单测全绿，只在真机点「启动采集」时表现为"6 秒没心跳"
21. PC 端浮窗启动脚本（`tools/pc-overlay/手机帧率显示_启动.ps1`）必须是转调 `start-mobile.ps1` 的薄包装：必须出现 `start-mobile.ps1`，且不许自带设备逻辑（`pkill -f` / `pgrep -f` / `am start` / `adb push`），README 必须提到 `tools/pc-overlay/`。`scripts/` 下 4 个设备端文件（2 个 sh + 2 个 awk）与 `pkill` / `pgrep` 锚定整行（`^sh /data/local/tmp/fpsd\.sh$`，宽匹配会杀掉或数到执行命令的 `sh -c` 自己）由 `start-mobile.ps1` 的部署清单一处负责。这条是 2026-12-16 code review 的教训（新脚本只推 2 个脚本、用宽匹配，干净设备上起不来，自检还永远报"运行中"），1.8.12 外审后改成薄包装，设备逻辑只留一处
22. `tools/`、`tests/` 下所有 `.ps1` 必须以 UTF-8 BOM 开头：Windows PowerShell 5.1 读无 BOM 的 UTF-8 会按 ANSI 解码中文，直接解析报错（`check.ps1` 与 `migrate-history.ps1` 都踩过，pwsh 7 下却一切正常）
23. README 与 `tools/pc-overlay/` 脚本清单双向一致：目录里每个 `.ps1` / `.cmd` 都要在 README 里出现，README「PC 端替代方案」一节里点名的 `.ps1` 必须真实存在（防删了旧监视器，文档还留着引用）
24. 应用内更新（1.8.0）：清单必须有 `INTERNET` / `REQUEST_INSTALL_PACKAGES` 与只读 `UpdateProvider`（`exported=false` + `grantUriPermissions=true`），`AppUpdate` 只允许 https 且用 `parseSha256` 核对下载内容，`UpdateProvider` 只放行 `"r"` 且用 canonical 路径钉死目标；README / `architecture.md` 有说明且 README 不再声称"不申请网络权限"
25. 一键安装 `tools/install.ps1`（+ `install.cmd`）存在，串起 `install-apk.ps1` / `start-mobile.ps1`，下载走带 sha256 校验的 GitHub 直链，README 与 `docs/build.md` 都有说明
26. 发布流水线加固（1.8.2）：`.github/workflows/*.yml` 里所有第三方 `uses:` 必须固定到 40 位十六进制 commit SHA（仓库内 `./` 复合 action 除外）；`release.yml` 必须有独立的 `test:` job 并跑 `tests/docs/check.ps1`，`release:` job 通过 `needs` 依赖 `test`；`release.yml` 与 `ci.yml` 安装 Pester 都要带 `-RequiredVersion 6.2.0`
27. 采集脚本版本对齐（1.8.2）：`fpsd.sh` 的 `SCRIPT_VER=` 必须等于 manifest 的 `versionName`，脚本写 `/data/local/tmp/fpsd.ver`，`SettingsActivity` 读 `fpsd.ver` 并含「采集脚本需重新部署」，`data-format.md` 列出该文件
28. Shizuku 脚本投递（1.8.2）：`ShizukuBridge.java` 不许再出现 `scriptsDir` / `syncScripts` / `cp -f`，必须经 `getOutputStream()` 的 stdin 直写（`cat > … .new`），`architecture.md` 写明 stdin 与 `.new`
29. 自检与更新边界（1.8.2）：`WakeReceiver` 调用 `PosFile.isValidPos(pos)` 且六个位置名在 `PosFile` 与 `SettingsActivity` 两边一致；`UPD_BLOCKED` 终态存在（`UpdateCoordinator.BLOCKED`）且 `UpdateCoordinator.afterCacheSync` 的迁移分支不含 `BLOCKED`（`cache_blocked_kept` 单测）；`AppUpdate` 检查 `version.txt` 写返回值；README / build.md / 设置页三处写「只防传输损坏」，README 与设置页标「实验性」
30. 发布证书指纹与历史回拨解析（1.8.2）：`UpdatePolicy.RELEASE_CERT_SHA256` 必须是 64 位小写十六进制并出现在 `docs/build.md` 和 `architecture.md`，`AppUpdate.signatureProblem` 必须先调用 `releaseSignerProblem(b)`；`HistoryStore` / `HistoryParser` 必须有 `parseDay(List<List<String>> files)`、文件内回拨 `r.sec = prev + 1` 与 `r.time = fmtHms(r.sec)`，且不再出现 `a.tod - b.tod` 全局排序；`HistorySource` 必须调用 `HistoryStore.parseDay(dayFiles)` 而不是 `parse(lines)`
31. 历史统计双口径（1.8.2 外审复核，1.8.6 统一称大厅）：`HistoryStore` / `HistoryAnalyzer` 必须区分对局口径（排除局首/局尾大厅，`avgFps` / `minFps`）与前台口径（`fgAvgFps` / `fgMinFps`），大厅时长按时间跨度（`offEnd - offStart + 1`）、`durationSec = last.sec - first.sec + 1`；`data-format.md` 有「对局平均 / 前台平均 / 大厅时长」口径表与「末秒 − 首秒 + 1」；`SessionActivity` 同时出现「对局平均帧率 / 对局最低帧率 / 前台平均帧率 / 前台最低帧率 / 大厅时长」，`HistoryActivity` 写「对局均」且不再把样本条数当秒数（`s.frames + " 秒"`）
32. 连续零帧无效采样清零（1.8.2 外审复核，1.8.5 复审接线）：`fpsd.sh` 必须有 `update_zeros()`；主循环用 `zarg` 承载"本拍合法帧差"，只在有合法基线时赋 `df`，并在该分支**之外**调用 `update_zeros "$zarg"`（无效采样传空串），不再保留 `update_zeros "$df"` 与 `[ "$df" -eq 0 ]` 旧写法；`tests/shell/run.sh` 覆盖 `0 0 unknown 0` 不触发、`0 0 0` 触发，并跑真实主循环（冻结—丢图层—恢复）确认不触发 `need_clear`
33. 配置原子覆盖不丢旧值（1.8.2 外审复核）：`PosFile` 有可注入的 `Ops`、`replace(File tmp, File dst, Ops ops)`、`ops.rename(dst, bak)` / `ops.rename(bak, dst)` 与 `bakOf(dst)`，且不再出现 `dst.delete()`；`OverlayStateStore` 写 `overlay.state` 调 `PosFile.replace(tmp, dst, PosFile.REAL_OPS)` 且不再有 `dst.delete()`；`Tests.java` 含 `pos.txt` / `mode.txt` / `collect.txt` 三个失败用例
34. 更新包身份核对（1.8.2 外审复核）：`UpdatePolicy.packageProblem` 比对包名、versionName 与发布声明一致、versionCode 严格大于本机；`AppUpdate.signatureProblem` 调用 `UpdatePolicy.packageProblem(c.getPackageName(), theirs.packageName, downloadedVersion(c), ...)`、用 `getLongVersionCode()` 取版本号并保留 `releaseSignerProblem(b)`；`architecture.md` 写明包名 / versionName / versionCode，`testing.md` 与 `Tests.java` 覆盖错包名 / 错版本 / 降级
35. Android 17 Shizuku 降级提示（1.8.2 外审复核）：`ShizukuPolicy` 的 `AUTH_BLOCKED_SDK = 37`、文案含「当前系统不支持授权」、有 `clickHint`；`SettingsActivity` 走 `ShizukuPolicy.stateText` / `ShizukuPolicy.clickHint` / `shzText(`；README / architecture / 设置页至少一处含该文案；Java 单测覆盖 `shizuku/blocked_no_permission` 与 `shizuku/click_blocked_hint`
36. 依赖还原与构建前检查（1.8.2 外审复核）：`tools/lib/ShizukuDependencies.ps1`（由 `Common.ps1` 加载）有 `Get-ShizukuDeps` / `Get-ShizukuDepStatus`；`tools/restore-deps.ps1` 校验 AAR 与 jar SHA-256 并抽 `classes.jar`；`build-apk.ps1` 在 `javac 编译 Java 源码` 之前调用 `Get-ShizukuDepStatus` 且报错含 `restore-deps.ps1`；libs/README、build.md、README 都提到 `restore-deps.ps1`
37. 设计边界（1.8.2 外审复核）：`architecture.md` 与 README 写明不采集触摸 / 陀螺仪 / 网络，不能单凭 FPS 日志判断角色漂移根因
38. 不抢焦点防冻结（1.8.4 / 1.8.5，1.8.20 收紧）：`AndroidManifest.xml` 的 `OverlayService` 必须 `exported="true"` 且挂 `android.permission.DUMP`，`WakeActivity` 必须 `exported="true"` 且挂 `android.permission.DUMP`，`MainActivity` 不再接受 `--ez silent true` / `--es pos`；`OverlayService.java` 必须有 `setCompactWindow` / `syncWindowLayout` / `ensureWindowSynced`，`OverlayService.java` + `OverlayWindowController.java` 必须有 `layout.wantPos` / `layout.wantCompact` / `lp.width = 1`，不再出现 `applyPos` 与 `root.setVisibility(View.GONE)`；窗口几何统一在纯状态类 `OverlayLayout`（`geometry()` + `markFailed()` 退避重试），`Tests.java` 覆盖位置/紧凑更新失败后的重试恢复；`fpsd_guard.sh` 必须走 `am start-foreground-service` / `start_overlay_service`，直接拉 `WakeActivity` 的命令只允许保留在「进程缺失且不在对局」那一处兜底，对局中（`reading_active`）绝不出现；`start-mobile.ps1` 调用 `Resolve-OverlayServiceStart`（`tools/lib/AndroidDevice.ps1`），只有服务启动失败信息含 `not exported` / `Permission Denial` 等服务未导出/权限拒绝特征时才退回 `am start -n <pkg>/.WakeActivity`（1.8.20+ 才含该入口，真正旧版 APK 需先升级），其它失败保留「不退回静默 Activity」提示；`verify-device.ps1` 的 `Wake-App` 在 `am start-foreground-service` 输出为空或报错（冻结态 `am` 非 0 退出，重试后为空串）时都回退 `WakeActivity` 解冻
39. 1.8.7-C：TimeStats 生命周期（启动不无条件 `-enable`、进入/切换/首轮探测失败回退才走 `stats_enable`、离开与 `collect=off` 只 `-disable` 一次、`cleanup()` 校验 `fpsd.pid` 属自己且持有统计、空闲 `/proc` 快路径 2s 探测与回退 10s）；CSV v4（`mono_ms`/`session` 写入、解析、长整型、导出补列、`HistoryCsv.ps1` 带出）；历史完整率（缺失秒 / 零帧 / 恢复 / 采集重启 / 设备重启 / 改时，列表与详情展示完整率、采集异常、低帧区间）；`HistorySource` 单线程执行器 + `cancel(true)` + 请求代号丢弃过期结果
40. 1.8.8：标准/图表档主行带当拍刷新率（极简仍是单数字、`hz` 无效不拼 `0Hz`），第二行前缀为 `帧P95 `；文案由 `Reading.mainText` / `Reading.metaText` 生成并有 Java 单测，README / architecture / testing / 设置页说明同步
41. 1.8.9：CSV 表头核对缓存与双目标独立大小检查（`csv_hdr_dl`/`csv_hdr_hist`、`csv_sz_dl`/`csv_sz_hist`）、发布成败分路径计数（`pub_tmp_ok` / `pub_ext_ok` / `pub_all_fail`）、TimeStats 状态按返回码记账（`ts_enable_ok` / `ts_clear_ok` / `ts_ready` / `stats_disable`）；`architecture.md` / `data-format.md` 写明 TimeStats 是共享资源不是独占锁与 `stat` 行新字段；shell 单测覆盖表头缓存、history 独立换号、两路发布都失败计数、`-enable` / `-clear` / `-disable` 失败分支
42. 1.8.10 采集热路径减负：`fpsd.sh` 必须有 `umask 022`、`mvf()`（mksh `KSH_VERSION` + `rename` 优先）、内建 `echo` 发布 `/data/local/tmp` 与 external 两份读数、CSV/心跳不再 `printf`、不再出现 `DUMPT` / `printf --`、`__end $_drc` 管道标记与 `mvf "$SNAPT" "$SNAP"`；`timestats_select.awk` 先识别 `/^__end /` 再预过滤 `!in_layer && !/^[ld_*]|DUMP TIMEOUT/ { next }`（1.8.10 引入预过滤，1.8.21 前置到所有规则最前并放行 `_` / `*`）、`END` 开头输出 `if (has_end) print "__end", end_rc, end_ms`；`ci.yml` 装 `mksh`；shell 单测含 `__end` 管道标记用例与 mksh 稳态每拍外部进程 ≤ 7 用例；`architecture.md` / `data-format.md`（不再列 `fpsd-dump.tmp`、写明 `__end`）/ `testing.md` 同步
43. 1.8.11 浮层定宽与 guard 小项：`Reading` 有 `FPS_MIN_WIDTH_MINIMAL_DP = 24` / `FPS_MIN_WIDTH_WITH_HZ_DP = 64` / `META_MIN_WIDTH_DP = 140` 与 `fpsMinWidthDp` / `metaMinWidthDp`；`OverlayWindowController` 有 `applyMode(String mode)` 并设两个 `setMinWidth(dp(...))`，`OverlayService.applyModeUi` 调 `win.applyMode(mode)`、第二行无内容时为 `View.INVISIBLE`；`Tests.java` 有 `overlayMinWidth()`；`fpsd_guard.sh` 不再出现 `printf`，主循环有 `daemons=$(list_daemons)` 单次快照；`architecture.md` / `testing.md` 含 1.8.11 说明
44. 1.8.17 code review 修复：历史页导出在后台线程只读 `shown` 快照（`new ArrayList<HistoryStore.Session>(shown)`，`detailCsv(snap, low)` / `summaryCsv(snap)`，不再把 `shown` 直接传进后台线程）且 `CsvExport.startAsync` 用 try/catch 包住 `text.make()` 收口为 `staged=false`；`HistoryActivity.render()` 末尾重设状态条（`status.setText(statusText(lastCollecting))`）且加载回调把 `r.collecting` 记入 `lastCollecting`；`fpsd.sh` 的 `ts_owned` 只增不减（`if [ "$ts_enable_ok" = "1" ]; then ts_owned=1; fi`，不再出现 `ts_owned=$ts_enable_ok`），`ts_reenable()` 重试成功写 `TSMARK` 且主循环调用它
45. 1.8.20 不抢焦点解冻入口：`WakeActivity` 挂 `DUMP` 权限且不接受 `--ez silent true` / `--es pos`，`MainActivity` 退化为纯 launcher；guard / `start-mobile.ps1` / `verify-device.ps1` / `install-apk.ps1` 全改走 `.WakeActivity`（正文不再写「旧版退回静默 Activity」）；shell / Java / Pester 用例覆盖
46. 更新检查失败后的缓存拦截修复：`UpdateCoordinator.isCachedBlocked` 与 4 参 `afterCheckFailure`、`SettingsActivity` 的 `preCheckState` / `preCheckCachedVersion`；Java 单测覆盖
47. 历史后台线程与定时收口：`HistorySource.stamp` / `statusText` / `collecting` 移 `LOAD_POOL`，`SessionActivity` 导出走 `startAsync`，`Adapter.getView` 复用 `convertView`，`SettingsRepository` 写盘后台化，`SessionActivity.onLoaded` 处理 `r.error` / `r.isPartial()`；`SettingsActivity` / `HistoryActivity` 用 `shutdown()` 收口
48. `fpsd.sh` 温度扫描与时钟收口：`read_temp` 一次枚举 `thermal_zone*/type`、电池不可用约 60s 退避、`clock_rebase` 前 `stat_flush`、`publish()` 删 arg-less 死分支；`Reading` / `FrameSparklineView` 提公共阈值常量，`SettingsActivity` 复用 `C_*` 常量；shell 单测覆盖
49. 发布链校验门与恢复失败收口（93fda7c）：`update.ps1` 缺 `app.apk.sha256` 拒绝安装、`publish-lanzou.ps1` 缺资产 sha256 拒绝上传、卸载重装备份清单集中在 `Get-ApkBackupList` 且恢复侧覆盖 pos/mode/collect/target/history
50. 批次 D 测试补齐：`HistorySelect` / `UpdatePolicy` 纯函数单测、`is_frozen` / `overlay_perm` / 权限拒绝分支 shell 用例；`README` / `docs/architecture.md` / `docs/testing.md` 版本与用例数同步
51. README / `docs/testing.md` 的当前版本标签与 `AndroidManifest.xml` `versionName` 一致（防止文档先宣称未发布版本，发版漏 bump Manifest / `SCRIPT_VER`）
52. `docs/architecture.md` / `docs/testing.md` 的 `WakeActivity` 回退描述与 `fpsd_guard.sh` 一致，正文不再出现 `am start --ez silent true` 或把回退说成旧版专属入口
53. 设备端部署清单与文档一致：`scripts/` 实际只有 2 个 .sh + 2 个 .awk，`docs/architecture.md` / `docs/troubleshooting.md` 不再写 6 个 .awk
54. 1.8.20 P0 超时/残缺 dump 整拍跳过：`fpsd.sh` 的 `dump_ok` 门禁（带 `__end` 标记、`drc=0`、awk 退出码 0 才进入选层/发布/提交基线，否则 `update_zeros ""` 并保留基线）、截断夹具 `tests/fixtures/timestats_trunc.txt`、shell 用例含「超时截断夹具」「超时残缺 dump」「超时截断到无图层」；`architecture.md` / `data-format.md` / `testing.md` 写明坏拍口径
55. 1.8.20 P2 `dumpsys -t 5` 代替 `timeout`：`fpsd.sh` 主 dump 调用必须是 `dumpsys -t 5 SurfaceFlinger --timestats -dump`，1.8.21 复审起保留启动探测 `dumpsys -t 1 -l` 与老 ROM 回退 `timeout 5 dumpsys SurfaceFlinger --timestats -dump`（假 dumpsys 的 `old_dumpsys` 场景验证回退后不再带 `-t 5`、照常出读数）；`timestats_select.awk` 匹配 `/SERVICE .*DUMP TIMEOUT/`（不锚行首，前置预过滤按子串 `DUMP TIMEOUT` 放行）并在 END 执行 `if (timed_out) end_rc = 124`；shell 用例含哨兵改写与 `-t 5` 参数断言；`architecture.md` / `data-format.md` / `testing.md` 同步（真机对照有收益已合入）
56. 1.8.21 外审性能补丁：`Reading` 有 `READ_ALIGN_LEAD_MS = 150` 与 `alignedIntervalMs(int fps, long age)`，`OverlayService` 读线程调用 `Reading.alignedIntervalMs(...)`；`timestats_select.awk` 第一道规则是 `!in_layer && !/^[ld_*]|DUMP TIMEOUT/ { next }` 且位于 `/^__end /` 规则之前，旧写法 `!/^[ld]/` 不再存在；`fpsd.sh` 的 collect.txt / rate.txt 检查点用内建 `read`（`IFS= read -r _co < "$COLLECT"`、`_rt` 同理）配 `${_co%"$CR"}` 去 CRLF；`Tests.java` 有 `alignedInterval()`，shell 用例含 `rate.txt 带 CRLF`；`architecture.md` / `testing.md` 含 1.8.21 说明
57. 1.8.21 守护脚本减负：`fpsd_guard.sh` 不再出现 `awk '{print` 与 `Uid:/{print`（/proc 字段全改内建 read）、不再有 `tr -d` 与 `cat "$` 读开关/位置文件；`list_daemons` 有 `*') '*) _sl=${_sl##*') '}` 与 `set -- $_sl`（按最后一个 `") "` 剥 comm 后切词），`is_frozen` 有 `while read -r _fk _fv _fr` 与 `IFS= read -r _fz < "$f"`，主循环有 `IFS= read -r collect < "$COLLECTFILE"` 与 `IFS= read -r pos < "$POSFILE"`；shell 用例含 `守护每轮 0 次 awk 调用`、`comm 带空格时 starttime 仍排对`、`guard：collect.txt 带 CRLF 仍认成 off`；`architecture.md` / `testing.md` 同步

（第 3–6、7、10 条就是为了防这次 1.4.7 里出现过的那几种漂移：只写两列协议、状态文件少写一个字段、改了常量忘了改文档。）

## CI

`.github/workflows/ci.yml` 三个 job 并行：

1. `shell`：安装 `shellcheck` / `mksh` / `original-awk`（Android `/system/bin/sh` 与 awk 同款），`shellcheck -s sh -S warning` 检查两个设备端脚本、`-s bash` 检查 `tests/shell/run.sh`，再跑 `bash tests/shell/run.sh`（含 mksh 稳态每拍外部进程数用例，装了 mksh 才会执行）
2. `pester`：安装 Pester（锁 `6.2.0`）后跑 `tests/run-tests.ps1 -Only Pester`；再装 JDK 17 跑 `-Only Java`（纯函数单测，几秒）；最后跑 `tests/docs/check.ps1`
3. `apk`：JDK 17 + runner 自带 Android SDK，跑 `tools/build-apk.ps1`，再断言包内有 `classes.dex`、签名可验、`aapt2 dump badging` 正常，产物上传为 artifact

`release.yml` 在 `v*` 标签（或 `workflow_dispatch` 输入 tag）上拆成三个 job：`target` 只解析并校验标签格式；`test` 重跑一遍测试门禁（shellcheck + 装 `mksh` / `original-awk` 跑 shell 单测含 mksh 稳态进程数用例 + Pester 6.2.0 + Java 纯函数 + `tests/docs/check.ps1`，参数与 `ci.yml` 相同），失败即停——CI 是另一个工作流，它的红点拦不住发布，只要标签指向的提交能编译出 APK 就会被发出去；测试代码全部跑在 `test` job，拿不到写权限；`release` 依赖 `[target, test]`，在另一台全新 runner 上只做检出、JDK、还原 keystore、构建签名、校验与发布，keystore 只写到 `$RUNNER_TEMP/release.jks` 且 `if: always()` 清理。之后再：`versionName` 必须等于标签（防止发了 v1.2 但包里还是 1.1）、生成 `app.apk.sha256` 一并上传、**按目标标签检出源码**并核对 HEAD 与 `refs/tags/<tag>` 的 SHA 一致（避免在同版本号的分支上构建出"看起来合法"的包）。所有第三方 actions 固定到 40 位 commit SHA，Pester 锁版本（2026-12 加固）。

## 加用例

- 解析类 bug：把出错的那段 `-dump` 输出存成 `tests/fixtures/xxx.txt`，在 `run.sh` 里加一条 `eq`
- 逻辑类 bug：先在 `Common.ps1` 里找到对应纯函数，在 `Common.Tests.ps1` 补 `It`
- Java 纯函数：能把逻辑从 Activity/Service 摘出来的就摘到 `Reading` / `PosFile`（不 import `android.*`），在 `tests/java/src/.../Tests.java` 加一条 `eq`；摘不动说明它依赖 Android 对象，属于真机冒烟的范畴
- 设备状态类：能被字符串驱动的解析放 `Common.ps1`（如 `ConvertFrom-OverlayState`），在 Pester 里覆盖；只有真机才有的状态迁移写进 `verify-device.ps1`，不要塞进 `run-tests.ps1`——那会让没有设备的人一跑就红
- 不要在测试里连真机：需要设备状态的场景，一律构造字符串输入
