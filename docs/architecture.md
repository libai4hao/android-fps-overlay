# 原理说明

## 1. 为什么难：无 root 拿不到帧统计

安卓上能反映"每秒多少帧"的数据源不多，逐个排除过：

| 数据源 | 结果 |
| --- | --- |
| 应用内自带 FPS 显示 | 需要改游戏，或只有自家引擎的调试菜单 |
| `dumpsys gfxinfo <pkg>` | Android 12+ 只保留最近 3 帧的耗时，做不了速率统计 |
| `dumpsys SurfaceFlinger --latency <layer>` | 新版本只剩一行 `16666666`，已废弃 |
| `dumpsys SurfaceFlinger --timestats` | **可用**：每层有 `totalFrames`、`averageFPS`、直方图 |
| `/sys/kernel/fpsgo` 等厂商节点 | 需要 root，且机型差异大 |

`--timestats` 是唯一同时满足"普通 shell 可读 + 有累计帧数"的接口，所以整套方案围绕它构建。

## 2. 采样算法

`timestats -dump` 输出的是**累计值**，速率必须差分：

```
fps = (totalFrames_now - totalFrames_prev) / (t_now - t_prev)
```

两个坑：

1. **时间精度**。`date +%s` 只有秒级，抖动 ±0.5 秒，会把 120fps 算成 141fps。改用 `/proc/uptime`（10ms 精度）转毫秒。1.8.2 性能项起用 shell 内建 `read` 直接读（不再每拍 3 次 fork awk），结果放全局 `ms_now` 供调用方复用：
   ```sh
   now_ms() {
     read -r _up _ < /proc/uptime
     # 取整数秒 + 小数补/截到 3 位，写进全局 ms_now；调用方 `now_ms; now=$ms_now`
   }
   ```
   1.8.14 修正 32 位溢出：Android 的 mksh 整数算术只有 32 位（有符号，上限 2147483647），旧实现算 `开机秒数 * 1000` 在开机 2147484 秒（约 24.85 天）后溢出成负数——主循环里 `[ "$prevt" -gt 0 ]` 恒假，读数一行都写不出来，约 49.7 天回绕后暂时恢复、之后周期性复发。现在 `ms_now` 是相对基点（启动或最近一次换基点）的毫秒（从 10000 起算，0 留给未初始化哨兵）；`timestats_select.awk` 的 `__end` 绝对毫秒由 `abs_ms_to_rel()` 拆字符串换算到同一基点；CSV 的 `mono_ms` 由 `now_ms` 字符串拼接出绝对毫秒（`mono_str`，不进算术），值不变。连续运行到 `REBASE_MS`（1e9 ms ≈ 11.57 天，32 位上限的一半）时，空闲分支原地换基点（`clock_rebase()`，写一条「空闲期时钟换基点」日志）——只要每 11.5 天内有过离开游戏的空闲拍就碰不到 32 位上限；一直停在游戏前台超过约 24.8 天才仍会溢出。
   1.8.15 墙钟减负：每拍一次 `date` fork（真机实测约 28ms/次）去掉。mksh 有内建 `$EPOCHREALTIME`（形如 `1798023573.789928`，实测 0.03ms，不 fork），`wall_now()` 每 60 秒才用一次 `date '+%s %H:%M:%S %Y%m%d'` 校准（拿本地时区偏移、日期，并记下校准时的相对 uptime 毫秒）；中间各拍用内建 epoch 秒 + 校准偏移算 `HH:MM:SS`、沿用校准时的 `YYYYMMDD`。跨本地日（`(epoch+偏移)/86400` 变了）、墙钟跳变（与校准值差 <0 或 >120 秒）、或已到 60 秒校准点时提前重校；校准失败沿用上一拍的值（不把空串写进 CSV），下一拍再试。没有 `EPOCHREALTIME` 的 shell（dash 等）照旧每拍一次 `date` 走原路径；测试模拟时钟仍是假的 `date`，因此 `sim_setup` 那一套行为不变。
2. **计数器冻结**。`timestats` 的累计值在某些 ROM 上会停更（观察到 `totalFrames` 卡住不动，差分恒为 0，表现为浮层一直显示 `0`）。对策是检测到"连续 3 秒零帧"时做一次 `--timestats -clear` 重建基线（早期版本是无条件每 110 秒清一次，每次会丢 3–4 秒样本，已去掉）。零帧先要排除"已经离开游戏"这一类——那种冻结不该触发重建，见第 5 节。

除此之外还做了两道校验：

- 采样间隔 `dt` 必须落在 400ms–4000ms，否则丢弃（dumpsys 卡顿时不写脏数据）
- 结果超过 180fps 直接丢弃（只可能是采样抖动）；读数高于**本窗口内有新增帧的最高刷新率桶**时钳到该刷新率（不是直接拿 `displayRefreshRate` 字段：同一图层会按刷新率拆块，帧数不涨的高刷块说明这段时间其实跑在低刷上；该字段缺失时记 0，等于不钳制）；低于 5fps 不丢，记为 `stall` 并计入导出汇总

解析与直方图统计都收在两个 awk 里：`scripts/timestats_select.awk` 解析快照、选活跃图层（1.8.7-B 合并了原 `timestats.awk` + `select_layer.awk`），1.8.16 起还在同一次调用里用窗口算 P95/卡顿帧并裁剪窗口（原 `scripts/hist_stats.awk`，单独起第二个 awk 每拍约 25ms 里约 22ms 只是进程启动）；速率与钳制由 `fpsd.sh` 的 `calc_fps_delta` 内联计算（原 `fps_delta.awk`），`fpsd.sh` 负责调度与落盘。拆开的原因不只是好读：awk 文件可以用真实快照在电脑上直接跑单测，不需要手机（见 [testing.md](testing.md)）。

## 3. 图层匹配

一个游戏的窗口通常有两层：

```
SurfaceView[pkg/Activity](BLAST)#123456   <- 真正出帧的层
pkg/Activity#123457                        <- 窗口层，只在 UI 变化时出帧
```

必须匹配带 `SurfaceView` 的那层，否则拿到的是窗口层的零星帧。同时 `#id` 每次启动会变，所以匹配用包名 + `SurfaceView` 关键字，不用固定 id。

包名按边界匹配（`pkg` 后面紧跟 `/` 或 `]`，前面不能是标识符字符）：子串匹配会让 `com.example.game` 命中 `com.example.game.beta`，同机装了相似包名的应用时就会采到别人家的 SurfaceView。前台判断用同一套边界规则。

同一时刻可能有**多个**匹配的 SurfaceView：Activity 重建后旧实例可能还留在 dump 里、分屏、或者 ROM 干脆保留已销毁图层的累计统计。这时不能按"累计帧数最多"挑：

```
图层            累计帧数   这一秒
旧 SurfaceView   50000     0        <- 已经不出帧
新 SurfaceView     180     120      <- 当前真正在出帧
```

按总量挑会一直锁死在旧图层上，读到 0 然后触发重建基线，来回抖。所以 `timestats_select.awk` 把每个图层的计数抠出来（写成下一拍的快照），同时拿上一拍的快照比**帧差**再选：

1. 帧差 > 0 的优先（这一秒还在长）
2. 上一拍没有的（新图层）次之：基线待建，这一拍只记基线不出读数
3. 帧差为 0 的最后
4. 同档再比帧差、累计帧数，最后回退到上次选中的图层，避免两拍之间来回跳

换图层不需要重建基线：`timestats_select.awk` 把**所选这一层**在上一拍的分桶一并给出来（第 7 列），`fpsd.sh` 拿它当差分的起点，所以切层那一拍照样有读数。只有这一拍才冒出来的图层（Activity 重建出的新实例、计数器刚被 `-clear`）才没有基线，那一拍只记基线。退到后台、`-clear` 之后、以及整份快照拿不到时，基线整体清掉。

这条"按图层各取基线"的做法是后补的：早期版本要求"这一拍选中的图层 == 上一拍选中的图层"才做差分，两个 SurfaceView 都在出帧、增量又接近时，选层会在两拍之间来回跳，最坏每两拍才有一个样本。

这套逻辑是否必要取决于 ROM：如果 `-clear` 之后旧图层会从 dump 里消失，多图层只是理论问题；如果 ROM 保留旧统计，这就是读数停住的直接原因。两种都要在目标机上验证。

## 4. 数据怎么送到 App

App 不能执行 `dumpsys`（需要 `android.permission.DUMP`，属系统签名权限），所以采集必须在 `adb shell`（uid 2000）里跑。

传递方式排除了几种方案：

| 方案 | 结论 |
| --- | --- |
| App 直接 `Runtime.exec("dumpsys ...")` | 权限拒绝 |
| localhost socket | 可行但多一层进程和端口，收益不大 |
| 只写 App 的 external files 目录 | `/sdcard/Android/data/<pkg>/files/` shell 可写、App 名义上可读；真机上文件属主是 shell（0660），部分 ROM 的 FUSE/SELinux 会把 App 挡在外面 |
| 写 `/data/local/tmp/fps.txt` | 0644，App 可读（实测可行），`shell` 与 `adb shell` 都能写 |

所以**两份都写**：external files（历史路径，`export-logs` 与 CSV 同目录，便于对照）与 `/data/local/tmp/fps.txt`。两份都从这一拍刚生成的临时文件发布，各自判成功，一份失败不影响另一份；失败的路径和时刻写进 `fpsd.log`（`publish failed`）。

**external 那份必须给 other 读权限**（`files/fps.txt` 664、`history/` 2775、`history/*.csv` 664）。脚本是 shell（uid 2000），App 是独立的 uid，而在 ColorOS / Android 17 上 `/sdcard/Android/data` 走的是 unix 权限而不是包名白名单：目录 2770、文件 660 时 App 进不去 `history/`、也读不了 CSV，历史页会一直显示"这段时间还没有历史数据"，而浮层因为有 `/data/local/tmp/fps.txt`（644）照常出数——2026-12-12 在 1.7.3 上就是这么表现，查了很久才定位到权限。新建的文件在 `csv_ensure` 里 chmod，存量的在 daemon 启动时 chmod 一次。

两者之间不能互相复制：早期实现是"先替换 external，再把它 `cat` 到备用文件"，external 替换失败时复制过去的是上一轮的内容，还顺带刷新了 mtime——App 按新鲜度挑文件，于是把旧读数当成这一秒的读数一直显示。

协议是一行 `"<fps> <hz> <帧间隔P95> <卡顿%> <温度℃> <温度来源>"`（1.6.0 起五列、1.7.7 起六列；P95 还没算出来时第三列是 `-`，卡顿占比与温度取不到时也是 `-`，老版本采集脚本只有前三列），游戏不在前台时写 `"-- 0"`。退出游戏之后空闲分支继续跑：游戏进程存在但在后台时 2 秒一拍，进程不存在时放慢到 5 秒一拍（`/proc` 回退路径保持 10 秒）；`-- 0` **只在这次退出时写一次**（`idle_published` 标记，回到游戏时复位）：内容不变，重复 `cp/chmod/mv` 只是白刷 mtime，而 App 读到 `--` 就隐藏，慢半拍看不出差别。基线（`SNAP` / `HIST` / `prevt` 等）也只在离开游戏的首拍清一次（1.8.13；此前空闲期每拍都会 fork 一次 `rm`）。

第 4 列是这一秒的卡顿帧（`timestats_select.awk` 随本拍直方图一起算的直方图差）÷ 这一秒新增帧数，是"这一秒"的口径；第 3 列是 10 秒窗口的分布，两者刻意不混。卡顿帧的阈值取"这一秒自己的加权中位数 × 1.5"（1.7.9 起），换 60/120Hz 的那一秒不会被整秒判成卡顿。第 5 列按 `battery` → `mtktsbattery` → `battery_therm` → `*batt*` → `dumpsys battery` 的顺序认电池温度，全都没有才退 SoC / CPU 节点（精确名优先，其次名字里带 `soc` / `cpu` 的，如 `cpu-0-0-0`），并把这个来源写进第 6 列（`BAT` / `SOC` / `CPU`）——没有来源标签时，浮层会把 SoC 的 45℃ 写成电池温度。皮肤温度 `skin-msm-therm` 不认。内核 thermal 的 `temp` 一律按**毫摄氏度**解释（`battery` 给 `27900` → 27℃，`8500` → 8℃），÷1000 后只认 1–120℃，读不到写 `-`。

这里刻意**不再按量级猜单位**。旧版为了兼容"百分之一度"的节点（把 `vbat` 的 4185 mV 误当成温度），在 `1000 ≤ v < 10000` 时按 ÷100 处理，结果电池真实温度 1–12℃（raw 1000–12000 的毫摄氏度）全部放大 10 倍——冬天、空调房、室外导航会整屏 50–120℃ 假高温。白名单里的节点本来就是 milli-degree，`4185 mV` 那种值根本不在白名单里，没有为它猜单位的必要；越界就写 `-`，宁可不说也不说错。

白名单与 `*batt*` 兜底都没命中时（部分精简 ROM 连 `battery` 类型都没有），退到 `dumpsys battery` 的 `temperature`（Android 官方 0.1℃ 口径，`279` → 27℃）；它也读不到或给 0 时，才看扫到的 SoC / CPU 节点并标来源（`SOC` / `CPU`）；连那些都没有才写 `-`。几条路径都用向下取整，同一个温度不会因为走哪条给出两个数。温度是慢变量，游戏内 5 拍读一次；空闲期不读（无电池节点 ROM 不再每 10 秒走一次 `dumpsys battery` 兜底），进入/切回游戏时计数归零、首拍立即重读（1.8.13），不会先显示上一局的旧温度。

App 读线程活跃时约每 1 秒读一次（1.8.7 起，与采集脚本 1 秒一拍对齐；1.8.2–1.8.6 为 500ms；1.8.21 起改 `Reading.alignedIntervalMs` 按本次读到的文件年龄对齐到下一份写出后约 150ms，实际睡眠 151–1150ms），空闲（读数为 `--`、过期或无读数文件）时退避到 2 秒一轮（与采集脚本闲置分支同拍；`overlay.state` 心跳每 10 秒写一次，`attached` / `pos` / `retry` 变化时立即写、不等心跳），**按更新时间挑新鲜的那份**：

- 两个候选按 `lastModified` 从新到旧排，最新的一份超过 6 秒没更新就直接判过期、隐藏浮层
- 新鲜的里读到 `--` 就隐藏，不拿另一份的旧数字顶上
- 一份读不到（权限 / 空文件 / 半截写入）就试下一份；只有两份都过期才隐藏

早期版本只判 `/data/local/tmp/fps.txt`「存在且可读」，镜像写失败时那份会停在旧内容，external files 明明在更新，浮层却按过期隐藏。现在按新鲜度选，并在 logcat 里打实际读的路径。

这些读（含 `pos.txt`）都在**专属读线程**里做，主线程只消费读线程产出的样本：每份样本带产出时刻、来源路径、新鲜度和 fps（或隐藏原因），内容没变就不碰视图。`/sdcard` 走 FUSE，单次 `open` 卡上几百毫秒是常态，读放在主线程时 `tick` 会一起停摆——浮层定在最后一帧，日志也断，任务还会排队堆积。挪走之后读线程卡住只表现为「样本变旧」：超过 6 秒没新样本，主线程按过期隐藏浮层，读线程恢复后自动重新显示。`pos.txt` 读到 `off` 或 `stopSelf()` 都会让读线程退出。1.8.2 性能项起，读线程在空闲（`fps < 0`）时把轮询间隔从 500ms 退避到 2000ms（`Reading.readIntervalMs`），桌面待机不再每秒做 8 次 FUSE stat/open；从桌面切回游戏最多多等约 2 秒出数。1.8.7 性能项进一步把活跃轮询从 500ms 放宽到 1000ms（每拍要读 `pos.txt` / `mode.txt` / 两份候选 mtime / 最新 `fps.txt`，500ms 是数据更新频率的两倍）；1.8.21 起活跃时不再固定睡 1000ms，而是用本次样本的 `age` 对齐到"下一份读数写出后约 150ms"（`alignedIntervalMs`：`1150 - age % 1000`，范围 151–1150ms，平均仍 1 秒一读），把显示延迟从 0–1 秒摆动收敛到约 150ms，也避免脚本周期略大于 1000ms 时连续两次读到同一份文件漏掉一拍；2 秒档下两次读出同样锁到各自写出后 150ms（每份文件仍读两次），空闲与 `age < 0`（时钟回拨）退回固定间隔。改为**样本驱动刷新**：读线程读到新的一拍（读数文件 `stamp`/mtime 变化）或展示字段变化时立即 `h.post(applyNow)` 唤醒主线程，读数上屏延迟仍约 1 拍；空闲原因里的 `age` 文案变化不算新事件（`OverlaySample.isNewerThan`），空闲期不重复唤醒。主线程 `tick` 同步放宽到 1 秒（`TICK_MS`），只做 6 秒过期检查、窗口几何退避重试与心跳日志（每 60 秒一条），不再承担拉取样本的职责。设置页 `refresh()` 的同类读（`pos.txt` / `collect.txt` / `mode.txt` / `overlay.state` / `fpsd.beat` / `fpsd.ver` / 历史目录列表）也整套挪到后台线程采集（`gather()`），主线程只按快照渲染，旧一轮结果用 `refreshSeq` 丢弃。

## 5. 前台判断

首选是**不调 dumpsys**：`pidof <pkg>` 拿到游戏主进程，读 `/proc/<pid>/oom_score_adj`，`0` 就是前台 TOP（负值属于系统进程，同样算前台）。一次文件读，不碰 ActivityManager / WindowManager 的锁。2026-12-10 真机（PKG110 / Android 17）实测：对局中游戏进程 `0`，后台的 `com.tencent.mm` `455`，判据分得开。

拿不到 pid 或读不到 adj（ROM 限制 `/proc`、`pidof` 不可用）时才回退 `dumpsys activity activities`，每 10 秒只 dump 一次，交给 `scripts/top_activity.awk` 取前台行：先找 `topResumedActivity`，没有（或为 `null`）才依次退回 `mResumedActivity:` / `ResumedActivity:` 等写法；**连一条 resumed 行都没有**的 dump（少数精简 / 魔改 ROM 会裁掉它们）最后才退回 `mCurrentFocus` / `mFocusedApp`。命中目标包名才开始采样，这样游戏退出后浮层自动变成 `--`，也不会在桌面上空转 dumpsys 浪费电。

`pidof` 能用却**一个 pid 都没给**时，直接判"不在游戏"、不再 dump（1.7.9 起）：那已经确定进程没起，回退只是白花一次 AM/WM 锁。以前这条会落到 `dumpsys activity`，于是游戏没开的整段时间也每 10 秒 dump 一次，与上面"不在桌面空转"相反。只有"查到进程、但读不到 `oom_score_adj`"才回退 dumpsys。

焦点字段为什么排在最后一档：输入法、权限对话框、系统弹窗都会抢走窗口焦点，而游戏进程此时仍是 resumed。拿它抢优先级，弹一个系统对话框就会让浮层误判"游戏退到后台"；只在没有 resumed 行时兜底，才是它的唯一用处。

回退路径里不用 `grep -m1` 的原因：有的 ROM 会同时输出多个相关字段、还按 Display 分段各来一份，取"第一个匹配"可能正好是别的 Display 的 resumed 行，前台判断就翻了。优先级写死之后，多种排列顺序都有 fixture 覆盖。

频率是压出来的：`dumpsys activity` 要拿 ActivityManager / WindowManager 的锁，3 秒一次（还带一次补偿调用）在 120fps 游戏里会变成肉眼可见的周期性卡顿。回退路径保持 10 秒一次、只 dump 一次；主路径（读 adj）对局中随 10 秒复检节拍走，代价只是一次 `pidof` + 一次 `read`。1.8.7-C 起空闲期（`fg=0`）若确认 `/proc` 快路径可用（`PIDOF_OK=1` 且读到过数字型 `oom_score_adj`；游戏还没启动时读自身 `/proc/self/oom_score_adj` 来确认，所以从启动空闲期起就生效），探测周期从 10 秒降到 2 秒；1.8.13 起游戏进程都不存在（`pidof` 查不到目标包）时进一步放慢到 5 秒，进程存在但不在前台仍为 2 秒，把再次进入游戏的首个读数从最坏约 12 秒压到约 5–6 秒；走 `dumpsys activity` 回退时保持 10 秒，不增加 AM/WM 锁开销。

唯一的例外是"读到零帧"这一拍：计数器冻结和真的卡住，数值上完全一样，只问前台分得开。退出游戏后 `TimeStats` 仍保留该图层的累计计数，帧差一直是 0，如果不问，退到桌面后的几秒会被记成 `0` + `stall`（浮层先红一下 0，CSV 多出几行假记录，还会进导出汇总）。所以 `note` 为 `stall` 时补探一次前台，确认不在目标包里就切到"不在游戏"状态、这一拍不记，下一拍走正常的 `--` 分支。

唯一要留意的是阈值：实测同一个 App 的 adj 会随可见性变化（浮层自己 `50` → `200`），所以判据取 `<= 0` 而不是"等于 0 或 50"。如果对局中读数偶尔闪成 `--`，先在设备上确认游戏进程的 adj 是否真的离开了 0（`dumpsys activity` 若仍认定它是 top，那说明这台 ROM 的 TOP 也有非 0 的 adj，需要把这个阈值放宽并回退到 dumpsys 交叉判断）。

补探是限流的：每段 `stall` 的第一拍一定探，之后 2 秒一次。真卡顿时整秒一次 `dumpsys activity` 会把锁占得更死、反而加重卡顿，而退到桌面这种情形第一拍就能问出来。探针本身失败（限流 / 超时 / 空输出）时维持上一次判断、照原样记录这一拍 —— 宁可留一条可能是真的 `stall`，也不因为拿不到输出就把状态翻成"不在游戏"。

**TimeStats 生命周期（1.8.7-C，1.8.9 补状态记账）**：启动不再无条件 `-enable`，没进过游戏时 TimeStats 保持关闭；只在确认进入游戏、A→B 切换、或首轮前台探测失败回退（`fg=-1→1`）时调用 `stats_enable`（`-enable` + `-clear`）。1.8.9 起按 `dumpsys` 返回码分开记状态，不再"命令发出去了就算成功"：`ts_enable_ok`（`-enable` 返回 0）、`ts_clear_ok`（`-clear` 返回 0）、`ts_ready = ts_enable_ok`（统计确认已开启、可用于计算；只作观察，不拦截采样）、`ts_owned`（持有状态，**只增不减**：某次 `-enable` 返回 0 置 1，再次 `stats_enable` 时 `-enable` 失败不清零——此前已开着还没关掉，不能当作"没改变系统状态"，只有 `stats_disable` 成功才归零；离开/cleanup 才由本进程负责 `-disable`）。部分失败时写一条 `TimeStats 部分失败：-enable rc=… -clear rc=…`；`-enable` 失败时进入日志写"TimeStats 未就绪"，nolayer 30 拍回退重试（`ts_reenable`）也检查返回码，成功同样记持有并补归属标记。`stats_disable` 成功才把 `ts_owned` 等状态归零并返回 0，失败返回 1 且保留 `ts_owned`：离开时记日志、由 `cleanup()` 或下次进入再收尾，`collect=off` 与 `cleanup()` 同样按返回码处理。

**TimeStats 是系统级共享资源**：`ts_owned` 与 `fpsd.pid` 租约只说明本采集进程自己的生命周期，**不是独占锁**，不能证明没有别的工具在同时使用；别的 FPS 监控工具同时运行时，本脚本的 `-clear` / `-disable` 仍可能影响它们，反之亦然。产品说明与排障文档都按"共享资源、可能互相影响"来写，不宣称独占。

**TimeStats 残留清理（1.8.15）**：进程被 `kill -9` 或系统直接杀掉时 `cleanup()` 跑不到，统计会一直开着留在系统里（那之后 SurfaceFlinger 每帧都在记，直接影响日常使用）。现在加了一个归属标记 `/data/local/tmp/fpsd.ts_owned`：`stats_enable` 或 `ts_reenable` 成功（`ts_owned=1`）时创建（每次 `stats_enable` 后只要仍持有就确保标记在），`stats_disable` 成功时删除（`cleanup()` 走的也是它）；启动时（单实例自检通过、写完 pid 文件之后）若发现标记还在，说明上次没收到尾，先补一次 `dumpsys SurfaceFlinger --timestats -disable`：成功则删标记并写日志「发现上次残留的 TimeStats 归属标记，已补 -disable 并清理标记」，失败则保留标记等下次启动再试。标记只表示"本工具开过且没收尾"，同样不是独占锁（设备重启后标记可能残留，补一次 `-disable` 无害）。

离开游戏只 `-disable` 一次（AOSP 的 `disable` 不清累计计数）；不在这里 `-clear`：无法确认机器上没有别的工具共用 TimeStats，清零留到下次进入再做。`need_clear` 只做 `-clear`（此刻统计由本进程持有且已开启），`-clear` 失败也照样重置基线（下一拍按累计值重建，不会产生负差分）并写日志。`cleanup()` 只在仍持有统计**且** `fpsd.pid` 仍指向本进程时才 `-disable`，防止接管场景里旧进程收到 TERM 误关新进程刚开启的统计。

同样的问题也出现在**切屏**上（对局中切出去回个消息再切回来）：切开那段时间脚本不采样，切回来的第一份读数帧差跨了整个离开时间，算出来必然是假的低帧率与大卡顿。所以切走那一刻补一条 `leave`（只标记时刻与包名），切回后的第一份读数 `note` 记 `resume`、`interval_p95` 写 `-`、`jank` 留空，统计卡顿率时按 note 把这一拍排除（1.7.3 起）。前台探针每 10 秒才 dump 一次，**短切屏可能整段落在两次探针之间**（探不到 `leave`），所以任何间隔超过 `RESUME_MS`（1 秒档 3 秒、2 秒档 5 秒）的读数也按 `resume` 处理（1.7.5 起，`stall` 除外——那是"在前台却不出帧"的真凭据）。两处合起来，`stall` 只剩"确实在游戏前台却不出帧"这一种来源。

**换游戏**是另一条边界，和切屏不是一回事：`TARGET_PKG` 写了多个包、A 玩着直接切到 B 时，前台判断一直报"在游戏里"，`leave` / `exit_game` 都不会出现，帧差却已经换了一条累计曲线（另一款游戏的 SurfaceView 是另一个图层）。1.7.7 起采集侧用 `cur_pkg` 记"这一局采的是谁"，发现变了就写一条 `switch`、清差分基线与 TimeStats、按 10 秒节拍的下一次复检重新起基线；历史侧同时按 `switch` 与 `pkg` 列变化切局——**两层各管一半**：标记给出准确的边界时刻，`pkg` 变化兜住"标记没写出来、包名列晚几拍才变"的情况（探针 10 秒一拍，最长会滞后 3 拍左右；换图层时会主动把复检提前到下一拍）。

## 6. 悬浮窗

```java
type = TYPE_APPLICATION_OVERLAY;       // Android 8+ 唯一允许的第三方悬浮层
flags = NOT_FOCUSABLE                   // 不抢输入焦点
      | NOT_TOUCHABLE                   // 不拦截任何触摸，游戏照常操作
      | LAYOUT_IN_SCREEN | LAYOUT_NO_LIMITS;  // 可以贴到屏幕最边缘
alpha = 0.8f;
layoutInDisplayCutoutMode = SHORT_EDGES; // API 28+：允许延伸到短边刘海/挖孔区域
```

`layoutInDisplayCutoutMode = SHORT_EDGES`（1.8.2 加）是为了横屏游戏：不设时部分 ROM 会把悬浮窗从刘海一侧整体挤开，`top_left` 贴不到屏幕真实左上角。目标机（PKG110，居中打孔）横屏时挖孔在短边中间，不挡左上角读数；左刘海机型则让浮层能按用户选择贴住左上角，是否被刘海遮住由用户换位置规避。minSdk 26，API 26–27 没有这个字段，用版本判断跳过。

位置与紧凑/展开由纯状态类 `OverlayLayout` 统一管理（不 import `android.*`，单测在 `tests/java`）：位置仍用 `gravity + offset` 表达（左上/右上/左下/右下/顶部居中/右侧居中），但每次改变都先把期望几何（`gravity`、`x/y`、紧凑/展开）写进 `LayoutParams` 与 `View` 外观，再只走一次 `syncWindowLayout()` → `updateViewLayout`，不重建窗口。成功标记已同步，同状态样本不再重复调用；失败保留期望几何（不丢新位置），按 500ms 起翻倍、封顶 4s 的退避由 1s 健康 tick 的 `ensureWindowSynced()` 重试直到生效（退避值本身仍是 500ms 起，实际重试粒度是 1 秒；1.8.4 外审复核：旧实现位置失败后 `curPos` 已变，后续同位置样本被相等判断挡掉，窗口会停在旧位置）。

位置有两条来源：菜单里点选时走**显式命令**（`onStartCommand` 的 `pos` extra），读线程（活跃 1 秒 / 空闲 2 秒）读 `pos.txt` 只是兜底。两者会撞车：命令生效之后，主线程可能才消费到"命令之前读出来的"那份样本，里面的 `pos` 是旧值，`usePos` 会照它 `updateViewLayout` 把刚设好的位置切回去（真机上就是"点了右下角，一秒后自己跳回左上角"）。所以命令到达时记下 `cmdAt`，主线程丢掉比它更早产出的样本——只丢那一份，下一份读到的就是新值。

显示形态刻意做小：11sp 数字 + 下面一行 9sp 的明细，4dp 圆角、半透明底。1.8.8 起标准 / 图表档在主行帧率右侧标当拍刷新率（如 `118 120Hz`），极简档保持只有帧率数字；`hz` 无效（`<=0`）时只显示数字，不拼 `0Hz`。主行与第二行文案由纯函数 `Reading.mainText` / `Reading.metaText` 生成，Service 只负责 `setText`；1.8.13 起 `OverlayService` 的 `setTextIfChanged` 在两行文本与当前内容相同时跳过 `setText`（配合原有的 `sameAs` 早退：只有卡顿/温度字段变化时不再重设未变的主行，极简档同样受益；meta 真变或图表档推点仍重绘）。

第二行是"能算出哪项显示哪项"：帧间隔 P95（`帧P95 16.0ms`，取自 `interval_p95`）、这一秒的卡顿占比（`卡1.2%`）、温度（`电池41℃`；采集侧退到 SoC / CPU 节点时是 `SoC45℃` / `CPU45℃`），用 ` · ` 连接，三项都没有就整行收起。P95 只在 10 秒窗口算得出时出现——用 `1000/fps` 冒充会把平均值当分布，卡顿被抹平；卡顿占比同理，`-` 表示取不到，`0.0` 才是"这一秒确实没卡"。

1.7.0 起显示形态分三档：**极简**（默认，只有一个帧率数字）、**标准**（主行帧率 + 当拍刷新率，第二行帧P95 / 卡顿 / 温度）、**图表**（标准 + 一条 140×36dp 的折线，`FrameSparklineView`，纯 Canvas，最近 40 拍，按段着色 ≥90% 目标刷新率绿 / ≥70% 琥珀 / 其余红，顶部虚线是目标刷新率）。折线的着色基准逐点存（1.7.1 起）：对局中系统把屏幕切到 60Hz 的那几拍按 60 算，不会被误涂成红色，切回来之后旧点的颜色也不跟着变；相邻两点间隔超过 5 秒（`CHART_GAP_MS`，1 秒档容忍漏 4 拍、2 秒档容忍漏 1 拍）视为换了局（退出游戏再进来），先清空再画，避免上一局的尾巴和这一局接成一条线。

第二行三项都带前缀（`帧P95 16.7ms`、`卡0.0%`），因为浮层离游戏 HUD 很近：单写 `16.7ms` 会被当成网络延时——两者量级接近、都在两位数，这是 1.6.x 收到过的真实误读；1.8.8 把前缀从 `帧` 改成 `帧P95`，进一步说明这是帧间隔 P95 而不是网络延时。帧间隔 P95 是"这段时间 95% 的帧间隔不超过多少 ms"，与网络无关。

开关不挂在浮层手势上——窗口带 `FLAG_NOT_TOUCHABLE`，改成可点就会吃掉悬浮窗区域的游戏触摸，而"不拦截触摸"是硬约束。所以显示形态走 `files/mode.txt`（`minimal` / `standard` / `chart`，1.6.x 的 `compact` 折成 `standard`），由设置页写，读线程和 `pos.txt` 用同一条通路取，不新增命令通道。

**隐藏浮层和停止采集是两个开关**（1.7.9 起分家，以前只有 `pos.txt`，点「关闭浮层」之后采集照旧每秒 dump、每秒写两份 CSV，手机上再没有别的出口）：

| 文件 | 值 | 效果 |
| --- | --- | --- |
| `files/pos.txt` | `off` | 只隐藏浮层：读线程退出、guard 不再拉起窗口；采集与 CSV 照常 |
| `files/collect.txt` | `off` | 真停：`fpsd.sh` 下一次看开关时（≤5 秒）先写一次 `-- 0`、清掉基线、`SurfaceFlinger --timestats -disable`、退出；guard 读到 `off` 也不再拉起采集 |

`collect.txt` 不存在或不是 `off` 都按"照常采集"处理，所以老部署不用补文件。改回采集：设置页点「恢复采集」写 `on`，guard 下一轮（≤20 秒）拉起 `fpsd.sh`；`ShizukuBridge` 启动采集时也会先写一次 `on`。两个开关彼此独立：`pos=off` + `collect=on` 是"不显示但在记录"，`collect=off` 无论 `pos` 是什么都不采样。

## 7. 自愈

两块：

- `fpsd.sh` 每一拍先写一次采集心跳 `/data/local/tmp/fpsd.beat`（不经过发布链路，所以"写不出去"不会让心跳停）
- `fpsd_guard.sh` 每 20 秒检查一次：采集进程不在就 `setsid` 拉起；心跳超过 120 秒没更新才重启；浮层 App 进程不在 / 被冻结 / 服务失联（`overlay.state` 心跳过期）时直接 `am start-foreground-service -n <pkg>/.OverlayService`（1.8.4 起服务导出并挂 `DUMP` 权限，不经过 Activity、不抢焦点）；对局中绝不 `am start MainActivity`；服务未导出 / 权限拒绝特征且不在对局时，才退回 `am start -n <pkg>/.WakeActivity`（1.8.20+ 才有该入口，真正旧版 APK 需先升级）
- 采集进程用 `setsid` 启动，父进程挂到 init 下，`adb disconnect` 后继续运行

**`pidof` 不等于服务健康。** `OverlayService` 在 `addView` 一直失败时会走到"加不上浮层"这条路：**没有悬浮窗权限时不停服务**——原地每 30 秒重看一次权限（用户去设置页点开之后就自己挂上），否则 guard 见心跳消失就唤醒、起来又重试一轮，变成"每两分钟自停自起"，通知反复闪；只有"有权限却仍然加不上"才在重试到上限（约两分钟）后 `stopSelf()`：进程还在、Service 已经停了。guard 只看 `pidof` 就会认为"已恢复"，之后要么靠用户手动重开 App，要么一直没浮层。现在服务在读线程里每 10 秒往 `files/overlay.state` 写一行 `beat=<epoch秒> attached=<0|1> retry=<n> stopping=<0|1> pos=<位置|off>`（1.8.20 起由 2 秒放宽到 10 秒，`attached` / `pos` / `retry` 变化时立即再写一份；guard 阈值仍是 30 秒，留 3 个周期余量；先写 `.tmp` 再改名，guard 不会读到半截）。guard 的判定顺序是：

| 状态文件 | 判定 | 动作 |
| --- | --- | --- |
| 心跳 ≤ 30 秒 | 服务在跑 | 只处理冻结，其余不动 |
| 心跳 > 30 秒且 `stopping=1` | 用户点了关闭 | 不拉起 |
| 心跳 > 30 秒 | 服务失联 | 直接拉起前台服务；2 秒后心跳还没回来只记日志并按 120 秒退避，不 `am start` |
| 文件不存在 | 未知（老版本 App 不写） | 只记一条，不拉起 |

恢复还加了两道闸：悬浮窗权限被拒（`appops get … SYSTEM_ALERT_WINDOW` 读到 `deny`）时不拉起——拉起也只会两分钟后再自停；游戏不在前台（读数是 `--` 或过期）时也不拉起，等进游戏那一拍再恢复。两次恢复尝试之间至少间隔 120 秒。所有这些分支在对局中都只调用前台服务，不再把 Activity 推到前台。

判活的依据是心跳，不是某一个输出文件。旧版只盯 external files 的 `fps.txt`，而 App 读的是两份里 mtime 更新的那份（更早的版本只读 `/data/local/tmp`）：两份健康状况不一致时，会出现"App 读到过期读数、guard 认为一切正常"，或者反过来"采集好好的，只因为 external 写失败就被每 20 秒杀一次"。心跳同时解决这两种情况；发布失败只在日志里体现，不触发重启（重启也治不了权限或空间问题）。老设备上只更新了 guard、没重推 `fpsd.sh` 时没有心跳文件，会自动退回"看两份输出里较新的那份"。

**"读数是 `--`"的判定也必须和 App 同一条规则。** 旧版 `reading_active()` 固定先看 external、再看 `/data/local/tmp`，见到第一份新鲜且是 `--` 就直接判"游戏不在前台"；App 却是按 mtime 择优。两份文件内容不一致时，App 显示正常帧率、guard 认为游戏没开，被冻结的进程就永远等不到唤醒。现在两边都按 mtime 从新到旧取第一份"新鲜且非空"的读数，`--` 才算不在前台。

去重与重启前都先 `kill -CONT` 再 `kill`：被 `SIGSTOP` / 系统 freezer 挂住的进程收不到 `TERM`，不先放它跑一下就会一直留在进程表里，`pgrep | wc -l` 长期是 2，guard 会卡在去重分支不再判活（2026-12-10 真机遇到过）。判活也因此放在去重分支之外，不管这一轮有没有去重都要跑。

只发信号不算完，去重要**回读确认**。2026-12-10 真机上出现过 `TERM` 发出去没生效、guard 连续 7 拍都记"发现 2 个 fpsd"却始终两个进程并存，半小时里 CSV 写了 139 个重复时间戳。现在的做法是：发完 `TERM` 等 1 秒重新 `pgrep`，还有残留就记下 `pid(进程状态)`（`/proc/<pid>/stat` 第三列，`D`/`T` 一眼能看出是卡在 IO 还是被挂起），对保留实例以外的补 `kill -9`，再确认一次才落日志。`tools\keepalive.ps1` 的去重命令同一口径。

**保留哪一个不能按 pid 大小挑。** 旧实现用 `pgrep … | sort -u`（字符串排序）再取最后一行：`10000 9999` 排完最后一行是 `9999`，去重时正好杀错新进程；而 pid 本身会复用，"pid 最大"也不等于"后启动"。现在按 `/proc/<pid>/stat` 第 22 列（`starttime`）数值排序，取真正最后启动的那个；如果 `/data/local/tmp/fpsd.pid` 里的实例还活着、命令行对得上、心跳在 10 秒内，就优先保留它——它自己写的单实例指针比任何外部推断都可靠。设备端 guard 与 `tools\keepalive.ps1` 用同一套规则。

**"数到 2 个"不等于真有两个进程**。sh 跑管道时会 fork 一个 argv 与父进程完全相同的子进程（`$(printf … | awk …)` 这种），而 `fpsd.sh` 每拍都有一两个这样的管道：`pgrep -f '^sh /data/local/tmp/fpsd\.sh$'` 会间歇命中它们。真机实测 guard 每 6–7 分钟记一次"发现 2 个 fpsd（列表里只有一个 pid）"、每轮多睡 1 秒，`kill_dups` 再回读时又只剩一个。这类子 shell 恰好是"刚 fork 出来"的那个，按启动时间挑也会挑到它。所以所有"有几个采集进程"的判断都走 `list_daemons()`：候选里某个 pid 的父进程也在候选里，就说明它是子 shell，排除掉。`tools\keepalive.ps1` 用同一段逻辑（`probeAll` / `dedupeDaemon`，前者把采集与 guard 两个计数合成一条 adb shell）。

这条也回头解释了上面那次事故的日志：当时 7 连发的"发现 2 个 fpsd"里混着这种假象，不能只凭日志断言"确实有两个进程并存"；真重复要由心跳和 CSV 时间戳判定。

guard 自身也要少 fork：`overlay.state` 的字段读取 `state_field()` 旧版是 `tr ' ' '\n' | tr -d '\r' | sed -n 's/^key=//p' | head -n 1`，每调一次 4 个外部进程，一轮健康巡检最多调 4 次（`beat` / `stopping` / `attached` / `retry`），据静态清单占一轮约 18 个外部进程的 4 个。1.8.15 改成内建 `read` 读第一行 + 参数展开切词（`CR` 常量在 guard 启动时取一次），0 fork；行为不变（单行多字段、CRLF 去 `\r`、缺字段/空值/文件缺失输出空、重复键取第一个、通配符不展开）。

`tools\keepalive.ps1` 里的多行命令有个 Windows 专属坑：脚本文件是 CRLF，多行字符串原样发给 `adb shell` 时每行末尾都带 `\r`，设备端 `sh` 直接报 `syntax error: unexpected 'do\r'`。`Invoke-Dev` 见非零退出码返回 `$null`，看门狗把这当成"采集进程不存在"，于是每轮都重新拉起一个（新实例被单实例自检挡掉，但日志和进程表全乱），去重分支从来没真正执行过（2026-12-10 实跑发现）。现在 `Invoke-Dev` 发送前统一把 `\r\n` 换成 `\n`；探测结果也改成三态（`ConvertFrom-DaemonProbe`）：只有明确数到 0 才拉起，`$null` / 空输出 / 解析不了都是 Unknown，只记录原因、等下一轮。看门狗自己还加了一把文件锁，两个实例不会同时各拉起一份。

`fpsd.sh` 自己还有一道闸：启动时读 `/data/local/tmp/fpsd.pid`，里面的进程还活着且心跳在 10 秒内就说明它循环正常，新实例直接让位退出；心跳过期或进程已死才接管（先 `CONT` 再 `TERM`，最后 `KILL`）。这样即使 guard 慢半拍、或者部署命令和 guard 同时拉起，也不会长期两个进程并行写同一份 CSV。注意 `TERM` 必须显式 `exit`：设了 trap 之后信号只触发处理函数，脚本会继续跑，guard 就杀不掉了。

`pid` 会被系统复用，而 `/data/local/tmp/fpsd.pid` 能跨重启活下来：重启后同一个 pid 可能是 guard 自己，也可能是部署用的 adb shell。所以动手前先核对 `/proc/<pid>/cmdline` 是不是 `sh <本脚本>`；对不上就按过期残留处理——不杀、也不让位（否则心跳文件缺失时会被当成"已有实例"直接退出，一个采集进程都不剩），自己接管并把 pid 文件改写。

找采集进程用锚定匹配 `^sh /data/local/tmp/fpsd\.sh$`，不是 `sh /data/local/tmp/fpsd.sh` 这种宽匹配。宽匹配会命中任何命令行里带这串路径的进程——部署命令的 `setsid sh /data/local/tmp/fpsd.sh ...` 就在其中，guard 于是把正在部署的 shell 当成"多出来的采集进程"杀掉，部署脚本报 `adb 退出码 143`（2026-12-10 真机遇到过）。`tools\keepalive.ps1` 与 `start-mobile.ps1` 的自检同一口径：只认进程名为 `sh`、参数恰好是脚本路径的那个进程。

**浮层 App 的恢复路径（1.8.4 重做）。** 1.8.3 及以前的 guard 在进程缺失/冻结/服务失联时先发 `WakeReceiver` 广播，2 秒解不开就退回 `am start MainActivity --ez silent true`。真机日志显示每次进对局 5–20 秒就会因进程被 ROM 冻住触发一次回退：Activity 把整个 App 任务（历史页/设置页）拉到前台，游戏失焦，`fpsd.sh` 立刻记「已退出」并清 TimeStats，十几秒后再「进入」，一局被切碎并丢约 20 秒样本。现在改成两层：

- **App 侧防冻结**：`OverlayService` 无读数时不再把 `root` 设 `View.GONE`（真机 `mViewVisibility=0x8`、无 surface，等于"没有可见窗口"，ColorOS 会把前台服务也冻进 freezer）。现在始终保持窗口 `VISIBLE`，无读数时收成 1×1 透明、`FLAG_NOT_FOCUSABLE | FLAG_NOT_TOUCHABLE` 的可见占位（`setCompactWindow(true)`），有读数时恢复气泡尺寸/背景；位置与紧凑/展开共用 `OverlayLayout` + `syncWindowLayout()` 统一同步（失败按退避重试），`pos=off` 或服务停止时整个窗口移除。真机实测（PKG110 / Android 17）：亮屏状态下退到别的应用后 `cgroup.freeze` 持续为 `0`，心跳每 2 秒前进，历史页/游戏不会再因为等待第一拍读数被冻住。熄屏进入 Dozing 后系统仍会把它冻住（`cgroup.freeze=1`），点亮屏幕回到 Awake 时自动解冻为 `0`，所以不影响亮屏对局。
- **guard 侧无焦点拉起**：`OverlayService`（1.8.4 起）`exported=true` + `android:permission="android.permission.DUMP"`（signature|privileged，只有 shell/root 持有），guard 改用 `am start-foreground-service -n <pkg>/.OverlayService`。真机实测进程被 `am force-stop` 后也能直接拉起，不创建 Activity、`topResumedActivity` 不变；进程仍在但服务停止时同样幂等恢复。**但进程已经冻在 freezer（`cgroup.freeze=1`）时，ColorOS 会拒绝 startService**（`am` 打印 `Error: Not found; no service started.`），`am broadcast` 与 `am unfreeze` 也解不开——所以冻结分支仍每 120 秒试一次起服务（别的 ROM 可能有效）并记日志，**但无论成败都不在对局中 `am start`**；服务未导出 / 权限拒绝特征时的 `am start -n <pkg>/.WakeActivity` 回退只在游戏不在前台（读数 `--`）才允许走，且只在 1.8.20+ 的 APK 上存在（真正旧版 APK 需先升级）。对局数据优先于当场显示浮层。

## 7.5 免电脑启动（Shizuku，1.6.0）

默认链路是电脑端 `start-mobile.ps1` 经 adb push。装了 Shizuku 之后可以在手机上做同样的事：Shizuku 的进程跑在 shell（uid 2000）下，`dumpsys` 与 `setsid` 都能用，正好是采集需要的那点权限。

```
APK assets（构建时从 scripts/ 复制：2 个 .sh + 2 个 .awk）
  └─ App 经 Shizuku 的 stdin 管道逐个写入（1.8.2 起，不经 external files）：
       sh -c "cat > /data/local/tmp/<name>.new && chmod 755/644 … && mv -f … /data/local/tmp/<name>"
        └─ /data/local/tmp/fpsd_guard.sh（路径与电脑端部署完全一致）
```

三处取舍都是刻意的：

1. **不放 App 私有目录，也不经 external files 中转**。私有目录是 0700 + app uid，shell 连穿越都不行（真机 `ls -ld` 直接 Permission denied），SELinux 的 `app_data_file` 也不对 shell 域开放。1.8.0–1.8.1 走的是"先释放到 external files/scripts/、再由 shell `cp` 到 /data/local/tmp"：minSdk 26，在 Android 10 及以下任何持有存储权限的应用都能写别的应用的 `Android/data/<pkg>/`，在释放与 `cp` 之间换掉脚本就能借本 App 的 Shizuku 授权以 shell 身份执行代码。现在每个脚本由 App 直接把 assets 的字节写进 `newProcess` 的 stdin，远端 `cat` 落到 `/data/local/tmp/<name>.new`、设好权限再 `mv -f` 覆盖——字节从 assets 到目标不经过任何其他应用可写的目录，目标路径也不会出现写了一半的脚本。
2. **落到 `/data/local/tmp` 而不是改脚本里的路径**。`fpsd.sh` 的 `AWK_*` / `BEAT` / pid 文件都是绝对路径，`fpsd_guard.sh` 的 `DAEMON_RE` 锚定 `^sh /data/local/tmp/fpsd\.sh$` 做单实例自检；换目录要同时改两处，还会让电脑端部署与手机端部署互相看不见。写过去之后脚本一个字节都不用改。
3. **成功与否看心跳，不看退出码**。`sh -c "… &"` 永远返回 0。写入脚本的退出码只代表 `cat/chmod/mv` 成功；`ShizukuBridge.start()` 随后的启动命令先最多等 3 秒（15 × 0.2 秒）让旧 `fpsd` 退出，`pkill -9` 兜底后再花至多 1 秒确认它真的消失，然后起守护；起完守护后再轮询 `fpsd.beat` 的 mtime（最多 6 秒），拿不到就报"命令执行了但没心跳"。

**启动时要把旧采集进程一起收掉**（1.7.9 修）：以前只 `pkill` 旧 guard，`fpsd.sh` 还在跑，新 guard 见采集进程活着就不重启——于是脚本更新了却仍按老代码采样，界面还因为旧进程的心跳报"已启动"。现在两条都杀，再 `setsid` 起新的。包名也不再依赖脚本里的 `TARGET_PKG=` 那一行：`start-mobile.ps1 -Package` 与 App 都写 `files/target.txt`，`fpsd.sh` 启动时读它覆盖默认值，所以 Shizuku 释放包内默认脚本不会把自定义包名冲掉。启动时还会写一次 `files/collect.txt=on`，否则上一轮点过「停止采集」的话，新 guard 第一轮就会看到 `off` 又退出。

用的是 `IShizukuService#newProcess(String[], String[], String)`，不是 `Shizuku.newProcess`——后者在 13.1.5 已被删除（`javap` 全量方法表里没有），`ShizukuRemoteProcess` 也没有公开构造函数。依赖是从 AAR 里取出的四个 `classes.jar`（来源与哈希见 `libs/README.md`），因为本项目没有 Gradle，也刻意不引 androidx。脚本写入与启动命令各调一次 `newProcess`：写脚本时把 assets 字节写进远端 stdin 再 `waitForTimeout` 判退出码（超时 5 秒/个），启动命令沿用原来那条收旧进程 + `setsid` 的 `sh -c`。

**边界要说清楚**：无 root 时 Shizuku 每次重启都要重新启动（官方说明），所以这一步给的是「免电脑启动 / 免电脑恢复」，不是「开机自启」。没装 / 没运行 / 没授权时 App 完全照旧：设置页显示状态并提示回电脑端启动，其余链路一行不改。

**Android 17 的降级提示（1.8.2 外审复核）**：在这台目标机（Android 17 / SDK 37）上 Shizuku 授权路径被系统收回，不是 App 内改等待时间或进程清理顺序能解决的，因此把「当前系统不支持授权」做成明确的产品状态，而不是让用户反复点：

- `ShizukuPolicy`（纯函数，`tests/java` 覆盖）：`AUTH_BLOCKED_SDK = 37`；`authBlocked(sdkInt)` 判 SDK ≥ 37；`stateText(基础文案, blocked, ready)` 在未就绪时追加「（当前系统不支持授权）」；`clickHint(blocked, ready)` 给出走电脑端 `tools/start-mobile` 的提示。
- 设置页状态行、自检行、点击状态行与「用 Shizuku 启动采集」按钮都改用 `ShizukuPolicy`：Android 17+ 未就绪时只显示说明与电脑端指引，不再弹授权框 / 打开 Shizuku；已就绪（如 root 起服务）照常可用，不加否定文案。
- Shizuku 相关功能迭代暂停，等上游兼容方案或系统权限机制变化后再恢复验收；电脑端 `tools/start-mobile.ps1` 仍是稳定主路径。

验收清单（真机）：

- 三态降级：没装 → 灰；没运行 → 点它打开 Shizuku；没授权 → 弹授权框；就绪 → 可直接启动
- 启动后 6 秒内 `fpsd.beat` 变新，浮层出数
- 杀掉采集进程，20 秒内 guard 自恢复
- 关掉 Shizuku 后状态回落，App 不崩

2026-12-11 真机实测（PKG110 / Android 17 / Shizuku 13.1.5）：

- 降级路径全部成立：状态行显示「Shizuku 未授权」，点启动弹出 Shizuku 的授权页，退出后 App 不崩、采集与浮层不受影响
- 自恢复成立：`kill -9` 采集进程后 guard 在 25 秒内换了新 pid 并刷新心跳
- **授权这一步在这台机器上过不去**：Android 17 把 shell（uid 2000）的 `GRANT_RUNTIME_PERMISSIONS` 收走了。`pm grant … API_V23` 直接 `SecurityException`，Shizuku 自己的授权页也弹「adb 权限受限」。也就是说 13.1.5 装在 Android 17 上授不了自己的权限，与 App 侧代码无关；要么等 Shizuku 适配，要么用 root 起服务。等授权的机器上，默认链路（电脑端 `start-mobile.ps1`）必须继续可用，这一点已在本次验收里跑通

2026-12-13 复测（还是 PKG110 / Android 17，Shizuku 换到 13.6.0）：结论没变，而且**两条启动路径都堵**。

- 用「通过连接电脑启动」那条 adb 命令起服务端（`adb shell …/lib/arm64/libshizuku.so`，进程确实起来），App 点按钮时 Shizuku 弹的仍是「adb 权限受限」——实测 `pm grant` / `pm revoke` 依旧 `SecurityException`，`GRANT_RUNTIME_PERMISSIONS` 与 `REVOKE_RUNTIME_PERMISSIONS` 都不在 shell 手里
- 改用 Shizuku 自己的「无线调试配对」也不通：ColorOS 不把配对码发成通知，Shizuku 一直停在「正在搜索配对服务」；手动打开系统配对对话框后报「配对失败 — 请确保设备已连接到同一网络」（手机就在本机 Wi‑Fi 上）
- 所以在这台机器上，Shizuku 这条路在 shell 权限被收回的前提下没有可用入口，App 里那个按钮只会走到「Shizuku 未授权」的降级提示；主路径仍是电脑端 `start-mobile.ps1`

## 7.6 换机型、换游戏（1.6.1）

采集侧只用 shell 与 `/system/bin` 里的工具（`dumpsys`、`pidof`、`setsid`、`awk`、`cat`、`stat`），不依赖 root，也不依赖某一家 ROM 的私有接口。已经踩过的差异与现在的处理方式：

| 差异点 | 处理 |
| --- | --- |
| thermal 节点命名、单位 | 白名单 `battery / battery_therm / mtktsbattery`，全没命中再取带 `*batt*` 的第一个，再没有就退 `dumpsys battery`（0.1℃）；这三层都以 `BAT` 记。它们全读不到时才退 SoC / CPU（精确名 `socd` / `soc_therm` / `cpuss-0` / `cpu-therm`，再兜名字里带 `soc` / `cpu` 的，如 `cpu-0-0-0`），并标 `SOC` / `CPU`；`skin-msm-therm` 不认。`temp` 一律按毫摄氏度（÷1000）后只认 1–120℃，不猜单位。`TEMP_ROOT` 可覆盖根目录，单测用它注入假 sysfs |
| 冻结状态在 cgroup 里的布局 | Android 14+ 是 `apps/uid_<uid>/pid_<pid>/`，更早是 `uid_<uid>/pid_<pid>/`；`fpsd_guard.sh` 与 `tools/verify-device.ps1` 两处都试 |
| `pidof` / `/proc/<pid>/oom_score_adj` 不可用 | 回退 `dumpsys activity activities`，再用 `top_activity.awk` 兼容 `topResumedActivity=` / `mResumedActivity:` / `ResumedActivity:` 三种写法。但 `pidof` 能用、只是**一个 pid 都没给**时直接判"不在游戏"，不回退（1.7.9 起）：进程确实没起，dump 只是白花一次 AM/WM 锁 |
| external files 被 FUSE 挡住 App 读取 | 读数再镜像一份到 `/data/local/tmp`（0644），App 按 mtime 取新的那份 |
| 温度值本身就是垃圾 | 0、`-273000`（传感器未接）、vbat 的 mV 都会被范围与量级两道过滤挡掉，写 `-` 而不是 `0℃` |
| 换游戏 | 包名写一次就够：`start-mobile.ps1 -Package` 写 `files/target.txt`（1.7.9 起，脚本里的 `TARGET_PKG=` 仍是默认值，`target.txt` 优先级更高），App 的 Shizuku 启动不会覆盖它；图层按 `SurfaceView[pkg/Activity]#id` 的包名边界匹配，GL 与 Vulkan 都是这条路。渲染不走 SurfaceView 的应用取不到图层，会退化成 `--` |
| 一台机器同时玩两个游戏 | `TARGET_PKG` 可以是空格分隔的多个包（`start-mobile.ps1 -Package "com.a.game com.b.game"`）：前台判定逐个试 `oom_score_adj` / `topResumedActivity`，`timestats_select.awk` 把多个包名拼成一条边界正则，同一时刻只有前台那个在出帧，剩下的被帧差筛掉；CSV 的 `pkg` 列写这一拍命中的包。**从 A 直接切到 B** 时写一条 `switch` 并重建基线（1.7.7 起，见第 5 节末），历史侧据此切局 |

换机型的验证顺序：`start-mobile.ps1 -Serial <序列号>` 部署 → `verify-device.ps1` 过 9 条 → 进游戏看一眼第五列是否有合理温度（40℃ 左右而不是 0 或 `-`），第 6 列在正常机型上应是 `BAT`。

## 7.7 能力边界：FPS 工具不定位角色漂移的根因

采集只覆盖渲染侧：FPS、屏幕刷新率、帧间隔 P95、上屏延迟 P95、jank / dropped frames、温度及其来源。**不采集触摸**输入时序、陀螺仪采样、触控到显示延迟，也不采集网络 RTT / 丢包。因此它能说明「角色漂移发生时有没有伴随明显的渲染卡顿」，但**不能单凭** FPS 日志判断漂移是输入、传感器、网络还是游戏本身导致的。短期内不扩展这些采集模块：先把现有 FPS 与帧时间记录做可靠，确有需要再按实际问题引入诊断数据，避免把一个简洁工具扩张成难维护的游戏诊断平台。

## 8. 采样节拍

1 秒一拍，用**绝对锚点**推进（1 秒档 `tick += 1000`，2 秒省电档 `tick += 2000`，睡到下一个 tick），不是"每轮补差额（周期 - 本轮耗时）"。补差额会把每轮的 fork/sleep 开销（约 50–60ms）累加进去：实测周期变成 1.06 秒，约 18 秒就越过一个整秒，CSV 里表现为规律性缺一条、时间戳也不再逐秒连续。锚点法不受单轮开销影响；某一拍超时就直接跳到下一个整秒，不补拍（补拍会产生重复时间戳）。1.8.2 性能项把热路径的 fork 从每拍约 35 个降到约 19 个（`now_ms` 改内建 `read`、wall clock 每拍一次 `date` 复用、`next_stamp`/卡顿占比/睡眠秒数改 shell 算术、`publish` 直接写 tmpfs 镜像——**1.8.10 更正**：mksh 没有内建 `printf`，这一步当时仍每拍 fork `/system/bin/printf`，1.8.10 才改成内建 `echo` + `rename`、温度读取改内建 `read`）：真机 PKG110 实测游戏内 `fpsd` 从 112 → 86 jiffies/30s（约 3.7% → 2.9% 单核），空闲从约 1.6% 降到约 0.5%；剩下的主要是 `dumpsys SurfaceFlinger --timestats -dump` 与解析/统计子进程，暂不值当改常驻 awk（先把 P95/卡顿/差分合并进一个常驻进程是大改）。1.8.7-B 又把五个 awk 合并成两个并内联速率计算：`timestats_select.awk` 一次完成解析与选层（省掉中间快照的落盘再读回），`hist_stats.awk` 一次算 P95/卡顿并把窗口裁剪回 `HIST`，`calc_fps_delta` 直接写在 shell 里——每拍少 5 次 fork 与一次中间文件读写。1.8.16 起 `hist_stats.awk` 也并进 `timestats_select.awk`（见下一段 1.8.16）：每拍只剩一个 awk 进程。

1.8.7 性能项先把"到底慢在哪"做成常驻观测：`fpsd.sh` 每 60 秒向 `fpsd.log` 写一行 `stat`（字段定义见 `docs/data-format.md`），记录拍数 / 有基线 / 有效读数 / 发布成功（1.8.9 起按 `/data/local/tmp` 与 `external files` 两条路径分开计数：`pub_tmp_ok` / `pub_ext_ok` / `pub_all_fail`）/ 跳槽 / dump 超时与失败 / 解析失败 / CSV 失败 / 无图层，以及整拍最大耗时、dump / parse / calc / write 分阶段均值与进程树 CPU%。`dumpsys ... -dump` 的退出码与结束时刻用内建命令拼成 `__end <rc> <uptime秒>` 标记行随管道带回（1.8.7 曾先落 `/data/local/tmp/fpsd-dump.tmp`，1.8.10 起不再落盘），以拿到退出码区分超时（124）与失败；`proc_cpu_ticks()` 读 `/proc/<pid>/stat` 的 utime+stime+cutime+cstime（含已回收子进程）折算单核占用百分比。口径提醒：`dumpsys cpuinfo` 不计每拍这些短命子进程，1.8.5 基线复算（40 条样本、跨度 626.6s）里 fpsd 父进程列均值 3.055%、awk 子进程列 40/40 为 0.0%，只能当父进程近似口径；`stat` 行的 `cpu` 与 1.8.2 的 jiffies 测量同口径。观测本身只写日志，不改读数与 CSV 列。

1.8.9 性能项只动采集侧 I/O、计数准确性与状态记账，不改 FPS 算法、采样节拍与 CSV v4 字段：两份 CSV 的表头核对改为启动 / 换日 / 新建 / 轮转 / 迁移以及每分钟大小检查这拍读首行，常规拍命中缓存；大小检查时刻按目标独立（修掉 1.8.8 两份共用 `csv_sz_at` 导致 history 的 2MB 换号从未触发的缺陷）；`publish()` 拆成两条发布路径各自成败计数（`pub_tmp_ok` / `pub_ext_ok` / `pub_all_fail`），不再出现两份读数都失败而 `valid` 照涨；TimeStats 生命周期按 `-enable` / `-clear` / `-disable` 返回码记状态。双写与实时发布路径数量暂不变（见 1.8.8 外审复核：取消 Download 实时双写、批量落盘属于行为变更，需单独立项验证）。

1.8.10 性能项只动采集热路径、不改 FPS 算法、采样节拍、CSV v4 字段与发布语义：Android 的 `/system/bin/sh` 是 mksh，没有内建 `printf`（`echo` / `rename` / `read` 才是内建），`publish()`、CSV 追加与心跳改用内建 `echo`，`mv` 改用 `mvf()`（mksh 下内建 `rename` 原子覆盖，其它 sh 回退 `mv -f`），显式 `umask 022` 去掉每拍 `chmod`，external `fps.txt` 原地覆盖、仅新建时 `chmod 664`（截断窗口由 `OverlayReader` 回退已写好的 tmpfs 镜像）；`timestats_select.awk` 在识别 `__end` 标记之后加非图层行预过滤 `!in_layer && !/^[ld]/ { next }`（1.8.21 前置到所有规则最前并放行 `_` / `*`，现为 `!in_layer && !/^[ld_*]|DUMP TIMEOUT/ { next }`，见下）；`dumpsys ... -dump` 不再落 `/data/local/tmp/fpsd-dump.tmp`（`/data` 是 f2fs 不是 tmpfs），直接管道进 `timestats_select.awk`，退出码与结束时刻用 `__end <rc> <uptime秒>` 标记行带回（`dump_to` / `dump_err` / `parse_err` 口径见 `docs/data-format.md`）。本机 mksh R59 模拟（非真机）：稳态每拍外部进程 16.3 → 6.3（含 `sleep`），合成 1.19MB / 233 层 dump 解析 45 → 29ms（original-awk）；真机部署后复测：`cycle_avg` 约 112.5–155.0ms（1.8.8 基线约 372.4–415.5ms），`write_avg` 约 6.5–9.3ms（基线约 198–217ms），`parse_avg` 约 10.5–24ms（基线约 41.6–50ms），`cpu` 约 10.7–15.8%（基线约 29–35%），`dump_avg` 仍为 50–59ms；详见 2026-12-22 复核记录。P1（TimeStats dump 锁的 Perfetto 验证、浮层 minWidth）与 `TaskFpsCallback` 数据源试验不在本版。

1.8.11 性能项（App 侧文本定宽 + guard 小项，采集脚本行为不变仅版本对齐）：`OverlayWindowController.applyMode()` 按显示档位给两行文字设固定 `minWidth`（纯函数 `Reading.fpsMinWidthDp`：极简 24dp、标准/图表 64dp；`Reading.metaMinWidthDp`：标准/图表 140dp、极简 0），窗口本身仍 `WRAP_CONTENT`，与折线固定 140dp 同理——帧率位数、卡顿占比、P95/温度数值变化不再带动每秒 relayout / surface 重排；标准/图表档第二行无内容时用 `INVISIBLE` 保留占位高度，避免 P95 / 温度首次出现时高度跳一次。`fpsd_guard.sh` 的 `list_daemons` 两处 `printf` 改内建 `echo` / 循环拼串，主循环健康轮一轮只取一次快照并用内建循环计数（不再 fork `wc` / `tr`），`kill_dups` 仍回读真实进程。真机验证（2026-12-22）：极简档读数在 13.3→12.1→1.1 变化期间窗口请求宽度固定为 `w=102`、frame 不变；Perfetto（FrameTimeline 30s 与 `sched_switch` 10s）未发现与每秒 dump 对齐的掉帧或持续锁等待，详见复核记录。

1.8.13 空闲与重绘减负（不改 1 秒采样节拍、CSV v4 字段与读数口径）：`fpsd.sh` 的空闲分支只在离开游戏首拍清一次基线（不再每拍 fork `rm`）；`pidof` 查不到游戏进程时 `sleep 5`（进程存在但在后台保持 2 秒）；温度读取移入游戏内分支、空闲期不读，进入/切回游戏时 `tickn=0` 让首拍立即重读。`OverlayService` 增加 `setTextIfChanged`，文本相同跳过 `setText`（同色 `setTextColor` 本来就不会 invalidate）。按代码推算空闲期采集脚本新起进程从约 2 个/秒降到不足 1 个/秒（真机未复测）；真机验证重点见复核记录。

1.8.14 时钟溢出修复（不改采样节拍、CSV v4 字段与读数口径，详见第 1 节「时间精度」）：真机（PKG110 / Android 17，mksh R59）实测 `$((2147483647+1))` = -2147483648、`$((3000000*1000))` = -1294967296（32 位整数）；用自带模拟框架在真机 mksh 上跑真实 `fpsd.sh`：1.8.13 在时钟 3000000.000s 时 12 拍 dump 一次不少但 `fps.txt` / CSV 全空，1000.000s 正常；修复后两者都正常（`mono_ms` = 3000001000 起）。shell 单测 319 → 329 条（含 `abs_ms_to_rel` 换算/钳 0/拒绝非数字；真机 32 位复验用 `tools/verify-uptime-sim.ps1` 在手机 mksh 上对比 1000s 与 3000000s 时钟）。真机已部署 1.8.14 并回归（记录见 `docs/testing.md`）。

1.8.15 性能与残留清理（不改采样节拍、CSV v4 字段、读数口径与 App 行为）：① 去掉每拍 `date` fork——`wall_now()` 改用 mksh 内建 `$EPOCHREALTIME`，每 60 秒（跨本地日/校时立即）用一次 `date` 校准（见第 1 节）；按 1.8.14 真机实测 `date` 约 28ms/次，这一项把每拍一个 ~28ms 的外部进程去掉，`$EPOCHREALTIME` 实测 0.03ms。② TimeStats 残留：`stats_enable` 成功建 `/data/local/tmp/fpsd.ts_owned`、`stats_disable` 成功删；启动时若标记还在说明上次被 `kill -9` 没收到尾，补一次 `-disable`（成功删标记并写日志，失败保留待下次）。③ `fpsd_guard.sh` 的 `state_field()` 原来 `tr | tr | sed | head` 每调一次 fork 4 个进程（真机静态计数一轮 18 个外部进程里占 4 个），改成内建 `read` + 参数展开切词（`CR` 在 guard 启动时取一次），0 fork。`-dump -maxlayers 8` 真机实测无耗时收益（已记入 `docs/testing.md`，不采用）；`hist_stats.awk` 合并与否按真机单测结果定（见下一条 1.8.16）。

1.8.16 第二次合并 awk（不改采样节拍、CSV v4 字段、读数口径与 App 行为）：真机单测把 `hist_stats.awk` 的每次调用拆开——总耗时约 25ms 实时（约 17–18ms CPU），其中单独起一次 one-true-awk 的固定开销约 21–22ms 实时 / 14ms CPU，算法本身（10 行窗口 × 两列 P95 + 卡顿 + 裁剪）只占约 3.8ms 实时 / 3.5ms CPU。也就是说 `calc_avg` 里的大头不是算，而是第二个 awk 进程的启动。1.8.16 把直方图统计（`hist_stats.awk` 的 `pct` / `wmedian` / 窗口裁剪，逐条照搬）并进 `timestats_select.awk` 的 END，选中图层行后面附五列统计结果；裁剪后的新窗口先写 `fpsd-hist.tmp`，`fpsd.sh` 只在"这一拍出了合法读数且 p2p 有效"时才用内建 `rename`（`mvf`）提交回 `fpsd-hist.txt`——无效拍不进窗口，与旧流程的追加时机完全一致；`histid` 与选中图层不同（换层）时 awk 丢弃旧窗口行重新起窗，等价于旧的先 `rm` 再追加。`hist_stats.awk` 文件删除，部署清单（`start-mobile.ps1` / `verify-uptime-sim.ps1` / `ShizukuBridge`）从 3 个 awk 减到 2 个。真机与 mksh 稳态模拟：每拍外部进程从约 6.3 降到约 4.1（`docs/testing.md` 有实测记录）；对局 `stat` 的 `calc_avg` 随之从 25–28ms 降到个位数毫秒（见 `docs/testing.md`）。

**2 秒省电档（1.8.20）**：App 设置页「采样间隔」写 `files/rate.txt`（`2` = 2 秒档，其余一律 1 秒），`fpsd.sh` 启动读一次，运行中与 `collect.txt` 共用 5 秒检查点热切换。每拍约 100ms 的固定成本里 dump 约 54ms、parse 约 18ms，脚本层能省的 fork 前几版已基本省完，所以降占用主要靠降频：2 秒档把 dump / 解析次数减半，按现在约 11% 单核估算约降到 5–6%（未上真机实测），代价是浮层刷新慢一倍、短时掉帧会被平均掉一部分。原先按 1 秒写死的阈值统一由 `apply_rate` 按周期重算：`PERIOD_MS`（1000 / 2000）、`CALC_MAX_MS`（4000 / 7000，2 秒档漏一拍约 4 秒不能被当脏数据丢掉）、`RESUME_MS`（3000 / 5000）、`HIST_MAX`（10 / 5，保持 10 秒窗口）、`ZEROS_LIMIT`（3 / 2）、`NOLAYER_LIMIT`（30 / 15，约 30 秒）、`TEMP_EVERY`（5 / 3，约 5–6 秒）；热切换保留 `SNAP` / `prevt` 基线（下一拍按实际经过时间继续算）、清直方图窗口与 `zeros`、锚点从切换时刻重排。App 侧 `CHART_GAP_MS` 放宽到 5000ms，`HistoryAnalyzer` 用 `mono_ms` 差值中位数 + 下四分位（两者都 ≥1.5 秒才判 2 秒档，防 1 秒档大量丢拍误判）推断周期并按周期加权完整率 / 卡顿 / 大厅 / 低帧段（CSV 格式不变，见 `docs/data-format.md`）；`STALE_MS` 保持 6 秒（2 秒档只留 3 拍余量，属已知取舍）。

**`dumpsys -t 5` 代替 `timeout 5`（1.8.20 P2，已合入）**：主 dump 从 `timeout 5 dumpsys SurfaceFlinger --timestats -dump` 改成 `dumpsys -t 5 SurfaceFlinger --timestats -dump`，每拍少 fork 一个 `timeout` 进程。坑在 AOSP `dumpsys.cpp`：`-t SEC` 到点后只打印 `*** SERVICE 'SurfaceFlinger' DUMP TIMEOUT (5000ms) EXPIRED ***`，进程仍以 0 退出——如果只看退出码，残缺输出会同时满足「有 `__end`、`drc=0`、awk 退出码 0」骗过 P0 门禁。所以 `timestats_select.awk` 的预过滤必须放行 `*`（1.8.21 起为 `!in_layer && !/^[ld_*]|DUMP TIMEOUT/ { next }`），并在 END 把 `end_rc` 改写成 124，下游 `dump_to` 计数与 P0 整拍跳过口径不变；测试假 dumpsys 按同一行为模拟超时（`TIMEOUT_AT` 截断帧数 / `TIMEOUT_EMPTY_AT` 只剩全局段，末尾补哨兵行、退出码 0；哨兵由超时线程异步写 stdout，dump 截在没有换行的半行时会接在半行后面，所以 awk 按子串 `SERVICE .*DUMP TIMEOUT` 识别、不锚行首，预过滤也按 `DUMP TIMEOUT` 放行整行）。按评审要求先做 P0 再做本项；真机同场景对照（DFM 前台 / 1 秒档）`dump_avg` 60–63ms → 36–39ms、`cycle_avg` 133–136ms → 87–92ms、`cpu` 16.1–16.5% → 10.8–12.3%，有明确收益，已合入 `main`。1.8.21 复审补老 ROM 兼容：`dumpsys -t` 是较新 Android 才有的选项，旧版会把 `-t` / `1` 当服务名跳过（stderr 打 `Can't find service`，退出码仍 0），等于完全失去超时保护；启动时用无副作用的 `dumpsys -t 1 -l` 探测一次，输出含 `Can't find service` / `Unknown option` / `usage` 或为空就令 `DUMP_T=0` 并记一条日志，主 dump（`dump_main`）回退外层 `timeout 5 dumpsys SurfaceFlinger --timestats -dump`，两种方式的 `__end` 标记与 124 口径完全一致。

**1.8.21 外审性能补丁（v1.8.20 发布后合入，随下一版发布）**：① 解析器预过滤前置——`timestats_select.awk` 原来先跑 `/^__end /` 与超时哨兵两条正则、再做 `{ sub(/\r$/, "") }`，最后才用 `!in_layer && !/^[ld]/` 丢掉非图层行（约 1MB dump 的绝大多数，真实 dump 223 条记录里目标游戏只占约 33 条），现在第一道规则就是 `!in_layer && !/^[ld_*]|DUMP TIMEOUT/ { next }`（放行 `_` 的 `__end` 标记与 `*` 的超时哨兵，其余行不再跑任何正则或 `sub`）；输出与改前逐字节一致，x86 容器里用 original-awk 实测 233 层 / 338KB 合成 dump 单次 21.0 → 12.1ms（gawk 7.0 → 6.6ms），真机上 `parse_avg` 里约 22ms 是 awk 进程启动不受影响，每拍净省几毫秒。② 浮层读线程对齐写出节拍见第 2 节读线程段（`Reading.alignedIntervalMs`，延迟改善按逻辑推算，未真机实测）。③ `fpsd.sh` 的 `collect.txt` / `rate.txt` 5 秒检查点改 mksh 内建 `read` + `${_co%"$CR"}` 去 CRLF，每 5 秒少 fork 两个 `tr`（启动时一次性读 rate 仍用 `tr`，不在热路径）。④ `fpsd_guard.sh` 一轮减负——`list_daemons` 对每个候选 pid 原来起两次 awk 读 `/proc/$p/stat`（ppid `$4`、starttime `$22`），尾部再用 awk 取 pid；`is_frozen` 每轮还起一个 awk 读 `/proc/$pid/status` 的 `Uid:`，`collect.txt` 每轮一个 `tr`、`pos.txt` 与 `cgroup.freeze` 各一个 `cat`。现在全改内建 `read`：同一份 stat 行一次读完，先剥到最后一个 `") "`（comm 可含空格/括号，旧 awk 按空白切词在 comm 带空格时会把 ppid/starttime 错位）再 `set --` 切词取 `$2`/`$20`（对应字段 4/22），`kill_dups` 的残留状态取 `$1`，尾部换 `read` 循环（`sort -n -k1,1 -k2,2` 不变），`Uid:` 用 `while read` 扫 status，`cgroup.freeze` 用 `read` 代替 `cat`；有 App 进程的空闲一轮少 7 次 fork（4 awk + 1 tr + 2 cat），按 20 秒一轮折合每小时约 1260 次、全天约 3 万次，进程去重/starttime 排序/冻结判定口径不变（假 awk 用例证实一轮 0 次 awk 调用且判活不误重启）。

帧数差分的时间窗取"两次 dump 各自完成的时刻"，不是这一拍的起点。`dumpsys --timestats -dump` 本身要 150–300ms，拿起点算出来的窗口比帧数实际覆盖的窗口短，会系统性把读数算高、撞上刷新率上限被钳制（CSV 里 `clamp`）。

**超时/残缺 dump 整拍跳过（1.8.20 P0）。** 判据：带 `__end` 标记（`drc` 非空）、`drc=0`、awk 退出码 0，三者同时成立才进入选层/算帧差/发布/提交基线；否则整拍跳过：不选层、不出数、不提交 `SNAPT`/`HISTT`（`SNAP`/`HIST`/`prevt`/`previd` 原样保留），也不走"无图层"分支（不 `reset_baseline`、不累加 `nolayer`），只记 `dump_to`/`dump_err`/`parse_err` 并清 `zeros`。原因：`timeout 5` 杀掉 dumpsys 时输出可能截在两个刷新率块之间（真机样本 `timestats_a.txt` 截到第 86 行：1636 → 1588 帧，少 48 帧），残缺快照若被当基线提交，下一拍帧差凭空多出被截掉的帧（虚高或被钳成 `clamp`）；若残缺差值仍为正（如对上拍 1500 帧算出 88），这一拍还会直接拿它出数。截断在目标图层块之前时 `SNAPT` 为空，不拦住就会落进无图层分支把基线清掉、白丢一拍。下一拍正常 dump 沿用旧基线按实际经过时间算（T≈2 秒仍是正确均值）；间隔超过 `RESUME_MS`（1 秒档 3 秒、2 秒档 5 秒）则按既有规则标 `resume`（P95/卡顿写 `-`）。

## 8.5 dump 体积与清理

`--timestats -dump` 是**全量**输出：所有被统计过的图层、每个图层的所有刷新率分块。2026-12-10 真机（PKG110 / Android 17，开机约 18 小时）实测 **1,007,876 字节 / 223 条记录**，单次 dump 90ms，连 `timestats_select.awk` 解析整拍 **0.32s**（`user` 0.21s）—— 每秒一次就是常驻 20% 一个核，全程还持有 TimeStats 锁。对局中这个数几乎不变（多 3 条），说明体积不是游戏帧数撑起来的，是**历次启动/Activity 重建留下的旧图层**：一局里游戏自己只占 33 条切片，散在 11 个旧实例 id 上。

对策是**进入和退出游戏时各清一次**（`fg` 变 0 / 0→1 这两个转折点，每次转折清一次）。两处基线本来就要重建（退到后台 `reset_baseline`、进游戏时 `prevt=0`），清理不丢任何可用样本；对局中途绝不 `-clear`。进游戏那次是关键：手机用了一整天之后记录集可能有上百条，光靠"上次退出时清过"不足以保证开局是小的。局中手动清一次实测：**1,007,880 字节 / 223 条 → 10,064 字节 / 2 条**，约 20 秒后随图层活动涨到 15,322 字节 / 3 条，整拍从 0.32s 降到 **0.03s**。清完第一拍帧差是负的（累计值归零），`calc_fps_delta` 会判非法、不输出读数，只丢一拍。

不用 `-maxlayers` 截断：它按记录顺序截，真机上 `-maxlayers 64` 只留下 15/33 条游戏切片（`30` 留 13 条），而我们是按图层 id 累加帧数 —— 少一条切片就是少算帧，等于给读数制造负差。

## 8.6 帧时间与丢帧

`timestats` 每个图层除了 `totalFrames`，还给 `droppedFrames`、`jankyFrames` 和七条 1ms 分桶的累计直方图（`present2present` / `desired2present` / `latch2present` / `acquire2present` / `post2present` / `post2acquire` / `present2presentDelta`）。**没有现成的百分位**，也全是累计值，所以只能差分。

- 丢帧：`timestats_select.awk` 连同 `droppedFrames` 一起报出并把选中图层的上一拍这个值带出，`fpsd.sh` 相减写进 CSV 的 `dropped`。取不到上一拍（换层、`-clear`、老 ROM 缺字段）时留空而不是 0。
- 卡顿帧：**先差再套阈值**（1.7.9 起）。`fpsd.sh` 维护同一个 `HIST_MAX` 行窗口（每拍一行 `<图层id> <p2p> <d2p>`，存在 `fpsd-hist.txt`；1 秒档 10 行、2 秒档 5 行，都是 10 秒窗口），1.8.16 起交给 `scripts/timestats_select.awk` 在同一次选层解析里算（原 `scripts/hist_stats.awk`）：它取最后两行相减，得到"这一秒新增的帧"在各桶上的分布，再以这一秒自己的加权中位数为基准，把间隔 > 1.5 × 基准的桶加起来；同一次调用顺手把窗口裁剪到最近 10 行（写进 `fpsd-hist.tmp`，本拍合法才提交）。以前是"累计直方图套一个由累计 averageFPS 推出来的阈值、再两拍相减"，阈值一旦漂过桶边界，那个桶里整局的历史帧会一次性算进来或踢出去——30fps 锁帧、每秒只新增 30 个正常帧的场景下实测会报出 `jank 40 / 30 帧 = 133%`，而实际一帧没卡（1.7.6–1.7.8 的数据不能拿来下结论）。
- 基准为什么用"这一秒自己的中位数"而不是 10 秒窗口的：窗口里混着 120Hz 和 60Hz（系统在对局中切刷新率、或换到结算界面）时，拿窗口基准去判换挡那一秒，会把整整一秒的正常 16ms 帧全判成卡顿。这一秒帧数少于 3 帧（判断不出中位数）时才退回窗口分布的中位数。
- P95：`timestats_select.awk` 把两条必需直方图压成"只含非零桶"的稀疏串（`16:2692,33:22437`）并原样透传；1.8.16 起窗口首末两拍的差分也在同一次调用里一起算（`fpsd.sh` 只在合法拍把裁剪后的窗口提交回 `/data/local/tmp/fpsd-hist.txt`，只留 10 行），按帧数累计到 95% 落在哪个桶，写进 `interval_p95`/`latency_p95`。

直方图必须**按桶累加**，和 `totalFrames` 一个口径。同一图层会按刷新率切块（120Hz 一块、60Hz 一块），每块各带一份直方图；如果逐块解析时后一块覆盖前一块，真机上最后那块往往是个几乎不出帧的 60Hz 块（累计 4 帧），窗口里只剩 4 个永不变化的桶，差分恒为 0 → 帧数不够 20 → P95 永远 `- -`（2026-12-10 真机遇到，测试用 `timestats_blocks.txt` 复刻）。

为什么是 10 秒而不是 1 秒：1 秒窗口只有 30–120 帧，第 95 帧随一帧抖动就换桶；10 秒窗口有几百到上千帧才稳定。代价是数值慢 10 秒左右，所以 `fps`/`note` 负责"刚刚这一下"，P95 负责"整体手感"。

窗口的生命周期跟基线绑在一起：`reset_baseline()` 同时删掉帧数快照与直方图窗口。换层、退后台、计数器重建之后再拿首末两拍相减，得到的会是两条不同累计曲线的差（负数或荒谬的大值），必须一起清。窗口不足 3 拍、窗口内换过图层、或差分出现负数时，`timestats_select.awk` 的 P95 两列输出 `- -`，`fpsd.sh` 写进 CSV 的 `-`。

差分必须按**两份直方图键的并集**做。直方图是稀疏编码，计数器被 `-clear` 重置后，首拍有的桶可能整桶消失、末拍里根本不再出现这个键；只遍历末拍的键就会把"旧桶消失"当成没发生，把新桶的累计值当成整段增量（首拍 16/33ms 各上百帧、末拍只剩 50ms 桶时，会得出 `50` 而不是无效）。所以只要任何一个桶出现负增量——包括"首拍有、末拍没有"——整个窗口就判无效。

帧间隔 P95 除了写 CSV，也随读数下发到浮层（协议第三列），屏幕上显示成 `16ms` 这一行。用 `1000/fps` 冒充帧时间会把平均值当分布，卡顿时反而最平滑，所以没有有效窗口时这一行直接收起。

## 9. 误差来源

- **1 秒窗口**：突发掉帧会被平均，短于 1 秒的尖峰可能只体现为一次偏低读数
- **presented ≠ rendered**：统计的是上屏帧，如果应用渲染了但没提交（buffer 复用），不计入
- **计数器精度**：部分 ROM 的 `totalFrames` 是批量更新，会出现连续两秒 0 再突然补上，这也是需要 `dt` 合法性校验的原因

## 10. 前台服务与 target SDK

`minSdkVersion=26`、`targetSdkVersion=34`（1.4.0 起）。

34 的硬门槛只有一个：**声明 `foregroundServiceType`，且 `startForeground` 传的类型要与 Manifest 一致**，否则 `MissingForegroundServiceTypeException` 启动即崩。这个服务是常驻悬浮窗读数，不归 `dataSync` / `mediaPlayback` / `camera` 等任何既存类型，用 `specialUse`：

```xml
<service android:name=".OverlayService" android:foregroundServiceType="specialUse">
    <property android:name="android.app.PROPERTY_SPECIAL_USE_FGS_SUBTYPE"
              android:value="Floating FPS readout ..." />
</service>
<uses-permission android:name="android.permission.FOREGROUND_SERVICE_SPECIAL_USE" />
```

代码侧按版本分支：34+ 走三参 `startForeground(1, n, FOREGROUND_SERVICE_TYPE_SPECIAL_USE)`；34 以下走两参版本，由系统沿用 Manifest 声明的类型——`specialUse` 这个常量在低版本系统上还不存在，没必要提前传。

其余版本的影响：

| target | 影响 | 处置 |
| --- | --- | --- |
| 31（Android 12） | 后台启动前台服务受限；`exported` 必填 | `BOOT_COMPLETED` / `MY_PACKAGE_REPLACED` 在豁免清单里，四个组件早已显式 `exported`，无需改 |
| 33（Android 13） | `POST_NOTIFICATIONS` 变运行时权限 | 1.5.0 起主界面是历史页，所以由 `HistoryActivity` 首次交互式打开时申请一次（设置页自检那一行也能补申请）；**拒绝也只影响通知栏条目**，服务与浮层照常，绝不因此停服务 |
| 35（Android 15） | `BOOT_COMPLETED` 不得拉起 dataSync / camera / mediaPlayback 等类型；**后台启动前台服务的豁免收紧了**：持有 `SYSTEM_ALERT_WINDOW` 不再自动等于"可以从后台起 FGS"，还要求此刻已经有可见的悬浮窗 | `specialUse` 不在开机限制列表，开机自启仍可。1.8.4 起 `OverlayService` 建窗口后就保持 1×1 透明可见占位（不再初始 `GONE`）；升级 targetSdk 35 前仍应实测 `BootReceiver` / `WakeReceiver` 两条后台起 FGS 路径 |
| 36/37 | 延续 34 的类型校验；本项目无 native 库，无 16KB page 问题 | 回归为主 |

`BootReceiver` 保持 `exported="true"`（部分 ROM 的开机广播只投递给导出组件），靠 Action 白名单收口，异常也会写 logcat（`FpsOverlay`）。如果目标 ROM 能把 `BOOT_COMPLETED` 投给非导出 Receiver，可以改成 `false` 进一步收窄。

常驻通知除了 `IMPORTANCE_MIN` 的标题与「正在显示」，还带一个「关闭浮层」按钮。按钮不直接 `stopSelf()`：`pos.txt` 还停在旧位置时，`fpsd_guard.sh` 下一轮就会把浮层重新拉起来。它用 `PendingIntent.getForegroundService` 直接把 `pos=off` 送给服务，`onStartCommand` 把 `pos.txt` 落盘交给服务内的单线程后台队列（1.8.21 复审：不再在主线程 fsync；设置页点位置/关闭也只发命令、不再自己重复写 `pos.txt`，避免两条路径并发写同一个 `pos.txt.tmp`；落盘失败由服务侧 Toast 提示）后 `shutdown()`，与用户在菜单里点「关闭浮层」完全同一条路径；不经过 Activity（1.7.11 起 `MainActivity` 不再接受外部 `pos`）。**点通知本体不关浮层**（1.8.2 起）：1.7.x–1.8.1 本体与按钮共用同一个 `pos=off` 的 PendingIntent，游戏中下拉通知栏误触通知条就会把浮层关掉，守护脚本看到 `pos=off` 之后也不再拉起，只能手动恢复；现在 `contentIntent` 改为 `PendingIntent.getActivity` 打开历史页，只有「关闭浮层」按钮写 `pos=off`。

**命令通道只有一个：`WakeReceiver`。** `MainActivity` 是 `exported` 的 launcher 入口，任何应用都能显式启动它，所以它不能兼作命令通道——否则第三方应用传一个 `pos=off` 就能关掉浮层、改掉位置（1.7.10 复查发现，1.7.11 收口）。现在它只处理 `--ez silent`（看护脚本在"进程不存在"时必须靠 Activity 到前台拿一次后台启动豁免）与普通打开，带 `pos` 的调用只记一条日志、什么都不改。位置命令走接收器，**并且跟前一步唤醒**：

```
adb shell am start -n <pkg>/.WakeActivity
adb shell am broadcast -f 0x20 -n <pkg>/.WakeReceiver -a com.libai4hao.fpsoverlay.WAKE --es pos off
```

为什么要两条：targetSdk 34 起，广播投递给**后台（cached）进程会被延后**，而且本机（PKG110 / ColorOS）实测，App 没有可见窗口、进程进了后台时单独发广播**整条不投递**（`am broadcast` 照样打印 `Broadcast completed: result=0`，接收器一行日志都没有）；先 `am start --ez silent` 把进程拉到前台，紧接着发的那条广播立刻就能收到。`tools/` 里两个脚本都是这个顺序，`fpsd_guard.sh` 的"先广播、2 秒没解开再 `am start`"正是同一条规律的另一面。

通知里只有「关闭浮层」，没有「停止采集」：通知栏的按钮是给"对局中随手藏一下"用的，而彻底停采集是"这一段时间都不记录了"，放进设置页由用户明确点一次（1.7.9 起，见第 6 节的两个开关表）。

## 11. 图标、资源与第三方依赖

`res/` 里只有图标（1.6.0 起 `assets/` 里多了随包的设备端脚本）：

```
app/res/mipmap-mdpi|hdpi|xhdpi|xxhdpi|xxxhdpi/
    ic_launcher.png             48/72/96/144/192      legacy 图标（整张图）
    ic_launcher_foreground.webp 108/162/216/324/432   adaptive 前景（WebP q95）
app/res/mipmap-anydpi-v26/ic_launcher.xml、ic_launcher_round.xml
app/res/values/colors.xml       ic_launcher_background = #10151B
```

`minSdk=26`，所以 8.0 起所有设备都走 `mipmap-anydpi-v26` 的自适应图（启动器按自己的形状裁：圆形、方圆、水滴都行）；legacy PNG 是给"取整张图"的场景兜底（部分系统对话框、`aapt2 dump badging` 之外的工具）。

前景把原图缩到 108dp 画布的 94%，四周补满背景色。整张图铺满画布也能看，但圆角遮罩会在 1–2dp 上啃掉原图卡片的一角，缩到 94% 后卡片完整落在圆形遮罩内，露出的那圈颜色与画面边缘同色，看不出拼接。

前景用 WebP 而不是 PNG：这张图细节多（半透明玻璃面板 + 细密线条），PNG 在 432px 一档就要 180KB、五档合计 340KB，整包从 29KB 涨到 481KB；q95 的 WebP 每档 3–19KB，肉眼分不出差别，包体落到 165KB。legacy 那五张是纯色块为主的小图（合计 86KB），继续用 PNG。

构建侧因此多了一步 `aapt2 compile --dir app\res -o build\res.zip`，link 时把 `res.zip` 与清单一起传进去（没有 `res/` 时退化为只打清单，与 1.4.8 及更早一致）。图标都是位图，不需要 `aapt2` 生成 `R` 类，Java 侧也没有引用资源 id 的地方。

**assets 与依赖（1.6.0）**：`scripts/` 里的 2 个 shell + 2 个 awk（1.8.7-B 合并后，1.8.16 再并入 `hist_stats.awk`）在构建时复制到 `build/assets/`，`aapt2 link` 追加 `-A`。仓库里只有 `scripts/` 一份真值，避免"手机跑的是哪一版脚本"说不清。

资产刻意**平铺在 assets 根下**：Windows 版 aapt2 会用反斜杠拼子目录，打出 `assets/scripts\fpsd.sh` 这种条目名，`AssetManager.open("scripts/fpsd.sh")` 打不开，而 Linux/CI 上又是正斜杠——两边包内容还不一致。平铺之后没有分隔符可拼，两个平台同名。

第三方只有 Shizuku 的四个 `classes.jar`（`libs/`，从 AAR 里取出，`libs/README.md` 记录来源与 sha256）：`javac -cp` 与 `d8` 直接吃 jar，不需要 Gradle，也不需要 androidx（`javap -c` 核过，这四个 jar 没有任何 `androidx` 引用）。代价是 dex 变大：1.5.3 的 209KB → 1.6.0 的 298KB（其中约 70KB 是 Shizuku 的类，当时的 5 个脚本压缩后约 27KB）。

## 12. 历史页与导出

三个页面加一个透明入口，都不申请额外权限：

```
MainActivity      透明入口，只做分发：--ez silent 处理完立刻 finish（pos 命令已收口到 WakeReceiver），
                  普通打开转 HistoryActivity（历史页是主界面）
HistoryActivity   历史列表：时间（今天 / 昨天 / 近 7 天 / 选日期…）、游戏（≥2 个包名才出现）、
                  只看低帧开关；底部两个导出按钮（明细 / 汇总）
SessionActivity   单局详情：摘要 + 低帧段列表，可只导出这一局
SettingsActivity  位置六档、显示形态（极简/标准/图表）、关闭浮层、停止/恢复采集、
                  免电脑启动（Shizuku）、应用更新（实验性，1.8.0：检查 GitHub 最新 Release →
                  下载校验 sha256/签名 → 系统安装器）、
                  状态自检（悬浮窗/通知权限、浮层服务、采集脚本含脚本版本对齐、Shizuku 四态、
                  历史文件数与体积、最新数据时间、采集脚本日志末尾 3 行）
```

三页都在 `setContentView` 之前 `requestWindowFeature(FEATURE_NO_TITLE)`（1.5.1 起）：系统标题栏与页内标题重复，而且会把筛选条往下挤。

| 自检项 | 数据来源 | 判据 |
| --- | --- | --- |
| 浮层服务 | `files/overlay.state` 的 `beat` | ≤30 秒算运行中；点一下能拉起服务，2.5 秒后自动刷新 |
| 采集脚本 | `fpsd.beat` → 今天的历史文件 → `fps.txt` | 三档递退（20s / 150s / 15s），1.5.2 起不再只看 `fps.txt`——它只在游戏前台写，在桌面上永远是旧的 |
| 脚本版本 | `/data/local/tmp/fpsd.ver`（`fpsd.sh` 启动时写的 `SCRIPT_VER`，0644） | 与 App `versionName` 逐字相等显示绿；不等或老脚本没有 `.ver` 文件时显示黄并写「采集脚本需重新部署」（1.8.2 起） |
| 脚本日志 | `/data/local/tmp/fpsd.log` 末尾 4KB | 后台线程取最后 3 条非空行（单行截 120 字符），缺 awk、publish 失败、nolayer 重新 `-enable` 等都在这里，没接电脑也能判断卡在哪（1.8.2 起） |
| 最新数据 | `files/history/` 里最新文件的 mtime | 1.5.3 起用这个替代「最近一次采集」，后者读的是同一个 `fps.txt`，会与上一行自相矛盾 |

`采集脚本` 那一行点一下只解释「去电脑端重跑 `start-mobile`」，不假装能在这里起脚本（1.5.2 之前它去 `startForegroundService`，名不副实）；版本不一致时改为提示用「用 Shizuku 启动采集」或电脑端重新部署。

数据链路是纯读：`HistorySource` 用**单线程后台执行器**按日期前缀读 `files/history/fps-YYYYMMDD*.csv`（同一天的 `-2.csv` / `-v1.csv` 一起合），新请求取消上一个未完成任务并丢弃过期结果（1.8.7-C；不再每次 load 新建线程），`HistoryStore` 保留数据模型与向后兼容入口，解析 / 切局低帧双口径统计 / CSV 导出分别由 `HistoryParser` / `HistoryAnalyzer` / `HistoryExporter` 完成（1.8.5 拆分，均为纯 Java，不 import `android.*`，581 条单测在 `tests/java`）。CSV v4 末尾追加 `mono_ms`/`session`（1.8.7-C）：`HistoryAnalyzer` 据此统计每局缺失秒、完整率与采集异常（零帧 / 切屏恢复 / 采集重启 / 设备重启 / 改时），并推断采样周期（`mono_ms` 差值中位数，2 秒档每行按 2 秒加权）；历史列表与局详情展示完整率、采集异常与低帧区间（列表最多列两段，详情列全部），`HistoryExporter.detailCsv` 把旧格式行补空列到 12 列。切局（含连续前台会话内按 ≥30 秒局间大厅拆成多局）、低帧口径与统计口径写在 `docs/data-format.md`，UI、汇总表、`-low` 导出共用同一套判定。大厅与结算统一算「大厅」：只认紧贴局首 / 局尾的 ≥5 秒降档段，局中短掉档照常算对局内低帧。单局详情始终显示「对局平均 / 最低帧率」，有大厅样本时追加「前台平均 / 最低帧率」与「大厅时长」；列表的「对局均 / 最低」与最低帧率告警色也都按对局口径，结算界面锁 30 帧不会再让「低帧段 0 段」的一局亮警告色。

导出走 `ACTION_CREATE_DOCUMENT`：framework 里没有 `FileProvider`（那是 AndroidX），自己写 Provider 要维护路径白名单与 `grantUriPermissions`，出错就是越权读；写 `Download/` 在 29+ 要 MediaStore、26–28 要 `WRITE_EXTERNAL_STORAGE`。系统选择器全版本一致、零权限。待导出的文本先落到 `files/exports/export.pending.csv` 再复制到用户选的 Uri——转屏会重建 Activity 并重新投递 `onActivityResult`，内容留在内存里会丢。没有选择器的 ROM 就留在 `files/exports/` 并提示路径。

**导出健壮性（1.8.17）**：导出后台线程只读 `shown` 这份只读快照，不再把主线程 `render()` 会 clear+重填的活列表直接交给后台线程（此前迭代中途可能抛 `ConcurrentModificationException` 把线程打死，用户点了导出既不弹选择器也不弹提示）；拼 CSV 阶段的异常统一收口成「写入暂存失败」提示。点「只看低帧」或切换游戏筛选后，`render()` 末尾重设状态条的「N 局」，与列表立即一致（此前只在整页加载完时刷新）。

## 13. 应用内更新（1.8.0，1.8.2 起标为实验性）

设置页「应用更新」把升级做成手机上的两步（检查 → 下载并安装），全部只用手动触发。**标"实验性"**：这条链路没有真机端到端跑过，Shizuku 路径在 Android 17 也被堵；稳妥的升级路径仍是电脑端 `tools/update.ps1` / `tools/install.ps1`。

1. `AppUpdate.fetchLatest()` GET `https://api.github.com/repos/libai4hao/android-fps-overlay/releases/latest`（10s 连接 / 15s 读取超时），取 `tag_name`、`app.apk` 与 `app.apk.sha256` 两个资产的 `browser_download_url` 与大小；标签经 `UpdatePolicy.versionFromTag` 规范化；
2. `UpdatePolicy.isNewer(remote, local)` 按数字段比较 `versionName`（比不出来、相同、更旧都不提示更新）；
3. 点「下载并安装」：先取 `app.apk.sha256`（`UpdatePolicy.parseSha256` 必须给出 64 位十六进制），再流式下载到 `cache/update/app.apk.part` 边下边算 SHA-256，对不上就删掉半成品；对上了改名成 `cache/update/app.apk` 并写 `version.txt`（下载进度/取消只改 UI 状态，不留半截"可安装"的包）；
4. `signatureProblem()` 先用 `UpdatePolicy.packageProblem()` 核对包身份（1.8.2 外审复核）：包名必须等于当前应用包名、versionName 必须等于本次 Release 声明的版本（下载时写入的 `version.txt`）、versionCode 必须严格大于本机已装（同号重装 / 降级包都拒绝），任一不符直接说明并拒绝，不交给系统安装器；再用 `GET_SIGNING_CERTIFICATES`（API 26–27 退化到 `GET_SIGNATURES`）取本机包与下载包的签名证书摘要：先要求下载包**恰好只有一张**签名证书且 SHA-256 等于 `UpdatePolicy.RELEASE_CERT_SHA256`（写死的官方发布证书指纹，`releaseSignerProblem`），再要求与本机已装包签名一致；任一不过（调试签名、改过的包、多签名、本机装的是别的签名包）都提前说明并建议用 PC 端 `tools/install.ps1`，不等系统安装器报 `INSTALL_FAILED_UPDATE_INCOMPATIBLE`；
5. `canRequestPackageInstalls()` 为假时跳 `ACTION_MANAGE_UNKNOWN_APP_SOURCES`（`package:` 本应用），授权后返回再点安装；
6. `ACTION_VIEW` + `application/vnd.android.package-archive` 交给系统安装器，读权限通过 `FLAG_GRANT_READ_URI_PERMISSION` 临时授予 `UpdateProvider`。

更新状态（`UPD_*`、`updBusy`、`updCancel` 等）是 `SettingsActivity` 的**进程级静态字段**，`updBusy` 的读写统一在 `UPD_LOCK` 锁内（1.8.2 统一锁风格，后台线程结束时也在锁内清闸），页面只通过弱引用挂着当前存活实例，后台线程改完状态统一 `notifyUpdate()` 到主线程重画。1.8.5 起状态名与迁移决策（点击动作、检查成功/失败、缓存同步、服务授权返回刷新）抽到纯类 `UpdateCoordinator`，设置与状态文件读写抽到纯类 `SettingsRepository`，Activity 只保留线程、Handler 与系统安装器调用。效果：下载中退出设置页不会取消任务，再进来能接上实时进度，也不会回到空闲再点一次「下载并安装」；`AppUpdate.download()` 里另有进程级 `downloading` 锁兜底，同一时刻只允许一个线程写 `app.apk.part`。已下载状态（`UPD_DOWNLOADED`）主按钮是「安装 X」，旁边保留次要按钮「重新检查」——重新检查发现同一版本且缓存包还在时仍停在已下载状态，不强制重下；缓存被系统清掉则退回「检查更新」。点「安装」后的签名比对在后台线程做（`updInstalling` 单飞防连点重复拉起安装器），不卡主线程。从「安装未知应用」授权页允许后返回设置页时（1.8.3），`syncUpdateCache()` 通过 `UpdatePolicy.grantedResumeMsg()` 把过期的权限引导刷回「已下载…点下面安装」，不必再点一次安装才更新提示。

**信任模型（1.8.2 写明并加固）**：`app.apk.sha256` 与 `app.apk` 来自同一个 Release、同一条 HTTPS 链路，所以 sha256 只能防传输损坏，防不了发布源（仓库或 Release 资产）被篡改；真正的防线是三层——App 内 `signatureProblem()` 先要求下载包恰好由写死的官方发布证书签名（`UpdatePolicy.RELEASE_CERT_SHA256`），再比对本机已装包签名，最后系统安装器还会做自己的同签名检查。写死指纹后，即使本机已装的是别人签的包，下载包也无法仅凭"与本机同签名"过关；不要把"校验通过"理解成"发布源一定没被篡改"的替代品，指纹只保护"这个包确实是官方 keystore 签的"。换发布 keystore 时必须同步更新该常量：旧版本 App 内置旧指纹，无法应用内升级到新钥匙签的包，只能走电脑端卸载重装流程。`version.txt` 写失败时 `AppUpdate.download()` 会把 `app.apk` 一起删掉并报错（1.8.2 起），不留没有版本标记的包。

**签名被拦是终态（1.8.2）**：`signatureProblem()` 非空时进入 `UPD_BLOCKED`（不是 `UPD_ERROR`）。`syncUpdateCache()` 只在空闲 / 已是最新 / 普通出错时按缓存切状态，不会把 `UPD_BLOCKED` 覆盖成 `UPD_DOWNLOADED`——1.8.0/1.8.1 里签名不符的提示一离开设置页就被"已下载可安装"顶掉，回来还能再点一次安装。现在只有用户点「重新检查」才会离开这个状态。

`UpdateProvider` 只读：`exported=false`、`grantUriPermissions=true`，uri 只认 `content://com.libai4hao.fpsoverlay.update/app.apk` 一条，`openFile` 只允许 `"r"`，目标用 `getCanonicalFile` 钉死在 `cache/update/app.apk`；没有 AndroidX 的 FileProvider，这几条就是路径越权的全部边界。

隐私影响：1.7.x 的「不申请网络权限」不再成立——manifest 新增 `INTERNET` 与 `REQUEST_INSTALL_PACKAGES`。网络只在点「检查更新」时访问 github.com / api.github.com（全 HTTPS，重定向手动逐跳校验协议，最多 5 跳），不轮询、不后台上报；不采集也不上传任何本地数据。装成新包后由系统发 `MY_PACKAGE_REPLACED`，`BootReceiver` 照旧把浮层服务拉起来。

已知边界：GitHub API 未登录限额 60 次/小时/IP（共享出口 IP 或反复点时容易撞上，1.8.2 起 403 / 429 会直接提示"可能是 GitHub 未登录访问限额"）；GitHub 不可达时给的是「连不上 GitHub / 超时」提示，可换网络或走 PC 端 `tools/install.ps1`；系统缓存可能清掉已下载的包（重新下载即可，`version.txt` 缺失时不会误报「已下载」）。应用内更新只换 APK：`/data/local/tmp` 里的采集脚本要另行部署（Shizuku 启动采集或电脑端），两边版本不一致时设置页的「采集脚本」一行会提示「采集脚本需重新部署」（见 7.5 与第 12 节的 `fpsd.ver`）。

## 14. 1.8.5 结构治理与跨端契约

1.8.5 只做外审提出的 P1/P2/P3 治理项，不改用户可见行为：

- **服务拆分**：`OverlayService` 只做协调者，读数选择与解析在 `OverlayReader` / `OverlaySample`、`overlay.state` 格式化与写入在 `OverlayStateStore`、add 重试/停止与 guard 恢复策略矩阵在 `OverlayLifecycle`、窗口 View / LayoutParams / 几何同步在 `OverlayWindowController`。`OverlayLayout` 仍是唯一的窗口几何状态机。
- **历史与设置拆分**：`HistoryStore` 保留常量、模型与兼容委托入口；`HistoryParser` / `HistoryAnalyzer` / `HistoryExporter` 分别负责解析、统计、导出；`HistoryNaming` 承接导出日期命名。`SettingsActivity` 接入 `UpdateCoordinator` 与 `SettingsRepository`。
- **PowerShell 纯函数拆分**：`tools/lib/Common.ps1` 变成兼容加载器，dot-source `BuildEnvironment.ps1` / `AndroidDevice.ps1` / `HistoryCsv.ps1` / `ReleaseSecurity.ps1` / `ShizukuDependencies.ps1`；`tools/start-mobile.ps1` 的前台服务启动失败分类走 `Resolve-OverlayServiceStart`。
- **跨端契约**：`scripts/fpsd_guard.sh` 的 `reading_active()` 与 App `Reading` / `OverlayReader` 对首 token 三态、6 秒新鲜度、候选顺序（mtime 新→旧，平局 `/data/local/tmp` 优先）保持一致，共享夹具 `tests/contracts/reading_selection.tsv` 同时驱动 Java 与 shell 单测；规则见 `docs/contracts/runtime-protocol.md`。
- **采集脚本 P3**：不拆 `fpsd.sh` / `fpsd_guard.sh`，只补状态转换说明、关键注释与故障日志说明（见两个脚本顶部注释）。
