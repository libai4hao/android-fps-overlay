#Requires -Version 5.1
<#
.SYNOPSIS
    Shizuku 依赖清单、SHA-256 与本地自检（1.8.5 从 Common.ps1 拆出）。
#>#

function Get-ShizukuDeps {
    <#
    .SYNOPSIS Shizuku 四个必需 jar 的清单：Maven 来源、jar 文件名与固定 SHA-256。
    .DESCRIPTION
        与 libs/README.md 的表格逐项一致（Pester 会拿文档对照）。构建前自检（tools/build-apk.ps1）
        与依赖还原（tools/restore-deps.ps1）共用这一份真值；归档包可能不带 libs/*.jar，
        缺了就用 tools/restore-deps.ps1 按这里下载、抽 classes.jar 并逐个校验。
    #>
    [CmdletBinding()]
    param()
    $ver = '13.1.5'
    $base = "https://repo1.maven.org/maven2/dev/rikka/shizuku"
    return @(
        [pscustomobject]@{ Artifact = 'api'; JarName = "shizuku-api-$ver.jar";
            Url = "$base/api/$ver/api-$ver.aar";
            AarSha256 = '4def9bde498ef8626614c2fc5db9af4749c86f16f6c33e3f5658d35e70bab59b';
            JarSha256 = '4315fcd853f487321548be5a997749fe43105fa29aaaa6f6e7a8cdc958a38357' }
        [pscustomobject]@{ Artifact = 'provider'; JarName = "shizuku-provider-$ver.jar";
            Url = "$base/provider/$ver/provider-$ver.aar";
            AarSha256 = 'b0f18cd9812464ec171c53cac93a819fe411718a3965c311f01eb4de265381b3';
            JarSha256 = '35aee86b938cb8d06b315c9d73c30f41ec7cfdc10009a5de83733bc5c4db5051' }
        [pscustomobject]@{ Artifact = 'aidl'; JarName = "shizuku-aidl-$ver.jar";
            Url = "$base/aidl/$ver/aidl-$ver.aar";
            AarSha256 = '33fe7191cdd69fcb66d649264f3b0c47acb2f3d6343afc05b98dbbff6f221963';
            JarSha256 = '584945c98f21b0c4e3ccdb74b51528f89852174c30bb2a4786c43a8ca456e496' }
        [pscustomobject]@{ Artifact = 'shared'; JarName = "shizuku-shared-$ver.jar";
            Url = "$base/shared/$ver/shared-$ver.aar";
            AarSha256 = '4659642c9339be0a26e9c65bb8648f7ad6d8f4a465f557993ccbc78802381635';
            JarSha256 = '8557b8c715d374f8da18e148ca5b971d1c7435e91447e6d4f7664403c7328760' }
    )
}

function Get-ShizukuDepStatus {
    <#
    .SYNOPSIS 检查 libs/ 里四个 Shizuku jar 是否齐全且 SHA-256 对得上。
    .DESCRIPTION
        返回 { Missing; BadHash; Ok }：Missing 是缺失的 jar 名，BadHash 是存在但哈希不符的 jar 名。
        build-apk.ps1 据此在 javac 之前直接停下并提示 restore-deps.ps1；
        restore-deps.ps1 还原完也用它做最终自检。
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][string]$LibsDir)
    $missing = @()
    $bad = @()
    foreach ($d in Get-ShizukuDeps) {
        $p = Join-Path $LibsDir $d.JarName
        if (-not (Test-Path -LiteralPath $p -PathType Leaf)) { $missing += $d.JarName; continue }
        if ((Get-FileSha256Hex -Path $p) -ne $d.JarSha256) { $bad += $d.JarName }
    }
    return [pscustomobject]@{
        Missing = @($missing)
        BadHash = @($bad)
        Ok      = (($missing.Count + $bad.Count) -eq 0)
    }
}

