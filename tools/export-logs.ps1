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

.EXAMPLE
    pwsh -File tools\export-logs.ps1 -Top 30
#>
[CmdletBinding()]
param(
    [string]$Serial,
    [string]$Adb,
    [string]$OutDir,
    [int]$Top = 15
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

foreach ($f in $files) {
    $name = ($f -split '/')[-1]
    & $adb -s $dev pull $f (Join-Path $OutDir $name) 2>$null | Out-Null
    Write-Host "已导出：$name" -ForegroundColor Green
}

# 汇总本次导出的全部文件（按天累积，便于看趋势）
$rows = @()
Get-ChildItem -LiteralPath $OutDir -Filter *.csv | ForEach-Object {
    $rows += ConvertFrom-FpsCsvLines -Lines (Get-Content -LiteralPath $_.FullName)
}

$s = Get-FpsSummary -Rows $rows -Top $Top
if ($s.Count -eq 0) {
    Write-Host '日志里没有有效样本。' -ForegroundColor Yellow
    exit 0
}

Write-Host ''
Write-Host ('样本 {0} 条  平均 {1:N1}  最低 {2}  最高 {3}' -f $s.Count, $s.Average, $s.Min, $s.Max)
Write-Host ('≥{0}fps 占 {1:N1}%   <{2}fps 占 {3:N1}%' -f $s.ThresholdHigh, $s.PctHigh, $s.ThresholdLow, $s.PctLow)

if ($s.LowRows.Count -gt 0) {
    Write-Host ''
    Write-Host "低于 $($s.ThresholdLow)fps 的片段（前 $($s.LowRows.Count) 条）："
    foreach ($r in $s.LowRows) { Write-Host ('  {0}  {1}fps  {2}Hz  SF均值 {3}' -f $r.Time, $r.Fps, $r.Hz, $r.SfAvg) }
}

Write-Host ''
Write-Host "CSV 在：$OutDir" -ForegroundColor Green
