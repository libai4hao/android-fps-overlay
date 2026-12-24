#Requires -Version 5.1
<#
.SYNOPSIS
    手机端一键安装：取最新 Release APK（或本地包）→ 保数据装包 → 引导开悬浮窗权限 → 部署采集脚本并拉起浮层 → 自检。

.DESCRIPTION
    和现有三个脚本的分工：
      install-apk.ps1  只管把一个 APK 装上去（保数据），不取包、不部署脚本；
      update.ps1       给已经会用电脑端脚本的手机升级（需要 gh CLI），不推送采集脚本；
      start-mobile.ps1 只管推送脚本/拉起浮层，不装包；
      install.ps1（本脚本）是「新手机 / 重装」的一步到位入口：
        1. 不需要 gh CLI：直接用 HTTPS 从 GitHub Releases 下最新正式版的 app.apk 与
           app.apk.sha256，核对 SHA-256 一致才装（也可 -Apk 指定本地包，-Tag 指定标签）；
        2. 调 install-apk.ps1 装包：同签名原地覆盖；换签名自动备份/恢复 pos 与 history；
        3. 查悬浮窗权限（Android 17 起 adb 的 appops 授权会被拒）：没开就跳到手机的
           悬浮窗权限页，并轮询等你打开（-PermissionWaitSeconds，默认 90 秒）；
        4. 调 start-mobile.ps1 推送脚本、打开采集、拉起浮层并自检读数；
        5. 汇总结果：权限没开就只做到第 3 步并退出码 1，开好后重跑即可（已装的不会重装）。

.PARAMETER Serial
    指定设备序列号。多台在线时必填。

.PARAMETER Package
    要统计的目标应用包名，默认 com.tencent.tmgp.dfm（传给 start-mobile.ps1，可空格分隔多个）。

.PARAMETER Adb
    adb 可执行文件路径，默认自动探测。

.PARAMETER Apk
    本地 APK 路径。不给就下载 Release 资产。

.PARAMETER Tag
    Release 标签，默认 latest（最新正式版）。下载时才生效。

.PARAMETER Repo
    GitHub 仓库，默认 libai4hao/android-fps-overlay。

.PARAMETER Force
    手机已是同版本也重新装一遍（默认跳过装包，只补权限与部署）。

.PARAMETER UninstallLegacy
    发现换包名之前的旧包时顺手卸载（传给 install-apk.ps1；会清掉旧版历史，默认只提示）。

.PARAMETER NoOpenSettings
    悬浮窗权限未开时，不自动跳手机设置页。

.PARAMETER PermissionWaitSeconds
    跳转悬浮窗设置页后等待用户打开开关的秒数，默认 90；0 表示不等待。

.EXAMPLE
    pwsh -File tools\install.ps1

.EXAMPLE
    pwsh -File tools\install.ps1 -Apk build\app.apk -Package com.example.game
#>
[CmdletBinding()]
param(
    [string]$Serial,
    [string]$Package = 'com.tencent.tmgp.dfm',
    [string]$Adb,
    [string]$Apk,
    [string]$Tag = 'latest',
    [string]$Repo = 'libai4hao/android-fps-overlay',
    [switch]$Force,
    [switch]$UninstallLegacy,
    [switch]$NoOpenSettings,
    [ValidateRange(0, 600)]
    [int]$PermissionWaitSeconds = 90
)

$ErrorActionPreference = 'Stop'
# 原生命令的退出码由下面逐个判，不让 PS 7.4+ 的这个开关抢先抛通用异常
$PSNativeCommandUseErrorActionPreference = $false
. (Join-Path $PSScriptRoot 'lib\Common.ps1')

$appPkg = 'com.libai4hao.fpsoverlay'
$results = @()
$downloadDir = $null

function Write-Step([string]$Msg) { Write-Host "[install] $Msg" -ForegroundColor Cyan }

function Add-Result([string]$Name, [bool]$Ok, [string]$Detail) {
    $script:results += [pscustomobject]@{ Name = $Name; Ok = $Ok; Detail = $Detail }
    if ($Ok) { Write-Host "  OK    $Name $Detail" -ForegroundColor Green }
    else { Write-Host "  需处理 $Name $Detail" -ForegroundColor Yellow }
}

function Invoke-Shell([string]$cmd) {
    $out = & $script:adb -s $script:dev shell $cmd 2>&1 | Out-String
    return $out.Trim()
}

function Get-InstalledVersion {
    $dump = Invoke-Shell "dumpsys package $appPkg"
    if ($dump -match 'versionName=([0-9][0-9.]*)') { return $Matches[1] }
    return ''
}

function Get-ApkVersion([string]$Path) {
    try {
        $sdk = Get-AndroidSdkRoot -Given $null
        $bt = Get-BuildToolsDir -SdkRoot $sdk
        $aapt2 = Find-AndroidTool -Dir $bt -Name 'aapt2'
        if ($aapt2) {
            $badge = & $aapt2 dump badging $Path 2>$null | Out-String
            if ($badge -match "versionName='([^']+)'") { return $Matches[1] }
        }
    } catch {
        # 取不到版本不算错：只是不能提前跳过装包
    }
    return ''
}

function Get-OverlayPermission {
    $op = Invoke-Shell "appops get $appPkg SYSTEM_ALERT_WINDOW"
    return (Test-OverlayPermissionAllowed -AppOpsOutput $op)
}

function Enable-Tls12 {
    # Windows PowerShell 5.1 的默认安全协议可能不含 TLS 1.2，而 GitHub 只收 TLS 1.2+
    try {
        $cur = [Net.ServicePointManager]::SecurityProtocol
        [Net.ServicePointManager]::SecurityProtocol = $cur -bor [Net.SecurityProtocolType]::Tls12
    } catch {
        # 老 .NET 没有 Tls12 枚举就交给系统默认
    }
}

try {
    Write-Step '1/5 查找 adb 与设备'
    $adb = Resolve-AdbPath -Given $Adb
    $dev = Select-AdbDevice -Devices (Get-AdbDeviceList -AdbPath $adb) -Serial $Serial
    Write-Host "   设备: $dev"

    Write-Step '2/5 获取安装包'
    $want = $null
    if ($Apk) {
        if (-not (Test-Path -LiteralPath $Apk)) { throw "APK 不存在：$Apk" }
        $apkFull = (Resolve-Path -LiteralPath $Apk).Path
        Write-Host "   本地包: $apkFull"
    } else {
        Enable-Tls12
        $ProgressPreference = 'SilentlyContinue'
        $downloadDir = Join-Path ([System.IO.Path]::GetTempPath()) ('fps-install-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
        New-Item -ItemType Directory -Path $downloadDir -Force | Out-Null
        $apkUrl = Get-GitHubReleaseAssetUrl -Repo $Repo -Asset 'app.apk' -Tag $Tag
        $shaUrl = Get-GitHubReleaseAssetUrl -Repo $Repo -Asset 'app.apk.sha256' -Tag $Tag
        $apkFull = Join-Path $downloadDir 'app.apk'
        $shaFile = Join-Path $downloadDir 'app.apk.sha256'
        Write-Host "   下载: $apkUrl"
        try {
            Invoke-WebRequest -Uri $apkUrl -OutFile $apkFull -UseBasicParsing
            Invoke-WebRequest -Uri $shaUrl -OutFile $shaFile -UseBasicParsing
        } catch {
            throw "下载失败（GitHub 不通或被限流？）：$($_.Exception.Message)。可改用 -Apk 指定本地包"
        }
        $want = ConvertFrom-Sha256Text -Text ([System.IO.File]::ReadAllText($shaFile))
        if (-not $want) { throw 'app.apk.sha256 格式不对（不是 64 位十六进制），拒绝安装' }
        $got = (Get-FileHash -LiteralPath $apkFull -Algorithm SHA256).Hash.ToLowerInvariant()
        if ($want -ne $got) { throw "下载包 sha256 与发布值不一致，拒绝安装：$got != $want" }
        Write-Host "   sha256 一致: $got"
    }
    $hash = (Get-FileHash -LiteralPath $apkFull -Algorithm SHA256).Hash.ToLowerInvariant()
    $size = [math]::Round((Get-Item -LiteralPath $apkFull).Length / 1KB, 1)
    $apkVersion = Get-ApkVersion $apkFull
    $installed = Get-InstalledVersion
    $verNote = if ($apkVersion) { "，版本 $apkVersion" } else { '' }
    Write-Host "   包 ${size} KB，sha256 $hash$verNote"
    if ($installed) { Write-Host "   手机当前: $installed" } else { Write-Host '   手机当前: 未安装' }

    Write-Step '3/5 安装 APK（保留数据）'
    if ($apkVersion -and $installed -and (Test-VersionStringEqual -Left $installed -Right $apkVersion) -and -not $Force) {
        Write-Host "   手机已经是 $installed，跳过装包（-Force 可重装；只比 versionName，换过签名或来源不同也请加 -Force）"
    } else {
        $apkArgs = @{ Apk = $apkFull; Adb = $adb; Serial = $dev }
        if ($UninstallLegacy) { $apkArgs['UninstallLegacy'] = $true }
        if ($want) { $apkArgs['ExpectedSha256'] = $want }
        & (Join-Path $PSScriptRoot 'install-apk.ps1') @apkArgs
        if ($LASTEXITCODE -ne 0) { throw "安装失败（install-apk.ps1 退出码 $LASTEXITCODE）" }
    }
    $nowVersion = Get-InstalledVersion
    if ($nowVersion) { Add-Result '已装版本' $true $nowVersion }
    else { Add-Result '已装版本' $false '读不到 versionName（手机没连上 / 安装没成功）' }
    if ($nowVersion -and $apkVersion -and (Compare-VersionString -Left $nowVersion -Right $apkVersion) -ne 0) {
        throw "装完版本不对：手机是 $nowVersion，安装包是 $apkVersion（可能被系统拦截，或装到了别的用户）"
    }

    Write-Step '4/5 悬浮窗权限'
    $permOk = Get-OverlayPermission
    if (-not $permOk) {
        if ($NoOpenSettings) {
            Write-Host '   未授权（-NoOpenSettings：不自动跳设置页）' -ForegroundColor Yellow
        } else {
            Write-Host '   未授权：正在打开手机的悬浮窗权限页…' -ForegroundColor Yellow
            Invoke-Shell "am start -a android.settings.action.MANAGE_OVERLAY_PERMISSION -d package:$appPkg" | Out-Null
            if ($PermissionWaitSeconds -gt 0) {
                Write-Host "   请在手机上打开「帧率浮层」的悬浮窗开关（最多等 $PermissionWaitSeconds 秒）…" -ForegroundColor Yellow
                $deadline = (Get-Date).AddSeconds($PermissionWaitSeconds)
                while ((Get-Date) -lt $deadline) {
                    Start-Sleep -Seconds 2
                    if (Get-OverlayPermission) { $permOk = $true; break }
                }
            }
        }
    }
    if ($permOk) {
        Add-Result '悬浮窗权限' $true 'allow'
    } else {
        Add-Result '悬浮窗权限' $false '未授权：在手机 设置 → 应用 → 特殊应用权限 → 悬浮窗 → 帧率浮层 里打开'
    }

    if ($permOk) {
        Write-Step '5/5 部署采集脚本并拉起浮层'
        & (Join-Path $PSScriptRoot 'start-mobile.ps1') -Serial $dev -Package $Package -Adb $adb
        if ($LASTEXITCODE -ne 0) { throw "部署/自检失败（start-mobile.ps1 退出码 $LASTEXITCODE）" }
    } else {
        Write-Host '   跳过第 5 步：先把悬浮窗权限打开，再重跑 tools\install.ps1（已装的包不会重装）' -ForegroundColor Yellow
    }

    Write-Host ''
    $failed = @($results | Where-Object { -not $_.Ok })
    if ($failed.Count -gt 0) {
        Write-Host "安装未全部完成：$($failed.Count) 项需处理（见上）。" -ForegroundColor Yellow
        exit 1
    }
    Write-Host "安装完成：版本 $nowVersion，悬浮窗已授权，采集脚本与浮层已就绪。进游戏（$Package）后看左上角读数。" -ForegroundColor Green
    exit 0
} catch {
    Write-Host ''
    Write-Host "安装失败：$($_.Exception.Message)" -ForegroundColor Red
    exit 1
} finally {
    if ($downloadDir -and (Test-Path -LiteralPath $downloadDir)) {
        Remove-Item -LiteralPath $downloadDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}
