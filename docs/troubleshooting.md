# 排错

先看三个现场：

```powershell
adb shell cat /data/local/tmp/fpsd.log          # 采集/看护自己的日志
adb shell cat /data/local/tmp/fpsd.out          # 采集脚本的 stdout（异常堆栈在这里）
adb shell cat /data/local/tmp/fps.txt           # 浮层会读到的那份（0644）
adb shell cat /sdcard/Android/data/com.libai4hao.fpsoverlay/files/fps.txt   # 镜像的那份
```

## 浮层不出现 / 一闪就没了

现在没有有效读数时浮层是**隐藏**而不是显示 `--`：游戏不在前台、`fps.txt` 超过 6 秒没更新、或采样本身失败，都会让浮层消失。九成是下面几种情况：

| 检查 | 命令 | 判断 |
| --- | --- | --- |
| 采集进程在不在 | `adb shell "pgrep -f '^sh /data/local/tmp/fpsd\.sh$'"` | 没有就是没启动，重跑 `start-mobile.cmd` |
| 是不是缺解析器 | `adb shell "cat /data/local/tmp/fpsd.log"` 里有 `missing awk parser` | 推送不完整，重跑 `start-mobile.cmd`（8 个文件都要在：2 个 .sh + 6 个 .awk） |
| 游戏是不是前台 | `adb shell "dumpsys activity activities" \| awk -f scripts/top_activity.awk`（脚本内部就是这么判的；手边没有仓库时可以退回 `grep -m1 topResumedActivity`，部分 ROM 只有 `mResumedActivity`） | 不是前台时脚本故意写 `-- 0`，浮层也就隐藏 |
| 图层名能否匹配 | `adb shell "dumpsys SurfaceFlinger --timestats -dump \| grep -i surfaceview"` | 一个都不到说明包名写错，或游戏用了别的层名 |
| 是否自己关掉了 | `adb shell "cat /sdcard/Android/data/com.libai4hao.fpsoverlay/files/pos.txt"` | 是 `off` 就一直不显示，点浮层 App 里的角标重新选位置即可 |
| 进程是不是被冻住了 | 见下面「切过后台就不显示了」 | `cgroup.freeze=1` 就是被 ROM 冻住 |

## 每次更新都要重新授权、重新配置、重新扫描？

典型症状：更新一版之后浮层不出来（悬浮窗权限没了）、位置回到左上角、手机上又弹一次安装扫描或 USB 调试授权。

根因只有一个：**更新时走了卸载重装**。只有卸载才会收回权限、清掉 `files/`（`pos.txt` 在里面）、让系统把应用当新装的再扫一遍。卸载的原因通常是新包与已装包**签名不同**，被 `INSTALL_FAILED_UPDATE_INCOMPATIBLE` 拒掉。

正确做法（细节见 `docs/build.md` 的「更新流程」）：

```powershell
pwsh -File tools\update.ps1
```

同签名下 `adb install -r` 是原地替换，权限、位置、系统设置全保留，装完脚本还会把四项状态查一遍。系统侧的一次性设置（做完就不再反复）：

| 现象 | 一次性处理 |
| --- | --- |
| 每次插线都弹「允许 USB 调试」 | 弹窗里勾「一律允许使用这台计算机进行调试」；之后 `adb kill-server` 也不会再问 |
| 安装时弹「正在扫描 / 安全检测」 | 设置 → 安全 → 更多安全设置 → 安装外部来源应用，关掉安装前扫描（ColorOS 在「密码与安全 → 系统安全」） |
| 更新后要重新点悬浮窗权限 | 只在卸载重装后发生；`update.ps1` 发现权限缺失会自动打开系统设置页，点一次即长期保留 |
| 切后台后浮层不回 | 电池 → 应用耗电管理 → 帧率浮层 → 允许后台活动，别让系统冻结（见上一节） |

## 切过后台就不显示了（进程被冻结）

游戏切到桌面、或者锁屏再回来，浮层就再也不出现；`pidof` 有值、服务 `isForeground=true`，看着一切正常。

原因是进程被 ROM 的 freezer 冻住了：浮层隐藏时 App 没有可见窗口，前台服务身份不足以豁免，ROM 就把它冻了。冻住的进程不再回调 `tick`，视图停在隐藏状态，只有解冻才会恢复。

```powershell
adb shell 'pid=$(pidof com.libai4hao.fpsoverlay); uid=$(awk "/^Uid:/{print \$2; exit}" /proc/$pid/status); cat /sys/fs/cgroup/apps/uid_$uid/pid_$pid/cgroup.freeze'
```

`1` 就是冻住了。1.8.4 起无读数时浮层窗口会收成 1×1 透明可见占位，正常不再被 ROM 冻结；若仍看到 `1`，在游戏外手动解冻一次（会切到 App 任务并立即 finish；**对局中不要用**，对局中 guard 也只会无焦点重试服务，绝不 `am start`）：

```powershell
adb shell "am start -n com.libai4hao.fpsoverlay/.MainActivity --ez silent true"
```

说明：在 Android 17 / ColorOS 上，进程已冻住时 `am start-foreground-service -n com.libai4hao.fpsoverlay/.OverlayService` 会报 `Error: Not found; no service started.`，`am broadcast` 与 `am unfreeze` 也解不开——只有 Activity 到前台能唤醒它。所以 1.8.4 的重点是**不让进程进入冻结**（可见窗口占位），guard 在冻结分支只每 120 秒无焦点重试起服务并记日志，不会为了浮层显示把对局切走。老版本 App 没有可见窗口占位，日志里会看到 `浮层进程被冻结` 后退回 `am start`，可据此判断要升级 APK。老版本 guard 只能手动解冻，或者重跑 `start-mobile.cmd` 刷新脚本。

## 发了位置命令但 `pos.txt` 没变（浮层没动）

`am broadcast` 打印了 `Broadcast completed: result=0` 却什么都没发生，`logcat | grep FpsOverlay` 里也没有 `wake: broadcast received`——广播根本没送到接收器。targetSdk 34 起，投递给**后台（cached）进程**的广播会被延后；本机（PKG110 / ColorOS）实测更狠：App 没有可见窗口时单独发的那条广播直接丢弃。

先唤醒、再发命令，两条一起（1.8.4 起优先用前台服务唤醒，不拉界面；旧版本服务未导出时改用 `am start -n com.libai4hao.fpsoverlay/.MainActivity --ez silent true`）：

```powershell
adb shell "am start-foreground-service -n com.libai4hao.fpsoverlay/.OverlayService"
adb shell "am broadcast -f 0x20 -n com.libai4hao.fpsoverlay/.WakeReceiver -a com.libai4hao.fpsoverlay.WAKE --es pos top_left"
```

1.7.11 起 `MainActivity` 不再接受 `--es pos`：`am start --es pos off` 只会在 logcat 里留一条"忽略 MainActivity 上的 pos 命令"，这本身是预期的（那是 1.7.10 及以前的老写法）。

## 浮层显示的读数不更新（停在上一秒的数字）

App 只在读数 6 秒内更新过时才显示数字，所以"数字不动"多半是采集侧写不出去，不是 App 卡住。先看两处：

```powershell
adb shell "tail -5 /data/local/tmp/fpsd.log"                   # 有 publish failed 就是落盘失败
adb shell "date -r /data/local/tmp/fpsd.beat +%s; date +%s"    # 心跳不走了 = 采集循环卡死
```

- **心跳在走、`publish failed` 反复出现**：`/sdcard/Android/data/<pkg>/files/` 或 `/data/local/tmp` 写不进去（空间满、FUSE/SELinux 拒绝、目录被别的进程占住）。两份文件现在各自从本拍内容发布，一份失败不影响另一份，`publish failed` 行会写出这两个路径。
- **心跳也停了**：采集循环卡死（`dumpsys` 长时间不返回等）。`fpsd_guard.sh` 会在 120 秒后重启它；也可以手动 `pkill -f '^sh /data/local/tmp/fpsd\.sh$'`，guard 立刻拉起。
- **心跳正常、CSV 有新行，浮层仍不更新**：`adb shell "ls -l /data/local/tmp/fps.txt /sdcard/Android/data/com.libai4hao.fpsoverlay/files/fps.txt"` 看哪份在更新。App 按 mtime 读较新的那份，写入失败的那份会停在旧内容上。

## 帧率有数字、下面那行帧时间不显示

帧时间来自 10 秒窗口的帧间隔 P95，窗口有效才出数：

- 刚启动 / 刚换过图层 / 计数器被 `-clear` 重置后，窗口不足 3 拍，或首末两拍不是同一条累计曲线（任何一个桶出现负增量，包括"首拍有、末拍整桶消失"）→ 直方图统计（1.8.16 起在 `timestats_select.awk` 里，原 `hist_stats.awk`）的 P95 两列输出 `- -`（CSV 写 `-`），浮层把这一行收起，FPS 照常显示
- 一直不出现：`adb shell "tail -3 /data/local/tmp/fpsd-hist.txt"` 看窗口在不在；CSV 的 `interval_p95` 列同样是 `-` 就说明是窗口问题，不是显示问题

## 进程在，浮层却一直不出现（Service 自己停了）

`pidof` 有值不代表服务在跑：有悬浮窗权限却仍 `addView` 不上时，`OverlayService` 重试到上限（约两分钟）后会 `stopSelf()`。**没权限的情况相反**：服务会原地留着、每 30 秒重看一次权限，`retry` 停在 0 附近，不会再自停自起。看状态文件：

```powershell
adb shell cat /sdcard/Android/data/com.libai4hao.fpsoverlay/files/overlay.state
# beat=1766000000 attached=0 retry=40 stopping=0 pos=top_left
```

- `beat` 是服务心跳（epoch 秒），超过 30 秒没更新就是服务没在跑；`attached=0` 就是没浮层——`retry` 接近 40 说明"有权限也加不上"，`retry≈0` 说明在等授权（`Settings → 特殊应用权限 → 悬浮窗`），两种情况都先去开权限再看
- `stopping=1` 是用户点过「关闭浮层」，guard 不会拉起；把 `pos.txt` 改回位置即可
- guard 的恢复动作有退避：权限被拒（`appops get com.libai4hao.fpsoverlay SYSTEM_ALERT_WINDOW` 为 `deny`）或游戏不在前台时不拉起，两次尝试至少隔 120 秒

## 数字一直是 0 / 12

- **一直是 0**：连续零帧现在会记为 `stall`，所以 CSV 里出现 stall 是正常记录；但如果整局都是 stall，通常是 `totalFrames` 冻结（部分 ROM 的 timestats 计数会停），脚本在连续 3 秒零帧时会 `-clear` 重建基线（不再周期性清理，避免丢样本）。仍不行就手动执行一次看差值：
  ```
  adb shell "dumpsys SurfaceFlinger --timestats -dump | grep -A3 'layerName.*SurfaceView' | grep totalFrames"
  sleep 2
  adb shell "dumpsys SurfaceFlinger --timestats -dump | grep -A3 'layerName.*SurfaceView' | grep totalFrames"
  ```
  两次数字完全相同 → 计数器不工作，本方案在这台机器上不可用。
- **一直 12**：通常是把窗口层当成了出帧层（窗口层只在 UI 变化时出帧），或游戏真的在菜单里静止。检查匹配条件是否同时包含包名与 `SurfaceView`。

## 数字跳得比刷新率还高

采样间隔抖动会放大差分结果。脚本已做两道保护：`dt` 限定 400–4000ms、结果钳到"本窗口内有新增帧的最高刷新率桶"。若仍出现，先看 CSV 的 `hz` 列：`hz=0` 表示这次采样没拿到刷新率（个别 ROM 的 dump 没有 `displayRefreshRate` 字段），此时不钳制、读数就是原始差分值；需要硬性上限时可临时在 `fpsd.sh` 里把它换成固定值。

## CSV 里时间戳不是逐秒 / 每十几秒缺一条

用这个一眼判断：

```powershell
pwsh -NoProfile -Command "Get-Content fps-YYYYMMDD.csv | Select-Object -Skip 1 | ForEach-Object { ($_ -split ',')[0] } | Group-Object | Where-Object Count -gt 1"
```

- **约每 18 秒缺一条、整局平均 1.06 秒一行**：旧版按"每轮补差额"排节拍（`sleep 1000-本轮耗时`），单轮的 fork/sleep 开销会累加进周期。已改为绝对锚点推进，正常情况下应当逐秒连续。
- **出现重复时间戳（同一秒两行，一行 `clamp` 一行 `ok`）**：设备上同时跑了两个 `fpsd.sh`。两个进程各 dump 一次、各写一行。查 `pgrep -f '^sh /data/local/tmp/fpsd\.sh$' | wc -l`，大于 1 就是这个问题；`fpsd_guard.sh` 和 `tools\keepalive.ps1` 现在会按 `/proc/<pid>/stat` 的启动时间保留最新实例（优先保留 `fpsd.pid` 里那个），不再按 pid 大小挑。
- **中间整整断掉几分钟**：采集进程被 ROM 清了，见下一节。

## 对局中偶发掉到 30 帧、刷新率同时切到 60Hz

现象：整局大多数秒都在 110–120，但每隔一到两分钟出现 2–6 秒的 27–31 帧，`hz` 同时变 60，之后自己回到 120。

这是**系统在切刷新率**，不是采集丢样本，也不是浮层影响。一加（ColorOS/OxygenOS）的 VRR 场景策略会直接下命令：

```
W/RefreshRate: setGameRefreshRate: rate=2
D/OplusVrrScenePolicy: VRR WMS setGameRefreshRate [com.tencent.tmgp.dfm, 60.0]
D/RefreshRate: Refresh rate changing from 120.00001 to 60.000004
```

判断依据：把 `adb logcat -d` 里 `Refresh rate changing` 的时间点和 CSV 的 `hz=60` 对齐，能逐条对上；并且这类切换在采集进程根本没跑的时候也会发生（本轮 16:06:22、16:06:49 两次，而 CSV 当时已经断了 4 分钟）。

想看现场就挂着这条命令打一局：

```powershell
adb logcat -c
adb logcat -v time -s RefreshRate:V OplusVrrScenePolicy:V DisplayModeDirector:V > vrr.txt
```

能缓解的方向（都在手机设置里，与本工具无关）：屏幕刷新率选「高」而不是「智能切换」；游戏助手里关掉智能帧率 / 自适应一类的开关。

## 结算界面的数据不要算进对局均值

一局打完后停在结算/仓库界面时，游戏自己锁 30fps、屏幕跟着跑 60Hz，CSV 会连续出现 29–31 的读数（本轮 16:11:15 之后 41 秒全是 29.7）。算平均帧率前先按时间把这段切掉，否则均值会被拉低十几帧。



| 现象 | 处理 |
| --- | --- |
| `am start` 后无窗口 | 悬浮窗权限没开。设置 → 应用 → 特殊应用权限 → 悬浮窗 → 「帧率浮层」 |
| 打开权限后仍然没有 | 1.3 起 `addView` 失败会每 3 秒重试（最多 40 次），打开开关后通常几秒内自己出现；老版本会直接 `stopSelf`，必须再 `am start` 一次 |
| 想看它到底哪一步失败 | `adb logcat -s FpsOverlay`：`addView 失败` / `浮层已挂载` / `隐藏浮层：原因` 都有 |
| 用 `appops set` 想绕过 | 不行，shell（uid 2000）没有 `MANAGE_APP_OPS_MODES`，会抛 SecurityException，必须走 UI |
| 在权限设置页/安装器里看不到 | 系统对敏感界面强制隐藏第三方悬浮窗，防点击劫持，退出这些界面即恢复 |
| 窗口有了但被状态栏压住 | 换到左右下角，或改 `OverlayLayout.geometry` 的 `y` 偏移 |

## 点了「关闭浮层」又自己回来了

浮层 App 由 `fpsd_guard.sh` 每 20 秒巡检拉起。1.3 起见 `pos.txt` 写成 `off` 就不再拉起：

```bash
adb shell cat /sdcard/Android/data/com.libai4hao.fpsoverlay/files/pos.txt   # 期望 off
adb shell 'echo top_left > /sdcard/Android/data/com.libai4hao.fpsoverlay/files/pos.txt'  # 想恢复就改回来
```

再跑一次 `tools/start-mobile.cmd` 也会把位置恢复成左上角。

## 点了「停止采集」还是有 CSV / 采集没停

「停止采集」写的是 `files/collect.txt=off`（1.7.9 起），和浮层位置是两个开关。采集侧 5 秒看一次这个文件：看到 `off` 就先写一次 `-- 0`、关 TimeStats、退出，守护脚本也不再拉起。排查顺序：

```bash
adb shell cat /sdcard/Android/data/com.libai4hao.fpsoverlay/files/collect.txt   # 期望 off
adb shell "pgrep -f '^sh /data/local/tmp/fpsd\.sh$'"                            # 期望没有输出（≤5 秒）
adb shell 'cat /data/local/tmp/fpsd.log' | tail -5                              # 期望一条 collect=off
```

- 文件是 `on` 或不存在：那就是没停机（不存在按"照常采集"处理），在设置页点一次「停止采集」
- 文件已经是 `off`、进程却还在：多半是用了旧脚本（守护或采集是 1.7.8 之前的），重跑 `start-mobile.cmd` 或 App 里点一次 Shizuku 启动
- 想恢复采集：设置页点「恢复采集」（写 `on`，20 秒内守护拉起），或直接 `adb shell 'echo on > …/files/collect.txt'`

`pos.txt=off` 只藏浮层、采集照常，所以"关了浮层还有 CSV"是设计如此；要彻底不记录用 `collect.txt`。

## 数字被游戏画面挡住看不见

默认 11sp、30% 黑底；标准 / 图表档主行在帧率右侧标当拍刷新率（如 `118 120Hz`，1.8.8 起），第二行帧间隔前缀为 `帧P95`。数字颜色随满帧比例变化（1.8.2 起，与图表档折线同一套阈值）——`fps ÷ 当拍刷新率` ≥90% 绿、70–90% 黄、<70% 红；`hz` 读不到时回退绝对阈值 ≥110 绿、80–109 黄、<80 红。60Hz 或锁 60 帧的游戏满帧也是绿，120Hz 屏上 90fps 是黄。绝大多数场景够用。若仍不好辨认：

- 换位置（点浮层 App 图标 → 选角）
- 调 `OverlayService` 中 `setTextSize`、底色 `0x4D000000` 的 alpha、`setShadowLayer` 的模糊半径
- 不要在浮层上加描边/边框——那会明显增加视野干扰

## 安装被拦截

`INSTALL_FAILED_USER_RESTRICTED` / `INSTALL_FAILED_INVALID_APK` 多见于国产 ROM：

1. 开发者选项里打开「USB 安装」
2. 或把 APK 拷到手机，文件管理器里点开安装
3. 覆盖安装时签名要一致，否则先卸载（注意卸载会清掉 `files/` 目录里的 `pos.txt`）

## 设置页「应用更新」失败（实验性，1.8.0 起）

- **检查失败：连不上 GitHub / 连接超时**：网络到不了 GitHub，或系统时间不对；换网络/稍后重试，或直接用电脑端 `tools\install.ps1` / `tools\update.ps1`。
- **检查失败：HTTP 403 / 429**：GitHub API 未登录限额（60 次/小时/IP）用完了（共享出口 IP 时更容易撞上），1.8.2 起会直接提示可能是限额；等一会儿，或走 PC 端。
- **提示「请先允许帧率浮层安装未知应用」**：点按钮会跳到系统的「安装未知应用」页面，把开关打开后按返回，再点「安装」；Android 8+ 每个应用单独一项，系统设置里在 应用 → 特殊应用权限 → 安装未知应用。
- **提示「下载包 sha256 与发布值不一致」或「签名不一致」**：下载被改、包坏了，或手机上装的是本地调试签名（/改过的包）。发布签名的正式包才能应用内覆盖；装过调试包的话改用电脑端 `tools\install.ps1`（换签名会自动备份/恢复位置与历史）。签名不一致是终态：1.8.2 起离开设置页再回来仍保留提示，按钮是「重新检查」，不会被缓存里的包盖成「安装」。
- **系统安装器最后仍报「安装失败」**：部分 ROM 对应用内自更新还有额外确认（如「允许来自此来源的更新」或账号/安全检测）；按系统提示放行，或直接用 PC 端安装。
- **下载完成后重开设置页，按钮变回「检查更新」**：系统清理了缓存里的安装包（`cache/update/`），重新下载一次即可。

## 设置页「采集脚本」提示「采集脚本需重新部署」（1.8.2）

`fpsd.sh` 启动时把自身版本（`SCRIPT_VER`）写进 `/data/local/tmp/fpsd.ver`，设置页拿它和 App 的版本比。应用内更新（或 `update.ps1`）只换了 APK，`/data/local/tmp` 里的脚本要另行部署：用「用 Shizuku 启动采集」或电脑端 `start-mobile.cmd` 重推一次即可。老脚本没有 `.ver` 文件时显示「脚本版本未知（需重新部署）」，同样重推一次。同一处下面还显示 `fpsd.log` 末尾 3 行：`missing awk parser` 是解析器没推齐，`publish failed` 是落盘被挡，`nolayer … 重新 -enable` 是 TimeStats 被系统关掉后脚本自己在恢复。

## CSV 里同一秒出现两行 / 两个采集进程

现象：`fps-YYYYMMDD.csv` 里同一时间戳重复（`awk -F, 'NR>1{c[$1]++} END{for(k in c) if(c[k]>1) print k}'` 能列出来），`fpsd.log` 里反复出现 `发现 2 个 fpsd，保留最新`。

先确认现在到底几个：

```bash
adb shell "pgrep -f '^sh /data/local/tmp/fpsd\.sh$'"   # 期望只有一个 pid
adb shell "cat /data/local/tmp/fpsd.pid"               # 采集进程自己记的 pid，应与上面一致
adb shell "tail -20 /data/local/tmp/fpsd.log"           # 有 TERM 未生效 = 旧进程杀不掉，已经补 KILL
```

- 1.4.0 起去重会回读确认，杀不掉时记 `TERM 未生效 ... 已补 KILL`；看到这行说明防护生效过，不是还在重复。
- `fpsd.sh` 启动时若发现 pid 文件里的实例还活着且心跳 10 秒内，会直接让位退出（日志 `已有采集进程 pid=…，本实例退出`）。这条日志频繁出现说明有东西在反复拉起采集，先查 guard 与 `keepalive.ps1` 是不是同时在跑。
- 仍有两个进程时手动收口：`adb shell "pkill -f '^sh /data/local/tmp/fpsd\.sh$'"`，guard 20 秒内拉起一个。

## App 一启动就退出（Android 14 及以上）

logcat 里看到 `MissingForegroundServiceTypeException` / `IllegalArgumentException: ... foregroundServiceType`：

- Manifest 的 `android:foregroundServiceType` 与 `startForeground` 传的类型必须一致（本项目都是 `specialUse`）；
- 34+ 走三参 `startForeground`，34 以下走两参——如果改了分支条件，低版本可能不认 `specialUse` 常量；
- `adb logcat -s FpsOverlay AndroidRuntime` 能看到具体堆栈。先覆盖安装回上一个版本（同签名可 `-r -d` 降级），再排查。

## 通知栏没有常驻通知（Android 13 及以上）

`POST_NOTIFICATIONS` 被拒绝时的正常表现：前台服务在跑、浮层正常、任务管理器里能看到服务，只是通知栏没有那条「帧率浮层」。不影响采集与显示；想恢复去系统设置里给「帧率浮层」打开通知权限，不需要重装。

## 重启手机后没有数字

预期行为。无 root 时 shell 进程不能开机自启，重跑一次 `tools\start-mobile.cmd` 即可。浮层 App 自身有 `BOOT_COMPLETED`，但没有采集就没有读数，浮层会一直隐藏（不会显示 `--`）。另外若关机前点过「关闭浮层」，`pos.txt` 里是 `off`，开机后服务会立刻自停，需要重新选一次角标。

## adb 相关

- `no devices`：先 `adb devices` 看列表；无线调试需要先 `adb connect <ip:5555>`，且手机与电脑需在同一网段（很多路由器开了 AP 隔离会连不上）
- `adb server version doesn't match`：`adb kill-server` 后重试
- 端口被占用：`adb -P 5038 start-server`

## 采集进程在游戏里被清掉

现象：CSV 在某秒之后直接断掉、`fps.txt` 不再更新，`ps` 里 `fpsd.sh` 和 `fpsd_guard.sh` 都不在。

设备端 guard 每 20 秒自检，但它本身也是 shell 进程；实测游戏启动、系统负载 10+ 时，guard 会和采集进程一起被清掉，没人再拉起它们。

处理：在电脑上跑 `tools\keepalive.cmd`（或 `pwsh -File tools\keepalive.ps1`），默认每 15 秒通过 adb 检查一次（一条 shell 同时取采集与 guard 的计数），缺了就 `setsid` 拉起来，adb 掉线会自动 reconnect。要更密用 `-IntervalSec 5` 显式指定——设备端 guard 本身每 20 秒还会兜一次，间隔再短只是多开 adb shell。打局时挂着它即可，Ctrl+C 停。
## fpsd.log 越来越大 / 之前的记录不见了

`fpsd.log` 由采集（`fpsd.sh`）和守卫（`fpsd_guard.sh`）共用。没有轮转时，`pos=off`
期间守卫每 20 秒写一行"不拉起浮层"，一天 4300 行，跑几天就能把 `/data/local/tmp` 顶满。
现在守卫每轮查一次大小，超过 1MB 就把旧文件挪成 `fpsd.log.1`（只留一份），新文件从空开始。
看到 `fpsd.log.1` 说明旧记录被轮转走了，不是"日志丢了"。

同一状态也不再重复记：`pos=off`、`start overlay app`、`服务拉起失败`、`仍被冻结` 这些只在状态
翻转或每 120 秒重试时落一行；启动、重启、去重、心跳过期、直接拉起服务这些事件照旧每次都记。

## 想在桌面上确认 dump 有多大 / 记录集该不该清

```sh
adb shell "dumpsys SurfaceFlinger --timestats -dump | wc -c"        # 字节数
adb shell "dumpsys SurfaceFlinger --timestats -dump | grep -c '^layerName'"   # 记录数
```

真机参考值（PKG110 / Android 17，开机 18 小时、只跑日常应用）：**约 1MB / 220 条**，单次 dump
90ms，连解析整拍 0.32s。屏幕亮着、每秒一次的话就是常驻 20% 一个核，并且全程持有 TimeStats 锁。

采集脚本在**进入游戏时自动 `-enable` + `-clear` 一次**（`fpsd.log` 里记"进入 … 开启并清理 TimeStats 累计记录"），**离开游戏时只 `-disable` 一次**（记"已退出 … 关闭 TimeStats"；AOSP 的 disable 不清累计计数，清零留到下次进入再做；1.8.7-C 起不再在退出时重新开启统计），对局中途不清。所以正常打一局并退出后，上面的数字未必立刻回落，但下次进入并清一次后会回落到几十 KB、记录数几十条以内。如果它长期停在 1MB 附近，先确认 `fpsd.log` 里有没有进入时的清理记录——没有的话，可能是脚本一直没能判出进出（比如 `pidof` 读不到、`adj` 也不是 0），可以先 `adb shell "dumpsys activity activities | grep -m1 topResumedActivity"` 对照一下。手动清一次：

```sh
adb shell "dumpsys SurfaceFlinger --timestats -clear"
```

**TimeStats 是系统级共享资源**：脚本里的 `ts_owned` 与 `fpsd.pid` 租约只管本采集进程自己的生命周期，**不是独占锁**。同时开着别的帧率监控 / 性能工具时，本脚本进出游戏时的 `-clear` / `-disable` 可能影响它们，反之亦然（这也是离开游戏时不再 `-clear` 的原因）。1.8.9 起 `fpsd.log` 如实记录 `TimeStats 部分失败：-enable rc=… -clear rc=…` 与 `TimeStats -disable 失败 rc=…`：说明对应 `dumpsys` 命令返回非 0（超时 / 被限流 / 服务异常），脚本不再把失败当成已开启或已关闭；`-disable` 失败会保留持有状态，留到 cleanup 或下次进入再收尾。

不要用 `-maxlayers` 去压体积：它按记录顺序截，真机上给 64 也只留下 15/33 条游戏切片，而我们
按图层 id 累加帧数，少一条就少算帧，读数会偏低。

## 历史页只有最近几天 / 重装之后以前的对局没了

先分清是"数据没采到"还是"App 那份没了"。采集脚本一直双写：

| 位置 | 卸载 App / 换包名会怎样 |
| --- | --- |
| `/sdcard/Download/DFM-FPS/fps-YYYYMMDD.csv` | **不受影响**，公共目录 |
| `/sdcard/Android/data/<包名>/files/history/` | 跟着卸载一起清掉（换包名同理，新包从零起） |

所以历史页缺的那段大概率还在 `Download/DFM-FPS/` 里，搬回去就行：

```powershell
pwsh -File tools\migrate-history.ps1 -DryRun   # 看计划
pwsh -File tools\migrate-history.ps1           # 导入
```

导入是幂等的（按前五列"同一拍"去重），重复跑不会写重；写的是 `-import.csv` 新文件，不动采集侧
正在写的 `fps-YYYYMMDD.csv`。老对局的 `pkg` 为空，列表里显示 `unknown`，属于预期。

两个目录都空，才真的是没采到：去看 `fpsd.log` 那几节的排查顺序。

## 浮层不显示、CSV 没数据、日志里也什么都没有

`dumpsys SurfaceFlinger --timestats` 处于关闭状态时，dump 里一个图层都没有：快照恒空、
"连续零帧"永远不成立，旧版唯一那条 `-enable`（在 `need_clear` 分支里）就永远走不到，
表现就是整条链路静默。1.8.7 起改为：启动不无条件开启（空闲期保持关闭、不再空耗），
确认进入游戏 / 切换目标 / 首轮探测失败回退时才 `-enable` + `-clear`；如果前台是游戏却连续
30 拍没有候选图层，会记一行 `nolayer` 日志再 `-enable` 一次。

排查顺序：先看 `fpsd.log` 里有没有"没有它的 SurfaceView"这条；再跑
`dumpsys SurfaceFlinger --timestats -dump | head` 确认是否有该游戏的图层记录；
两者都没有，`am force-stop` 目标游戏重进一次。
