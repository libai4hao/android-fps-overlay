# 变更记录

只记面向使用者的变化。实现细节看 `git log`，踩坑过程看 `docs/troubleshooting.md`。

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

- **对局中不再被 `am start` 抢焦点**：旧版守卫在"浮层进程不见了 / 被系统冻住"时用 `am start --ez silent true` 拉起 App。即便带 silent，Activity 也会被推到前台——对局中屏幕上闪一下选择器，部分 ROM 还会因此抖一下。现在新增 `WakeReceiver`，manifest 上挂 `android:permission="android.permission.DUMP"`（signature|privileged，只有 shell/root 持有），**冻结**时改发显式广播 `am broadcast -n <pkg>/.WakeReceiver -a com.doubao.fpsoverlay.WAKE` 把前台服务唤醒，不抢焦点；广播没能解开冻结才退回 `am start`。**进程不存在**时仍用 `am start`：真机实测（PKG110 / Android 17）从广播里 `startForegroundService` 会被后台启动限制直接拒（`ForegroundServiceStartNotAllowedException`），进程起来了服务却不跑，而 `pidof` 非空会让判活误以为已恢复。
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
