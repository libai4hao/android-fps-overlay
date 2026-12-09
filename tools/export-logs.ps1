#Requires -Version 5.1
<#
.SYNOPSIS
    把手机上的帧率 CSV 拉到本地并做一次快速汇总。

.DESCRIPTION
    日志在手机 /sdcard/Download/DFM-FPS/fps-YYYYMMDD.csv，每秒一行。
    导出到 logs/ 目录后打印样本数、平均值与占比，并列出最低帧的若干条。
    解析与统计逻辑在 tools/lib/Common.ps1，单测覆盖。

.PARAMETER Serial
    指定设备序列号。多设备在线时必填。

.PARAMETER Adb
    adb 路径，默认自动探测。

.PARAMETER OutDir
    导出目录，默认仓库下 logs/。

.PARAMETER Top
    列出多少条低帧样本，默认 15。

.PARAMETER AllDays
    汇总 logs/ 下所有 CSV（含历史），默认只汇总本次成功拉取的文件。

.EXAMPLE
    pwsh -File tools\export-logs.ps1 -Top 30
#>
[CmdletBinding()]
param(
    [string]$Serial,
    [string]$Adb,
    [string]$OutDir,
    [int]$Top = 15,
    [switch]$AllDays
)

$ErrorActionPreference = 'Continue'
. (Join-Path $PSScriptRoot 'lib\Common.ps1')

$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
if (-not $OutDir) { $OutDir = Join-Path $repoRoot 'logs' }

$adb = Resolve-AdbPath -Given $Adb
$dev = Select-AdbDevice -Devices (Get-AdbDeviceList -AdbPath $adb) -Serial $Serial
New-Item -ItemType Directory -Force -Path $OutDir | Out-Null

$files = @((& $adb -s $dev shell 'ls /sdcard/Download/DFM-FPS/*.csv 2>/dev/null') -split "`r?`n" |
           Where-Object { $_ -match '\.csv$' })
if ($files.Count -eq 0) {
    Write-Host '手机上还没有日志：先进游戏跑一会儿。' -ForegroundColor Yellow
    exit 1
}

$pulled = @()
foreach ($f in $files) {
    $name = ($f -split '/')[-1]
    $dest = Join-Path $OutDir $name
    & $adb -s $dev pull $f $dest 2>$null | Out-Null
    $code = $LASTEXITCODE
    # 不看退出码就打印"已导出"，失败时会把目录里上次留下的同名文件当成这次的结果
    if ($code -ne 0 -or -not (Test-Path -LiteralPath $dest)) {
        Write-Host "导出失败：$name（adb 退出码 $code，文件未落盘）" -ForegroundColor Yellow
        continue
    }
    $pulled += $dest
    Write-Host "已导出：$name" -ForegroundColor Green
}

if ($pulled.Count -eq 0) {
    Write-Host '没有一个文件拉取成功，不做汇总（避免拿旧文件冒充本次导出）。' -ForegroundColor Yellow
    exit 1
}

# 默认只汇总本次成功拉取的文件；跨天趋势用 -AllDays 显式打开
$sources = $pulled
if ($AllDays) { $sources = @(Get-ChildItem -LiteralPath $OutDir -Filter *.csv | ForEach-Object { $_.FullName }) }

$rows = @()
foreach ($p in $sources) {
    $rows += ConvertFrom-FpsCsvLines -Lines (Get-Content -LiteralPath $p)
}

$s = Get-FpsSummary -Rows $rows -Top $Top
if ($s.Count -eq 0) {
    Write-Host '日志里没有有效样本。' -ForegroundColor Yellow
    exit 0
}

Write-Host ''
Write-Host ('样本 {0} 条  平均 {1:N1}  最低 {2}  最高 {3}' -f $s.Count, $s.Average, $s.Min, $s.Max)
Write-Host ('≥{0}fps 占 {1:N1}%   <{2}fps 占 {3:N1}%' -f $s.ThresholdHigh, $s.PctHigh, $s.ThresholdLow, $s.PctLow)

# v2 才有丢帧/卡顿/P95；老文件整列为空时明确说一句，避免把"没有数据"读成"没有掉帧"
if ($null -ne $s.DroppedTotal) {
    $i95 = if ($null -ne $s.IntervalP95Median) { "$($s.IntervalP95Median)ms" } else { '无' }
    $l95 = if ($null -ne $s.LatencyP95Median) { "$($s.LatencyP95Median)ms" } else { '无' }
    Write-Host ('丢帧合计 {0}  卡顿帧 {1}  帧间隔 P95 中位 {2}  上屏延迟 P95 中位 {3}' -f `
        $s.DroppedTotal, $s.JankTotal, $i95, $l95)
} else {
    Write-Host '该文件没有丢帧数据（v2 之前的格式），只有 fps/hz/sf_avg' -ForegroundColor DarkGray
}

if ($s.LowRows.Count -gt 0) {
    Write-Host ''
    Write-Host "低于 $($s.ThresholdLow)fps 的片段（前 $($s.LowRows.Count) 条）："
    foreach ($r in $s.LowRows) { Write-Host ('  {0}  {1}fps  {2}Hz  SF均值 {3}' -f $r.Time, $r.Fps, $r.Hz, $r.SfAvg) }
}

Write-Host ''
$allCount = @(Get-ChildItem -LiteralPath $OutDir -Filter *.csv).Count
if ($AllDays) { Write-Host "汇总范围：目录内全部 $allCount 个 CSV（含历史）" }
else { Write-Host "汇总范围：本次导出 $($pulled.Count) 个文件；目录内另有 $($allCount - $pulled.Count) 个历史文件（需 -AllDays 才汇总）" }
Write-Host "CSV 在：$OutDir" -ForegroundColor Green
