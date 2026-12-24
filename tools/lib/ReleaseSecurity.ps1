#Requires -Version 5.1
<#
.SYNOPSIS
    发布与安全：签名配置、证书/下载校验、版本比较与悬浮窗权限测试片段（1.8.5 从 Common.ps1 拆出）。
#>#

function Resolve-KeystorePass {
    <#
    .SYNOPSIS 取发布 keystore 的 storepass：命令行 > 环境变量 > 同目录的 sidecar 文件。
    .DESCRIPTION
        发布包的签名钥匙必须在每台机器上都一样，但口令不该写进命令行（会进 shell 历史和
        进程列表），也不该进仓库。约定两种本机来源：
          1. 环境变量（默认 FPS_KEYSTORE_PASS）；
          2. keystore 旁边的同名文件 `<keystore>.pass`（首行，UTF-8），放在仓库之外的密钥目录里，不随仓库走。
        CI 用 secret 注入环境变量，本地用 sidecar 文件，两边都能走发布签名。
    #>
    [CmdletBinding()]
    param(
        [string]$KeystorePath,
        [string]$Given,
        [string]$EnvName = 'FPS_KEYSTORE_PASS',
        [string]$SidecarSuffix = '.pass'
    )

    if ($Given) { return $Given }
    if ($EnvName) {
        $fromEnv = [System.Environment]::GetEnvironmentVariable($EnvName)
        if ($fromEnv) { return $fromEnv }
    }
    if ($KeystorePath) {
        $sidecar = [System.IO.Path]::GetFullPath($KeystorePath) + $SidecarSuffix
        if (Test-Path -LiteralPath $sidecar) {
            $first = ([System.IO.File]::ReadAllLines($sidecar, [System.Text.Encoding]::UTF8) | Select-Object -First 1)
            if ($first) { return $first.Trim() }
        }
    }
    return ''
}

function Compare-VersionString {
    <#
    .SYNOPSIS 比较两个 versionName（按数字段），返回 1 / 0 / -1。
    .DESCRIPTION
        只用于"手机上装的是不是已经等于这个包"，不做完整 semver：段数不同按 0 补齐，
        任一侧解析不出数字就返回 0（判"比不出来"，调用方按需要装处理，不要因为猜错而跳过）。
    #>
    [CmdletBinding()]
    param([string]$Left, [string]$Right)

    $parse = {
        param($v)
        if (-not $v) { return $null }
        $parts = @($v.Trim() -split '\.')
        $nums = @()
        foreach ($p in $parts) {
            if ($p -notmatch '^\d+$') { return $null }
            $nums += [int]$p
        }
        return $nums
    }
    # `return $null` 在脚本块里会输出一个 $null 元素，这里先滤掉，再按"段数 0 = 比不出来"处理
    $a = @(@(& $parse $Left) | Where-Object { $null -ne $_ })
    $b = @(@(& $parse $Right) | Where-Object { $null -ne $_ })
    if ($a.Count -eq 0 -or $b.Count -eq 0) { return 0 }
    $n = [Math]::Max($a.Count, $b.Count)
    for ($i = 0; $i -lt $n; $i++) {
        $x = if ($i -lt $a.Count) { $a[$i] } else { 0 }
        $y = if ($i -lt $b.Count) { $b[$i] } else { 0 }
        if ($x -gt $y) { return 1 }
        if ($x -lt $y) { return -1 }
    }
    return 0
}

function Resolve-SigningConfig {
    <#
    .SYNOPSIS 决定这次构建用哪套签名：默认调试 keystore，给了发布参数就用发布签名。
    .DESCRIPTION
        发布包必须用固定 keystore：调试 keystore 每次在 CI 上都是新生成的，签名一变，
        手机上覆盖安装就会被 INSTALL_FAILED_UPDATE_INCOMPATIBLE 拒掉。
        所以 -Release 下缺 keystore 或口令直接报错，不允许悄悄退回调试签名。
        非 -Release 但提供了 -KeystorePath 时同样按发布签名处理，本地想用固定签名不必再加开关。
        返回 Mode / Keystore / Alias / StorePass / KeyPass 五项；Mode 为 debug 时 Keystore 允许尚不存在（由构建脚本生成）。
    #>
    [CmdletBinding()]
    param(
        [switch]$Release,
        [string]$KeystorePath,
        [string]$KeystorePass,
        [string]$KeyPass,
        [string]$KeyAlias = 'fps',
        [string]$DebugKeystorePath,
        [string]$DebugPass = 'android'
    )

    if (-not $KeystorePath) {
        if ($Release) { throw '-Release 需要 -KeystorePath：发布包不能用调试签名（见 docs/build.md 的发布签名一节）' }
        return [pscustomobject]@{
            Mode      = 'debug'
            Keystore  = $DebugKeystorePath
            Alias     = 'fps'
            StorePass = $DebugPass
            KeyPass   = $DebugPass
        }
    }

    if (-not $KeystorePass) {
        # 口令优先走环境变量 / keystore 旁的 sidecar 文件：本地打发布包不必把口令写进命令行，
        # 否则会留在 shell 历史和进程列表里（CI 也是靠 secret 注入环境变量）。
        $KeystorePass = Resolve-KeystorePass -KeystorePath $KeystorePath -Given $KeystorePass
    }
    if (-not $KeystorePass) {
        throw "给了 -KeystorePath 但取不到口令：用 -KeystorePass、环境变量 FPS_KEYSTORE_PASS，或在 keystore 旁放 <keystore>.pass（首行口令，见 docs/build.md）"
    }
    $full = [System.IO.Path]::GetFullPath($KeystorePath)
    if (-not (Test-Path -LiteralPath $full)) { throw "keystore 不存在：$full" }

    # 注意：PowerShell 变量名大小写不敏感，$keyPass 会覆盖参数 $KeyPass，所以换个名字
    $keyPw = $KeystorePass
    if ($KeyPass) { $keyPw = $KeyPass }

    [pscustomobject]@{
        Mode      = 'release'
        Keystore  = $full
        Alias     = $KeyAlias
        StorePass = $KeystorePass
        KeyPass   = $keyPw
    }
}

# ---- 历史 CSV 迁移（tools/migrate-history.ps1）----
# 这三个函数只处理"名字与行文本"，不碰 adb 与文件系统，单测可以直接喂字符串。

function Get-GitHubReleaseAssetUrl {
    <#
    .SYNOPSIS GitHub Release 资产的直链（不需要 gh CLI，也走不通 API 限额）。
    .DESCRIPTION
        Tag 为 latest（默认）时用 /releases/latest/download/<asset>，由 GitHub 302 到最新正式版；
        指定 Tag 时用 /releases/download/<tag>/<asset>。
        仓库名 / 标签 / 资产名都只放行单段安全字符：不给拼 URL 的人留下改主机名或加 .. 的缝。
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Repo,
        [Parameter(Mandatory)][string]$Asset,
        [string]$Tag = 'latest'
    )
    if ($Repo -notmatch '^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$' -or $Repo -match '\.\.') {
        throw "非法仓库名：$Repo（应形如 owner/repo）"
    }
    if ($Asset -notmatch '^[A-Za-z0-9_.-]+$' -or $Asset -match '^\.+$') {
        throw "非法资产名：$Asset"
    }
    if ([string]::IsNullOrWhiteSpace($Tag) -or $Tag -eq 'latest') {
        return "https://github.com/$Repo/releases/latest/download/$Asset"
    }
    if ($Tag -notmatch '^[A-Za-z0-9_.-]+$' -or $Tag -match '^\.+$' -or $Tag -match '\.\.') {
        throw "非法标签：$Tag"
    }
    return "https://github.com/$Repo/releases/download/$Tag/$Asset"
}

function ConvertFrom-Sha256Text {
    <#
    .SYNOPSIS 解析 app.apk.sha256（sha256sum 格式）：取首 token，必须 64 位十六进制，统一小写。
    .DESCRIPTION
        空、字数不对、含非十六进制字符一律返回空串 —— 调用方必须把空串当"校验失败"拒装，
        不能跳过校验。
    #>
    [CmdletBinding()]
    param([AllowNull()][AllowEmptyString()][string]$Text)
    if ([string]::IsNullOrWhiteSpace($Text)) { return '' }
    $first = ($Text.Trim() -split '\s+')[0]
    if ($first -match '^[0-9A-Fa-f]{64}$') { return $first.ToLowerInvariant() }
    return ''
}

function Test-OverlayPermissionAllowed {
    <#
    .SYNOPSIS 判 `appops get <pkg> SYSTEM_ALERT_WINDOW` 的输出是否已授权。
    .DESCRIPTION
        真机输出形如 "SYSTEM_ALERT_WINDOW: allow"；被拒是 "deny" / "ignore"；
        没这个权限项的机器可能是 "No operations." 或空。只认 allow 这个模式。
    #>
    [CmdletBinding()]
    param([AllowNull()][AllowEmptyString()][string]$AppOpsOutput)
    if ([string]::IsNullOrWhiteSpace($AppOpsOutput)) { return $false }
    return [bool]($AppOpsOutput -match '(?i)\ballow\b')
}

function Get-FileSha256Hex {
    <#
    .SYNOPSIS 文件 SHA-256（小写十六进制）；路径为空、不存在或读不了返回空串。
    #>
    [CmdletBinding()]
    param([AllowNull()][AllowEmptyString()][string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) { return '' }
    try {
        if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return '' }
        return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
    } catch {
        return ''
    }
}

function Get-ReleaseChecksumErrors {
    <#
    .SYNOPSIS 校验"资产 + 同名 .sha256"是否齐全、哈希是否一致，返回问题清单。
    .DESCRIPTION
        发布链的完整性闸门：目录里每个非 .sha256 的资产，都必须有 <资产名>.sha256，
        且里面第一段哈希与实际文件一致。只按"文件对文件"配对，不解析 .sha256 里第二段
        路径——release.yml 写的是 `sha256sum build/app.apk`，第二段是带 build/ 的路径，
        按路径去 Join 会拼出不存在的子目录（历史 bug）。
        返回空数组表示全部通过；调用方拿到非空必须拒绝上传/安装。
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$WorkDir)

    $errors = New-Object System.Collections.Generic.List[string]
    $all = @(Get-ChildItem -LiteralPath $WorkDir -File -ErrorAction SilentlyContinue)
    $artifacts = @($all | Where-Object { $_.Name -notlike '*.sha256' })
    if ($artifacts.Count -eq 0) {
        $errors.Add('目录里没有可上传的资产（只有 .sha256 或为空）')
        return $errors.ToArray()
    }
    foreach ($f in $artifacts) {
        $shaFile = Join-Path $WorkDir ($f.Name + '.sha256')
        if (-not (Test-Path -LiteralPath $shaFile -PathType Leaf)) {
            $errors.Add("$($f.Name) 缺少 .sha256 校验文件")
            continue
        }
        $parts = @((Get-Content -LiteralPath $shaFile -Raw).Trim() -split '\s+')
        if ($parts.Count -lt 1 -or $parts[0] -notmatch '^[0-9A-Fa-f]{64}$') {
            $errors.Add("$($f.Name).sha256 格式不对")
            continue
        }
        $expect = $parts[0].ToLowerInvariant()
        $actual = (Get-FileHash -LiteralPath $f.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
        if ($expect -ne $actual) {
            $errors.Add("SHA-256 不匹配：$($f.Name)（本地 $actual，期望 $expect）")
        }
    }
    return $errors.ToArray()
}

function Test-VersionStringEqual {
    <#
    .SYNOPSIS 判断两个 versionName 是否"确实是同一版本"（两侧都能解析成纯数字段且逐段相等）。
    .DESCRIPTION
        Compare-VersionString 返回 0 有两种含义：真的相等，或任一侧解析不出（见它的注释）。
        跳过安装只用"真的相等"这一种——否则像 1.8.12-beta 这种非纯数字 versionName 会被
        当成"和 1.8.12 一样"而错误跳过更新。
    #>
    [CmdletBinding()]
    param([AllowNull()][AllowEmptyString()][string]$Left, [AllowNull()][AllowEmptyString()][string]$Right)

    $re = '^\d+(\.\d+)*$'
    if ($Left -notmatch $re -or $Right -notmatch $re) { return $false }
    return ((Compare-VersionString -Left $Left -Right $Right) -eq 0)
}
