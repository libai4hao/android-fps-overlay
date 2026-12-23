#Requires -Version 5.1
<#
.SYNOPSIS
    真机 32 位溢出复验：在手机自带的 mksh 上用模拟时钟跑真实 fpsd.sh，对比开机 1000 秒与 3000000 秒。

.DESCRIPTION
    背景：Android 的 /system/bin/sh（mksh）整数算术只有 32 位，1.8.13 及更早的 fpsd.sh 算"开机秒数 × 1000"，
    开机满约 24.85 天后溢出成负数，fps.txt 与 CSV 一行读数都写不出来（1.8.14 修复）。
    CI 是 64 位 shell，复现不了这个溢出：tests/shell/run.sh 里的"3000000 秒"端到端旧代码也能过，
    真正的 32 位回归只能靠 now_ms 抽取值用例锁住；真机复验用本脚本（把 tests/shell/device-uptime-sim.sh 推上去跑）。

    流程：把 scripts/ 下的 fpsd.sh、两个 awk（timestats_select.awk、top_activity.awk）与 device-uptime-sim.sh 推到
    /data/local/tmp/fps-uptime-sim，在手机上用 sh 跑两个时钟各 12 拍，最后清理临时目录。
    只读、不改手机上的采集进程与 App 状态。退出码：0 通过；1 不通过。

.PARAMETER Serial
    指定设备序列号。多台在线时必填。

.PARAMETER Adb
    adb 路径，默认自动探测。

.PARAMETER Keep
    跑完不删手机上的临时目录（排查用）。

.EXAMPLE
    pwsh -File tools\verify-uptime-sim.ps1
#>
[CmdletBinding()]
param(
    [string]$Serial,
    [string]$Adb,
    [switch]$Keep
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lib\Common.ps1')

$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$adb = Resolve-AdbPath -Given $Adb
$dev = Select-AdbDevice -Devices (Get-AdbDeviceList -AdbPath $adb) -Serial $Serial

# 前置：确认设备的 sh 真是 32 位整数（mksh）。64 位 shell 上旧代码也不溢出，跑了等于白跑。
$intProbe = (& $adb -s $dev shell 'echo $((2147483647+1))' 2>$null | Out-String).Trim()
if ($intProbe -ne '-2147483648') {
    Write-Host "设备 sh 的 32 位整数探测输出 '$intProbe'（期望 -2147483648）：这台设备的 sh 不是 32 位整数，32 位溢出复验对它没有意义。" -ForegroundColor Red
    exit 2
}

$remote = '/data/local/tmp/fps-uptime-sim'
$files = @(
    'scripts\fpsd.sh',
    'scripts\timestats_select.awk',
    'scripts\top_activity.awk',
    'tests\shell\device-uptime-sim.sh'
)

& $adb -s $dev shell "rm -rf $remote && mkdir -p $remote/src"
if ($LASTEXITCODE -ne 0) { throw "无法在设备上创建 $remote" }
foreach ($f in $files) {
    & $adb -s $dev push (Join-Path $repoRoot $f) "$remote/src/" | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "推送失败：$f" }
}

& $adb -s $dev shell "sh $remote/src/device-uptime-sim.sh $remote/src"
$rc = $LASTEXITCODE
if (-not $Keep) { & $adb -s $dev shell "rm -rf $remote" | Out-Null }
if ($rc -eq 0) {
    Write-Host '真机复验通过：1000s 与 3000000s 都照常出读数（1.8.14 的 32 位溢出修复在本机 mksh 上生效）。'
} else {
    Write-Host "真机复验失败（rc=$rc）：看上面的 FAIL 行与 fpsd.log 末尾。" -ForegroundColor Red
}
exit $rc