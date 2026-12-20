#Requires -Version 5.1
<#
.SYNOPSIS
    按 libs/README.md 记录的版本与 SHA-256 还原 Shizuku 的四个 classes.jar（全新环境 / 归档包缺 libs/*.jar 时用）。

.DESCRIPTION
    依赖只有四个 jar，全部来自 Maven Central 的 AAR（dev.rikka.shizuku 13.1.5）：
      逐个下载 AAR → 校验 AAR SHA-256 → 抽出 classes.jar → 校验 jar SHA-256 → 落到 libs/。
    已存在且校验通过的 jar 默认跳过；加 -Force 强制重下。
    任一校验不通过都会报错退出，不留下没校验过的 jar。
    tools/build-apk.ps1 在依赖不完整时会直接停下并提示先跑本脚本（不再拖到 javac 才失败）。

.PARAMETER LibsDir
    目标目录，默认仓库下的 libs/。

.PARAMETER Force
    已存在且校验通过的 jar 也重新下载。

.EXAMPLE
    pwsh -File tools\restore-deps.ps1

.EXAMPLE
    pwsh -File tools\restore-deps.ps1 -Force
#>
[CmdletBinding()]
param(
    [string]$LibsDir,
    [switch]$Force
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lib\Common.ps1')

$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
if (-not $LibsDir) { $LibsDir = Join-Path $repoRoot 'libs' }
$LibsDir = [System.IO.Path]::GetFullPath($LibsDir)
if (-not (Test-Path -LiteralPath $LibsDir)) { New-Item -ItemType Directory -Force -Path $LibsDir | Out-Null }

# Windows PowerShell 5.1 默认不一定开 TLS 1.2，Maven Central 只收 TLS 1.2+
try {
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
} catch { }

Add-Type -AssemblyName System.IO.Compression.FileSystem

$deps = @(Get-ShizukuDeps)
$tmpRoot = Join-Path ([System.IO.Path]::GetTempPath()) ('fps-deps-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Force -Path $tmpRoot | Out-Null
$code = 0
try {
    foreach ($d in $deps) {
        $dst = Join-Path $LibsDir $d.JarName
        if (-not $Force -and (Test-Path -LiteralPath $dst -PathType Leaf)) {
            $have = Get-FileSha256Hex -Path $dst
            if ($have -eq $d.JarSha256) {
                Write-Host "  [跳过] $($d.JarName) 已存在且校验通过"
                continue
            }
            Write-Host "  [重下] $($d.JarName) 已存在但校验不通过" -ForegroundColor Yellow
        }
        $aar = Join-Path $tmpRoot ($d.Artifact + '.aar')
        Write-Host "  [下载] $($d.Url)"
        try {
            Invoke-WebRequest -Uri $d.Url -OutFile $aar -UseBasicParsing -TimeoutSec 60
        } catch {
            throw "下载失败：$($d.Url)（$($_.Exception.Message)）"
        }
        $aarHash = Get-FileSha256Hex -Path $aar
        if ($aarHash -ne $d.AarSha256) {
            throw "AAR 校验不通过：$($d.JarName) 期望 $($d.AarSha256)，实际 $aarHash"
        }
        $jarTmp = Join-Path $tmpRoot $d.JarName
        $zip = $null
        try {
            $zip = [IO.Compression.ZipFile]::OpenRead($aar)
            $entry = $zip.GetEntry('classes.jar')
            if (-not $entry) { throw "AAR 里没有 classes.jar：$($d.Url)" }
            [IO.Compression.ZipFileExtensions]::ExtractToFile($entry, $jarTmp, $true)
        } finally {
            if ($zip) { $zip.Dispose() }
        }
        $jarHash = Get-FileSha256Hex -Path $jarTmp
        if ($jarHash -ne $d.JarSha256) {
            throw "jar 校验不通过：$($d.JarName) 期望 $($d.JarSha256)，实际 $jarHash"
        }
        Copy-Item -LiteralPath $jarTmp -Destination $dst -Force
        Write-Host "  [完成] $($d.JarName)" -ForegroundColor Green
    }
    $st = Get-ShizukuDepStatus -LibsDir $LibsDir
    if (-not $st.Ok) {
        $msg = @()
        if ($st.Missing.Count -gt 0) { $msg += ('缺少 ' + ($st.Missing -join ', ')) }
        if ($st.BadHash.Count -gt 0) { $msg += ('哈希不符 ' + ($st.BadHash -join ', ')) }
        throw ('依赖还原后自检仍不通过：' + ($msg -join '；'))
    }
    Write-Host "Shizuku 依赖就绪：$($deps.Count) 个 jar（$LibsDir）" -ForegroundColor Green
} catch {
    Write-Host "依赖还原失败：$($_.Exception.Message)" -ForegroundColor Red
    $code = 1
} finally {
    Remove-Item -LiteralPath $tmpRoot -Recurse -Force -ErrorAction SilentlyContinue
}
exit $code