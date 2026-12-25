# 安卓实时帧率浮层（免 root）

[![CI](https://github.com/libai4hao/android-fps-overlay/actions/workflows/ci.yml/badge.svg)](https://github.com/libai4hao/android-fps-overlay/actions/workflows/ci.yml)
[![Release](https://img.shields.io/github/v/release/libai4hao/android-fps-overlay)](https://github.com/libai4hao/android-fps-overlay/releases)
[![License](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)

在安卓手机上用一个几乎不挡视线的小数字，实时显示当前游戏的**实际出帧率**。
数据来自 `SurfaceFlinger --timestats`，不需要 root、不注入游戏进程、不需要抓包或录屏。`TimeStats` 是系统级共享统计资源，同时运行其他帧率 / 性能监控工具时可能互相影响（详见 [docs/troubleshooting.md](docs/troubleshooting.md)）。

> 起因：手机自带的游戏助手帧率面板要滑出来、占半个屏幕，而且数据口径不明——同一时刻它显示 120，游戏其实只跑 30。于是做了这套「采集 + 极小浮层 + 本地日志」的工具，能显示、也能事后核对。

## 特性

- **免 root**：借助 `adb shell` 的读权限采集，全部在用户态完成
- **免电脑启动**（1.6.0 起）：装了 Shizuku 就能在手机上直接把采集拉起来，不用连电脑；没装 / 没运行 / 没授权时一切照旧
- **极简显示**：11sp 帧率数字 + 9sp 明细（`帧P95 16.7ms · 卡0.0% · 电池33℃`），半透明底，默认贴左上角，可切换 6 个位置；明细可关，见[显示形态](#显示形态)
- **一眼读懂**：数字颜色按满帧比例分档（1.8.2 起）——`fps ÷ 当拍刷新率` ≥90% 绿、70–90% 黄、<70% 红，与图表档折线同一套阈值（60Hz / 锁 60 帧的游戏满帧也是绿）；`hz` 读不到时回退绝对阈值 ≥110 绿、80–109 黄、<80 红。帧时间取 10 秒窗口的 P95，比 `1000/fps` 更能看出卡顿
- **可省电（1.8.20 起）**：设置页「采样间隔」默认 1 秒一拍，可切「2 秒省电档」——采集的 dump / 解析次数减半（按约 11% 单核估算降到 5–6%，未上真机实测），5 秒内热切换不用重启采集；代价是浮层刷新慢一倍、短时掉帧会被平均掉一部分。历史统计按 `mono_ms` 自动识别周期换算，CSV 格式不变
- **能看趋势**（1.6.0 起）：图表档多一条最近 40 个采样点（约 40 秒，2 秒档约 80 秒）的折线，按帧率着色
- **不干扰操作**：窗口带 `FLAG_NOT_TOUCHABLE`，绝不拦截触摸；`FLAG_NOT_FOCUSABLE` 不抢焦点
- **可核对**：每秒写一行 CSV（出帧率 / 刷新率 / SurfaceFlinger 自报均值），能复盘整局
- **自愈**：guard 脚本每 20 秒巡检，采集进程或浮层被杀后自动拉起；App 进程在、Service 已被回收时也能识别并恢复
- **口径明确**：显示的是「该图层每秒真正上屏的帧数」，不是面板刷新率
- **可切换**（1.7.0 起）：极简 / 标准 / 图表三档，默认极简；标准与图表档主行在帧率旁标当拍刷新率（如 `118 120Hz`），第二行的 `帧P95 16.7ms` 是帧间隔 P95，与网络延时无关（见[显示形态](#显示形态)）
- **能回看**（1.5.0 起）：打开 App 就是历史页，按时间 / 游戏 / 低帧筛；点一局看低帧段；明细与汇总都能导出 CSV（走系统文件选择器，零权限）
- **能自己装新版**（1.8.0 起，1.8.2 起标为**实验性**）：设置 → 应用更新（实验性）→ 「检查更新」。只在你点它时联网：取 GitHub 最新 Release，下载 `app.apk` 并核对 `app.apk.sha256`（与包同源，只防传输损坏），再核对安装包由写死的官方发布证书签名且与本机已装版本一致，交给系统安装器覆盖安装（悬浮窗权限与历史数据保留）。防篡改靠的是官方证书指纹、同签名比对与系统安装器自己的检查；没把握时仍建议用电脑端 `tools\update.ps1`

## 显示形态

三档在设置页「浮层显示」里选，也可以直接改 `files/mode.txt`（`minimal` / `standard` / `chart`）。游戏在跑时改完浮层约 1 秒内自己切过去（读线程活跃 1 秒一拍，新样本到达即时刷新浮层；不在游戏时读线程空闲退避到 2 秒，浮层本来就隐藏），不用重启 App；1.6.x 写过的 `compact` 会被当成 `standard`，读不到或其它无法识别的值回落 `minimal`。

| 档位 | 浮层内容 | 适合什么时候用 |
| --- | --- | --- |
| 极简（默认） | 只有一个帧率数字 | 余光看着就行，画面一点不挡 |
| 标准 | `118 120Hz` + `帧P95 16.7ms · 卡0.0% · 电池33℃` | 想知道这一秒卡不卡、机器热不热 |
| 图表 | 标准 + 最近 40 个采样点（约 40 秒）的折线 | 看趋势：偶发掉帧、持续低帧 |

下面是同一台机器（一加 Ace 5 / Android 17）在对局中的实拍（1.8.8），浮层固定在左上角。截图只裁了浮层附近，所以和游戏自己的计数、准星、提示叠在一起——这是贴角落的常态，不是渲染错误：

| 极简 | 标准 | 图表 |
| --- | --- | --- |
| <img src="docs/images/mode-minimal.png" width="230" alt="极简档：只有一个帧率数字"> | <img src="docs/images/mode-standard.png" width="230" alt="标准档：主行帧率加刷新率，第二行帧P95、卡顿、温度"> | <img src="docs/images/mode-chart.png" width="230" alt="图表档：标准内容加一条折线"> |

标准与图表档主行在帧率右侧标当拍刷新率（如 `118 120Hz`，`hz` 读不到时只显示数字）；第二行三个数：`帧P95` 是**帧间隔 P95**（95% 的帧间隔不超过这个值），`卡` 是这一秒卡顿帧占的比例，最后是温度（`电池33℃`）。正常机器上的温度就是电池温度；某些 ROM 没有电池温度节点，采集侧会退到 SoC / CPU 并如实写 `SoC45℃` / `CPU45℃`，不会把 SoC 温度冒充成电池温度。`帧P95 16.7ms` 和游戏 HUD 里的 `36ms` 不是一回事——后者是网络延时，两者互不影响，别拿它们互相验证。

图表档的折线 1 秒 1 点、只保留最近 40 点，按「这一拍的帧率 ÷ 它自己那一拍的刷新率」着色：≥90% 绿、70–90% 黄、<70% 红——对局中系统把屏幕切到 60Hz 的那几秒不会被误判成掉帧，切回来之后历史也不会集体变色。纵轴上限取目标刷新率与 60Hz 中的较大值。退出游戏再进来时，空 5 秒以上就断开重画，不会把上一局的尾巴接在这一局前面（1.8.20 起由 3 秒放宽到 5 秒，2 秒省电档丢一拍 4 秒也不断线）。

## 架构

```
dumpsys SurfaceFlinger --timestats -dump        （每秒一次）
        │
        ▼
   fpsd.sh（在 adb shell 里跑，uid 2000）
        ├─ 写 fps.txt：external files + /data/local/tmp（0644），内容 "<fps> <hz> <帧间隔P95> <卡顿%> <温度℃> <温度来源>"
        │      └─► Overlay App 活跃时每 1 秒（空闲退避 2 秒）按更新时间择优读，新样本到达即时刷新，按档位显示（极简 / 标准 / 图表）
        ├─ 写 fpsd.beat：采集心跳，给守卫判活（不经过上面的落盘）
        ├─ 写 fpsd.log：采集与守卫共用的运行日志（每 60 秒一行 `stat` 记录采集拍数、失败计数与耗时），超过 1MB 就挪成 fpsd.log.1（只留一份）
        └─ 追加 CSV（双写）：Download/DFM-FPS/ 与 App 的 files/history/ 各一份（每秒一行）

Shizuku（可选，1.6.0）：App 把 assets 里的脚本释放到 files/scripts/，
由 shell 复制到 /data/local/tmp 并起 guard —— 与电脑端部署落到同一组路径

Overlay App（每 10s，attached/pos/retry 变化立即写）：写 files/overlay.state 服务心跳，guard 靠它区分"进程在"和"Service 在跑"
fpsd_guard.sh（设备端，每 20s）：采集进程没了就拉起；心跳停 120s 就重启；浮层服务失联/冻结时直接起服务（不拉起界面）
keepalive.ps1（电脑端，每 15s）：连 guard 都被 ROM 清了，就经 adb 再拉起来
```

三层职责划分是刻意的：**采集要 shell 权限，显示要悬浮窗权限，两者都拿不到时就无法工作**，拆开后任何一层挂了都能单独重启。

## 快速开始

前置条件：Android 8.0+、电脑装好 `adb`、手机打开 USB 或无线调试。

1. **构建 APK**（或使用 Releases 里的成品）：见 [docs/build.md](docs/build.md)
2. **安装**：`adb install -r app.apk`（Releases 的包用固定的发布签名，后续版本可直接覆盖安装；**1.7.5 起包名换成 `com.libai4hao.fpsoverlay`，从 1.7.4 及更早升级必须先卸载旧版**——两版共用 `/data/local/tmp` 下的采集进程与 `fps.txt`，装在一起会互相顶掉；从 v1.2 及更早升级同理，见 [docs/build.md](docs/build.md)）
3. **给悬浮窗权限**：设置 → 应用 → 特殊应用权限 → 悬浮窗 → 找到「帧率浮层」并打开
   （这一步多数 ROM 无法用 adb 授予，必须手动点一次）
4. **一键部署**：双击 `tools/start-mobile.cmd`
   脚本会自动找到 adb 和设备，推送 4 个设备端文件（2 个 shell 脚本 + 2 个 awk 解析器）、起守护、拉起浮层并自检
   自检不只看"东西在不在"：读数还要格式合法、6 秒内更新过；连更新时间都取不到时按"未知"处理，同样不算通过。失败会以退出码 1 指出卡在哪一项
5. **进游戏**：屏幕左上角出现小数字；退到桌面或读数失效（超过 6 秒没更新）浮层自动隐藏

想一步到位（新手机 / 重装）：双击 `tools\install.cmd`（即 `tools\install.ps1`）——下载最新 Release 的 APK 并核对 sha256 → 保数据装包 → 打开悬浮窗权限页并等你打开 → 推送采集脚本、拉起浮层并自检。上面的第 2–4 步它都替你做（换签名时自动备份/恢复位置与历史），不需要 `gh` CLI。已经部署过只想升级 APK 时用 `tools\update.ps1`，或者直接在手机上点 设置 → 应用更新 → 「检查更新」（1.8.0 起，详见 [docs/build.md](docs/build.md#应用内更新180)）。

不想连电脑的话，第 4 步可以换成手机本地启动（1.6.0 起）：手机装 [Shizuku](https://shizuku.rikka.app/) 并启动服务 → 打开 App → 设置 → **免电脑启动** → 点「用 Shizuku 启动采集」。它会授权一次、把随包脚本部署到 `/data/local/tmp` 并起守护，判活仍看 `fpsd.beat`。注意无 root 时 Shizuku 每次重启都要重新启动一次，所以这是"免电脑启动"，不是"开机自启"。**Android 17 起系统收回了 shell 的授权权限，Shizuku 免电脑启动在这类系统上不可用**：设置页会标出「当前系统不支持授权」并提示改用电脑端 `start-mobile`（1.8.2 起，不再让人反复点授权）；已就绪的路径（如 root 起服务）不受影响。这项功能暂停迭代，等上游兼容方案或系统权限机制变化后再恢复验收。

脚本不写死任何路径和设备，`-Serial` / `-Package` 参数可覆盖（`-Package` 可空格分隔写多个游戏，只采前台那个）；只装了 `adb` 没配环境变量也能自动探测常见安装位置。

## PC 端替代方案（不装 App）

`tools/pc-overlay/` 下有一套不经 App、只用 adb 读 `dumpsys SurfaceFlinger --timestats` 的脚本，适合只想在电脑上看帧率的情况（目标包默认 `com.tencent.tmgp.dfm`，用 `-Package` 可改）：

- **置顶浮窗**：双击 `tools/pc-overlay/启动帧率浮窗.cmd`（即 `dfm-fps-overlay.ps1`），1 秒一拍，显示 FPS / 刷新率 / 5% 低帧 / 抖动% / 大核频率 / 电池温度与最近 180 秒曲线；CSV 默认追加到 `tools/pc-overlay/fps-logs/fps-YYYYMMDD.csv`（跨午夜自动换新文件），窗口位置记在同目录（运行态，不入库）。`-Console` 走纯命令行，`-Csv` 指定 CSV，`-Serial` 指定设备。原先另放的旧版监视器已并入本脚本并删除，只保留这一套。
- **一键部署 + 拉起 App**：双击 `tools/pc-overlay/启动手机帧率显示.cmd`（即 `手机帧率显示_启动.ps1`），与 `tools/start-mobile.cmd` 完全相同（薄包装，只转调上一级 `tools/` 下的 start-mobile 脚本，部署逻辑只有一份）：推 `scripts/` 下 4 个设备端文件（2 个 sh + 2 个 awk）到 `/data/local/tmp`，重启采集与守护，再静默拉起浮层 App。可传 `-Serial`；`-Wireless <ip:端口>` 是本入口独有，先 `adb connect` 再交给 start-mobile。

浮窗与启动脚本查找 adb 的顺序一致：`-Adb` → `ADB_PATH` 环境变量 → `PATH` → 常见安装目录（`%LOCALAPPDATA%\Android\Sdk\platform-tools` 等）。

## 日志

| 位置 | 说明 |
| --- | --- |
| 手机 `Download/DFM-FPS/fps-YYYYMMDD.csv` | 每秒一行，直接可用文件管理查看或分享 |
| 手机 `files/history/fps-YYYYMMDD.csv` | 同一份数据的另一写（1.5.0 起），给 App 的历史页读；两边都保留 30 天，单文件满 2MB 换号成 `-2.csv` |
| 电脑 `tools/export-logs.cmd` | 拉到本地 `logs/` 并输出平均值、低帧时段清单、丢帧合计与 P95 |
| 电脑 `tools/migrate-history.ps1` | 把 `Download/DFM-FPS`（以及旧包的 `files/history`）并进 App 的历史目录：App 那份起点晚（换包名 / 换签名重装）时，历史页能补齐到更早的对局。按"同一拍"去重，重复跑不会写重（1.7.7 起） |

CSV 共十二列（1.8.7-C 起）：`time,fps,hz,sf_avg,note,dropped,jank,interval_p95,latency_p95,pkg,mono_ms,session`。前五列与 1.3 及更早版本一致；`dropped`/`jank`/`interval_p95`/`latency_p95` 是这一秒的丢帧/卡顿增量与 10 秒窗口的 P95（1.4.0 起）；`pkg` 是目标包名（1.5.0 起）；`mono_ms` 是采样时的单调毫秒（`/proc/uptime`，不受改时影响）、`session` 是采集进程会话标识（1.8.7-C 起，用于区分进程重启/设备重启/改时/真实中断）。历史页每局展示采集完整率、缺失秒数、采集异常与低帧区间。字段、切局与低帧口径见 [docs/data-format.md](docs/data-format.md)。

## 数据口径（为什么常和游戏助手对不上）

| 来源 | 含义 | 取值方式 |
| --- | --- | --- |
| 本工具 | 目标图层**每秒实际呈现**的帧数 | `totalFrames` 差分 ÷ 真实耗时 |
| SurfaceFlinger `averageFPS` | 同一图层的均值 | 自上次基线起的累计值，反应慢 |
| 游戏助手一类面板 | 常见为**屏幕刷新率**或长时间窗均值 | 因此菜单里常显示 120，而游戏只有 30 |
| 游戏 HUD 的 `36ms` | 网络延时（RTT），走的是服务器往返 | 与帧间隔无关；浮层的 `帧P95 16.7ms` 是本地渲染节奏，两者不必相等 |

实测对照：出帧率 118 时 `averageFPS` 是 122.8，差异来自取样窗口；而在 60Hz 的结算界面，两者都掉到 28–32，此时若面板仍写 120，就能确认它读的是刷新率。

## 已知限制

- **重启手机后要重新拉起采集**：无 root 时 shell 进程不会开机自启。用电脑跑一次 `start-mobile.cmd`，或用手机上的 Shizuku 点一次「用 Shizuku 启动采集」——Shizuku 自己同样没有 root 开机自启，重启后要先重新启动服务。浮层 App 有开机广播自启（`BOOT_COMPLETED` 等系统广播，ROM 可能裁剪），但没有采集脚本就没有数据
- **敏感界面会被系统隐藏**：悬浮窗授权页、安装器等界面会强制隐藏第三方悬浮窗（防点击劫持），这是系统行为，不是 bug
- **只统计指定包的 SurfaceView 图层**：同包有多个 SurfaceView 时按帧差选当前出帧的那个；分屏、小窗、多实例场景需要自行调整匹配规则（`scripts/fpsd.sh` 顶部）
- **采集精度约 ±1 帧**：1 秒窗口的固有误差；需要更细粒度可自行把窗口改长或加平滑
- **画面长时间完全冻结时日志有空档**：连续 3 秒零帧会重建基线，因此只保证记下开头几条 `stall`，之后到重新出帧前可能没有样本行
- **点了「关闭浮层」就不会自己回来**：位置记在 `files/pos.txt`，写成 `off` 后守护脚本也不再拉起；想恢复改回 `top_left` 或重跑 `start-mobile.cmd`
- **想彻底不记录要另外点「停止采集」**：`pos.txt` 只管藏浮层，采集与 CSV 照常；设置页的「停止采集」写 `files/collect.txt=off`，采集侧 5 秒内清显示、关 TimeStats 后退出，守护脚本也不再拉起（1.7.9 起）
- **`hz` 是窗口内的最高刷新率**：同一秒里从 120Hz 切到 60Hz 时，只有真正出现过新增帧的档位才计入；整窗口零帧记 `0`
- **P95 有约 10 秒的滞后**：帧间隔/上屏延迟的 P95 是 10 秒滑动窗口的统计（1 秒窗口帧数太少、百分位不稳）。看"刚刚这一下卡不卡"用 `fps`/`note`，看整体手感用 `interval_p95`/`latency_p95`
- **通知被关掉不影响浮层**：Android 13 起通知是运行时权限，首次打开会申请一次；拒绝后前台服务与浮层照常工作，只是通知栏没有常驻条目。通知栏那条带一个「关闭浮层」按钮（1.4.9 起），点它等于在菜单里选「关闭浮层」，`pos.txt` 一起写成 `off`，看护脚本不会再把浮层拉起来；**点通知本体只打开历史页，不会关浮层**（1.8.2 起；此前本体与按钮共用同一条关闭命令，游戏中下拉通知栏误触就会把浮层关掉）
- **对局中偶发的 30 帧段来自系统切刷新率**：一加的场景策略会直接把游戏切到 60Hz（`OplusVrrScenePolicy`），持续 2–6 秒，CSV 里表现为 `fps≈30 / hz=60`。判断与缓解见 [docs/troubleshooting.md](docs/troubleshooting.md)
- **应用内更新只接受官方发布证书签名且身份对得上的包**：下载包必须恰好由写死的官方发布证书签名（`UpdatePolicy.RELEASE_CERT_SHA256`），且包名 = 本应用、versionName = 本次 Release 声明、versionCode 严格大于本机已装（1.8.2 起；同签名不等于同一个应用 / 同一版本），再要求与本机已装包同签名；手机上的包是发布签名时可覆盖升级，本地调试签名、改过的包、多签名包、错误包名或版本异常会被提前拦下并提示（终态提示，重回设置页也不会被盖掉），请改用电脑端 `tools\install.ps1`
- **应用内更新只换 APK，不换采集脚本**：`/data/local/tmp` 里的脚本要另行部署（Shizuku 启动采集或电脑端 `start-mobile`）。`fpsd.sh` 启动时会写 `/data/local/tmp/fpsd.ver`，设置页「状态自检 → 采集脚本」显示脚本版本，与 App 版本不一致时提示「采集脚本需重新部署」（1.8.2 起）；同一处还展示 `fpsd.log` 末尾 3 行，没接电脑也能看采集卡在哪
- **大厅 / 结算 ≈30 帧，不算进对局均值（统一算大厅）**：打完后停在结算/仓库界面，游戏锁 30fps、屏幕跑 60Hz，这段会明显拉低平均帧。1.8.2 起单局详情同时给出「对局平均 / 最低帧率」（排除局首 / 局尾大厅，大厅与结算统一算大厅）与「前台平均 / 最低帧率」（含整段前台）、「大厅时长」（按时间跨度算）；1.8.6 起局中 5–18 秒的短掉档不再算大厅，照常计入对局口径与低帧段。历史列表的「对局均 / 最低」、低帧段与最低帧率告警色都按对局口径，无大厅样本时两套数字相等、只列对局口径
- **只测渲染侧，不定位角色漂移的根因**：本工具不采集触摸输入时序、陀螺仪、触控到显示延迟与网络 RTT / 丢包，只能说明漂移发生时有没有伴随渲染卡顿，不能单凭 FPS 日志判断根因；短期不扩展这些采集模块
- **真机验证覆盖范围**：只在 一加 PKG110（Android 17 / ColorOS / mksh）上做过真机验收；Android 8–16 与其他 ROM 按代码路径理论支持，但没有真机验证。Android 17 起系统收回 shell 的授权权限，手机端 Shizuku「免电脑启动」在这类系统上不可用（见上文「免电脑启动」），只能用电脑端 `start-mobile`；应用内更新、Shizuku 启动采集的端到端链路也未真机验证过

## 目录结构

```
app/            Android 悬浮窗工程（除 libs/ 的 Shizuku 外无第三方依赖，纯 framework API）
  AndroidManifest.xml
  src/com/libai4hao/fpsoverlay/
  res/            只有图标：mipmap-* 五档 legacy PNG + mipmap-anydpi-v26 自适应图
libs/           第三方纯字节码依赖：Shizuku 的四个 classes.jar（来源与 sha256 见 libs/README.md）
scripts/        推到手机 /data/local/tmp 后常驻
  fpsd.sh         采集：读 timestats → 写共享文件 + CSV（含丢帧/卡顿/P95），另写采集心跳
  fpsd_guard.sh   看护：进程不在 / 心跳停了就重启，去重后回读确认
  timestats_select.awk 解析 timestats 快照、按两拍帧差挑出当前出帧的图层，并（1.8.16 起）在同一次调用里算 P95/这一秒卡顿帧、裁剪直方图窗口
  top_activity.awk 从 dumpsys activity 里取前台 Activity（topResumedActivity 优先）
tools/          电脑侧 PowerShell（自动探测 adb / 设备，跨平台）
  lib/Common.ps1  兼容加载入口（dot-source 下面 5 个主题文件）
  lib/BuildEnvironment.ps1 / AndroidDevice.ps1 / HistoryCsv.ps1 / ReleaseSecurity.ps1 / ShizukuDependencies.ps1
                 纯函数：构建环境探测、设备选择与浮层启动分类、日志/历史 CSV、发布校验、Shizuku 依赖
  build-apk.ps1   一条命令构建签名 APK
  restore-deps.ps1 按 SHA-256 还原 libs/ 里四个 Shizuku jar（源码包不带 jar 时先跑它）
  migrate-history.ps1 把公开目录的旧 CSV 并进 App 的 files/history（按拍去重、不删文件）
  start-mobile.ps1 / .cmd    一键部署并自检
  export-logs.ps1 / .cmd     导出 CSV 并汇总
  keepalive.ps1 / .cmd       电脑侧看门狗：采集进程被 ROM 清掉时自动拉起
  verify-device.ps1 / .cmd   设备侧回归冒烟：心跳、挂载、关闭不复活、再拉起恢复
  verify-uptime-sim.ps1 / .cmd 真机 32 位复验：手机 mksh 上用 1000s / 3000000s 假时钟跑真实 fpsd.sh（1.8.14）
  install-apk.ps1 / .cmd     装包并保住数据：能覆盖就覆盖，换签名时自动备份/恢复 files/
  update.ps1 / .cmd          一条命令更新：取最新 Release 覆盖安装，装完自检权限与配置
  publish-lanzou.ps1 / .cmd  发版后把 Release 资产镜像到蓝奏云，链接回写 Release 正文
  pc-overlay/     PC 端独立浮窗与一键部署（不装 App，只经 adb 读 timestats；见"PC 端替代方案"）
tests/          单测（不需要真机）
  shell/run.sh            awk/sh：解析、钳制、丢弃、换行、跨端读数契约
  shell/device-uptime-sim.sh 设备端假时钟 harness（由 tools/verify-uptime-sim.ps1 推到手机跑）
  powershell/*.Tests.ps1  Pester：设备选择、日志汇总、路径探测、浮层启动分类
  java/src/.../Tests.java Java 纯函数：帧时间/卡顿/温度列、颜色分档、目录回退、pos.txt 与 mode.txt 原子写、pos 白名单、历史切局与导出文件名、更新/生命周期状态机
  contracts/              跨端共享夹具（读数选择 TSV）
  docs/check.ps1          文档与代码一致性（版本号、协议、字段、阈值）
  run-tests.ps1           本地一次跑完四组
docs/           原理、构建、排错、数据格式、测试；跨端运行契约见 docs/contracts/runtime-protocol.md
.github/        CI（shellcheck + Pester/Java + APK 构建）与标签发布流水线
```

## 开发与测试

```powershell
pwsh -File tests\run-tests.ps1              # 四组都跑
pwsh -File tests\run-tests.ps1 -Only Pester # 只跑 PowerShell 侧
pwsh -File tests\run-tests.ps1 -Only Java   # 只跑 Java 纯函数（不需要手机）
bash tests/shell/run.sh                     # 只跑 awk/sh 侧（Windows 请用 WSL；run-tests.ps1 会自动优先走 WSL）
```

测试不依赖手机：`tests/fixtures/` 里放了真实的 `timestats -dump` 快照和构造的双图层快照，用来验证图层匹配（不会误取窗口层、不会命中相似包名）、多图层按帧差选层、帧差计算、越界丢弃、刷新率钳制与前台 Activity 解析。`fpsd.sh` 的主循环也在假 `dumpsys` / 假时钟下跑真脚本，覆盖退出游戏、发布失败、跨午夜、守护判活。详情见 [docs/testing.md](docs/testing.md)。

CI 在 Ubuntu 上跑三件事：`shellcheck` + awk 单测、Pester 与 Java 纯函数单测、用 Linux 版 SDK 工具链实际构建 APK（顺带证明构建脚本可移植）。推 `v*` 标签时 `release.yml` 拆成三个 job：`target` 解析并校验标签格式、`test` 重跑同一套测试加文档一致性检查（CI 的红点拦不住发布）、`release` 只做检出与构建签名发布——keystore 只出现在 `release` job，测试步骤里的代码碰不到；它按标签检出源码（并核对 SHA）、用 secret 里的固定 keystore 构建、校验 `versionName` 与标签一致、算 SHA-256 并发布到 Releases（缺 keystore secret 会直接失败，不会发出调试签名的包），结束时无论成败都清理临时 keystore。所有第三方 actions 固定到 40 位 commit SHA，Pester 锁 `6.2.0`（2026-12 加固）。发布签名的配置见 [docs/build.md](docs/build.md#发布签名)。

### 发版与补发

正常发版就是打标签。已经发出去的版本要重发（构建挂了、资产传坏了、想验证构建可复现），用 `workflow_dispatch` 指到**同一个标签**重跑，别挪标签、也别删了重建：

```bash
git tag -a v1.4.3 -m "v1.4.3" && git push origin v1.4.3   # 发版：打标签即触发
gh workflow run release.yml -f tag=v1.4.3 --ref main       # 补发/重跑：按该标签检出源码，覆盖同名资产
gh run watch                                              # 盯住这次运行
gh release view v1.4.3 --json assets,body                 # 核对 app.apk 与 app.apk.sha256
```

`tag` 输入就是检出目标：工作流先校验格式、按该 ref 检出、再比对 `HEAD` 与 `refs/tags/<tag>`，标签不存在或填错直接失败，不会拿主分支源码打出同版本号的包。资产用 `--clobber` 覆盖，所以 `app.apk.sha256` 可以和上一次逐字比对——两边一致就说明构建确实可复现（见 [docs/build.md](docs/build.md#字节可复现)）。

### 国内镜像（蓝奏云）

GitHub 下载慢时再镜像一份：`tools/publish-lanzou.ps1` 取 Release 资产 → 用 `app.apk.sha256` 复核 → 传蓝奏云 → 把链接写回该 Release 正文（同名先删、正文按标记块替换，重跑不堆链接）。默认手动跑：

```powershell
pwsh -File tools\publish-lanzou.ps1 -Tag v1.4.8 -DryRun   # 先裸跑一次：只校验 cookie 与目录
pwsh -File tools\publish-lanzou.ps1 -Tag v1.4.8            # 正式上传并回写正文
```

它是独立工作流 `mirror-lanzou.yml`，挂在发布后面，但**默认关闭**：仓库变量 `LANZOU_MIRROR=1` 且自托管 runner 就绪后才会自动跑。蓝奏云只是镜像，校验仍以 GitHub 上的 `*.sha256` 为准；配置、幂等规则、接口失效怎么改见 [docs/mirror-lanzou.md](docs/mirror-lanzou.md)。

## 隐私

- 应用只在 设置 → 应用更新 → 「检查更新」里访问网络（`INTERNET` 权限只用于这一件事）：手动点一次才访问 GitHub API 与该仓库的 Release 资产（全 HTTPS，核对 sha256 只防传输损坏）；平时不联网、不后台检查、不上传任何数据
- 应用内更新会申请「安装未知应用」（`REQUEST_INSTALL_PACKAGES`），只用于把下载并校验过的 `app.apk` 交给系统安装器，装不装仍由系统弹窗让你确认
- 采集脚本只读系统统计，写入的文件留在手机本地
- 仓库内不含任何设备序列号、IP、SSID、账号等标识

对外只暴露以下入口：

- `MainActivity`：纯 launcher 入口（普通打开转历史页）；**不接受位置命令或静默参数**（1.7.11 / 1.8.20 起）；`WakeActivity` 是挂 `DUMP` 权限的透明解冻入口，仅供 adb shell/root 拉起 `OverlayService`；
- `OverlayService`（1.8.4 起）：`exported=true` 但挂 `android:permission="android.permission.DUMP"`，只有 shell/root 能 `am start-foreground-service` 直接拉起（进程已冻结时 ColorOS 会拒绝，靠 App 侧 1×1 可见窗口占位防冻结），不经过 Activity、不抢焦点；无额外 extra 时幂等返回 `START_STICKY`，不改变位置/状态；
- `WakeReceiver`：给 adb 用的唤醒 / 命令广播（`--es pos off` 等）。manifest 上挂 `android:permission="android.permission.DUMP"`——这是 signature|privileged 权限，只有 shell/root 持有，普通应用发不进来，所以它不能被第三方应用用来唤醒浮层或改位置；`pos` 值还会过白名单（六个位置 + `off`，与设置页、`install-apk.ps1` 同一套，1.8.2 起），白名单之外的值只记一条警告、不落盘；
- `ShizukuProvider`（1.6.0 起）：Shizuku 客户端握手用的 provider，`exported=true` 但挂着 `android.permission.INTERACT_ACROSS_USERS_FULL`（signature|privileged），只有系统与 Shizuku 的 shell 进程够得着；它只做 binder 握手，不读也不写任何数据；
- `UpdateProvider`（1.8.0 起）：应用内更新用的只读 provider，`exported=false`、`grantUriPermissions=true`，只认 `content://com.libai4hao.fpsoverlay.update/app.apk` 一条路径、只读 `cache/update/app.apk`；只有拿到安装 Intent 临时读权限的系统安装器打得开。

## 许可

MIT，见 [LICENSE](LICENSE)。

变更记录见 [CHANGELOG.md](CHANGELOG.md)。
