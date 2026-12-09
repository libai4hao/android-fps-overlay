# 日志格式与分析

## 文件

- 手机：`/sdcard/Download/DFM-FPS/fps-YYYYMMDD.csv`（按天滚动，跨天自动新建）
- 电脑：`tools\export-logs.ps1` 拉到 `logs/` 后可直接用 Excel 打开

浮层读的是另一条通路（每秒覆盖写，不累积）：

| 路径 | 作用 |
| --- | --- |
| `/sdcard/Android/data/<app>/files/fps.txt` | external files（历史路径），属主是 shell（`0660`） |
| `/data/local/tmp/fps.txt` | 同一份内容的另一份（`0644`），绕开部分 ROM 对 external files 的 FUSE/SELinux 限制 |
| `/data/local/tmp/fpsd.beat` | 采集心跳：内容是本拍开始时设备的 epoch 秒，每拍覆盖写一次；守护脚本看它的 mtime 判活 |
| `/sdcard/Android/data/<app>/files/pos.txt` | App 写入的位置（`top_left` 等）或 `off`；看护脚本读它，`off` 时不再拉起浮层 |

两份读数各自从本拍内容发布，互不依赖。发布失败时不写任何文件（也就不会刷新旧文件的时间戳），失败信息只进 `fpsd.log` 的 `publish failed` 行。

App 不认固定优先级：两份都看，**按 `lastModified` 取最新的那份**（某份写失败时会停在原地），超过 6 秒没更新就隐藏浮层。

## 字段

| 列 | 示例 | 含义 |
| --- | --- | --- |
| `time` | `21:03:47` | 采样时刻（手机本地时间，只有时分秒） |
| `fps` | `118` | 该图层**这一秒实际呈现**的帧数 |
| `hz` | `120` | 该采样窗口内**有新增帧的最高刷新率**（同一图层的 120Hz / 60Hz 桶分开累计）；整窗口零帧时为 `0` |
| `sf_avg` | `122.8` | SurfaceFlinger 自报的 `averageFPS`，按块用帧数加权后合并，仍是自上次基线起的累计均值，反应比逐秒值慢 |
| `note` | `ok` | `ok` 正常；`clamp` 超过刷新率被钳制；`stall` 本窗口只有 0–4 帧；`exit_game` 检测到游戏退到后台 |

游戏不在前台时不写样本行，每分钟最多写一条 `exit_game` 作为分隔。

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
time,fps,hz,sf_avg,note
21:03:44,118,120,122.8,ok
21:03:45,119,120,122.5,ok
21:03:46,96,120,121.0,ok
21:03:47,58,120,116.4,ok
21:03:48,104,120,115.1,ok
```

同一时段结算界面（游戏自身限 30）：

```
21:10:02,30,60,29.6,ok
21:10:03,31,60,29.8,ok
```
