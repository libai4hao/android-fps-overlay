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

1. **时间精度**。`date +%s` 只有秒级，抖动 ±0.5 秒，会把 120fps 算成 141fps。改用 `/proc/uptime`（10ms 精度）转毫秒：
   ```sh
   now_ms() { awk '{ printf "%d", $1 * 1000 }' /proc/uptime; }
   ```
2. **计数器冻结**。`timestats` 的累计值在某些 ROM 上会停更（观察到 `totalFrames` 卡住不动，差分恒为 0，表现为浮层一直显示 `0`）。对策是检测到"连续 3 秒零帧"时做一次 `--timestats -clear` 重建基线（早期版本是无条件每 110 秒清一次，每次会丢 3–4 秒样本，已去掉）。

除此之外还做了两道校验：

- 采样间隔 `dt` 必须落在 400ms–4000ms，否则丢弃（dumpsys 卡顿时不写脏数据）
- 结果必须在 5–180fps，且不超过刷新率（超过说明是采样抖动，直接钳到刷新率）

解析与算速率拆成了两个 awk 文件（`scripts/timestats.awk`、`scripts/fps_delta.awk`），`fpsd.sh` 只负责调度与落盘。拆开的原因不只是好读：这两个文件可以用真实快照在电脑上直接跑单测，不需要手机（见 [testing.md](testing.md)）。

## 3. 图层匹配

一个游戏的窗口通常有两层：

```
SurfaceView[pkg/Activity](BLAST)#123456   <- 真正出帧的层
pkg/Activity#123457                        <- 窗口层，只在 UI 变化时出帧
```

必须匹配带 `SurfaceView` 的那层，否则拿到的是窗口层的零星帧。同时 `#id` 每次启动会变，所以匹配用包名 + `SurfaceView` 关键字，不用固定 id。

## 4. 数据怎么送到 App

App 不能执行 `dumpsys`（需要 `android.permission.DUMP`，属系统签名权限），所以采集必须在 `adb shell`（uid 2000）里跑。

传递方式排除了几种方案：

| 方案 | 结论 |
| --- | --- |
| App 直接 `Runtime.exec("dumpsys ...")` | 权限拒绝 |
| 写到 `/data/local/tmp/` 让 App 读 | SELinux 拦截，App 读不到 |
| localhost socket | 可行但多一层进程和端口，收益不大 |
| **写到 App 的 external files 目录** | **可行**：`/sdcard/Android/data/<pkg>/files/` shell 可写、App 可读 |

于是约定一个极简协议：文件里一行 `"<fps> <hz>"`，游戏不在前台时写 `"-- 0"`。App 每 500ms 读一次，超过 6 秒没更新、读到 `--`、或没有文件时，直接隐藏浮层（不留灰色旧值）。

## 5. 前台判断

每 10 秒执行一次 `dumpsys activity activities | grep topResumedActivity`，命中目标包名才开始采样。这样游戏退出后浮层自动变成 `--`，也不会在桌面上空转 dumpsys 浪费电。

频率是压出来的：`dumpsys activity` 要拿 ActivityManager / WindowManager 的锁，3 秒一次（还带一次补偿调用）在 120fps 游戏里会变成肉眼可见的周期性卡顿。现在 10 秒一次、只 dump 一次。

## 6. 悬浮窗

```java
type = TYPE_APPLICATION_OVERLAY;       // Android 8+ 唯一允许的第三方悬浮层
flags = NOT_FOCUSABLE                   // 不抢输入焦点
      | NOT_TOUCHABLE                   // 不拦截任何触摸，游戏照常操作
      | LAYOUT_IN_SCREEN | LAYOUT_NO_LIMITS;  // 可以贴到屏幕最边缘
alpha = 0.8f;
```

位置用 `gravity + offset` 表达（左上/右上/左下/右下/顶部居中/右侧居中），改位置只需改 `LayoutParams` 再 `updateViewLayout`，不重建窗口。

显示形态刻意做小：11sp 数字、4dp 圆角、半透明底、无单位文字。刷新率只在日志里记录，不上屏，避免占地方。

## 7. 自愈

两块：

- `fpsd_guard.sh` 每 20 秒检查一次：采集进程不在就 `setsid` 拉起；`fps.txt` 超过 120 秒没更新也重启；浮层 App 进程不在就 `am start --ez silent true`（静默模式，不弹界面）
- 采集进程用 `setsid` 启动，父进程挂到 init 下，`adb disconnect` 后继续运行

## 8. 采样节拍

1 秒一拍，用**绝对锚点**推进（`tick += 1000`，睡到下一个 tick），不是"每轮补差额（1000 - 本轮耗时）"。补差额会把每轮的 fork/sleep 开销（约 50–60ms）累加进去：实测周期变成 1.06 秒，约 18 秒就越过一个整秒，CSV 里表现为规律性缺一条、时间戳也不再逐秒连续。锚点法不受单轮开销影响；某一拍超时就直接跳到下一个整秒，不补拍（补拍会产生重复时间戳）。

帧数差分的时间窗取"两次 dump 各自完成的时刻"，不是这一拍的起点。`dumpsys --timestats -dump` 本身要 150–300ms，拿起点算出来的窗口比帧数实际覆盖的窗口短，会系统性把读数算高、撞上刷新率上限被钳制（CSV 里 `clamp`）。

## 9. 误差来源

- **1 秒窗口**：突发掉帧会被平均，短于 1 秒的尖峰可能只体现为一次偏低读数
- **presented ≠ rendered**：统计的是上屏帧，如果应用渲染了但没提交（buffer 复用），不计入
- **计数器精度**：部分 ROM 的 `totalFrames` 是批量更新，会出现连续两秒 0 再突然补上，这也是需要 `dt` 合法性校验的原因
