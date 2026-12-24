#Requires -Version 5.1
<#
.SYNOPSIS
    更新手机上的浮层：默认取最新发布包，覆盖安装，权限与配置都不动。

.DESCRIPTION
    为什么"更新一次就要重新授权、重新配置"：只有卸载重装才会清掉数据与权限。而不卸载的前提是
    **新包与已装包同一把签名钥匙**——CI 的发布包一直用同一把，所以走这条路的更新是纯覆盖：

      1. 同签名 → adb install -r → 悬浮窗权限、pos.txt、电池/后台设置全部保留；
      2. 万一签名不同（本地调试包混进来过）→ 交给 install-apk.ps1 备份并恢复位置；
      3. 万一权限还是没了（首次安装 / 手动卸载过）→ 直接打开系统悬浮窗权限页，并把点哪儿写清楚。

    比"更新一次就要重扫一遍安装包"更省事的做法在 docs/build.md「更新流程」里：手机侧一次性关掉
    应用扫描与 USB 调试反复确认，之后就只剩这一条命令。

.PARAMETER Apk
    直接用本地 APK（不给就去 GitHub Release 下载）。本地包签名若与手机不同会走备份恢复路径。

.PARAMETER Tag
    Release 标签，默认 latest（最新正式版）。

.PARAMETER Repo
    仓库，默认 libai4hao/android-fps-overlay。

.PARAMETER Adb
    adb 可执行文件路径，默认自动探测。

.PARAMETER Serial
    指定设备序列号。多台在线时必填。

.PARAMETER Force
    手机上已经是同一个版本时也照装（默认跳过）。

.PARAMETER NoOpenSettings
    权限缺失时不自动打开系统设置页（CI / 远程机器上用）。

.EXAMPLE
    pwsh -File tools\update.ps1

.EXAMPLE
    pwsh -File tools\update.ps1 -Tag v1.4.8 -Force
#>
[CmdletBinding()]
param(
    [string]$Apk,
    [string]$Tag = 'latest',
    [string]$Repo = 'libai4hao/android-fps-overlay',
    [string]$Adb,
    [string]$Serial,
    [switch]$Force,
    [switch]$NoOpenSettings
)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false
. (Join-Path $PSScriptRoot 'lib\Common.ps1')

$appPkg = 'com.libai4hao.fpsoverlay'
$statePath = "/sdcard/Android/data/$appPkg/files/overlay.state"
$posPath = "/sdcard/Android/data/$appPkg/files/pos.txt"
$results = @()

function Write-Step([string]$Msg) { Write-Host "[update] $Msg" -ForegroundColor Cyan }

function Add-Result([string]$Name, [bool]$Ok, [string]$Detail) {
    $script:results += [pscustomobject]@{ Name = $Name; Ok = $Ok; Detail = $Detail }
    if ($Ok) { Write-Host "  OK    $Name $Detail" -ForegroundColor Green }
    else { Write-Host "  需处理 $Name $Detail" -ForegroundColor Yellow }
}

$adb = Resolve-AdbPath -Given $Adb
$dev = Select-AdbDevice -Devices (Get-AdbDeviceList -AdbPath $adb) -Serial $Serial

function Invoke-Shell([string]$cmd) {
    $out = & $script:adb -s $script:dev shell $cmd 2>&1 | Out-String
    return $out.Trim()
}

function Get-InstalledVersion {
    $dump = Invoke-Shell "dumpsys package $appPkg"
    if ($dump -match 'versionName=([0-9][0-9.]*)') { return $Matches[1] }
    return ''
}

$want = $null
$tmp = $null
try {
Write-Step "设备 $dev"

# ---- 1. 拿到要装的 APK ----
if ($Apk) {
    $apkFull = (Resolve-Path -LiteralPath $Apk).Path
} else {
    if (-not (Get-Command gh -ErrorAction SilentlyContinue)) {
        throw '没有 gh（GitHub CLI）：请用 -Apk 指定本地包，或先装 gh'
    }
    $tmp = Join-Path ([System.IO.Path]::GetTempPath()) ("fps-update-" + (Get-Date -Format 'yyyyMMdd-HHmmss'))
    New-Item -ItemType Directory -Path $tmp -Force | Out-Null
    Write-Step "下载发布包（$Repo $Tag）"
    # gh 的 latest 不是标签名：不给 tag 参数才是"最新正式版"，给 latest 会报 release not found
    $dlArgs = @('release', 'download', '--repo', $Repo, '--dir', $tmp, '--pattern', 'app.apk', '--pattern', 'app.apk.sha256', '--clobber')
    if ($Tag -and $Tag -ne 'latest') { $dlArgs += $Tag }
    & gh @dlArgs 2>&1 | Select-Object -Last 1 | Out-Host
    $apkFull = Join-Path $tmp 'app.apk'
    if (-not (Test-Path -LiteralPath $apkFull)) { throw "下载失败：$apkFull 不存在" }
    $shaFile = Join-Path $tmp 'app.apk.sha256'
    if (Test-Path -LiteralPath $shaFile) {
        $want = ConvertFrom-Sha256Text -Text (Get-Content -LiteralPath $shaFile -Raw)
        if (-not $want) { throw "app.apk.sha256 格式不对：$shaFile" }
        $got = (Get-FileHash -LiteralPath $apkFull -Algorithm SHA256).Hash.ToLowerInvariant()
        if ($want -ne $got) { throw "下载包 sha256 与发布值不一致：$got != $want" }
        Write-Step "sha256 一致：$got"
    } else {
        # gh release download 对不存在的 --pattern 既不报错也不下载，缺了校验文件就会装未校验的包
        throw "缺少校验文件 $shaFile：拒绝安装未校验的包（发布至少要有 app.apk + app.apk.sha256）"
    }
}

# ---- 2. 版本比较：已经是这个版本就别折腾 ----
$installed = Get-InstalledVersion
$apkVersion = ''
try {
    $sdk = Get-AndroidSdkRoot -Given $null
    $bt = Get-BuildToolsDir -SdkRoot $sdk
    $aapt2 = Find-AndroidTool -Dir $bt -Name 'aapt2'
    if ($aapt2) {
        $badge = & $aapt2 dump badging $apkFull 2>$null | Out-String
        if ($badge -match "versionName='([^']+)'") { $apkVersion = $Matches[1] }
    }
} catch {
    # 取不到版本不算错：只是不能提前跳过
}
Write-Step ("手机 $installed" + $(if ($apkVersion) { " / 待装 $apkVersion" } else { '' }))
if ($apkVersion -and $installed -and (Test-VersionStringEqual -Left $installed -Right $apkVersion) -and -not $Force) {
    Write-Host ''
    Write-Host "已完成：手机已经是 $installed，跳过安装（-Force 可以强制重装）。" -ForegroundColor Green
} else {
    # ---- 3. 覆盖安装（换签名时会自动备份并恢复位置）----
    $apkArgs = @{ Apk = $apkFull; Adb = $adb; Serial = $dev }
    if ($want) { $apkArgs.ExpectedSha256 = $want }
    & (Join-Path $PSScriptRoot 'install-apk.ps1') @apkArgs
    if ($LASTEXITCODE -ne 0) { throw "安装失败（install-apk.ps1 退出码 $LASTEXITCODE）" }
}

# ---- 4. 装完自己查一遍：权限、位置、服务 ----
Write-Host ''
Write-Step '检查更新后状态'
$nowVersion = Get-InstalledVersion
Add-Result '版本' ([bool]$nowVersion) $nowVersion

$op = Invoke-Shell "appops get $appPkg SYSTEM_ALERT_WINDOW"
$permOk = Test-OverlayPermissionAllowed -AppOpsOutput $op
Add-Result '悬浮窗权限' $permOk ($(if ($permOk) { 'allow（不重装就不会丢）' } else { '未授权：需要手动开一次' }))

$pos = Invoke-Shell "cat $posPath 2>/dev/null"
$posOk = ($pos -match '^\s*(top_left|top_right|bottom_left|bottom_right|top_center|mid_right|off)\s*$')
Add-Result '浮层位置（pos.txt）' $posOk ($(if ($posOk) { $pos } else { '读不到：App 起来后会写默认值' }))

$st = Invoke-Shell "cat $statePath 2>/dev/null"
$svcOk = ($st -match 'beat=')
Add-Result '服务状态（overlay.state）' $svcOk ($(if ($svcOk) { '有心跳，Service 在写状态' } else { '还没有状态文件：App 还没被拉起' }))

if (-not $permOk -and -not $NoOpenSettings) {
    Write-Host ''
    Write-Host '悬浮窗权限需要用手机点一次：设置 → 应用 → 特殊应用权限 → 悬浮窗 → 帧率浮层 → 打开' -ForegroundColor Yellow
    Write-Host '（Android 17 上 adb 的 appops / pm grant 都以缺权限被拒，脚本授不了；这里帮你把页面打开）' -ForegroundColor Yellow
    Invoke-Shell 'am start -a android.settings.action.MANAGE_OVERLAY_PERMISSION' | Out-Null
}
}
finally {
    if ($tmp -and (Test-Path -LiteralPath $tmp)) { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue }
}

Write-Host ''
$failed = @($results | Where-Object { -not $_.Ok })
if ($failed.Count -gt 0) {
    Write-Host "更新完成，但有 $($failed.Count) 项需要处理（见上）。" -ForegroundColor Yellow
    exit 1
}
Write-Host "更新完成：$nowVersion，权限与配置都在，没有卸载重装。" -ForegroundColor Green
# 显式 exit 0：被别的脚本用 & 调用时，不写会保留上一条外部命令的 $LASTEXITCODE
exit 0
