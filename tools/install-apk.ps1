#Requires -Version 5.1
<#
.SYNOPSIS
    装包到手机：优先原地覆盖（数据不动）；只有签名不一致、必须卸载时才自动备份并恢复 files/。

.DESCRIPTION
    为什么需要它：adb install -r 只有在"与已装包同签名"时才保留数据。本地调试签名与发布
    签名不同，换包时会被 INSTALL_FAILED_UPDATE_INCOMPATIBLE 拒掉，只能卸载重装——
    卸载会清掉 /sdcard/Android/data/<pkg>/files 下的 pos.txt（浮层位置）等数据。

    这个脚本把这条路径做成一步：
      1. adb install -r 直接成功 → 什么都不动，数据保留；
      2. 报签名不一致 → 备份 files/ 里的用户数据 → 卸载 → 安装 → 恢复：
           pos.txt      用命令入口让 App 自己写回去（`am broadcast -n <pkg>/.WakeReceiver --es pos <位置>`），
                        属主/权限由 App 给；adb push 会留下 shell 属主的文件
           history/     整个目录 push 回去（App 历史页只读这一份），权限补到 2775 / 664
           mode.txt     显示形态，只能 push（没有命令入口），App 下次保存时会覆盖
           overlay.state / fps.txt 过程文件，不恢复，进程起来就重写
      3. 报版本更低 → 提示加 -AllowDowngrade（会带 -d 重装，仍保留数据）；
      4. 其它失败 → 原样抛出，不猜。

    1.7.5 换过包名（旧名 → com.libai4hao.fpsoverlay），所以安装前先探一次旧包：
    两个包共用 /data/local/tmp 下的 fpsd.sh / fpsd.pid / fps.txt，同时装着时后起的采集
    进程会被单实例自检让位，现场表现是"旧版点得开但没有数"。默认只提示，要连带卸载
    得显式加 -UninstallLegacy（卸载会清掉旧版的历史与悬浮窗授权，不替用户做这个决定）。

    换签名这条路从 1.7.3 起就是常规路径了（那一版换过发布签名，旧 keystore 口令找不回来），
    所以"卸载重装"不能再当成偶发情况：history/ 与 mode.txt 必须跟着恢复，否则用户升一次
    就丢一整个 App 历史页和显示形态。

    安装一律带 --no-incremental：真机（Android 17 / 一加）实测，卸载后紧接着做
    增量安装会卡在 "Performing Incremental Install" 不返回，关掉增量即恢复。

    注意：走第 2 条路时悬浮窗权限会被系统收回，且 Android 17 上 adb 没有
    MANAGE_APP_OPS_MODES（appops 授权会被拒），必须在手机上手动重开：
    设置 → 应用 → 特殊应用权限 → 悬浮窗 → 帧率浮层。

.PARAMETER Apk
    要安装的 APK 路径。

.PARAMETER Adb
    adb 可执行文件路径，默认自动探测。

.PARAMETER Serial
    指定设备序列号。多台在线时必填。

.PARAMETER AllowDowngrade
    允许安装 versionCode 更低的包（adb install -d）。换签名失败时不需要它。

.PARAMETER LegacyPkg
    换包名之前的旧包名，默认 com.doubao.fpsoverlay。装之前探一下，装着就提示。

.PARAMETER UninstallLegacy
    发现旧包就直接卸载它（连带清掉旧版的历史 CSV 与悬浮窗授权）。不给这个开关只提示。

.EXAMPLE
    pwsh -File tools\install-apk.ps1 build\app.apk

.EXAMPLE
    pwsh -File tools\install-apk.ps1 app.apk -AllowDowngrade
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true, Position = 0)]
    [string]$Apk,
    [string]$Adb,
    [string]$Serial,
    [string]$ExpectedSha256,
    [switch]$AllowDowngrade,
    [string]$LegacyPkg = 'com.doubao.fpsoverlay',
    [switch]$UninstallLegacy
)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false
. (Join-Path $PSScriptRoot 'lib\Common.ps1')

$appPkg = 'com.libai4hao.fpsoverlay'
$dataDir = "/sdcard/Android/data/$appPkg/files"
# 与 WakeReceiver.ACTION_WAKE / scripts/fpsd_guard.sh 的 WAKE_ACTION 必须一致
$wakeAction = 'com.libai4hao.fpsoverlay.WAKE'

function Write-Step([string]$Msg) { Write-Host "[install] $Msg" -ForegroundColor Cyan }

# 卸载重装时要备份的用户数据清单（1.8.12 从备份循环里抽出来，便于 Pester / check.ps1 钉住）。
function Get-ApkBackupList {
    # 用户自己的选择（浮层位置、显示形态、采集开关、目标包名）必须原样恢复；
    # overlay.state / fps.txt 只是过程文件留档，不恢复。
    @('pos.txt', 'mode.txt', 'collect.txt', 'target.txt', 'overlay.state', 'fps.txt')
}

function Invoke-Adb([string[]]$AdbArgs) {
    $out = & $script:adb -s $script:dev @AdbArgs 2>&1 | Out-String
    return [pscustomobject]@{ Ok = ($LASTEXITCODE -eq 0); Text = $out.Trim() }
}

if (-not (Test-Path -LiteralPath $Apk)) { throw "APK 不存在：$Apk" }
$apkFull = (Resolve-Path -LiteralPath $Apk).Path
$hash = (Get-FileHash -LiteralPath $apkFull -Algorithm SHA256).Hash.ToLowerInvariant()
if ($ExpectedSha256 -and ($hash -ne $ExpectedSha256.Trim().ToLowerInvariant())) {
    throw "APK 的 sha256 与期望不一致，拒绝安装：本地 $hash，期望 $($ExpectedSha256.Trim())"
}
$size = [math]::Round((Get-Item -LiteralPath $apkFull).Length / 1KB, 1)

$adb = Resolve-AdbPath -Given $Adb
$dev = Select-AdbDevice -Devices (Get-AdbDeviceList -AdbPath $adb) -Serial $Serial
if (-not (Test-AndroidPackageName -Name $LegacyPkg)) { throw "非法旧包名：$LegacyPkg" }
Write-Step "设备 $dev"
Write-Step "包 $apkFull（$size KB，sha256 $hash）"

# ---- 换包名残留：旧包还在就提示（或按开关卸载） ----
# 不默认卸载：旧版里可能还有没导出的历史，卸不卸由用户定；但不提示的话，现场
# 只会表现成"新版装好了，旧图标点开没数"，很难联想到是两个采集进程在抢同一个 pid 文件。
$legacy = Invoke-Adb @('shell', "pm list packages $LegacyPkg 2>/dev/null")
if ($legacy.Ok -and $legacy.Text -match [regex]::Escape("package:$LegacyPkg")) {
    if ($UninstallLegacy) {
        # 旧包的 history/ 只能在"还没卸载"时读到（卸载会连 /sdcard/Android/data/<pkg> 一起删），
        # 所以先看一眼：有数据就提醒先跑迁移，别让卸载把旧历史一起带走。
        $lh = Invoke-Adb @('shell', "ls /sdcard/Android/data/$LegacyPkg/files/history 2>/dev/null | wc -l")
        $lhN = 0
        if ($lh.Ok) { $lhN = [int](($lh.Text -split "`r?`n")[0].Trim()) }
        if ($lhN -gt 0) {
            Write-Host ''
            Write-Host "注意：旧包 $LegacyPkg 的 history/ 里还有 $lhN 个 CSV，卸载会把它们一起删掉。" -ForegroundColor Yellow
            Write-Host '      要留下这份历史，先按 Ctrl+C 退出，跑一次迁移再回来：' -ForegroundColor Yellow
            Write-Host '        pwsh -File tools\migrate-history.ps1 -IncludeLegacy' -ForegroundColor Yellow
            Write-Host '      （迁移只读旧目录、只往新包的 history/ 里加文件，不删任何东西）' -ForegroundColor Yellow
            Write-Host ''
        }
        Write-Step "手机里还装着旧包 $LegacyPkg，按 -UninstallLegacy 先卸载"
        $lu = Invoke-Adb @('uninstall', $LegacyPkg)
        if (-not $lu.Ok -or $lu.Text -match 'Failure') { throw "卸载旧包失败：$($lu.Text)" }
        Write-Host '   旧包已卸载：它的 history/、悬浮窗权限、后台白名单一并清掉（数据本来也不通新版）' -ForegroundColor Yellow
    } else {
        Write-Host ''
        Write-Host "注意：手机里还装着换包名之前的旧包 $LegacyPkg。" -ForegroundColor Yellow
        Write-Host '      两版共用 /data/local/tmp 下的 fpsd.sh、fpsd.pid、fps.txt，同时装着会互相顶掉，' -ForegroundColor Yellow
        Write-Host '      现场表现是"旧版点得开但没有数"。要连带卸载就重跑并加 -UninstallLegacy。' -ForegroundColor Yellow
        Write-Host '      旧包 history/ 里的历史可以并进新包（不删任何东西）：' -ForegroundColor Yellow
        Write-Host '        pwsh -File tools\migrate-history.ps1 -IncludeLegacy' -ForegroundColor Yellow
        Write-Host ''
    }
}

# 增量安装（Incremental Install）在"卸载完紧接着装"这条路径上会挂住：
# 真机（PKG110 / Android 17）实测 adb install 卡在 Performing Incremental Install 不返回，
# 换 --no-incremental 一条命令就过。安装包不到 400KB（1.8.17 的发布包 394,732 B），不走增量没有代价。
$installArgs = @('install', '-r', '--no-incremental')
if ($AllowDowngrade) { $installArgs += '-d' }
$installArgs += $apkFull

Write-Step '尝试原地覆盖安装（数据不动）'
$r = Invoke-Adb $installArgs
# 老 platform-tools 不认 --no-incremental（报 unknown option）：去掉重试一次，
# 并把后续"卸载后重装"也切成老写法，不然那条路径会以同样理由失败。
if (-not $r.Ok -and $r.Text -match 'unknown option|Unknown option|unrecognized option') {
    Write-Step '当前 adb 不认 --no-incremental（老版 platform-tools），去掉该参数重试'
    $installArgs = @('install', '-r')
    if ($AllowDowngrade) { $installArgs += '-d' }
    $installArgs += $apkFull
    $r = Invoke-Adb $installArgs
}
if ($r.Ok -and $r.Text -notmatch 'Failure') {
    Write-Host ''
    Write-Host '完成：覆盖安装成功，files/ 下的 pos.txt、overlay.state 原样保留。' -ForegroundColor Green
    exit 0
}

$kind = ConvertFrom-AdbInstallFailure -Text $r.Text
switch ($kind) {
    'VersionDowngrade' {
        Write-Host ''
        Write-Host '安装被拒：这个包的 versionCode 比手机上装着的低。' -ForegroundColor Yellow
        Write-Host '确认要降级就加 -AllowDowngrade 重跑（同样保留数据）。' -ForegroundColor Yellow
        Write-Host $r.Text
        exit 1
    }
    'SignatureMismatch' {
        Write-Step '签名与已装包不同：需要卸载重装，先备份 files/'
    }
    default {
        Write-Host ''
        Write-Host '安装失败（未做任何改动）：' -ForegroundColor Red
        Write-Host $r.Text
        exit 1
    }
}

# ---- 换签名：备份 → 卸载 → 安装 → 恢复 ----
$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$backup = Join-Path ([System.IO.Path]::GetTempPath()) "fps-apk-backup-$stamp"
New-Item -ItemType Directory -Path $backup -Force | Out-Null

# 备份清单：卸载会连 /sdcard/Android/data/<pkg>/files 一起清掉，所以这里列的是
# "卸载后拿不回来、App 也不会自己重建"的东西。分三类：
#   pos.txt / mode.txt / collect.txt / target.txt
#                          用户自己的选择（浮层位置、显示形态、采集开关、目标包名），必须原样恢复；
#                          collect=off 是用户明确点了「停止采集」，丢了会被当成默认 on 又被看护拉起；
#   history/               App 历史页的数据源，脚本双写进来的持续 CSV。Download/DFM-FPS
#                          那份不会被卸载清掉，但 App 历史页只读这一份，不会从那边自愈；
#   overlay.state / fps.txt 过程文件：Service 与采集脚本起来就重写，备份只为留档，不恢复。
$ls = Invoke-Adb @('shell', "ls $dataDir 2>/dev/null")
$hasData = ($ls.Ok -and $ls.Text -match '\S')
$histDir = Join-Path $backup 'history'
$histFiles = 0
if ($hasData) {
    foreach ($name in (Get-ApkBackupList)) {
        if ($ls.Text -match [regex]::Escape($name)) {
            $pull = Invoke-Adb @('pull', "$dataDir/$name", (Join-Path $backup $name))
            if (-not $pull.Ok) { throw "备份 $name 失败：$($pull.Text)" }
            Write-Step "已备份 $name"
        }
    }
    # 历史目录整个拉下来：一天一个 CSV，换号时还有 -2 / -v1 后缀，逐个枚举容易漏。
    # 目标路径必须不存在——adb pull 对"已经存在的目录"是"拷进这个目录里"，会多套一层 history/。
    if ($ls.Text -match '(?m)^history\s*$') {
        $pull = Invoke-Adb @('pull', "$dataDir/history", $histDir)
        if (-not $pull.Ok) { throw "备份 history/ 失败：$($pull.Text)" }
        if (-not (Test-Path -LiteralPath $histDir)) {
            # 个别老 platform-tools 对目录 pull 的处理是"平铺到目标路径"：退回按文件名逐个拉
            New-Item -ItemType Directory -Path $histDir -Force | Out-Null
            $names = @((Invoke-Adb @('shell', "ls $dataDir/history 2>/dev/null")).Text -split "`r?`n" |
                       ForEach-Object { $_.Trim() } | Where-Object { $_ })
            foreach ($n in $names) {
                $p = Invoke-Adb @('pull', "$dataDir/history/$n", (Join-Path $histDir $n))
                if (-not $p.Ok) { throw "备份 history/$n 失败：$($p.Text)" }
            }
        }
        $histFiles = @(Get-ChildItem -LiteralPath $histDir -File -ErrorAction SilentlyContinue).Count
        Write-Step "已备份 history/（$histFiles 个文件）"
        if ($histFiles -eq 0) { Write-Host '   history/ 里没有文件，跳过恢复' -ForegroundColor Yellow }
    }
} else {
    Write-Step '手机上还没有 files/ 数据，跳过备份'
}

Write-Step '卸载已装包'
$un = Invoke-Adb @('uninstall', $appPkg)
if (-not $un.Ok -or $un.Text -match 'Failure') { throw "卸载失败：$($un.Text)" }

Write-Step '安装新包'
$r2 = Invoke-Adb $installArgs
if (-not $r2.Ok -or $r2.Text -match 'Failure') { throw "安装失败：$($r2.Text)" }

$restored = 0
$histBack = 0
$restoreFailures = 0
if ($hasData) {
    # 只恢复 pos.txt 的"值"，而且交给 App 自己去写：adb push 过去的文件属主是 shell、
    # 权限 666，App 之后改名写回时会被 FUSE 的属主检查拦掉（真机实测：能读不能改）。
    # 用命令入口（与用户点按钮同一条路径）让 App 用 PosFile 原子写，属主/权限自然正确。
    # overlay.state 与 fps.txt 是过程文件，进程一起来就被 Service 和采集脚本重写，不恢复。
    $posVal = ''
    $posFile = Join-Path $backup 'pos.txt'
    if (Test-Path -LiteralPath $posFile) { $posVal = ((Get-Content -LiteralPath $posFile -TotalCount 1) + '').Trim() }
    $valid = @('top_left', 'top_right', 'bottom_left', 'bottom_right', 'top_center', 'mid_right', 'off')
    if ($posVal -and ($valid -contains $posVal)) {
        # 命令只走 WakeReceiver 广播（manifest 上挂 android.permission.DUMP，只有 shell/root 发得进）。
        # 1.7.11 起 MainActivity 不再接受 pos：它是 exported 的 launcher 入口，任何应用都能显式
        # 启动，兼作命令通道等于把"关浮层 / 改位置"开放给第三方。
        # 顺序必须是"先唤醒、再广播"：targetSdk 34 会延后投递给后台进程的广播，本机
        # （PKG110 / ColorOS）实测 App 没有可见窗口时单独发的广播整条丢弃（am broadcast 仍打印
        # result=0，接收器一行日志都没有）；刚装完的包还在 stopped 状态，更需要先拉一次。
        # 两条都带 -f 0x20（FLAG_INCLUDE_STOPPED_PACKAGES），stopped 状态的包也收得到。
        $now = $null
        for ($try = 1; $try -le 2 -and -not $restored; $try++) {
            if ($try -gt 1) { Start-Sleep -Seconds 3 }
            $null = Invoke-Adb @('shell', "am start -n $appPkg/.MainActivity --ez silent true")
            Start-Sleep -Milliseconds 600
            $cmd = Invoke-Adb @('shell', "am broadcast -f 0x20 -n $appPkg/.WakeReceiver -a $wakeAction --es pos $posVal")
            if (-not $cmd.Ok) {
                Write-Host "   位置恢复命令失败：$($cmd.Text)" -ForegroundColor Yellow
                continue
            }
            Start-Sleep -Seconds 2
            $now = Invoke-Adb @('shell', "cat $dataDir/pos.txt 2>/dev/null")
            if ($now.Text.Trim() -eq $posVal) { $restored = 1 }
        }
        if ($restored) {
            Write-Step "已恢复浮层位置：$posVal"
        } else {
            $nowText = if ($now) { $now.Text.Trim() } else { '读不到' }
            Write-Host "   位置恢复没生效（当前读到 [$nowText]），可手动再选一次" -ForegroundColor Yellow; $restoreFailures++
        }
    } elseif ($posVal) {
        Write-Host "   备份里的位置值不认识（[$posVal]），跳过恢复" -ForegroundColor Yellow; $restoreFailures++
    }

    # history/：App 历史页只读这一份（HistorySource 直接读 CSV），而 Download/DFM-FPS 那份
    # 卸载不会动也不会被 App 自动找回来。所以必须原样 push 回去。
    # 属主落成 shell 正好与采集侧一致（日常追加是脚本以 uid 2000 做的），App 只需要读；
    # 权限仍按 1.7.4 的口径放开到 2775 / 664，否则 ColorOS / Android 17 上 App 进不去目录。
    if ($histFiles -gt 0) {
        Invoke-Adb @('shell', "mkdir -p $dataDir/history") | Out-Null
        foreach ($f in Get-ChildItem -LiteralPath $histDir -File) {
            $p = Invoke-Adb @('push', $f.FullName, "$dataDir/history/$($f.Name)")
            if ($p.Ok) {
                $histBack++
            } else {
                Write-Host "   history/$($f.Name) 恢复失败：$($p.Text)" -ForegroundColor Yellow; $restoreFailures++
            }
        }
        Invoke-Adb @('shell', "chmod 2775 $dataDir/history 2>/dev/null; chmod 664 $dataDir/history/*.csv 2>/dev/null") | Out-Null
        if ($histBack -gt 0) { Write-Step "已恢复历史 CSV：$histBack / $histFiles 个" }
    }

    # mode.txt：显示形态没有命令入口（SettingsActivity 只能手点），只能 push。属主是 shell，
    # 但 App 下次保存走的是"写临时文件 → 旧目标挪到 .bak → 临时文件换入"（PosFile.replace），
    # 只需要目录写权限，能覆盖。
    $modeVal = ''
    $modeFile = Join-Path $backup 'mode.txt'
    if (Test-Path -LiteralPath $modeFile) { $modeVal = ((Get-Content -LiteralPath $modeFile -TotalCount 1) + '').Trim().ToLowerInvariant() }
    $modeValid = @('minimal', 'standard', 'chart')
    if ($modeVal -and ($modeValid -contains $modeVal)) {
        $mk = Invoke-Adb @('shell', "mkdir -p $dataDir")
        $p = Invoke-Adb @('push', $modeFile, "$dataDir/mode.txt")
        if ($p.Ok) {
            Invoke-Adb @('shell', "chmod 664 $dataDir/mode.txt") | Out-Null
            $back = (Invoke-Adb @('shell', "cat $dataDir/mode.txt 2>/dev/null")).Text.Trim()
            if ($back -eq $modeVal) {
                $restored++
                Write-Step "已恢复显示形态：$modeVal"
            } else {
                Write-Host "   显示形态恢复没生效（当前读到 [$back]），在设置页再点一次即可" -ForegroundColor Yellow; $restoreFailures++
            }
        } else {
            Write-Host "   显示形态恢复失败：$($p.Text)" -ForegroundColor Yellow; $restoreFailures++
        }
    } elseif ($modeVal) {
        Write-Host "   备份里的显示形态不认识（[$modeVal]），跳过恢复" -ForegroundColor Yellow; $restoreFailures++
    }

    # collect.txt / target.txt：同样是电脑端/设置页写进 files/ 的配置，没有命令入口，只能 push。
    # collect=off 表示用户主动停了采集；target.txt 是 start-mobile.ps1 -Package 写的目标包名。
    # 卸载后 App 不会重建它们（缺失时 collect 按 on、target 按脚本默认值），所以和 mode.txt 一样恢复。
    foreach ($cfgName in @('collect.txt', 'target.txt')) {
        $cfgFile = Join-Path $backup $cfgName
        if (-not (Test-Path -LiteralPath $cfgFile)) { continue }
        $cfgVal = ((Get-Content -LiteralPath $cfgFile -TotalCount 1) + '').Trim()
        if ($cfgName -eq 'collect.txt') {
            $cfgVal = $cfgVal.ToLowerInvariant()
            $cfgOk = @('on', 'off') -contains $cfgVal
        } else {
            $cfgOk = ($cfgVal.Length -le 300) -and ($cfgVal -match '^[A-Za-z0-9._]+([ \t]+[A-Za-z0-9._]+)*$')
        }
        if (-not $cfgOk) {
            Write-Host "   备份里的 $cfgName 值不认识（[$cfgVal]），跳过恢复" -ForegroundColor Yellow; $restoreFailures++
            continue
        }
        $p = Invoke-Adb @('push', $cfgFile, "$dataDir/$cfgName")
        if ($p.Ok) {
            Invoke-Adb @('shell', "chmod 664 $dataDir/$cfgName") | Out-Null
            $back = (Invoke-Adb @('shell', "cat $dataDir/$cfgName 2>/dev/null")).Text.Trim()
            $backCmp = if ($cfgName -eq 'collect.txt') { $back.ToLowerInvariant() } else { $back }
            if ($backCmp -eq $cfgVal) {
                $restored++
                Write-Step "已恢复 $($cfgName)：$cfgVal"
            } else {
                Write-Host "   $cfgName 恢复没生效（当前读到 [$back]），在设置页或 start-mobile.ps1 重设一次即可" -ForegroundColor Yellow; $restoreFailures++
            }
        } else {
            Write-Host "   $cfgName 恢复失败：$($p.Text)" -ForegroundColor Yellow; $restoreFailures++
        }
    }
}

Write-Host ''
if ($restoreFailures -gt 0) {
    Write-Host "完成：换签名安装，但有 $restoreFailures 项用户数据没恢复（见上黄字），请手动补一次（备份留在 $backup）。" -ForegroundColor Yellow
} else {
    Write-Host "完成：换签名安装，恢复数据 $restored 项 + 历史 CSV $histBack 个（备份留在 $backup）。" -ForegroundColor Green
}
Write-Host '注意：卸载会清掉悬浮窗权限，且 Android 17 上 adb 授不了（appops 被拒），需要在手机上手动重开：' -ForegroundColor Yellow
Write-Host '      设置 → 应用 → 特殊应用权限 → 悬浮窗 → 帧率浮层 → 打开' -ForegroundColor Yellow
# 数据没恢复全时非零退出：调用方（install.ps1 / update.ps1）只认退出码，否则会假报"安装完成"
if ($restoreFailures -gt 0) { exit 1 }
# 显式 exit 0：被别的脚本用 & 调用时，不写会保留上一条外部命令的 $LASTEXITCODE
exit 0
