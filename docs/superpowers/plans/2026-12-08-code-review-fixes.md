# Code Review 修复实施计划

> 勘误：plan 中 `scripts/device/`、`app/src/com/example/fpsoverlay/` 为笔误；仓库实际路径是 `scripts/` 与 `app/src/com/doubao/fpsoverlay/`，实现以真实路径为准。

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** 落实 android-fps-overlay 五轴代码 review 的确认发现：2 个功能 bug、1 个健壮性缺口、若干死代码/重复、3 处文档偏差。

**Architecture:** 设备端 shell/awk 修行为并加注释；PowerShell 侧抽纯函数 `Get-SmokeCheckState` 进 Common.ps1 并以 Pester TDD 覆盖；Java 侧因 manifest `minSdkVersion="26"` 将 `SDK_INT>=26` 死分支无条件化；文档对齐实现。

**Tech Stack:** Android（javac -source 8 / targetSdk 30，无 Gradle）、POSIX sh（mksh/toybox）、gawk、PowerShell 5.1+（脚本需 5.1 可跑）、Pester 5/6。

**Spec:** 本计划实现 review 报告（会话内五轴 review，2026-12-08）确认的发现；仓库文档 docs/*.md 为行为基线。

## Global Constraints

- `AndroidManifest.xml` minSdk=26、targetSdk=30、versionCode=3、versionName=1.2，不得改动。
- 设备端脚本必须兼容 mksh/toybox（禁 bashism、禁 GNU 专用参数）。
- PowerShell 脚本须在 5.1 下可运行；含中文注释；测试不得连真机（一律字符串/临时目录构造输入）。
- 仓库提交信息用 `fix:`/`refactor:`/`test:`/`docs:` 前缀 + 中文描述。
- 纯函数进 `tools/lib/Common.ps1`，Pester 测试在 `tests/powershell/Common.Tests.ps1`。
- 不得引入新依赖。

## Review Focus

1. dumpsys resumed 行标签随 ROM/版本变化（`topResumedActivity=` / `mResumedActivity:` / `ResumedActivity:`）——期望：首选前者，取不到回退宽匹配，仍取不到视为后台。真机行为，无 shell 单测；用 troubleshooting 命令人工验证。
2. fps.txt 尚未生成或不可读时 guard 误重启——期望：mtime 取不到视为新鲜，不重启。无自动化测试（guard 非 awk），靠人工审读。
3. adb 输出空串时 start-mobile.ps1 崩溃——期望：判定失败、提示、exit 1。Pester 用例钉死（Task 2）。
4. 未来若有人下调 minSdk，Java 无条件分支会崩——靠 manifest 值 + 本计划约束提醒。
5. 真实 dump 若在图层块之后再输出全局 totalFrames 行会被误并入当前层——fixture 显示不存在该场景，仅注释记录局限（Task 5）。

---

### Task 1: 设备端修复——guard 误重启 + 前台判断兼容 + 改名

**Files:**
- Modify: `scripts/device/fpsd_guard.sh:29`
- Modify: `scripts/device/fpsd.sh`（:67 grep、`fgt`/`tf` 变量改名）

**Interfaces:**
- Produces: fpsd.sh 前台判断逻辑不变的外部契约（`-- 0` / `fps 数字`），文件契约（fps.txt 格式）不变。

- [ ] **Step 1: 修 fpsd_guard.sh 误判 stale**

mtime 取不到（文件未生成/`date -r` 不支持）时视为新鲜：

```sh
mt=$(date -r "$FPSFILE" +%s 2>/dev/null)
[ -z "$mt" ] && mt=$(date +%s)
age=$(( $(date +%s) - mt ))
```

- [ ] **Step 2: 修 fpsd.sh 前台判断回退**

`:67` 首选 `grep -m1 topResumedActivity`，为空时回退 `grep -m1 -i resumedactivity`（覆盖 mResumedActivity:/ResumedActivity:），仍为空才视为后台。两次 dumpsys 调用仅在首次为空时发生。

- [ ] **Step 3: 变量改名（仅 fpsd.sh 内部）**

`fgt` → `fg_checked_at`，`tf` → `total_frames`（全文替换，grep 确认无残留）。

- [ ] **Step 4: 验证**

Run: `bash tests/shell/run.sh`
Expected: 22 条全部 PASS（含两脚本语法检查）。

- [ ] **Step 5: Commit**

```bash
git add scripts/device/fpsd_guard.sh scripts/device/fpsd.sh
git commit -m "fix: guard mtime 取不到时视为新鲜；前台判断兼容多版本 dumpsys 标签"
```

### Task 2: start-mobile.ps1 自检判定 + 退出码（TDD）

**Files:**
- Modify: `tools/lib/Common.ps1`（新增纯函数）
- Test: `tests/powershell/Common.Tests.ps1`
- Modify: `tools/start-mobile.ps1:91-106`

**Interfaces:**
- Produces: `Get-SmokeCheckState -ProcLine <string> -WinLine <string> -Reading <string>` → `[pscustomobject]@{ ProcOk; WinOk; ReadOk; Passed }`（bool ×4）。

- [ ] **Step 1: 写失败测试（Common.Tests.ps1 新 Describe 'Get-SmokeCheckState'）**

```powershell
It '进程/窗口/读数齐全时通过' {
    $s = Get-SmokeCheckState -ProcLine '123' -WinLine '7f2' -Reading '-- 0'
    $s.Passed | Should -BeTrue
}
It '进程行为空时失败' {
    (Get-SmokeCheckState -ProcLine '' -WinLine '7f2' -Reading '119').ProcOk | Should -BeFalse
}
It '窗口行为空时失败' {
    (Get-SmokeCheckState -ProcLine '123' -WinLine '' -Reading '119').WinOk | Should -BeFalse
}
It '读数为空串时失败（不抛异常）' {
    $s = Get-SmokeCheckState -ProcLine '123' -WinLine '7f2' -Reading ''
    $s.ReadOk | Should -BeFalse
    $s.Passed | Should -BeFalse
}
```

- [ ] **Step 2: 跑测试确认失败**

Run: `pwsh -File tests/run-tests.ps1 -Only Pester`
Expected: FAIL（函数不存在）。

- [ ] **Step 3: 实现（Common.ps1）**

```powershell
function Get-SmokeCheckState {
    param([string]$ProcLine, [string]$WinLine, [string]$Reading)
    $procOk = [bool]($ProcLine -match '\d')
    $winOk  = [bool]($WinLine  -match '\d')
    $readOk = [bool]($Reading  -match '\S')
    [pscustomobject]@{ ProcOk = $procOk; WinOk = $winOk; ReadOk = $readOk; Passed = ($procOk -and $winOk -and $readOk) }
}
```

- [ ] **Step 4: 跑测试确认通过**

Run: `pwsh -File tests/run-tests.ps1 -Only Pester`
Expected: PASS（25+4 条全绿）。

- [ ] **Step 5: 改 start-mobile.ps1 第 5 步**

用 `Get-SmokeCheckState` 替换 `:91-106` 的取值逻辑，删除 `[int]` 强转；任一项失败时 Write-Host 指明缺哪项并 `exit 1`，全过则提示成功（脚本自然结束）。

- [ ] **Step 6: Commit**

```bash
git add tools/lib/Common.ps1 tests/powershell/Common.Tests.ps1 tools/start-mobile.ps1
git commit -m "fix: 真机冒烟自检按下限判定并返回退出码，空输出不再崩溃"
```

### Task 3: Java 清理——死分支无条件化 + refresh 复用 read()

**Files:**
- Modify: `app/src/com/example/fpsoverlay/OverlayService.java`（refresh()、通知渠道/Builder、窗口 type）
- Modify: `app/src/com/example/fpsoverlay/MainActivity.java`（startSvc）
- Modify: `app/src/com/example/fpsoverlay/BootReceiver.java`

**Interfaces:**
- Consumes: 现有 `OverlayService.read(String name, String def)`。
- Produces: 行为不变（minSdk=26 下）；`startSvc`/`BootReceiver` 均无条件 `startForegroundService`。

- [ ] **Step 1: OverlayService**

`refresh()` 改为 `String line = read("fps.txt", null); if (line == null) { showIdle(); return; }`；通知渠道创建、`new Notification.Builder(this, ch)`、`TYPE_APPLICATION_OVERLAY` 去掉 `SDK_INT >= 26` 判断；`Build` import 无他用则删。

- [ ] **Step 2: MainActivity / BootReceiver**

`startSvc()` 与 `onReceive()` 直接 `startForegroundService(i)`，删 `SDK_INT >= 26` 分支与多余 `Build` import。

- [ ] **Step 3: 编译验证**

Run: `pwsh -File tools/build-apk.ps1`
Expected: BUILD OK，产物 APK 生成。

- [ ] **Step 4: Commit**

```bash
git add app/src/com/example/fpsoverlay/
git commit -m "refactor: minSdk=26 下删除 SDK_INT>=26 死分支，refresh 复用 read()"
```

### Task 4: PowerShell 工具清理

**Files:**
- Modify: `tools/lib/Common.ps1`（提取 SDK 候选列表、Find-AndroidTool 去 .sh 探测）
- Modify: `tools/build-apk.ps1:65-66`

**Interfaces:**
- Produces: `Get-AndroidSdkCandidateRoots`（返回 env 根 + 回退根，顺序与现两处一致）；`Resolve-AdbPath` 在其结果后追加 `-SearchRoots`。

- [ ] **Step 1: 提取候选列表**

`Resolve-AdbPath` 与 `Get-AndroidSdkRoot` 中重复构造的「环境变量根 + 回退根」抽成 `Get-AndroidSdkCandidateRoots`；行为逐项不变（先重读两函数现文再动手，保持候选顺序）。

- [ ] **Step 2: Find-AndroidTool 简化**

非 Windows 候选改为 `@($Name)`，删除 `.sh` 探测行。

- [ ] **Step 3: build-apk.ps1 复用 IsWindowsHost**

`:65-66` 的 `[Environment]::OSVersion` 判断改为 `$script:IsWindowsHost`。

- [ ] **Step 4: 验证**

Run: `pwsh -File tests/run-tests.ps1 -Only Pester`
Expected: 全绿（含 Resolve-AdbPath/Find-AndroidTool 既有用例，行为不变）。

- [ ] **Step 5: Commit**

```bash
git add tools/lib/Common.ps1 tools/build-apk.ps1
git commit -m "refactor: SDK 候选列表去重，Find-AndroidTool 删除无用 .sh 探测"
```

### Task 5: awk 注释/改名 + 文档对齐

**Files:**
- Modify: `scripts/device/timestats.awk`（`inb`→`in_layer`、`tf`→`total_frames`，头部注释记录「图层块之后的全局 totalFrames 行会被误并入」局限）
- Modify: `README.md:53`（「两个 shell 脚本」→「4 个设备端文件（2 shell + 2 awk）」）
- Modify: `README.md:79`（开机广播说明补充非 BOOT_COMPLETED action）
- Modify: `docs/troubleshooting.md:19`（命令补 `grep -i resumedactivity` 回退说明）
- Modify: `docs/troubleshooting.md:48`（颜色描述改为「绿/黄/红随帧率变化，阈值 110/80」）

- [ ] **Step 1: awk 改名与注释**（END 块引用同步改，`bash tests/shell/run.sh` 确认 fixture 输出不变）
- [ ] **Step 2: 文档四处对齐**
- [ ] **Step 3: Commit**

```bash
git add scripts/device/timestats.awk README.md docs/troubleshooting.md
git commit -m "docs: 推送文件数/开机广播/颜色描述对齐实现，awk 记录解析局限"
```

### Task 6: 收尾验证

- [ ] `pwsh -File tests/run-tests.ps1`（Pester + shell 全量）全绿
- [ ] `pwsh -File tools/build-apk.ps1` 成功
- [ ] `git log --oneline` 复核 5 个提交；requesting-code-review 收尾
