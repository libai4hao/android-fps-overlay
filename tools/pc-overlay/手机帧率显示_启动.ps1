# 手机端帧率浮层：一键启动（手机重启后运行一次即可）
# 作用：连上手机 -> 部署并启动采集脚本 + 看护脚本 -> 拉起浮层 App
# 兼容 PowerShell 7 / 5.1

$ErrorActionPreference = 'Continue'
$adb = 'D:\dev\androidSDK\platform-tools\adb.exe'
$wireless = '192.168.18.240:5555'
$usb = '3d3426d2'
$root = Split-Path -Parent $MyInvocation.MyCommand.Path
$pkg = 'com.doubao.fpsoverlay'
$fpsTxt = '/sdcard/Android/data/com.doubao.fpsoverlay/files/fps.txt'

if (-not (Test-Path -LiteralPath $adb)) {
    Write-Host "找不到 adb：$adb" -ForegroundColor Red
    exit 1
}

function Get-Dev {
    $out = & $adb devices
    if ($out -match ([regex]::Escape($wireless))) { return $wireless }
    if ($out -match ([regex]::Escape($usb))) { return $usb }
    return $null
}

Write-Host "1) 连接手机..."
& $adb connect $wireless | Out-Null
Start-Sleep -Seconds 2
$dev = Get-Dev
if (-not $dev) {
    Write-Host "   未找到设备。请确认：手机与电脑同一 Wi-Fi、已开 USB/无线调试。" -ForegroundColor Yellow
    & $adb devices
    exit 1
}
Write-Host "   已连接：$dev" -ForegroundColor Green

Write-Host "2) 部署脚本..."
& $adb -s $dev push "$root\fpsoverlay\fpsd.sh" /data/local/tmp/fpsd.sh | Out-Null
& $adb -s $dev push "$root\fpsoverlay\fpsd_guard.sh" /data/local/tmp/fpsd_guard.sh | Out-Null
& $adb -s $dev shell "chmod 755 /data/local/tmp/fpsd.sh /data/local/tmp/fpsd_guard.sh"

Write-Host "3) 启动采集与看护（旧进程先清掉）..."
& $adb -s $dev shell "pkill -f 'sh /data/local/tmp/fpsd.sh'; pkill -f 'sh /data/local/tmp/fpsd_guard.sh'; sleep 1"
& $adb -s $dev shell "setsid sh /data/local/tmp/fpsd.sh >/data/local/tmp/fpsd.out 2>&1 < /dev/null & sleep 1; setsid sh /data/local/tmp/fpsd_guard.sh >/data/local/tmp/guard.out 2>&1 < /dev/null & echo done" | Out-Null

Write-Host "4) 拉起浮层..."
& $adb -s $dev shell "am start -n $pkg/.MainActivity --ez silent true" | Out-Null
Start-Sleep -Seconds 2

Write-Host "5) 自检..."
$win = & $adb -s $dev shell "dumpsys window windows | grep -c '$pkg}'"
$proc = & $adb -s $dev shell "ps -A -o ARGS | grep -c 'sh /data/local/tmp/fpsd.sh'"
$val = & $adb -s $dev shell "cat $fpsTxt 2>/dev/null"
Write-Host "   浮层窗口数：$win"
if ([int]$proc -gt 0) { Write-Host "   采集进程：运行中" } else { Write-Host "   采集进程：未运行" -ForegroundColor Yellow }
Write-Host "   当前读数：$val"
if ("$win".Trim() -eq '0') {
    Write-Host "   浮层没起来：多半是悬浮窗权限掉了。设置 -> 应用 -> 特殊应用权限 -> 悬浮窗 -> 帧率浮层 打开。" -ForegroundColor Yellow
}
Write-Host ""
Write-Host "完成。游戏内顶部居中会显示帧率（游戏不在前台时显示 --）。" -ForegroundColor Green
