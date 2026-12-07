#Requires -Version 5.1
<#
.SYNOPSIS
    用纯命令行工具链构建帧率浮层的签名 APK（不需要 Gradle，也不需要 Android Studio 工程）。

.DESCRIPTION
    链路：javac -> d8 -> aapt2 link -> 注入 classes.dex -> zipalign -> apksigner
    首次运行会自动生成调试用 keystore（位于 build 目录，已被 .gitignore 忽略）。

.PARAMETER AndroidSdk
    Android SDK 根目录。默认依次探测 ANDROID_SDK_ROOT、ANDROID_HOME、%LOCALAPPDATA%\Android\Sdk。

.PARAMETER Jdk
    JDK 根目录（11 及以上）。默认依次探测 JAVA_HOME、PATH 中的 javac、常见安装位置。

.PARAMETER BuildTools
    指定 build-tools 版本，例如 34.0.0。默认取 SDK 中最高版本。

.PARAMETER OutDir
    产物目录，默认仓库下的 build/。

.PARAMETER KeystorePass
    调试签名口令，默认 android。仅用于本机安装调试，不要用于发布。

.EXAMPLE
    pwsh -File tools\build-apk.ps1

.EXAMPLE
    pwsh -File tools\build-apk.ps1 -BuildTools 34.0.0 -OutDir D:\out
#>
[CmdletBinding()]
param(
    [string]$AndroidSdk,
    [string]$Jdk,
    [string]$BuildTools,
    [string]$OutDir,
    [string]$KeystorePass = 'android'
)

$ErrorActionPreference = 'Stop'

$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$appDir   = Join-Path $repoRoot 'app'
if (-not $OutDir) { $OutDir = Join-Path $repoRoot 'build' }
$OutDir   = [System.IO.Path]::GetFullPath($OutDir)

function Write-Step([string]$msg) { Write-Host "[build] $msg" -ForegroundColor Cyan }

function Resolve-AndroidSdk([string]$given) {
    if ($given) {
        if (-not (Test-Path -LiteralPath $given)) { throw "指定的 SDK 目录不存在: $given" }
        return (Resolve-Path -LiteralPath $given).Path
    }
    $candidates = @()
    if ($env:ANDROID_SDK_ROOT) { $candidates += $env:ANDROID_SDK_ROOT }
    if ($env:ANDROID_HOME)     { $candidates += $env:ANDROID_HOME }
    if ($env:LOCALAPPDATA)     { $candidates += (Join-Path $env:LOCALAPPDATA 'Android\Sdk') }
    $candidates += 'C:\Android\Sdk'
    foreach ($c in $candidates) {
        if ($c -and (Test-Path -LiteralPath (Join-Path $c 'build-tools'))) { return (Resolve-Path -LiteralPath $c).Path }
    }
    throw "找不到 Android SDK，请用 -AndroidSdk 指定，或设置环境变量 ANDROID_SDK_ROOT。"
}

function Resolve-Jdk([string]$given) {
    if ($given) {
        if (-not (Test-Path -LiteralPath (Join-Path $given 'bin\javac.exe'))) { throw "指定的 JDK 目录无效: $given" }
        return (Resolve-Path -LiteralPath $given).Path
    }
    if ($env:JAVA_HOME -and (Test-Path -LiteralPath (Join-Path $env:JAVA_HOME 'bin\javac.exe'))) {
        return (Resolve-Path -LiteralPath $env:JAVA_HOME).Path
    }
    $javac = Get-Command javac.exe -ErrorAction SilentlyContinue
    if ($javac) { return (Split-Path (Split-Path $javac.Source -Parent) -Parent) }
    $roots = @('C:\Program Files\Java', 'C:\Program Files\Eclipse Adoptium', 'C:\Program Files\Microsoft')
    foreach ($r in $roots) {
        if (-not (Test-Path -LiteralPath $r)) { continue }
        $hit = Get-ChildItem -LiteralPath $r -Directory -ErrorAction SilentlyContinue |
               Where-Object { Test-Path -LiteralPath (Join-Path $_.FullName 'bin\javac.exe') } |
               Sort-Object Name -Descending | Select-Object -First 1
        if ($hit) { return $hit.FullName }
    }
    throw "找不到 JDK（需要 11+），请用 -Jdk 指定，或设置 JAVA_HOME。"
}

function Pick-BuildTools([string]$sdk, [string]$version) {
    $root = Join-Path $sdk 'build-tools'
    if ($version) {
        $p = Join-Path $root $version
        if (-not (Test-Path -LiteralPath (Join-Path $p 'aapt2.exe'))) { throw "build-tools $version 不存在或不完整: $p" }
        return $p
    }
    $dirs = Get-ChildItem -LiteralPath $root -Directory -ErrorAction SilentlyContinue |
            Where-Object { Test-Path -LiteralPath (Join-Path $_.FullName 'aapt2.exe') }
    if (-not $dirs) { throw "SDK 里没有任何 build-tools，请用 sdkmanager 安装 build-tools;34.0.0" }
    $sorted = $dirs | Sort-Object { try { [version]($_.Name -replace '[^\d\.].*$','') } catch { [version]'0.0.0' } }
    return $sorted[-1].FullName
}

function Pick-AndroidJar([string]$sdk, [int]$preferApi = 34) {
    $platforms = Join-Path $sdk 'platforms'
    $pref = Join-Path $platforms "android-$preferApi\android.jar"
    if (Test-Path -LiteralPath $pref) { return $pref }
    $dirs = Get-ChildItem -LiteralPath $platforms -Directory -ErrorAction SilentlyContinue |
            Where-Object { Test-Path -LiteralPath (Join-Path $_.FullName 'android.jar') }
    if (-not $dirs) { throw "SDK 里没有 platform（android.jar），请安装 platforms;android-34" }
    return (Join-Path ($dirs | Sort-Object Name)[-1].FullName 'android.jar')
}

$sdk        = Resolve-AndroidSdk $AndroidSdk
$jdkDir     = Resolve-Jdk $Jdk
$btDir      = Pick-BuildTools $sdk $BuildTools
$androidJar = Pick-AndroidJar $sdk 34

Write-Step "SDK        : $sdk"
Write-Step "build-tools: $(Split-Path $btDir -Leaf)"
Write-Step "JDK        : $jdkDir"

# d8 / apksigner 依赖 java，把目标 JDK 放到 PATH 最前面
$env:PATH = (Join-Path $jdkDir 'bin') + ';' + $env:PATH
$env:JAVA_HOME = $jdkDir

$javac     = Join-Path $jdkDir 'bin\javac.exe'
$keytool   = Join-Path $jdkDir 'bin\keytool.exe'
$aapt2     = Join-Path $btDir 'aapt2.exe'
$d8        = Join-Path $btDir 'd8.bat'
$zipalign  = Join-Path $btDir 'zipalign.exe'
$apksigner = Join-Path $btDir 'apksigner.bat'

foreach ($t in @($javac, $keytool, $aapt2, $d8, $zipalign, $apksigner)) {
    if (-not (Test-Path -LiteralPath $t)) { throw "缺少工具: $t" }
}

New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
$classesDir = Join-Path $OutDir 'classes'
$dexDir     = Join-Path $OutDir 'dex'
$unsigned   = Join-Path $OutDir 'unsigned.apk'
$aligned    = Join-Path $OutDir 'aligned.apk'
$finalApk   = Join-Path $OutDir 'app.apk'
$keystore   = Join-Path $OutDir 'debug.jks'
$manifest   = Join-Path $appDir 'AndroidManifest.xml'

foreach ($p in @($classesDir, $dexDir)) {
    if (Test-Path -LiteralPath $p) { Remove-Item -LiteralPath $p -Recurse -Force }
    New-Item -ItemType Directory -Force -Path $p | Out-Null
}
foreach ($f in @($unsigned, $aligned, $finalApk)) {
    if (Test-Path -LiteralPath $f) { Remove-Item -LiteralPath $f -Force }
}

# 1. javac
Write-Step 'javac 编译 Java 源码'
$sources = Get-ChildItem -LiteralPath (Join-Path $appDir 'src') -Recurse -Filter *.java | ForEach-Object { $_.FullName }
if (-not $sources) { throw "app/src 下没有 .java 文件" }
& $javac -nowarn -Xlint:none -encoding UTF-8 -source 8 -target 8 -bootclasspath $androidJar -d $classesDir @sources
if ($LASTEXITCODE -ne 0) { throw "javac 失败（退出码 $LASTEXITCODE）" }

# 2. d8 生成 dex（d8 不接受目录，逐个列出 .class）
Write-Step 'd8 生成 classes.dex'
$classFiles = Get-ChildItem -LiteralPath $classesDir -Recurse -Filter *.class | ForEach-Object { $_.FullName }
& $d8 --release --min-api 26 --lib $androidJar --output $dexDir @classFiles
if ($LASTEXITCODE -ne 0) { throw "d8 失败（退出码 $LASTEXITCODE）" }
$dex = Join-Path $dexDir 'classes.dex'
if (-not (Test-Path -LiteralPath $dex)) { throw "d8 没有产出 classes.dex" }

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

# 6. 签名（首次生成调试 keystore）
if (-not (Test-Path -LiteralPath $keystore)) {
    Write-Step '生成调试 keystore（build/debug.jks，口令来自 -KeystorePass）'
    & $keytool -genkeypair -keystore $keystore -storepass $KeystorePass -keypass $KeystorePass `
        -alias fps -keyalg RSA -keysize 2048 -validity 10000 `
        -dname 'CN=FPS Overlay Debug, O=Debug, C=CN'
    if ($LASTEXITCODE -ne 0) { throw "keytool 生成 keystore 失败" }
}

Write-Step 'apksigner 签名'
& $apksigner sign --ks $keystore --ks-key-alias fps `
    --ks-pass "pass:$KeystorePass" --key-pass "pass:$KeystorePass" `
    --out $finalApk $aligned
if ($LASTEXITCODE -ne 0) { throw "apksigner 签名失败（退出码 $LASTEXITCODE）" }

Write-Step '校验签名'
& $apksigner verify --print-certs $finalApk
if ($LASTEXITCODE -ne 0) { throw "签名校验未通过" }

$sizeKb = [math]::Round((Get-Item -LiteralPath $finalApk).Length / 1KB, 1)
Write-Host ""
Write-Host "构建完成: $finalApk ($sizeKb KB)" -ForegroundColor Green
Write-Host "安装: adb install -r `"$finalApk`"" -ForegroundColor Green
