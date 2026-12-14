# 手机端帧率浮层：一键启动（手机重启后运行一次即可）
# 作用：连上手机 -> 部署并启动采集脚本 + 看护脚本 -> 拉起浮层 App
# 兼容 PowerShell 7 / 5.1
#
# 设备：默认取 adb devices 里的第一台；有无线调试就传 -Wireless，插着线就传 -Serial
# adb：按 -Adb -> ADB_PATH 环境变量 -> PATH -> 常见安装位置 的顺序查找

param(
    [string]$Adb,
    [string]$Wireless,
    [string]$Serial,
    [string]$Remote = '/data/local/tmp'
)

$ErrorActionPreference = 'Continue'
$root = Split-Path -Parent $MyInvocation.MyCommand.Path
$scriptsDir = Join-Path (Join-Path $root '..\..') 'scripts'
$pkg = 'com.libai4hao.fpsoverlay'
$fpsTxt = "/sdcard/Android/data/$pkg/files/fps.txt"

if (-not $Adb) {
    if ($env:ADB_PATH -and (Test-Path -LiteralPath $env:ADB_PATH)) { $Adb = $env:ADB_PATH }
    else {
        $cmd = Get-Command adb -ErrorAction SilentlyContinue
        if ($cmd) { $Adb = $cmd.Source }
        else {
            foreach ($cand in @(
                    (Join-Path $env:LOCALAPPDATA 'Android\Sdk\platform-tools\adb.exe'),
                    'C:\platform-tools\adb.exe',
                    'D:\platform-tools\adb.exe',
                    'C:\Program Files\platform-tools\adb.exe')) {
                if (Test-Path -LiteralPath $cand) { $Adb = $cand; break }
            }
        }
    }
}
if (-not $Adb -or -not (Test-Path -LiteralPath $Adb)) {
    Write-Host "找不到 adb：请用 -Adb 指定路径，或设置 ADB_PATH 环境变量。" -ForegroundColor Red
    exit 1
}

function Get-Dev {
    $out = & $Adb devices
    if ($Wireless -and $out -match ([regex]::Escape($Wireless))) { return $Wireless }
    if ($Serial -and $out -match ([regex]::Escape($Serial))) { return $Serial }
    $line = @($out | Where-Object { $_ -match '^\S+\s+device$' })
    if ($line.Count) { return ($line[0] -split '\s+')[0] }
    return $null
}

Write-Host "1) 连接手机..."
if ($Wireless) {
    & $adb connect $Wireless | Out-Null
    Start-Sleep -Seconds 2
}
$dev = Get-Dev
if (-not $dev) {
    Write-Host "   未找到设备。请确认：数据线已插或 -Wireless 传了 IP:端口，且已开 USB/无线调试。" -ForegroundColor Yellow
    & $adb devices
    exit 1
}
Write-Host "   已连接：$dev" -ForegroundColor Green

Write-Host "2) 部署脚本..."
foreach ($f in 'fpsd.sh', 'fpsd_guard.sh') {
    $src = Join-Path $scriptsDir $f
    if (-not (Test-Path -LiteralPath $src)) { Write-Host "   缺脚本：$src" -ForegroundColor Red; exit 1 }
    & $adb -s $dev push $src "$Remote/$f" | Out-Null
}
& $adb -s $dev shell "chmod 755 $Remote/fpsd.sh $Remote/fpsd_guard.sh"

Write-Host "3) 启动采集与看护（旧进程先清掉）..."
& $adb -s $dev shell "pkill -f 'sh $Remote/fpsd.sh'; pkill -f 'sh $Remote/fpsd_guard.sh'; sleep 1"
& $adb -s $dev shell "setsid sh $Remote/fpsd.sh >$Remote/fpsd.out 2>&1 < /dev/null & sleep 1; setsid sh $Remote/fpsd_guard.sh >$Remote/guard.out 2>&1 < /dev/null & echo done" | Out-Null

Write-Host "4) 拉起浮层..."
& $adb -s $dev shell "am start -n $pkg/.MainActivity --ez silent true" | Out-Null
Start-Sleep -Seconds 2

Write-Host "5) 自检..."
$win = & $adb -s $dev shell "dumpsys window windows | grep -c '$pkg}'"
$proc = & $adb -s $dev shell "ps -A -o ARGS | grep -c 'sh $Remote/fpsd.sh'"
$val = & $adb -s $dev shell "cat $fpsTxt 2>/dev/null"
Write-Host "   浮层窗口数：$win"
if ([int]$proc -gt 0) { Write-Host "   采集进程：运行中" } else { Write-Host "   采集进程：未运行" -ForegroundColor Yellow }
Write-Host "   当前读数：$val"
if ("$win".Trim() -eq '0') {
    Write-Host "   浮层没起来：多半是悬浮窗权限掉了。设置 -> 应用 -> 特殊应用权限 -> 悬浮窗 -> 帧率浮层 打开。" -ForegroundColor Yellow
}
Write-Host ""
Write-Host "完成。游戏内顶部居中会显示帧率（游戏不在前台时显示 --）。" -ForegroundColor Green
