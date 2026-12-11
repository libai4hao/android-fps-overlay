# 日志格式与分析

## 文件

- 手机（人看）：`/sdcard/Download/DFM-FPS/fps-YYYYMMDD.csv`（按天滚动，跨天自动新建）
- 手机（App 看）：`/sdcard/Android/data/com.libai4hao.fpsoverlay/files/history/fps-YYYYMMDD.csv`
- 电脑：`tools\export-logs.ps1` 拉到 `logs/` 后可直接用 Excel 打开

**双写，不是复制**。1.5.0 起同一行追加两次：一份进 `Download/`（人看、电脑端工具用），一份进 App 的 `files/history/`（App 读它做历史页，不用碰分区存储、不用申请任何存储权限）。两路各自判失败——`Download` 写不了只影响电脑端，历史照常；反之亦然；采集本身永远不受影响。不能写成"写完主文件再 `cp` 一份"：一天 500KB、每秒一次就是 0.5MB/s 的持续写放大。

单文件超过 2MB 就换号成 `fps-YYYYMMDD-2.csv`（再满则 `-3.csv`）接着写。一天重度 4 小时约 560KB，2MB 只是保险丝。

保留 30 天：`fpsd_guard.sh` 每小时按 mtime 清理 `files/history/` 与 `Download/DFM-FPS/` 里超过 30 天的 `fps-*.csv*`。

浮层读的是另一条通路（每秒覆盖写，不累积）：

| 路径 | 作用 |
| --- | --- |
| `/sdcard/Android/data/<app>/files/fps.txt` | external files（历史路径），属主是 shell（`0660`） |
| `/data/local/tmp/fps.txt` | 同一份内容的另一份（`0644`），绕开部分 ROM 对 external files 的 FUSE/SELinux 限制 |
| `/data/local/tmp/fpsd.beat` | 采集心跳：内容是本拍开始时设备的 epoch 秒，每拍覆盖写一次；守护脚本看它的 mtime 判活 |
| `/data/local/tmp/fpsd-hist.txt` | 直方图滑动窗口：最近 10 拍各一行 `<图层id> <p2p> <d2p>`，用来算 P95；换层/退后台时清空 |
| `/data/local/tmp/fpsd.pid` | 当前采集进程 pid，启动时自检"是否已有实例在跑" |
| `/sdcard/Android/data/<app>/files/pos.txt` | App 写入的位置（`top_left` 等）或 `off`；看护脚本读它，`off` 时不再拉起浮层 |
| `/sdcard/Android/data/<app>/files/mode.txt` | 显示形态：`minimal`（默认，只有帧率）/ `standard`（加帧间隔·卡顿·温度）/ `chart`（再加 40 拍折线）。1.6.x 的 `compact` 等同于 `standard`；读不到、写坏都按 `minimal`。App 的读线程与 `pos.txt` 同一条通路读，读到就切，不需要额外命令通道 |
| `/sdcard/Android/data/<app>/files/overlay.state` | App 的服务健康状态：`beat=<epoch秒> attached=<0|1> retry=<n> stopping=<0|1> pos=<位置|off>`，读线程每 2 秒覆盖写一次；看护脚本据此区分"进程在"和"Service 在跑" |

两份读数各自从本拍内容发布，互不依赖。发布失败时不写任何文件（也就不会刷新旧文件的时间戳），失败信息只进 `fpsd.log` 的 `publish failed` 行。

读数的内容是 `<fps> <hz> <帧间隔P95> <卡顿%> <电池℃>`：

- 第 3 列是 10 秒窗口算出的 P95（ms），窗口还没算出来时是 `-`；
- 第 4 列（1.6.0 起）是**这一秒**的卡顿帧占比 = 本拍 `jankyFrames` 增量 ÷ 本拍新增帧数，`0.0` 表示这一秒确实没卡，`-` 表示取不到（换层、刚启动、没有上一拍）；
- 第 5 列（1.6.0 起）是电池温度（℃，整数，毫摄氏度 ÷1000 向下取整）。采集侧先按 `battery` / `mtktsbattery` / `battery_therm` / `socd` / `cpuss-0` / `skin-msm-therm` 的白名单顺序认 thermal 节点；一个都没命中时再退一步，取 type 里带 `*batt*` 的第一个 zone（不同厂商命名不一样）。内核 thermal 的 `temp` 一律按**毫摄氏度**解释（`27900` → 27℃、`8500` → 8℃），÷1000 后只认 1–120℃，读不到或者越界都是 `-`——**不按量级猜单位**，否则 8.5℃ 会被猜成 85℃；
  - 白名单与 `*batt*` 都没命中时（部分精简 ROM 没有这些节点），退到 `dumpsys battery` 的 `temperature`（Android 官方 0.1℃ 口径，`279` → 27.9℃ → 27，与 thermal 同一套向下取整）；它也读不到或给 0 时写 `-`；
- 游戏不在前台时整行是 `-- 0`。

老版本采集脚本只写前两列或三列，App 按列数退化显示；老版本 App 只读前三列，后两列被忽略。两个方向都不需要同时升级。

App 不认固定优先级：两份都看，**按 `lastModified` 取最新的那份**（某份写失败时会停在原地），超过 6 秒没更新就隐藏浮层。

## 字段

**表头即版本**。v1 是前五列，v2（1.4.0 起）在尾部追加四列，v3（1.5.0 起）再追加 `pkg`；前面各列的位置与含义始终不变，按表头取列就不会错位。

| 列 | 示例 | 含义 |
| --- | --- | --- |
| `time` | `21:03:47` | 采样时刻（手机本地时间，只有时分秒） |
| `fps` | `118` | 该图层**这一秒实际呈现**的帧数 |
| `hz` | `120` | 该采样窗口内**有新增帧的最高刷新率**（同一图层的 120Hz / 60Hz 桶分开累计）；整窗口零帧时为 `0` |
| `sf_avg` | `122.8` | SurfaceFlinger 自报的 `averageFPS`，按块用帧数加权后合并，仍是自上次基线起的累计均值，反应比逐秒值慢 |
| `note` | `ok` | `ok` 正常；`clamp` 超过刷新率被钳制；`stall` 本窗口只有 0–4 帧；`leave` 刚检测到游戏不在前台（只标记时刻）；`resume` 切回游戏后的第一份读数；`exit_game` 检测到游戏退到后台 |
| `dropped` | `2` | 这一秒新增的 `droppedFrames`（累计值差分，负数按 0） |
| `jank` | `1` | 这一秒新增的 `jankyFrames`（同上） |
| `interval_p95` | `33` | 最近 10 拍窗口内**帧间隔**（`present2present`）的 P95，单位 ms：16≈60fps、33=掉一帧、50 以上肉眼可见卡 |
| `latency_p95` | `26` | 同一窗口内**上屏延迟**（`desired2present`）的 P95，单位 ms，更接近"手感" |
| `pkg` | `com.tencent.tmgp.dfm` | 这一行的目标包名（1.5.0 起）。`TARGET_PKG` 只有一个包时它就等于那个包；写了多个包（空格分隔，1.6.2 起）时，这里是**这一拍前台命中的那个**。`exit_game` 行这一列一直是空的（与 1.5.0 起的行为一致，它只是一个"这局结束"的标记） |

老 ROM 或刚换层、刚重启时，`dropped`/`jank` 可能是空，`interval_p95`/`latency_p95` 可能是 `-`：**空和 `-` 都是"没有数据"，不是 0**。0 表示"这一秒确实没丢帧"。

游戏不在前台时不写样本行，每分钟最多写一条 `exit_game` 作为分隔（尾部五列留空，凑满十列）。

**离开与回来各有一条标记行**（1.7.3 起）：

- `leave`：检测到游戏不在前台的**那一刻**写一条，`fps`/`hz` 与尾部五列留空，只有 `pkg` 填离开前的那个包。它不带读数——离开前的最后一份读数就是它上面那一行，带上会让历史统计把同一拍算两遍。之后这段空窗才开始每分钟一条 `exit_game`。
- `resume`：切回游戏后的**第一份**读数。那一拍的帧差跨了整个离开时间，算出来必然是假的低帧率和大卡顿，所以 `interval_p95` 写 `-`、`jank` 留空，`note` 记 `resume`。统计卡顿率时按 note 把这一拍排除；`fps` 列本身仍是这一拍真实呈现的帧数。

对局中切出去回个消息再切回来，CSV 上就是 `…,ok` → `…,leave` → `…,exit_game` → `…,resume` → `…,ok`。App 的折线按"3 拍没新点就断开"处理，15 秒的切屏自然断成两段，不会连出一条横穿空窗的直线。

## 帧时间与丢帧是怎么来的

`timestats` 的 `droppedFrames` / `jankyFrames` 与 `present2present` / `desired2present` 直方图都是**自统计开始起的累计值**，直接用会得到"从开机到现在"的分布，所以都要差分：

- 丢帧/卡顿：每秒与同一图层的上一拍相减，得到这一秒的增量；
- P95：`fpsd.sh` 把最近 10 拍的直方图（`<图层id> <p2p> <d2p>`）存进 `/data/local/tmp/fpsd-hist.txt`，`frame_pct.awk` 拿首末两拍相减，按帧数累计到 95% 落在哪个 1ms 桶。窗口不足 3 拍、窗口内换过图层、计数器被重置时不出数（`-`）。

为什么是 10 秒：1 秒窗口只有 30–120 帧，第 95 帧随一帧抖动就换桶；10 秒窗口有几百到上千帧才稳定。代价是数值反应慢 10 秒左右——**看瞬时卡顿用 `fps`/`note`，看整体手感用 P95**。

## 快速分析

PowerShell（不用装别的东西）：

```powershell
# 本次导出的整体分布
$r = Import-Csv .\logs\fps-20261208.csv | Where-Object { $_.fps -match '^\d+$' }
$f = $r | ForEach-Object { [int]$_.fps }
"样本 {0}  平均 {1:N1}  中位 {2}  P5 {3}" -f $f.Count, ($f | Measure-Object -Average).Average,
    ($f | Sort-Object)[[int]($f.Count/2)], ($f | Sort-Object)[[int]($f.Count*0.05)]

# 低于 90 的时间点
$r | Where-Object { [int]$_.fps -lt 90 } | Select-Object -First 20

# v2：丢帧合计与最卡的几秒（按丢帧排序）
($r | Where-Object { $_.dropped -match '^\d+$' } | Measure-Object -Property dropped -Sum).Sum
$r | Where-Object { $_.dropped -match '^\d+$' } | Sort-Object { [int]$_.dropped } -Descending | Select-Object -First 10
```

awk（在手机上直接看）：

```sh
awk -F, 'NR>1 && $2 ~ /^[0-9]+$/ { s+=$2; n++; if($2<60) low++ } END { printf "avg=%.1f n=%d low60=%.1f%%\n", s/n, n, 100*low/n }' \
  /sdcard/Download/DFM-FPS/fps-*.csv
```

## 怎么解读

- **持续 110–120**：正常，满帧
- **80–110 抖动**：GPU/CPU 降频或场景负载尖峰，结合 `hz` 看是否掉到了 60Hz（有些 ROM 会动态切刷新率，切档瞬间掉帧是必然的）
- **稳定 30**：不是卡，通常是游戏在菜单/结算界面主动限帧，属真实值
- **个位数**：记为 `stall`，是真实样本但不必当成游戏真跑 5fps——切场景加载、锁屏、掉到后台的瞬间都长这样，对照相邻行与 `sf_avg` 一起看
- **`fps` 与 `sf_avg` 差很多**：`sf_avg` 窗口长，反应慢；差异大说明这一秒刚发生突变（进场景、切地图）

## 与"游戏助手"数值差异的定位方法

1. 在同一时刻记录两个数（截图或手抄）
2. 查对应时间点的 CSV，比对 `fps` / `hz` / `sf_avg`
3. 若助手读数是 `hz` 附近而 `fps` 明显更低 → 助手显示的是刷新率，不是出帧率
4. 若两者都偏低但助手更乐观 → 助手用的是长窗口均值，把掉帧摊平了

实测样本（120Hz 设备，S 形波动来自进入战斗）：

```
time,fps,hz,sf_avg,note,dropped,jank,interval_p95,latency_p95,pkg
21:03:44,118,120,122.8,ok,0,0,17,23,com.tencent.tmgp.dfm
21:03:45,119,120,122.5,ok,0,0,17,23,com.tencent.tmgp.dfm
21:03:46,96,120,121.0,ok,2,1,18,25,com.tencent.tmgp.dfm
21:03:47,58,120,116.4,ok,5,3,33,41,com.tencent.tmgp.dfm
21:03:48,104,120,115.1,ok,0,0,33,38,com.tencent.tmgp.dfm
```

同一时段结算界面（游戏自身限 30）：

```
21:10:02,30,60,29.6,ok,0,0,33,24
21:10:03,31,60,29.8,ok,0,0,33,24
```

v1 文件（1.3.x 及更早）仍是五列：

```
time,fps,hz,sf_avg,note
21:03:44,118,120,122.8,ok
```

`export-logs.ps1` 按表头取列，两种文件都能汇总；v1 文件不参与丢帧/P95 统计，汇总里会标一句"该文件没有丢帧数据"。

**升级到新列的那一天**：设备上当天那份文件还是旧表头（1.5 是九列，1.4 是五列）。`fpsd.sh` 追加前会比对表头，不匹配就把旧文件改名成 `fps-YYYYMMDD-v1.csv` 留档，新文件从当前表头重新开始——同一个文件里不会出现两种宽度，两个目录各判各的。历史文件不删不改。同一天迁移第二次时 `-v1.csv` 已被占用，新留档顺延成 `-v1-2.csv`（不会覆盖前一份）；改名失败就这一拍不写、下拍重试，绝不在旧文件里混入十列数据，也不截断它。表头读取失败（空输出）时按"不做判断"处理，不动文件。

`time` 列保证唯一且递增：节拍锚在 `uptime` 上、标签取自 wall clock，系统校时把时钟往回拨一下就会出现"同一秒两行、旁边一秒缺行"。现在每行都比上一行大，不比上一行大就顺延 1 秒（跨零点正常进位）。

## 切局（session）

App 的历史页按"局"聚合，切分规则（`HistoryStore` 实现，脚本不参与）：

- 遇到 `exit_game` 行 → 当前局结束，下一条有效帧行开新局
- 相邻两条有效帧行的 `time` 差 > 30 秒 → 断开
- 一局不跨日：文件按天命名、按日期分组解析，午夜那一局在文件边界处切开，不把 23:59 与 00:00 用 +24 小时接起来（接了会把两天的对局并成一局，时长也对不上）
- 同一天有多个文件（`-2.csv`、`-v1.csv`）时合并读取：按各行 `time` 排序后走上面两条规则，**不按文件强制拆局**——2MB 换号与老表头留档都是连续续写，硬拆会把一局切成两半；完全重复的行（同时间同内容）去重
- 切出来的片段里没有任何有效帧行（只有 `exit_game`）→ 不生成局

## 低帧口径

三处（主页「低帧」筛选、局详情的段列表、导出 `-low` 明细）必须用同一套判定，写死在 `HistoryStore` 里：

| 标签 | 条件 | 用途 |
| --- | --- | --- |
| 真低（Low） | `fps < 45` | 判决线：`stall`（0–4 帧）天然落在这里，不再单独记"低帧段"，否则段数虚高 |
| 没跑满（Sub-target） | `hz > 0` 且 `fps < 0.75 × hz` 且 `fps ≥ 45` | 只做标注/摘要，不切段：120Hz 屏跑 75fps 值得说一句，但不算低帧 |
| 低帧段（Low Segment） | 连续 ≥ 3 秒的「真低」，且中间无断档（相邻行 `time` 差 ≤ 1 秒） | 段记录：起止时间、持续秒数、最低 fps、段内 `jank` 合计 |

连续 1–2 秒的真低记为「短时抖动」，计入局摘要（次数与秒数），不单独成段。`hz = 0`（窗口里没有新增帧）不参与"没跑满"判断。

## 汇总口径

局级汇总一行一局，`max_interval_p95` 明确定义为**该局各秒 `interval_p95` 的最大值**，不是"重新算一遍全局分位数"——百分位数不能求均值，列名写 `max_` 就是为了不让人误读成严格 P95。同一列缺失（`-` 或空）时跳过，不按 0 计。
