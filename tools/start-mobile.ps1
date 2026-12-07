#Requires -Version 5.1
<#
.SYNOPSIS
    一键部署并启动手机端帧率浮层（手机重启后跑一次即可）。

.DESCRIPTION
    自动探测 adb 与已连接设备 -> 推送两个 shell 脚本 -> 重启采集与看护进程
    -> 以静默模式拉起浮层 App -> 自检窗口/进程/读数。

    设备选择顺序：-Serial 指定的设备 > 唯一在线设备 > 无设备时报错。
    不再写死 IP 或序列号；无线调试请先手动 adb connect 一次。

.PARAMETER Serial
    指定设备序列号（adb devices 第一列）。多设备时必填。

.PARAMETER Package
    要统计的目标应用包名，默认 com.tencent.tmgp.dfm。

.PARAMETER Adb
    adb 可执行文件路径。默认在 PATH 与常见 SDK 位置中自动探测。

.EXAMPLE
    pwsh -File tools\start-mobile.ps1

.EXAMPLE
    pwsh -File tools\start-mobile.ps1 -Serial emulator-5554 -Package com.example.game
#>
[CmdletBinding()]
param(
    [string]$Serial,
    [string]$Package = 'com.tencent.tmgp.dfm',
    [string]$Adb
)

$ErrorActionPreference = 'Continue'

$appPkg = 'com.doubao.fpsoverlay'
$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$fpsTxt = "/sdcard/Android/data/$appPkg/files/fps.txt"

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
    if ($online.Count -eq 0) { throw "没有在线设备。请开 USB 调试，或用 adb connect <ip:port> 连一次无线调试。" }
    throw "有多台设备在线（$($online -join ', ')），请用 -Serial 指定。"
}

Write-Host '1) 查找 adb 与设备...'
$adb = Resolve-Adb $Adb
$dev = Get-Device $adb $Serial
Write-Host "   adb : $adb"
Write-Host "   设备: $dev" -ForegroundColor Green

Write-Host '2) 部署脚本...'
# 把目标包名写进推送副本，设备端脚本保持通用
$tmpDir = Join-Path ([System.IO.Path]::GetTempPath()) ('fpsd-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force -Path $tmpDir | Out-Null
foreach ($name in @('fpsd.sh', 'fpsd_guard.sh')) {
    $src = Join-Path $repoRoot "scripts\$name"
    $text = Get-Content -LiteralPath $src -Raw -Encoding UTF8
    $text = $text -replace '(?m)^TARGET_PKG=.*$', "TARGET_PKG=$Package"
    $dst = Join-Path $tmpDir $name
    [System.IO.File]::WriteAllText($dst, ($text -replace "`r`n", "`n"), (New-Object System.Text.UTF8Encoding($false)))
}
& $adb -s $dev push (Join-Path $tmpDir 'fpsd.sh') /data/local/tmp/fpsd.sh | Out-Null
& $adb -s $dev push (Join-Path $tmpDir 'fpsd_guard.sh') /data/local/tmp/fpsd_guard.sh | Out-Null
Remove-Item -LiteralPath $tmpDir -Recurse -Force -ErrorAction SilentlyContinue
& $adb -s $dev shell 'chmod 755 /data/local/tmp/fpsd.sh /data/local/tmp/fpsd_guard.sh' | Out-Null

Write-Host '3) 重启采集与看护（先清旧进程）...'
& $adb -s $dev shell "pkill -f 'sh /data/local/tmp/fpsd.sh'; pkill -f 'sh /data/local/tmp/fpsd_guard.sh'; sleep 1" | Out-Null
& $adb -s $dev shell 'setsid sh /data/local/tmp/fpsd.sh >/data/local/tmp/fpsd.out 2>&1 < /dev/null & sleep 1; setsid sh /data/local/tmp/fpsd_guard.sh >/data/local/tmp/guard.out 2>&1 < /dev/null & echo started' | Out-Null

Write-Host '4) 拉起浮层...'
& $adb -s $dev shell "am start -n $appPkg/.MainActivity --ez silent true" | Out-Null
Start-Sleep -Seconds 3

Write-Host '5) 自检...'
# USB 侧偶发掉线，自检前重新确认一次设备，失败则重试
function Invoke-Shell([string]$cmd) {
    for ($i = 0; $i -lt 3; $i++) {
        $r = & $adb -s $script:dev shell $cmd 2>$null
        if ($LASTEXITCODE -eq 0) { return ($r | Out-String).Trim() }
        Start-Sleep -Milliseconds 800
        try { $script:dev = Get-Device $adb $Serial } catch { }
    }
    return ''
}

$procN = Invoke-Shell "ps -A -o ARGS | grep -c 'sh /data/local/tmp/fpsd.sh'"
$winN  = Invoke-Shell "dumpsys window windows | grep -c '$appPkg}'"
$val   = Invoke-Shell "cat $fpsTxt 2>/dev/null"

if ([int]("$procN".Trim()) -gt 0) { Write-Host '   采集进程：运行中' -ForegroundColor Green }
else { Write-Host '   采集进程：未运行（看 /data/local/tmp/fpsd.log）' -ForegroundColor Yellow }

if ([int]("$winN".Trim()) -gt 0) { Write-Host '   浮层窗口：已显示' -ForegroundColor Green }
else {
    Write-Host '   浮层窗口：未出现，多半是悬浮窗权限没开。' -ForegroundColor Yellow
    Write-Host '   设置 -> 应用 -> 特殊应用权限 -> 悬浮窗 -> 帧率浮层 -> 打开（用 adb 授权会被系统拒绝，必须手动点）'
}

Write-Host "   当前读数：$val"
Write-Host ''
Write-Host '完成。进游戏后角落会显示数字；游戏不在前台时显示 --。' -ForegroundColor Green
