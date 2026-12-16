# 手机端帧率浮层：一键启动（手机重启后运行一次即可）
# 作用：连上手机 -> 部署并启动采集脚本 + 看护脚本 -> 拉起浮层 App
# 兼容 PowerShell 7 / 5.1
#
# 设备：默认取 adb devices 里的第一台；有无线调试就传 -Wireless，插着线就传 -Serial
# adb：按 -Adb -> ADB_PATH 环境变量 -> PATH -> 常见安装位置 的顺序查找
#
# 与 tools/start-mobile.ps1 等价（精简版）：推 scripts/ 下 8 个设备端文件到 /data/local/tmp，
# 重启采集与守护，再以静默模式拉起浮层 App。设备端脚本里路径写死 /data/local/tmp，
# 这里不再提供 -Remote。

param(
    [string]$Adb,
    [string]$Wireless,
    [string]$Serial
)

$ErrorActionPreference = 'Continue'
# 原生命令的退出码下面逐个判，不让 PS 7.4+ 的开关抢先抛通用异常
$PSNativeCommandUseErrorActionPreference = $false
$remoteDir = '/data/local/tmp'
$scriptsDir = Join-Path (Join-Path (Split-Path -Parent $MyInvocation.MyCommand.Path) '..\..') 'scripts'
$pkg = 'com.libai4hao.fpsoverlay'
$fpsTxt = "/sdcard/Android/data/$pkg/files/fps.txt"
$filesDir = "/sdcard/Android/data/$pkg/files"

# 与 tools/start-mobile.ps1 同一份清单：两个 shell 脚本 + 六个 awk 解析器。
# 少推任何一个 awk，fpsd.sh 启动时的解析器自检就会退出（干净设备上必现）。
$remoteFiles = @('fpsd.sh', 'fpsd_guard.sh', 'timestats.awk', 'select_layer.awk',
    'fps_delta.awk', 'top_activity.awk', 'frame_pct.awk', 'jank_delta.awk')
$remoteAwks = @('timestats.awk', 'select_layer.awk', 'fps_delta.awk',
    'top_activity.awk', 'frame_pct.awk', 'jank_delta.awk')

# 采集进程的命令行锚定匹配。宽匹配（只写 "sh /data/local/tmp/fpsd.sh"）会命中执行这条命令的
# `sh -c` 自己：pkill -f 把自己这个 shell 杀掉（后面的 pkill guard / sleep 都不跑），
# ps|grep 或 pgrep 把自己数成采集进程（永远报"运行中"）。start-mobile.ps1 与 ShizukuBridge 同理。
$reDaemon = '^sh /data/local/tmp/fpsd\.sh$'
$reGuard = '^sh /data/local/tmp/fpsd_guard\.sh$'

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
    $out = & $adb devices
    $online = @($out | Where-Object { $_ -match '^\S+\s+device\s*$' } | ForEach-Object { ($_ -split '\s+')[0] })
    # 显式指定了目标却没在线：返回空去报错，不悄悄退回第一台（可能把脚本推到另一台设备上）
    if ($Wireless) { if ($online -contains $Wireless) { return $Wireless } else { return $null } }
    if ($Serial) { if ($online -contains $Serial) { return $Serial } else { return $null } }
    if ($online.Count) { return $online[0] }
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

Write-Host "2) 部署脚本与解析器（8 个文件）..."
foreach ($f in $remoteFiles) {
    $src = Join-Path $scriptsDir $f
    if (-not (Test-Path -LiteralPath $src)) { Write-Host "   缺脚本：$src" -ForegroundColor Red; exit 1 }
    & $adb -s $dev push $src "$remoteDir/$f" | Out-Null
    if ($LASTEXITCODE -ne 0) { Write-Host "   推送 $f 失败（adb 退出码 $LASTEXITCODE）" -ForegroundColor Red; exit 1 }
}
$awkList = ($remoteAwks | ForEach-Object { "$remoteDir/$_" }) -join ' '
& $adb -s $dev shell "chmod 644 $awkList; chmod 755 $remoteDir/fpsd.sh $remoteDir/fpsd_guard.sh" | Out-Null
if ($LASTEXITCODE -ne 0) { Write-Host "   设置设备端权限失败（adb 退出码 $LASTEXITCODE）" -ForegroundColor Red; exit 1 }

Write-Host "3) 启动采集与看护（旧进程先清掉）..."
# 锚定整行：未锚定的 pkill -f 会命中执行这条命令的 `sh -c` 自己，把自己杀掉，后面的 pkill 与 sleep 不执行
& $adb -s $dev shell "pkill -f '$reGuard'; pkill -f '$reDaemon'; sleep 1; true" | Out-Null
# 之前点过「停止采集」（collect.txt=off）时守护看到 off 会立刻退出；一键启动顺带恢复成 on
& $adb -s $dev shell "mkdir -p '$filesDir'; echo on > '$filesDir/collect.txt'" | Out-Null
& $adb -s $dev shell "setsid sh $remoteDir/fpsd.sh >$remoteDir/fpsd.out 2>&1 < /dev/null & sleep 1; setsid sh $remoteDir/fpsd_guard.sh >$remoteDir/guard.out 2>&1 < /dev/null & echo started" | Out-Null

Write-Host "4) 拉起浮层..."
& $adb -s $dev shell "am start -n $pkg/.MainActivity --ez silent true" | Out-Null
Start-Sleep -Seconds 2

Write-Host "5) 自检..."
$win = & $adb -s $dev shell "dumpsys window windows | grep -c '$pkg}'"
# 锚定 pgrep：旧写法（ps -A -o ARGS 配 grep -c）会命中执行自检的 shell 自己，永远报"运行中"
$proc = & $adb -s $dev shell "pgrep -f '$reDaemon' | wc -l"
$guardN = & $adb -s $dev shell "pgrep -f '$reGuard' | wc -l"
$val = & $adb -s $dev shell "cat $fpsTxt 2>/dev/null"
Write-Host "   浮层窗口数：$win"
if ([int]$proc -gt 0) { Write-Host "   采集进程：运行中" } else { Write-Host "   采集进程：未运行" -ForegroundColor Yellow }
if ([int]$guardN -gt 0) { Write-Host "   看护进程：运行中" } else { Write-Host "   看护进程：未运行" -ForegroundColor Yellow }
Write-Host "   当前读数：$val"
if ("$win".Trim() -eq '0') {
    Write-Host "   浮层没起来：多半是悬浮窗权限掉了。设置 -> 应用 -> 特殊应用权限 -> 悬浮窗 -> 帧率浮层 打开。" -ForegroundColor Yellow
}
Write-Host ""
Write-Host "完成。游戏内顶部居中会显示帧率（游戏不在前台时显示 --）。" -ForegroundColor Green
