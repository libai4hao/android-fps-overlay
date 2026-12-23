#Requires -Version 5.1
<#
.SYNOPSIS
    一键部署并启动手机端帧率浮层（手机重启后跑一次即可）。

.DESCRIPTION
    自动探测 adb 与已连接设备 -> 推送两个 shell 脚本和五个 awk 解析器（共 7 个文件）
    -> 重启采集与看护进程 -> 优先以无焦点方式拉起浮层前台服务（旧版本退回静默模式）->
    自检进程/守护/窗口/读数。

    自检不只看"东西在不在"：读数还要格式合法、且 6 秒内更新过。文件存在、窗口注册
    但采集卡住时，旧版自检照样打印"完成"，实际屏幕上没有新数字。

    设备选择顺序：-Serial 指定的设备 > 唯一在线设备 > 报错（多台在线时必须指定）。
    不写死 IP 或序列号；无线调试请先手动 adb connect 一次。

.PARAMETER Serial
    指定设备序列号（adb devices 第一列）。多设备时必填。

.PARAMETER Package
    要统计的目标应用包名，默认 com.tencent.tmgp.dfm。
    空格分隔可以写多个（1.6.2 起）：同一时刻只采当前在前台的那个，
    CSV 的 pkg 列写这一拍命中的包。例如 -Package "com.a.game com.b.game"。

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

$ErrorActionPreference = 'Stop'
# 原生命令的退出码由下面的 Invoke-AdbChecked 逐个判，不让 PS 7.4+ 的这个开关抢先抛通用异常
$PSNativeCommandUseErrorActionPreference = $false
. (Join-Path $PSScriptRoot 'lib\Common.ps1')

# 包名会原样写进设备端脚本的 TARGET_PKG= 行，必须先校验：
# 带空格、分号、换行、$() 的"包名"能直接在设备上拼出额外命令。
# 允许空格分隔多个包名（同一时刻只采前台那个）：逐个校验，任一个不合法就整体拒掉。
$pkgList = @($Package -split '\s+' | Where-Object { $_ })
if ($pkgList.Count -eq 0) { throw '没有给目标包名' }
foreach ($p in $pkgList) {
    if (-not (Test-AndroidPackageName -Name $p)) {
        throw "非法 Android 包名：$p（应形如 com.example.game；多个包名用空格分隔）"
    }
}
$pkgSpec = $pkgList -join ' '

$appPkg = 'com.libai4hao.fpsoverlay'
$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$fpsTxt = "/sdcard/Android/data/$appPkg/files/fps.txt"
$fpsTxtAlt = '/data/local/tmp/fps.txt'
# 1.8.7-B：三个 awk 解析器（timestats_select / hist_stats / top_activity）+ 两个 shell
$remoteFiles = @('fpsd.sh', 'fpsd_guard.sh', 'timestats_select.awk', 'hist_stats.awk', 'top_activity.awk')
$remoteAwks = @('timestats_select.awk', 'hist_stats.awk', 'top_activity.awk')

Write-Host '1) 查找 adb 与设备...'
$adb = Resolve-AdbPath -Given $Adb
$devices = Get-AdbDeviceList -AdbPath $adb
$dev = Select-AdbDevice -Devices $devices -Serial $Serial
Write-Host "   adb : $adb"
Write-Host "   设备: $dev" -ForegroundColor Green

# 每个 adb 操作都单独判退出码：静默失败会让设备上跑着新旧混搭的脚本，
# 或者权限没设上、进程没起来却照样打印"完成"。
function Invoke-AdbChecked {
    param(
        [Parameter(Mandatory)][string[]]$Arguments,
        [Parameter(Mandatory)][string]$Action
    )
    $out = & $script:adb -s $script:dev @Arguments 2>&1
    $code = $LASTEXITCODE
    if ($out) { $out | ForEach-Object { Write-Host "   $($_.ToString())" } }
    if ($code -ne 0) { throw "$Action 失败（adb 退出码 $code）" }
}

Write-Host '2) 部署脚本与解析器...'
# 目标包名写进推送副本，设备端脚本保持通用
$tmpDir = Join-Path ([System.IO.Path]::GetTempPath()) ('fpsd-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
try {
    New-Item -ItemType Directory -Force -Path $tmpDir | Out-Null
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    foreach ($name in $remoteFiles) {
        $src = Join-Path $repoRoot "scripts\$name"
        $text = Get-Content -LiteralPath $src -Raw -Encoding UTF8
        if ($name -eq 'fpsd.sh') {
            # 多个包名必须带引号写进脚本：TARGET_PKG=a b 会被 sh 拆成赋值 + 执行 b
            $text = $text -replace '(?m)^TARGET_PKG=.*$', "TARGET_PKG=`"$pkgSpec`""
        }
        # 设备端按 LF 解析，Windows 的 CRLF 会让 #!/system/bin/sh 带 \r
        $dst = Join-Path $tmpDir $name
        [System.IO.File]::WriteAllText($dst, ($text -replace "`r`n", "`n"), $utf8NoBom)
        Invoke-AdbChecked -Arguments @('push', $dst, "/data/local/tmp/$name") -Action "推送 $name"
    }

    $awkList = ($remoteAwks | ForEach-Object { "/data/local/tmp/$_" }) -join ' '
    Invoke-AdbChecked -Arguments @('shell', "chmod 644 $awkList; chmod 755 /data/local/tmp/fpsd.sh /data/local/tmp/fpsd_guard.sh") -Action '设置设备端权限'

    # 目标包名再写一份到 files/target.txt：脚本启动时以它为准，Shizuku 释放包内默认脚本
    # 时就不会把 -Package 设的包名冲掉（1.7.9）。目录可能还不存在（新装、清过数据）。
    $filesDir = "/sdcard/Android/data/$appPkg/files"
    Invoke-AdbChecked -Arguments @('shell', "mkdir -p '$filesDir'; echo on > '$filesDir/collect.txt'") -Action '恢复采集开关'
    $targetTmp = Join-Path $tmpDir 'target.txt'
    [System.IO.File]::WriteAllText($targetTmp, ($pkgSpec + "`n"), $utf8NoBom)
    Invoke-AdbChecked -Arguments @('push', $targetTmp, "$filesDir/target.txt") -Action '写入目标包名'

    Write-Host '3) 重启采集与看护（先清旧进程）...'
    # pkill 没有匹配进程时返回 1，后面跟一条 true 兜住，不让它算部署失败。
    # 1.8.14：改完等旧进程真的退干净（最多 3 秒）再起新的——原来只 sleep 1，旧 fpsd 还在做 cleanup
    # 时新实例会撞上单实例自检（「已有采集进程…本实例退出」），自检报"采集进程：未运行"，要等 guard 20 秒后才回来。
    Invoke-AdbChecked -Arguments @('shell', "pkill -f '^sh /data/local/tmp/fpsd_guard\.sh$'; pkill -f '^sh /data/local/tmp/fpsd\.sh$'; i=0; while [ `$i -lt 15 ] && pgrep -f '^sh /data/local/tmp/fpsd' >/dev/null 2>&1; do sleep 0.2; i=`$((i+1)); done; true") -Action '清理旧采集进程'
    Invoke-AdbChecked -Arguments @('shell', 'setsid sh /data/local/tmp/fpsd.sh >/data/local/tmp/fpsd.out 2>&1 < /dev/null & sleep 1; setsid sh /data/local/tmp/fpsd_guard.sh >/data/local/tmp/guard.out 2>&1 < /dev/null & echo started') -Action '启动采集与看护'

    Write-Host '4) 拉起浮层...'
    # 1.8.4 起 OverlayService 导出且挂 DUMP 权限，优先直接起前台服务：不拉 Activity、不抢焦点，
    # 对局中部署脚本也不会打断游戏。旧版本 App 服务未导出时退回静默 Activity。
    # 起服务刚重装/刚重启时偶发一次失败，先无焦点重试一次再考虑回退。
    # 1.8.5：退出码/输出分类收敛到 Common.ps1 的 Resolve-OverlayServiceStart（Pester 覆盖），
    # 脚本只负责重试与执行动作。
    $svcStart = $null
    for ($attempt = 1; $attempt -le 2; $attempt++) {
        $svcOut = (& $adb -s $script:dev shell "am start-foreground-service -n $appPkg/.OverlayService" 2>&1 | Out-String)
        $svcStart = Resolve-OverlayServiceStart -ExitCode $LASTEXITCODE -Output $svcOut
        if ($svcStart.Ok) { break }
        Start-Sleep -Milliseconds 1200
    }
    if ($svcStart.Ok) {
        Write-Host '   已通过前台服务拉起浮层（不经过界面）'
    } else {
        $trimmed = $svcStart.Trimmed
        # 只有旧版本 APK（OverlayService 未导出）才退回静默 Activity；锁屏 Doze / 进程冻结时的
        # "Not found; no service started"、空输出等失败绝不 am start——那会把 App 任务拉到前台，
        # 对局中来这么一下就会切走游戏焦点（宁可自检报失败让用户解锁后重跑）。
        if ($svcStart.OldService) {
            Write-Host "   前台服务拉起失败（$trimmed，旧版本服务未导出），退回静默模式" -ForegroundColor Yellow
            Invoke-AdbChecked -Arguments @('shell', "am start -n $appPkg/.MainActivity --ez silent true") -Action '拉起浮层 App'
        } else {
            Write-Host "   前台服务拉起失败（$trimmed）" -ForegroundColor Yellow
            Write-Host '   不退回静默 Activity（避免对局中抢焦点）；请确认屏幕已点亮/解锁（Dozing 下进程会被冻结）且已安装 1.8.4 APK 后重试'
        }
    }
    Start-Sleep -Seconds 3
} finally {
    Remove-Item -LiteralPath $tmpDir -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host '5) 自检...'
# USB 侧偶发掉线，自检前重新确认设备，失败则重试
function Invoke-Shell([string]$cmd) {
    for ($i = 0; $i -lt 3; $i++) {
        $r = & $adb -s $script:dev shell $cmd 2>$null
        if ($LASTEXITCODE -eq 0) { return ($r | Out-String).Trim() }
        Start-Sleep -Milliseconds 800
        try {
            $script:dev = Select-AdbDevice -Devices (Get-AdbDeviceList -AdbPath $adb) -Serial $Serial
        } catch { }
    }
    return ''
}

# 锚定匹配：只认 "sh /data/local/tmp/fpsd.sh" 这一条命令行。
# 宽匹配会命中部署命令自己的 `setsid sh /data/local/tmp/fpsd.sh ...`，把部署进程数成采集进程。
$procN  = Invoke-Shell 'pgrep -f ''^sh /data/local/tmp/fpsd\.sh$'' | wc -l'
$guardN = Invoke-Shell 'pgrep -f ''^sh /data/local/tmp/fpsd_guard\.sh$'' | wc -l'
$winN   = Invoke-Shell "dumpsys window windows | grep -c '$appPkg}'"

# 新鲜度必须在设备侧算：电脑与手机的时钟可能差几分钟，用电脑时间减手机 mtime 会得出负值。
# 内容与 mtime 必须来自同一个文件：旧实现用两份里较新的 mtime、却允许内容退回另一份，
# 于是可能"拿旧文件的有效 FPS + 新文件的 mtime"证明数据新鲜。App 是按 mtime 择优读一份，
# 自检也照同一条规则来：先挑文件，再从这份文件同时取 mtime 和首行。
$probe = 'n=$(date +%s); a=$(date -r ' + $fpsTxtAlt + ' +%s 2>/dev/null); ' +
         'b=$(date -r ' + $fpsTxt + ' +%s 2>/dev/null); ' +
         'if [ -n "$a" ] && { [ -z "$b" ] || [ "$a" -ge "$b" ]; }; then f=' + $fpsTxtAlt + '; else f=' + $fpsTxt + '; fi; ' +
         'echo "FILE=$f"; echo "NOW=$n"; echo "MT=$(date -r $f +%s 2>/dev/null)"; echo "VAL=$(head -n 1 $f 2>/dev/null)"'
$probeOut = Invoke-Shell $probe
$devNow = 0; $newestMt = 0; $val = ''; $valFile = ''
foreach ($line in ($probeOut -split "`r?`n")) {
    if ($line -match '^NOW=(\d+)$') { $devNow = [int]$Matches[1] }
    elseif ($line -match '^MT=(\d+)$') { $newestMt = [int]$Matches[1] }
    elseif ($line -match '^FILE=(.+)$') { $valFile = $Matches[1].Trim() }
    elseif ($line -match '^VAL=(.*)$') { $val = $Matches[1].Trim() }
}
$ageSec = -1
if ($devNow -gt 0 -and $newestMt -gt 0) { $ageSec = $devNow - $newestMt }

$state = Get-SmokeCheckState -ProcLine $procN -WinLine $winN -GuardLine $guardN `
                             -Reading $val -AgeSec $ageSec

if ($state.ProcOk) { Write-Host '   采集进程：运行中' -ForegroundColor Green }
else { Write-Host '   采集进程：未运行（看 /data/local/tmp/fpsd.log）' -ForegroundColor Yellow }

if ($state.GuardOk) { Write-Host '   守护进程：运行中' -ForegroundColor Green }
else { Write-Host '   守护进程：未运行（采集被清掉后不会自动拉起）' -ForegroundColor Yellow }

if ($state.WinOk) { Write-Host '   浮层窗口：已注册' -ForegroundColor Green }
else {
    Write-Host '   浮层窗口：未出现，多半是悬浮窗权限没开。' -ForegroundColor Yellow
    Write-Host '   设置 -> 应用 -> 特殊应用权限 -> 悬浮窗 -> 帧率浮层 -> 打开（用 adb 授权会被系统拒绝，必须手动点）'
}

$ageText = if ($ageSec -ge 0) { "$ageSec 秒前更新" } else { '取不到更新时间（Unknown）' }
$srcText = if ($valFile) { $valFile } else { '未知' }
Write-Host "   当前读数：$val（$ageText，来自 $srcText）"
if ($state.Idle) {
    Write-Host '   不在游戏（--）：采集侧按设计只写这一拍，新鲜度不参与判定；进游戏后才会持续刷新' -ForegroundColor DarkGray
}

if ($state.Passed) {
    Write-Host ''
    Write-Host '完成。进游戏后角落会显示数字；游戏不在前台或读数失效时浮层隐藏。' -ForegroundColor Green
} else {
    Write-Host ''
    if (-not $state.ReadOk) {
        Write-Host '   读数不是合法格式（应为 "<fps> <hz> [帧间隔P95]" 或 "-- 0"）' -ForegroundColor Yellow
    }
    if (-not $state.FreshKnown) {
        Write-Host '   新鲜度无法确认：两份读数里取不到 mtime，不能据此判定自检通过' -ForegroundColor Yellow
    } elseif (-not $state.FreshOk) {
        Write-Host "   读数已 $ageSec 秒没更新（阈值 6 秒）：采集进程在，但没在写新数据" -ForegroundColor Yellow
    }
    Write-Host '自检未全部通过，退出码 1（CI/脚本可据此判断失败）。' -ForegroundColor Yellow
    exit 1
}
# 显式 exit 0：被别的脚本用 & 调用时，不写会保留上一条外部命令的 $LASTEXITCODE
exit 0
