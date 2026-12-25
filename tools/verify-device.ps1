#Requires -Version 5.1
<#
.SYNOPSIS
    设备侧回归冒烟：验证 Service 真的在跑、浮层挂上了、关闭后不复活、再拉起能恢复。

.DESCRIPTION
    与 start-mobile.ps1 的分工：
      start-mobile  部署（推脚本、起进程、拉起 App），自检"东西在不在 + 读数新不新"；
      verify-device 回归（不重新部署），断言那几个只有真机才能验证的状态迁移：
        1. 设备在线、App 已安装、设备上已有 overlay.state
        2. 唤醒 App 后 beat 在 15 秒内前进（Service 没停、没死；1.8.20 起状态心跳 10 秒一次，原为 2 秒）
        3. attached=1（addView 成功；为 0 且 retry>0 多半是悬浮窗权限）
        4. 发 pos=off 后 20 秒内 stopping=1，且 beat 停止前进（没落盘就唤醒重发一次，再等 15 秒）
        5. 再等 35 秒（guard 的失联阈值是 30 秒），beat 仍不变 —— 用户关了就不许自己复活
        6. 发 pos=top_left 后 12 秒内 stopping 回到 0、beat 恢复前进

    全部用 overlay.state 与 pid 判断，不解析 dumpsys 文案（ROM 之间不一样）。
    退出码：0 全过，1 有失败（可以直接进 CI 之外的发布前检查清单）。

    真机已知的两件事（脚本已据此设计）：
      - 1.8.4 起 OverlayService 导出并挂 DUMP 权限，adb shell 可 am start-foreground-service
        直接拉起；Wake-App 在旧版本服务未导出、或前台服务拉起失败/进程冻结需要解冻时才退回静默
        Activity（验证脚本可能主动造冻结态，不在对局中使用）。位置/关闭命令仍走
        WakeReceiver 广播（同样挂 DUMP 权限，只有 shell/root 发得进）。
      - OnePlus/ColorOS 会把没有可见窗口的浮层进程按 pid 冻进 cgroup freezer（cgroup.freeze=1），
        冻结期间心跳不动、pos.txt 没人读。1.8.4 起 App 用 1×1 透明可见窗口占位防止进入冻结；
        若真遇到已冻结进程，本机后台 startService 会被拒，需要先唤醒（脚本输出会带冻结状态）。

.PARAMETER Serial
    指定设备序列号。多台在线时必填。

.PARAMETER Adb
    adb 可执行文件路径，默认自动探测。

.PARAMETER SkipLifecycle
    只跑 1–3（状态与心跳），不发 off / 恢复命令——不想打断正在用的浮层时用。

.PARAMETER ClosedWaitSec
    发 off 之后等多久确认"没复活"。默认 35 秒，比 guard 的 30 秒失联阈值多 5 秒。

.EXAMPLE
    pwsh -File tools\verify-device.ps1

.EXAMPLE
    pwsh -File tools\verify-device.ps1 -SkipLifecycle
#>
[CmdletBinding()]
param(
    [string]$Serial,
    [string]$Adb,
    [switch]$SkipLifecycle,
    [int]$ClosedWaitSec = 35
)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false
. (Join-Path $PSScriptRoot 'lib\Common.ps1')

$appPkg = 'com.libai4hao.fpsoverlay'
# 与 WakeReceiver.ACTION_WAKE / scripts/fpsd_guard.sh 的 WAKE_ACTION 必须一致
$wakeAction = 'com.libai4hao.fpsoverlay.WAKE'
$statePath = "/sdcard/Android/data/$appPkg/files/overlay.state"
$fpsPath = "/sdcard/Android/data/$appPkg/files/fps.txt"
$results = @()

function Add-Check([string]$Name, [bool]$Ok, [string]$Detail, [switch]$Warn) {
    $script:results += [pscustomobject]@{ Name = $Name; Ok = $Ok; Detail = $Detail; Warn = [bool]$Warn }
    if (-not $Ok -and $Warn) {
        Write-Host "WARN  $Name" -ForegroundColor Yellow
        if ($Detail) { Write-Host "        $Detail" -ForegroundColor DarkYellow }
        return
    }
    if ($Ok) {
        Write-Host "PASS  $Name" -ForegroundColor Green
    } else {
        Write-Host "FAIL  $Name" -ForegroundColor Red
        if ($Detail) { Write-Host "        $Detail" -ForegroundColor Yellow }
    }
}

# USB 侧偶发掉线：读命令失败就重选设备再试，仍失败返回空串（调用方按"未知"处理）
function Invoke-Shell([string]$cmd) {
    for ($i = 0; $i -lt 3; $i++) {
        $r = & $script:adb -s $script:dev shell $cmd 2>$null
        if ($LASTEXITCODE -eq 0) { return ($r | Out-String).Trim() }
        Start-Sleep -Milliseconds 800
        try { $script:dev = Select-AdbDevice -Devices (Get-AdbDeviceList -AdbPath $script:adb) -Serial $Serial } catch { }
    }
    return ''
}

function Read-State {
    $txt = Invoke-Shell "cat $statePath 2>/dev/null"
    return ConvertFrom-OverlayState -Text $txt
}

function Wait-Until([scriptblock]$Cond, [int]$TimeoutSec, [int]$IntervalMs = 1000) {
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    while ((Get-Date) -lt $deadline) {
        if (& $Cond) { return $true }
        Start-Sleep -Milliseconds $IntervalMs
    }
    return $false
}

# 唤醒：优先直接起 OverlayService（1.8.4 起 exported + DUMP 权限，不经过 Activity、不抢焦点），
# 服务未导出/权限拒绝或进程被 ROM 冻结需要解冻时，退回 WakeActivity（1.8.20+ 才有该入口）。
# 注意：冻结态下 am start-foreground-service 会打 "Error: Not found; no service started." 并以非 0
# 退出，Invoke-Shell 重试 3 次后返回空串——空输出也必须当作失败回退，否则不会解冻，随后发的
# WAKE 广播也会因进程冻结而送不达（2026-12-21 真机复验「关闭后重新拉起」一步踩到）。
function Wake-App {
    $out = Invoke-Shell "am start-foreground-service -n $appPkg/.OverlayService"
    if (-not $out -or $out -match 'Error|Exception|Permission Denial|not exported') {
        $out = Invoke-Shell "am start -n $appPkg/.WakeActivity"
    }
    return $out
}

# 发位置/关闭命令。走 WakeReceiver 广播：MainActivity 是 exported 的 launcher 入口，
# 1.7.11 起不再接受外部 pos（否则第三方应用也能关浮层）。
# 广播的接收方在 manifest 上挂了 android.permission.DUMP，shell/root 之外发不进来。
# 先 Wake-App 把进程拉成前台服务：进程被冻结时广播可能整条丢掉；命令本身仍然只走广播。
function Invoke-OverlayCommand([string]$Pos) {
    $null = Wake-App
    # 600ms 是实测下限：Activity 刚起、窗口还没到前台时发的广播会被当成"投递给后台进程"延后/丢弃
    Start-Sleep -Milliseconds 600
    $out = Invoke-Shell "am broadcast -f 0x20 -n $appPkg/.WakeReceiver -a $wakeAction --es pos $Pos"
    return $out
}

# 系统冻结状态：ColorOS / MIUI 一类 ROM 把进程塞进按 pid 的 cgroup freezer。
# 目录布局随 Android 版本变：Android 14+ 是 apps/uid_<uid>/pid_<pid>，更早是 uid_<uid>/pid_<pid>
# ——与 fpsd_guard.sh 的看法保持一致，两处都试。0/1 是确定答案，空串表示这台机器上都没有
# （非这类 ROM，或进程已被回收），调用方按"未知"处理。
function Get-OverlayFreeze {
    # 用 stat 直接要数字 uid：`ls -nd` 第 3 段在部分 ROM / toybox 版本上是别名（u0_a123）
    # 或干脆少一列，拼出来的 cgroup 路径永远不存在，于是"冻结状态取不到"被误当成"没冻结"。
    $uid = (Invoke-Shell "stat -c %u /sdcard/Android/data/$appPkg 2>/dev/null").Trim()
    if ($uid -notmatch '^\d+$') { $uid = '' }
    $proc = (Invoke-Shell "pidof $appPkg 2>/dev/null").Trim()
    if (-not $uid -or -not $proc) { return '' }
    # shell 里用 || 串起来：第一条存在就直接给值，不存在再试平铺布局
    $cmd = 'c=$(cat /sys/fs/cgroup/apps/uid_' + $uid + '/pid_' + $proc + '/cgroup.freeze 2>/dev/null || ' +
           'cat /sys/fs/cgroup/uid_' + $uid + '/pid_' + $proc + '/cgroup.freeze 2>/dev/null); printf "%s" "$c"'
    return (Invoke-Shell $cmd).Trim()
}

# 解冻：ColorOS 系 ROM 把后台进程冻进 cgroup freezer，冻结期间进程不执行任何代码，
# am start 只能解开约 6 秒。发"写状态"的命令前先确认 freeze 已不是 1，否则 intent
# 可能整条丢掉（2026-12-11 实测：首发 off 没落盘，重发才成功）。
# 读不到 freeze（非 ColorOS 的机型）直接返回 $true，行为与旧版一致。
function Wait-Unfrozen([int]$TimeoutSec = 8) {
    if ((Get-OverlayFreeze) -ne '1') { return $true }
    $null = Wake-App
    return [bool](Wait-Until { (Get-OverlayFreeze) -ne '1' } $TimeoutSec 400)
}

Write-Host '1) 设备与应用...'
try {
    $adb = Resolve-AdbPath -Given $Adb
    $dev = Select-AdbDevice -Devices (Get-AdbDeviceList -AdbPath $adb) -Serial $Serial
} catch {
    Add-Check '设备在线' $false $_.Exception.Message
    Write-Host ''
    Write-Host '冒烟未执行：先跑 pwsh -File tools\start-mobile.ps1 部署一次。' -ForegroundColor Yellow
    exit 1
}
Add-Check '设备在线' $true $dev
Write-Host "   adb : $adb"
Write-Host "   设备: $dev"

$installed = (Invoke-Shell "pm list packages $appPkg") -match "package:$([regex]::Escape($appPkg))"
Add-Check 'App 已安装' ([bool]$installed) '没装就先用 start-mobile.ps1 部署'

$freeze = Get-OverlayFreeze
if ($freeze -eq '1') {
    Write-Host '   冻结: 当前被系统冻结（cgroup.freeze=1，ColorOS 应用冻结）。心跳类断言会先唤醒再采样。' -ForegroundColor DarkYellow
} elseif ($freeze -eq '0') {
    Write-Host '   冻结: 未冻结（cgroup.freeze=0）' -ForegroundColor DarkGray
} else {
    Write-Host '   冻结: 这台设备读不到 cgroup.freeze（非 ColorOS，或进程没起来）' -ForegroundColor DarkGray
}

$st = Read-State
if ($null -eq $st) {
    Add-Check 'overlay.state 可读' $false "读不到 $statePath（App 不是 1.4.8+，或 Service 没启动）"
    Write-Host ''
    Write-Host '冒烟中止：没有状态文件，后续断言都无从判断。' -ForegroundColor Yellow
    exit 1
}
Add-Check 'overlay.state 可读' $true "beat=$($st.Beat) attached=$($st.Attached) retry=$($st.Retry) stopping=$($st.Stopping) pos=$($st.Pos)"

Write-Host ''
Write-Host '2) 心跳与浮层...'
# 先唤醒再采样：ColorOS 冻结的进程被 Activity 启动后只解开几秒，先读再睡必然读到同一个 beat
$null = Wake-App
$script:base = $null
$null = Wait-Until { $s = Read-State; if ($s) { $script:base = $s; return $true }; return $false } 5 500
$beat0 = if ($script:base) { $script:base.Beat } else { -1 }
$t0 = Get-Date
$advanced = Wait-Until { $s = Read-State; $s -ne $null -and $s.Beat -gt $beat0 } 15 500
$st = Read-State
$beat1 = if ($st) { $st.Beat } else { -1 }
$cost = [int]((Get-Date) - $t0).TotalMilliseconds
Add-Check '唤醒后心跳在前进（15 秒内）' ([bool]$advanced) `
    "beat $beat0 -> $beat1（${cost}ms 内没等到；Service 停了，或进程被系统冻结没解开——见上面的冻结状态）"
Add-Check '浮层已挂载（attached=1）' ($st -ne $null -and $st.Attached) `
    "attached=0 retry=$($st.Retry)：多半是悬浮窗权限没开（重装 / 换包名之后一定会被收回），或 addView 还在重试" -Warn

# 只验格式，不验新鲜度：新鲜度是 start-mobile 自检的职责，这里不重复一套口径
# 1.6.0 起协议是五列，1.7.7 起追加第 6 列温度来源（BAT / SOC / CPU / -）；第 3–6 列都可缺省
# （老脚本只有前三列），正则与 Common.ps1 的 Get-SmokeCheckState 同一口径
# 读顺序与 App 一致：先 /data/local/tmp（0644，绕开 FUSE），再 external。只查 external 会在
# "files/ 被系统重建过"或"shell 写不进 Android/data"的机器上误报红，而 App 其实读得到。
$reading = Invoke-Shell "cat /data/local/tmp/fps.txt 2>/dev/null | head -n 1"
if (-not $reading) { $reading = Invoke-Shell "head -n 1 $fpsPath 2>/dev/null" }
$readOk = ($reading -match '^(--|\d{1,3})\s+\d{1,3}(?:\s+(?:\d+(?:\.\d+)?|-)){0,3}(?:\s+(?:BAT|SOC|CPU|-))?\s*$')
Add-Check '读数格式合法' $readOk ('首行=[' + $reading + ']（应为 <fps> <hz> [帧间隔P95] [卡顿%] [温度℃] [BAT|SOC|CPU] 或 -- 0）')

if ($SkipLifecycle) {
    Write-Host ''
    Write-Host '（-SkipLifecycle：跳过关闭/恢复两项）' -ForegroundColor DarkGray
} else {
    Write-Host ''
    Write-Host '3) 关闭后不复活...'
    $beforeOff = $st.Beat
    $null = Wait-Unfrozen
    $out = Invoke-OverlayCommand 'off'
    if ($out) { Write-Host "   $out" -ForegroundColor DarkGray }

    $stopped = Wait-Until { $s = Read-State; $s -ne $null -and $s.Stopping } 20 500
    if (-not $stopped) {
        # 首发 intent 丢掉（进程刚解冻、Activity 冷启动）时补一次再等；命令本身没问题，
        # 只是投递没到，宁可多花 15 秒也不要报假红。
        Write-Host '   20 秒内没落盘，唤醒后重发一次 off...' -ForegroundColor DarkYellow
        $null = Wait-Unfrozen
        $null = Invoke-OverlayCommand 'off'
        $stopped = Wait-Until { $s = Read-State; $s -ne $null -and $s.Stopping } 15 500
    }
    $st = Read-State
    Add-Check '收到 off 后 stopping=1' ([bool]$stopped) `
        "20+15 秒内状态文件没写出 stopping=1（当前：$(if ($st) { "stopping=$($st.Stopping) beat=$($st.Beat)" } else { '读不到' })；命令没到服务时多半是 MainActivity 版本太旧，或 App 被系统冻结/节能限制挡住，手动打开一次 App 再跑一次）"

    $frozenBeat = if ($st) { $st.Beat } else { $beforeOff }
    Write-Host "   等 $ClosedWaitSec 秒确认没有心跳恢复..." -ForegroundColor DarkGray
    $resumed = Wait-Until { $s = Read-State; $s -ne $null -and $s.Beat -gt $frozenBeat } $ClosedWaitSec
    $st = Read-State
    Add-Check "关闭后 $ClosedWaitSec 秒内没有复活" (-not $resumed) `
        "beat 从 $frozenBeat 前进到 $(if ($st) { $st.Beat } else { '?' })：guard 又把服务拉起来了（应看 stopping=1 时不动）"

    Write-Host ''
    Write-Host '4) 重新拉起...'
    $null = Wait-Unfrozen
    $out = Invoke-OverlayCommand 'top_left'
    if ($out) { Write-Host "   $out" -ForegroundColor DarkGray }

    $back = Wait-Until {
        $s = Read-State
        $s -ne $null -and (-not $s.Stopping) -and $s.Beat -gt $frozenBeat
    } 12 500
    $st = Read-State
    Add-Check '恢复后停止位归零且心跳继续' ([bool]$back) `
        "当前：$(if ($st) { "stopping=$($st.Stopping) beat=$($st.Beat) attached=$($st.Attached)" } else { '读不到状态' })"
    if ($st) { Write-Host "   位置：$($st.Pos)（本脚本把它设成了 top_left）" -ForegroundColor DarkGray }
}

Write-Host ''
$failed = @($results | Where-Object { -not $_.Ok -and -not $_.Warn })
$warned = @($results | Where-Object { -not $_.Ok -and $_.Warn })
if ($failed.Count -gt 0) {
    Write-Host "设备冒烟：通过 $(@($results).Count - $failed.Count - $warned.Count)，警告 $($warned.Count)，失败 $($failed.Count)" -ForegroundColor Red
    exit 1
}
Write-Host "设备冒烟：通过 $(@($results).Count - $warned.Count)，警告 $($warned.Count)，失败 0" -ForegroundColor Green
Write-Host '注意：游戏内帧率、冻结解冻、120/60Hz 切换仍要人看一眼（见 docs/testing.md）。' -ForegroundColor DarkGray
# 显式 exit 0：被别的脚本用 & 调用时，不写会保留上一条外部命令的 $LASTEXITCODE
exit 0
