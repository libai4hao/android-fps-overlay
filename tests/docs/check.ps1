#Requires -Version 5.1
<#
.SYNOPSIS
    文档与代码的一致性检查：把"两处必须相同、但没人校验"的常量与表述钉在一起。

.DESCRIPTION
    只查机械可判的几项，不评判文字好坏：
      1. AndroidManifest 的 versionName 必须等于 CHANGELOG 顶部那一段的版本号
      2. versionCode 必须是正整数
      3. 读数协议必须写成三列（`<fps> <hz>` 后面必须跟 ` <`），README 与 docs 都不许只写两列
      4. overlay.state 的字段说明必须与 App 实际写的一致（beat/attached/retry/stopping/pos）
      5. README 里链接的 docs/*.md 必须存在
      6. 守护脚本的几个阈值必须与文档里的数字一致（30 / 120 / 2 / 6）
      7. testing.md 必须写明 shell / Pester / Java 三组的条数
      8. fpsd.sh 的 CSV_HEADER 必须是十列，且与 data-format.md 里的示例逐字一致

    退出码：0 全过，1 有失败（CI 与 `tests/run-tests.ps1` 都据此判红）。

.EXAMPLE
    pwsh -File tests\docs\check.ps1
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

$repoRoot = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
$failed = 0
$passed = 0

function Check([string]$Name, [bool]$Ok, [string]$Detail) {
    if ($Ok) {
        $script:passed++
        Write-Host "PASS  $Name" -ForegroundColor Green
    } else {
        $script:failed++
        Write-Host "FAIL  $Name" -ForegroundColor Red
        if ($Detail) { Write-Host "        $Detail" -ForegroundColor Yellow }
    }
}

# 一律用 '/' 拼相对路径：CI 在 Linux 上跑，反斜杠会被当成文件名的一部分
# 一律按 UTF-8 读：Windows PowerShell 5.1 的 Get-Content 默认按 ANSI，中文会变乱码，
# 后面所有中文匹配都会假失败（本机 5.1 实测过）。
function Read-Text([string]$Rel) {
    $p = Join-Path $repoRoot $Rel
    if (-not (Test-Path -LiteralPath $p)) { throw "缺文件：$Rel" }
    return [System.IO.File]::ReadAllText($p, [System.Text.Encoding]::UTF8)
}

$manifest = Read-Text 'app/AndroidManifest.xml'
$changelog = Read-Text 'CHANGELOG.md'
$readme = Read-Text 'README.md'
$arch = Read-Text 'docs/architecture.md'
$dataFmt = Read-Text 'docs/data-format.md'
$testing = Read-Text 'docs/testing.md'
$guard = Read-Text 'scripts/fpsd_guard.sh'
$svc = Read-Text 'app/src/com/doubao/fpsoverlay/OverlayService.java'

# ---------- 1/2 版本号 ----------
$mVer = if ($manifest -match 'android:versionName="([^"]+)"') { $Matches[1] } else { '' }
$cVer = if ($changelog -match '(?m)^##\s+([0-9]+\.[0-9]+\.[0-9]+)') { $Matches[1] } else { '' }
Check 'Manifest versionName 与 CHANGELOG 顶部一致' ($mVer -ne '' -and $mVer -eq $cVer) `
    "manifest=[$mVer] changelog=[$cVer]"

$mCode = if ($manifest -match 'android:versionCode="(\d+)"') { [int]$Matches[1] } else { 0 }
Check 'versionCode 是正整数' ($mCode -gt 0) "versionCode=$mCode"

# ---------- 3 读数协议三列 ----------
$bothBad = @()
foreach ($doc in @(@('README.md', $readme), @('docs/architecture.md', $arch), @('docs/data-format.md', $dataFmt))) {
    foreach ($m in [regex]::Matches($doc[1], '<fps> <hz>(?! <)')) {
        $bothBad += "$($doc[0]) 出现两列写法"
    }
}
Check '文档里的读数协议都是三列' ($bothBad.Count -eq 0) ($bothBad -join '；')

$hasProto = ($readme -match '<fps> <hz> <帧间隔P95>') -and ($dataFmt -match '<fps> <hz> <帧间隔P95>')
Check 'README 与 data-format 都写明第三列' $hasProto ''

# ---------- 4 overlay.state 字段 ----------
$stateFields = @('beat=', 'attached=', 'retry=', 'stopping=', 'pos=')
$missing = @()
foreach ($doc in @(@('docs/architecture.md', $arch), @('docs/data-format.md', $dataFmt))) {
    $line = ($doc[1] -split "`r?`n") | Where-Object { $_ -match 'overlay\.state' -and $_ -match 'beat=' } | Select-Object -First 1
    if (-not $line) { $missing += "$($doc[0]) 没有字段行"; continue }
    foreach ($f in $stateFields) { if ($line -notmatch [regex]::Escape($f)) { $missing += "$($doc[0]) 缺 $f" } }
}
# 代码侧必须真的写这五个字段
$svcMissing = @()
foreach ($f in @('beat=', 'attached=', 'retry=', 'stopping=', 'pos=')) {
    if ($svc -notmatch [regex]::Escape($f)) { $svcMissing += "OverlayService 没写 $f" }
}
Check 'overlay.state 字段在文档与代码里一致' (($missing.Count + $svcMissing.Count) -eq 0) `
    (($missing + $svcMissing) -join '；')

# ---------- 5 README 链接的 docs 文件 ----------
$links = [regex]::Matches($readme, 'docs/([A-Za-z0-9_\-]+\.md)') | ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique
$lost = @()
foreach ($l in $links) {
    if (-not (Test-Path -LiteralPath (Join-Path $repoRoot "docs/$l"))) { $lost += $l }
}
Check 'README 引用的 docs 文件都存在' ($lost.Count -eq 0) ("缺：" + ($lost -join '、'))

# ---------- 6 阈值与文档一致 ----------
$pairs = @(
    @('SERVICE_STALE=(\d+)', '心跳 ≤ (\d+) 秒', '服务失联阈值'),
    @('SERVICE_RETRY_GAP=(\d+)', '至少间隔 (\d+) 秒', '恢复退避间隔'),
    @('STATE_EVERY_MS = (\d+)', '每 (\d+) 秒往 `files/overlay.state`', '状态心跳间隔')
)
$drift = @()
foreach ($p in $pairs) {
    $codeVal = if ($guard -match $p[0] -or $svc -match $p[0]) { $Matches[1] } else { '' }
    if ($p[0] -like 'STATE_EVERY_MS*') {
        $codeVal = if ($svc -match $p[0]) { [string]([int]$Matches[1] / 1000) } else { '' }
    }
    $docVal = if ($arch -match $p[1]) { $Matches[1] } else { '' }
    if ($codeVal -eq '' -or $docVal -eq '' -or $codeVal -ne $docVal) {
        $drift += "$($p[2])：代码=[$codeVal] 文档=[$docVal]"
    }
}
# 读数过期阈值：代码 6000ms，文档写 6 秒
$staleMs = if ($svc -match 'STALE_MS = (\d+)') { [int]$Matches[1] / 1000 } else { 0 }
if ($staleMs -ne 6 -or $arch -notmatch '6 秒') { $drift += "读数过期阈值：代码=[${staleMs}s] 文档 6 秒=$($arch -match '6 秒')" }
Check '阈值数字与文档一致（30/120/2/6）' ($drift.Count -eq 0) ($drift -join '；')

# ---------- 7 测试条数声明 ----------
$hasShellN = $testing -match 'shell 侧（\d+ 条'
$hasPesterN = $testing -match 'Pester 侧（\d+ 条'
# Java 用例是逐条字面量（一条 eq/ok 一行），条数可以静态数出来，就直接与文档比对；
# shell / Pester 的条数要跑起来才知道，只能查"写了没有"。
$javaSrc = Read-Text 'tests/java/src/com/doubao/fpsoverlay/Tests.java'
$javaCount = ([regex]::Matches($javaSrc, '(?m)^\s*(?:eq|ok)\("')).Count
$docJava = if ($testing -match 'Java 侧（(\d+) 条') { [int]$Matches[1] } else { -1 }
Check 'testing.md 写明三组条数（Java 与用例数一致）' `
    ($hasShellN -and $hasPesterN -and $docJava -eq $javaCount) `
    "shell=$hasShellN pester=$hasPesterN java 文档=[$docJava] 用例=[$javaCount]"

# ---------- 8 CSV 表头 ----------
# 表头即版本：脚本里的 CSV_HEADER 与 data-format.md 的示例必须逐字一致（十列、末尾 pkg），
# 否则"文档说的列"和"实际写出来的列"会悄悄漂开，App 与导出按表头取列就会读错。
$fpsd = Read-Text 'scripts/fpsd.sh'
$csvHeader = if ($fpsd -match '(?m)^CSV_HEADER="([^"]+)"') { $Matches[1] } else { '' }
$csvCols = if ($csvHeader) { ($csvHeader -split ',').Count } else { 0 }
Check 'CSV 表头十列且与文档示例一致' `
    ($csvCols -eq 10 -and $csvHeader -match ',pkg$' -and $dataFmt.Contains($csvHeader)) `
    "CSV_HEADER=[$csvHeader] 列数=$csvCols 文档含该行=$($dataFmt.Contains($csvHeader))"

Write-Host ''
if ($failed -gt 0) {
    Write-Host "文档一致性：通过 $passed，失败 $failed" -ForegroundColor Red
    exit 1
}
Write-Host "文档一致性：通过 $passed，失败 0" -ForegroundColor Green
# 必须显式 exit 0：不写的话被 run-tests.ps1 用 & 调用时 $LASTEXITCODE 会保留上一条外部命令的值，
# 于是"检查通过"也会被当成失败（本机踩过）。
exit 0
