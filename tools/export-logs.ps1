#Requires -Version 5.1
<#
.SYNOPSIS
    把手机上的帧率 CSV 拉到本地并做一次快速汇总。

.DESCRIPTION
    日志在手机 /sdcard/Download/DFM-FPS/fps-YYYYMMDD.csv，每秒一行。
    导出到 logs/ 目录，然后打印样本数、平均值、≥110fps 与 <60fps 占比，
    以及最低帧的前若干条，便于快速定位掉帧时段。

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

$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
if (-not $OutDir) { $OutDir = Join-Path $repoRoot 'logs' }

function Resolve-Adb([string]$given) {
    if ($given) {
        if (-not (Test-Path -LiteralPath $given)) { throw "指定的 adb 不存在: $given" }
        return (Resolve-Path -LiteralPath $given).Path
    }
    $cmd = Get-Command adb.exe -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    $cands = @()
    if ($env:ANDROID_SDK_ROOT) { $cands += (Join-Path $env:ANDROID_SDK_ROOT 'platform-tools\adb.exe') }
    if ($env:ANDROID_HOME)     { $cands += (Join-Path $env:ANDROID_HOME 'platform-tools\adb.exe') }
    if ($env:LOCALAPPDATA)     { $cands += (Join-Path $env:LOCALAPPDATA 'Android\Sdk\platform-tools\adb.exe') }
    $cands += 'C:\Android\Sdk\platform-tools\adb.exe'
    foreach ($c in $cands) { if ($c -and (Test-Path -LiteralPath $c)) { return $c } }
    throw "找不到 adb，请安装 platform-tools 或用 -Adb 指定路径。"
}

function Get-Device([string]$adbPath, [string]$want) {
    $lines = & $adbPath devices 2>$null | Select-Object -Skip 1 |
             Where-Object { $_ -match '\tdevice$' } | ForEach-Object { ($_ -split "`t")[0] }
    $online = @($lines)
    if ($want) {
        if ($online -contains $want) { return $want }
        throw "设备 $want 不在线。当前在线: $($online -join ', ')"
    }
    if ($online.Count -eq 1) { return $online[0] }
    if ($online.Count -eq 0) { throw "没有在线设备，请先连接。" }
    throw "有多台设备在线（$($online -join ', ')），请用 -Serial 指定。"
}

$adb = Resolve-Adb $Adb
$dev = Get-Device $adb $Serial
New-Item -ItemType Directory -Force -Path $OutDir | Out-Null

$files = (& $adb -s $dev shell 'ls /sdcard/Download/DFM-FPS/*.csv 2>/dev/null') -split "`r?`n" |
         Where-Object { $_ -match '\.csv$' }
if (-not $files) {
    Write-Host '手机上还没有日志：先进游戏跑一会儿。' -ForegroundColor Yellow
    exit 1
}

foreach ($f in $files) {
    $name = ($f -split '/')[-1]
    & $adb -s $dev pull $f (Join-Path $OutDir $name) 2>$null | Out-Null
    Write-Host "已导出：$name" -ForegroundColor Green
}

# 汇总本次导出的文件（按天累积，便于看趋势）
$rows = @()
Get-ChildItem -LiteralPath $OutDir -Filter *.csv | ForEach-Object {
    foreach ($l in (Get-Content -LiteralPath $_.FullName | Select-Object -Skip 1)) {
        $p = $l -split ','
        if ($p.Count -ge 5 -and $p[1] -match '^\d+$') {
            $rows += [pscustomobject]@{
                Time = $p[0]; Fps = [int]$p[1]; Hz = $p[2]; SfAvg = $p[3]; Note = $p[4]
            }
        }
    }
}

if ($rows.Count -eq 0) { Write-Host '日志里没有有效样本。' -ForegroundColor Yellow; exit 0 }

$fps    = @($rows | Where-Object { $_.Fps -gt 0 } | ForEach-Object { $_.Fps })
$sorted = @($fps | Sort-Object)
$avg    = ($fps | Measure-Object -Average).Average
$hit110 = @($fps | Where-Object { $_ -ge 110 }).Count
$low60  = @($fps | Where-Object { $_ -lt 60 }).Count

Write-Host ''
Write-Host ('样本 {0} 条  平均 {1:N1}  最低 {2}  最高 {3}' -f $fps.Count, $avg, $sorted[0], $sorted[-1])
Write-Host ('≥110fps 占 {0:N1}%   <60fps 占 {1:N1}%' -f (100.0 * $hit110 / $fps.Count), (100.0 * $low60 / $fps.Count))

$bad = $rows | Where-Object { $_.Fps -lt 60 } | Select-Object -First $Top
if ($bad) {
    Write-Host ''
    Write-Host "低于 60fps 的片段（前 $Top 条）："
    foreach ($r in $bad) { Write-Host ('  {0}  {1}fps  {2}Hz  SF均值 {3}' -f $r.Time, $r.Fps, $r.Hz, $r.SfAvg) }
}

Write-Host ''
Write-Host "CSV 在：$OutDir" -ForegroundColor Green
