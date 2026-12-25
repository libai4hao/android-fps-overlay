# 跨端运行契约（脚本端 ↔ App 端）

本文记录 shell 脚本（`scripts/fpsd.sh`、`scripts/fpsd_guard.sh`）与 Android App
（`Reading` / `OverlayReader` / `OverlayStateStore`）共享的运行时协议。两边语言不同，
规则只写一份太散，改动任一实现都必须同步更新本文件和共享夹具
`tests/contracts/reading_selection.tsv`。

## 1. 读数文件与行格式

采集脚本每拍（默认 1 秒；1.8.20 起 App 可写 `rate.txt=2` 切到 2 秒省电档）写两份 `fps.txt`，内容相同：

| 路径 | 写入方 | 说明 |
| --- | --- | --- |
| `/sdcard/Android/data/com.libai4hao.fpsoverlay/files/fps.txt` | `fpsd.sh` | 历史路径，原先的共享入口 |
| `/data/local/tmp/fps.txt` | `fpsd.sh` | 0644，绕开部分 ROM 对 external files 的 FUSE 限制；App 与 guard 都读 |

每份文件只取**首行**，字段以空白分隔：

```text
<fps> <hz> <帧间隔P95> <卡顿%> <温度℃> <温度来源>
```

- 游戏在前台时第一列是有效读数（非负十进制整数或小数），其余列见 `docs/data-format.md`。
- 游戏不在前台时脚本写 `-- 0`（第一列为精确的 `--`）。
- 行首尾空白、`\r`（adb 转发/Windows 检出可能带入）在两端都先剥离。

### 第一列 token 三态

两端必须用同一套判定（App：`Reading.readingTokenState()`；guard：`reading_active()`）：

| 状态 | 条件 | 含义 |
| --- | --- | --- |
| 空闲 `TOKEN_IDLE` | 首个 token 恰好是 `--` | 游戏不在前台；这份读数新鲜，应隐藏浮层 |
| 有效 `TOKEN_ACTIVE` | 首个 token 是纯十进制非负数：至少一位数字，可带一个小数点且小数点前后都必须有数字 | 游戏在前台 |
| 非法 `TOKEN_INVALID` | 其它一切：空行、`--foo`、`abc`、`NaN`、负数、`.5`、`5.`、`1.2.3` 等 | 这一份不可作为判断依据，**跳过并尝试下一份** |

空文件（刚被 `publish()` 截断）、读不到的文件同样跳过；若两份都不能给出结论，
按"游戏不在前台 / 无读数"处理。

## 2. 候选文件选择与新鲜度

两份文件可能因一次镜像写失败而一份新、一份旧，所以不能固定先读某一路：

1. 按 mtime **从新到旧**排列两份候选；mtime 相同时 `/data/local/tmp/fps.txt` 优先（与 guard 的 `-ge` 一致）。
2. 新鲜窗口都是 **6 秒**：App 为 `STALE_MS = 6000` 毫秒；guard 为 `file_age <= 6` 秒。
3. 先看最新一份：若已超过 6 秒，则两份都过期，App 隐藏浮层（"读数过期"），guard 判定不在前台。
4. 在新鲜窗口内依次检查候选：空/读不到/非法 token 跳过试下一份；遇到精确 `--` 立即判空闲（不用另一份的旧数字顶上）；遇到有效数字立即判有效。
5. 两个候选都新鲜但内容矛盾时，mtime 更晚（平局 tmp）的那份说了算。

共享夹具 `tests/contracts/reading_selection.tsv` 用 6 列（TAB 分隔）描述用例，Java 单测（`tests/java` 的
`reading/contract_tsv_all_cases`）与 shell 单测（`tests/shell/run.sh`）读取同一份文件：

```text
name  tmpAge  tmpLine  extAge  extLine  expectActive
```

- `tmpAge` / `extAge`：文件年龄（秒）；`missing` 表示文件不存在；`same` 表示与 tmp 同 mtime（tie 用例）。
- `tmpLine` / `extLine`：首行内容；`<empty>` 表示空文件。
- `expectActive`：`1` = 有效（`TOKEN_ACTIVE`），`0` = 非有效（空闲、过期、非法等）。注意本列只区分"valid token / 其它"，精确 `--` 与非法行的区别由 Java 单测单独覆盖，避免把 `--` 和非法行混为一谈。

## 3. `overlay.state`（App → guard）

App 的 `OverlayService` 每 10 秒（`STATE_EVERY_MS = 10000`）覆盖写一次
`files/overlay.state`；`attached` / `pos` / `retry` 变化时由 `markStateDirty()` 立即再写一份、不等心跳
（guard 的 `SERVICE_STALE = 30` 秒阈值留 3 个周期余量）。由 `OverlayStateStore` 格式化并经 `PosFile.replace` 原子替换：

```text
beat=<epoch 秒> attached=<0|1> retry=<n> stopping=<0|1> pos=<位置名>
```

| 字段 | 含义 |
| --- | --- |
| `beat` | 写入时刻的 Unix 秒；guard 超过 `SERVICE_STALE = 30` 秒未更新即判服务失联 |
| `attached` | 浮层窗口是否已挂载到 WindowManager |
| `retry` | `addView` 重试计数（达到上限后 `stopSelf`） |
| `stopping` | 用户主动关闭浮层（`pos=off`）时为 `1`，guard 不应再拉起 |
| `pos` | 当前期望位置（`top_left` 等，或 `off`） |

guard 的恢复判定：进程缺失 / 被冻结 / 服务心跳过期后的恢复都要先看 `reading_active()`；
对局中（读数有效）只做无焦点 `am start-foreground-service`，失败退避 `SERVICE_RETRY_GAP = 120` 秒重试，
绝不 `am start MainActivity`；只有不在对局且服务启动输出含未导出/权限拒绝特征时才退回 `WakeActivity`（DUMP 权限保护的透明解冻入口，1.8.20+ 才有；真正旧版 APK 需先升级）。

## 3.1 `rate.txt`（App → 采集脚本，1.8.20+）

App 设置页的采样间隔开关写 `files/rate.txt`（`PosFile.save` 原子替换）：`2` = 2 秒省电档，其余（含缺失 / 非法 / 老脚本）按 `1` 秒。`fpsd.sh` 启动读一次，运行中与 `collect.txt` 共用 5 秒检查点热切换：

- 周期 `PERIOD_MS = RATE * 1000`，节拍锚点按周期推进；
- 按周期重算的阈值：`CALC_MAX_MS`（1 秒档 4000 / 2 秒档 7000）、`RESUME_MS`（3000 / 5000）、`HIST_MAX`（10 / 5，保持 10 秒窗口）、`ZEROS_LIMIT`（3 / 2）、`NOLAYER_LIMIT`（30 / 15，约 30 秒）、`TEMP_EVERY`（5 / 3，约 5–6 秒）；
- 切换时保留 `SNAP` / `prevt` 基线（下一拍按实际经过时间继续算，1→2 约 1 秒、2→1 约 2 秒都在放宽后的上限内），清 `HIST` / 直方图窗口归属与 `zeros`，锚点从切换时刻重排，日志记一行 `采样周期切换为 N 秒（rate.txt）`；
- CSV 十二列格式不变，周期由 App 侧 `HistoryAnalyzer` 用 `mono_ms` 差值中位数推断。

## 4. 启动失败分类（PC 脚本内部契约）

`tools/start-mobile.ps1` 调用 `Resolve-OverlayServiceStart`（`tools/lib/AndroidDevice.ps1`）把
`am start-foreground-service` 的退出码与输出分类，Pester 单测覆盖：

| 条件 | `Action` | 行为 |
| --- | --- | --- |
| 退出码 0 且输出非空、无失败特征 | `none` | 已拉起浮层 |
| 输出含 `not exported` / `Permission Denial` / `SecurityException` / `Requires permission` | `silent_activity` | 服务未导出/权限拒绝，退回 WakeActivity（1.8.20+；真正旧版 APK 需先升级） |
| 空输出、非零退出、`Not found` / `no service started` / `Error` / `Exception` 等其它失败 | `fail` | 只报告原因，**不**拉 Activity（避免对局中抢焦点） |

## 5. 改动检查清单

- 改读数行格式或第一列语义：同时改 `Reading.java`、`fpsd_guard.sh`、`fpsd.sh`、共享 TSV、Java 与 shell 契约测试，以及 `docs/data-format.md`。
- 改新鲜窗口：同步 `OverlayService.STALE_MS`、guard `reading_active()` 的 6 秒、本文档、`docs/architecture.md` 与 `tests/docs/check.ps1` 的阈值断言。
- 改 `overlay.state` 字段：同步 `OverlayStateStore.format()`、guard `state_field()`、`docs/architecture.md`、`docs/data-format.md` 与 `tests/docs/check.ps1` 第 4 条。
- 改启动失败分类：同步 `Resolve-OverlayServiceStart`、`tools/start-mobile.ps1`、Pester 用例与本文档。
- 改采样周期相关阈值：同步 `fpsd.sh` 的 `apply_rate`、`docs/architecture.md` 的采样节拍一节、`docs/data-format.md` 的 2 秒档口径、本文档 3.1 与 shell 模拟用例。
