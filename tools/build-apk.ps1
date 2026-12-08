#Requires -Version 5.1
<#
.SYNOPSIS
    用纯命令行工具链构建帧率浮层的签名 APK（不需要 Gradle，也不需要 Android Studio 工程）。

.DESCRIPTION
    链路：javac -> d8 -> aapt2 link -> 注入 classes.dex -> zipalign -> apksigner
    跨平台：Windows / Linux / macOS 都能跑，CI 在 ubuntu 上用同一份脚本构建。
    首次运行会自动生成调试用 keystore（位于产物目录，已被 .gitignore 忽略）。

.PARAMETER AndroidSdk
    Android SDK 根目录。默认依次探测 ANDROID_SDK_ROOT、ANDROID_HOME、%LOCALAPPDATA%\Android\Sdk、常见路径。

.PARAMETER Jdk
    JDK 根目录（11 及以上）。默认依次探测 JAVA_HOME、PATH 中的 javac、常见安装位置。

.PARAMETER BuildTools
    指定 build-tools 版本，例如 34.0.0。默认取 SDK 中最高版本。

.PARAMETER OutDir
    产物目录，默认仓库下的 build/。

.PARAMETER KeystorePass
    调试签名口令，默认 android。仅用于本机安装调试，不要用于发布。
    给了 -KeystorePath 时，这个参数表示发布 keystore 的 storepass。

.PARAMETER Release
    发布构建：必须同时给 -KeystorePath，缺了直接报错，避免发布包退回调试签名。

.PARAMETER KeystorePath
    发布 keystore（.jks）路径。给了就按发布签名处理，不必再加 -Release。

.PARAMETER KeyAlias
    发布 keystore 里的别名，默认 fps。

.PARAMETER KeyPass
    发布 keystore 的 keypass。不填则与 -KeystorePass 相同（keytool 默认行为）。

.EXAMPLE
    pwsh -File tools\build-apk.ps1

.EXAMPLE
    pwsh -File tools/build-apk.ps1 -BuildTools 34.0.0 -OutDir /tmp/out

.EXAMPLE
    pwsh -File tools\build-apk.ps1 -Release -KeystorePath D:\keys\fps-overlay.jks -KeystorePass ***
#>
[CmdletBinding()]
param(
    [string]$AndroidSdk,
    [string]$Jdk,
    [string]$BuildTools,
    [string]$OutDir,
    [string]$KeystorePass,
    [switch]$Release,
    [string]$KeystorePath,
    [string]$KeyAlias = 'fps',
    [string]$KeyPass
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lib\Common.ps1')

$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$appDir   = Join-Path $repoRoot 'app'
if (-not $OutDir) { $OutDir = Join-Path $repoRoot 'build' }
$OutDir   = [System.IO.Path]::GetFullPath($OutDir)

function Write-Step([string]$msg) { Write-Host "[build] $msg" -ForegroundColor Cyan }

# 先定签名：-Release 缺 keystore 这类配置错误要立刻报，不要等工具链探测完
$keystore = Join-Path $OutDir 'debug.jks'
$debugPass = 'android'
if ($KeystorePass) { $debugPass = $KeystorePass }
$sign = Resolve-SigningConfig -Release:$Release -KeystorePath $KeystorePath -KeystorePass $KeystorePass `
    -KeyPass $KeyPass -KeyAlias $KeyAlias -DebugKeystorePath $keystore -DebugPass $debugPass

$sdk        = Get-AndroidSdkRoot -Given $AndroidSdk
$jdkDir     = Get-JdkRoot -Given $Jdk
$btDir      = Get-BuildToolsDir -SdkRoot $sdk -Version $BuildTools
$androidJar = Get-AndroidJarPath -SdkRoot $sdk -PreferApi 34

Write-Step "SDK        : $sdk"
Write-Step "build-tools: $(Split-Path $btDir -Leaf)"
Write-Step "JDK        : $jdkDir"

# d8 / apksigner 需要 java，把目标 JDK 放到 PATH 最前面
$env:PATH = (Join-Path $jdkDir 'bin') + [System.IO.Path]::PathSeparator + $env:PATH
$env:JAVA_HOME = $jdkDir

$bin = Join-Path $jdkDir 'bin'
$javacName = if ($script:IsWindowsHost) { 'javac.exe' } else { 'javac' }
$keytoolName = if ($script:IsWindowsHost) { 'keytool.exe' } else { 'keytool' }
$javac     = Join-Path $bin $javacName
$keytool   = Join-Path $bin $keytoolName
$aapt2     = Find-AndroidTool -Dir $btDir -Name 'aapt2'
$d8        = Find-AndroidTool -Dir $btDir -Name 'd8'
$zipalign  = Find-AndroidTool -Dir $btDir -Name 'zipalign'
$apksigner = Find-AndroidTool -Dir $btDir -Name 'apksigner'

$missing = @()
foreach ($pair in @(@('javac', $javac), @('keytool', $keytool), @('aapt2', $aapt2),
                    @('d8', $d8), @('zipalign', $zipalign), @('apksigner', $apksigner))) {
    if (-not $pair[1] -or -not (Test-Path -LiteralPath $pair[1])) { $missing += $pair[0] }
}
if ($missing.Count -gt 0) { throw "缺少工具: $($missing -join ', ')（检查 build-tools 与 JDK 是否完整）" }

New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
$classesDir = Join-Path $OutDir 'classes'
$dexDir     = Join-Path $OutDir 'dex'
$unsigned   = Join-Path $OutDir 'unsigned.apk'
$aligned    = Join-Path $OutDir 'aligned.apk'
$finalApk   = Join-Path $OutDir 'app.apk'
$manifest   = Join-Path $appDir 'AndroidManifest.xml'

Write-Step "签名模式 : $($sign.Mode) ($($sign.Keystore))"

foreach ($p in @($classesDir, $dexDir)) {
    if (Test-Path -LiteralPath $p) { Remove-Item -LiteralPath $p -Recurse -Force }
    New-Item -ItemType Directory -Force -Path $p | Out-Null
}
foreach ($f in @($unsigned, $aligned, $finalApk)) {
    if (Test-Path -LiteralPath $f) { Remove-Item -LiteralPath $f -Force }
}

# 1. javac
Write-Step 'javac 编译 Java 源码'
$sources = @(Get-ChildItem -LiteralPath (Join-Path $appDir 'src') -Recurse -Filter *.java |
             ForEach-Object { $_.FullName })
if ($sources.Count -eq 0) { throw 'app/src 下没有 .java 文件' }
& $javac -nowarn -Xlint:none -encoding UTF-8 -source 8 -target 8 -bootclasspath $androidJar -d $classesDir @sources
if ($LASTEXITCODE -ne 0) { throw "javac 失败（退出码 $LASTEXITCODE）" }

# 2. d8 生成 dex（d8 不接受目录，逐个列出 .class）
Write-Step 'd8 生成 classes.dex'
$classFiles = @(Get-ChildItem -LiteralPath $classesDir -Recurse -Filter *.class | ForEach-Object { $_.FullName })
& $d8 --release --min-api 26 --lib $androidJar --output $dexDir @classFiles
if ($LASTEXITCODE -ne 0) { throw "d8 失败（退出码 $LASTEXITCODE）" }
$dex = Join-Path $dexDir 'classes.dex'
if (-not (Test-Path -LiteralPath $dex)) { throw 'd8 没有产出 classes.dex' }

# 3. aapt2 link 只打清单（本项目无 res/assets）
Write-Step 'aapt2 打包清单'
& $aapt2 link -o $unsigned --manifest $manifest -I $androidJar
if ($LASTEXITCODE -ne 0) { throw "aapt2 link 失败（退出码 $LASTEXITCODE）" }

# 4. 把 classes.dex 塞进 apk（aapt2 不会自动带 dex）
Write-Step '注入 classes.dex'
Add-Type -AssemblyName System.IO.Compression.FileSystem
$zip = [System.IO.Compression.ZipFile]::Open($unsigned, [System.IO.Compression.ZipArchiveMode]::Update)
try {
    $existing = $zip.GetEntry('classes.dex')
    if ($existing) { $existing.Delete() }
    [void][System.IO.Compression.ZipFileExtensions]::CreateEntryFromFile(
        $zip, $dex, 'classes.dex', [System.IO.Compression.CompressionLevel]::Optimal)
} finally {
    $zip.Dispose()
}

# 5. zipalign
Write-Step 'zipalign 对齐'
& $zipalign -f -p 4 $unsigned $aligned
if ($LASTEXITCODE -ne 0) { throw "zipalign 失败（退出码 $LASTEXITCODE）" }

# 6. 签名（调试模式下首次生成 keystore；发布模式用给定的固定 keystore）
if ($sign.Mode -eq 'debug' -and -not (Test-Path -LiteralPath $sign.Keystore)) {
    Write-Step "生成调试 keystore（$($sign.Keystore)，口令来自 -KeystorePass）"
    & $keytool -genkeypair -keystore $sign.Keystore -storepass $sign.StorePass -keypass $sign.KeyPass `
        -alias $sign.Alias -keyalg RSA -keysize 2048 -validity 10000 `
        -dname 'CN=FPS Overlay Debug, O=Debug, C=CN'
    if ($LASTEXITCODE -ne 0) { throw 'keytool 生成 keystore 失败' }
}

Write-Step "apksigner 签名（$($sign.Mode)）"
& $apksigner sign --ks $sign.Keystore --ks-key-alias $sign.Alias `
    --ks-pass "pass:$($sign.StorePass)" --key-pass "pass:$($sign.KeyPass)" `
    --out $finalApk $aligned
if ($LASTEXITCODE -ne 0) { throw "apksigner 签名失败（退出码 $LASTEXITCODE）" }

Write-Step '校验签名'
$certOut = (& $apksigner verify --print-certs $finalApk 2>&1 | Out-String)
if ($LASTEXITCODE -ne 0) { throw '签名校验未通过' }
$certOut.Trim() -split "`r?`n" | Where-Object { $_ -match 'SHA-256|DN:' } | ForEach-Object { Write-Host "  $($_.Trim())" }

if ($sign.Mode -eq 'debug') {
    Write-Host '  [注意] 这是调试签名，只能本机自用；发布请加 -Release -KeystorePath <jks>。' -ForegroundColor Yellow
}

$sizeKb = [math]::Round((Get-Item -LiteralPath $finalApk).Length / 1KB, 1)
Write-Host ''
Write-Host "构建完成: $finalApk ($sizeKb KB)" -ForegroundColor Green
Write-Host "安装: adb install -r `"$finalApk`"" -ForegroundColor Green
