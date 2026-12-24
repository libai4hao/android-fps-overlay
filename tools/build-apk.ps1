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
    给了 -KeystorePath 时，这个参数表示发布 keystore 的 storepass；不填则依次取
    环境变量 FPS_KEYSTORE_PASS、keystore 旁的 <keystore>.pass（首行），
    这样本地打发布包不必把口令写进命令行（见 docs/build.md）。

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
    pwsh -File tools\build-apk.ps1 -Release -KeystorePath D:\keys\android-fps-overlay\fps-overlay.jks
    # 口令经环境变量 FPS_KEYSTORE_PASS 或同名 sidecar <keystore>.pass 提供，不写在命令行上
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

# 0. 第三方依赖自检：先于签名配置 / 工具链 / javac。归档包或残缺的检出可能不带 libs/*.jar，
#    没有它们 javac 会报几十条"找不到符号 Shizuku"，看不出是少了还原步骤。
#    缺了或 SHA-256 不符就立刻停下并提示 tools/restore-deps.ps1（1.8.2 外审复核）。
$libsDir = Join-Path $repoRoot 'libs'
$depStatus = Get-ShizukuDepStatus -LibsDir $libsDir
if (-not $depStatus.Ok) {
    $why = @()
    if ($depStatus.Missing.Count -gt 0) { $why += ('缺少 ' + ($depStatus.Missing -join ', ')) }
    if ($depStatus.BadHash.Count -gt 0) { $why += ('哈希不符 ' + ($depStatus.BadHash -join ', ')) }
    throw ("第三方依赖不完整（$($why -join '；')）。请先运行：pwsh -File tools/restore-deps.ps1" +
        "（缺 libs/*.jar 的源码包 / 归档包需要它按 libs/README.md 的 SHA-256 还原）")
}

# 先定签名：-Release 缺 keystore 这类配置错误要立刻报，不要等工具链探测完
# 调试 keystore 固定放 build\ 下，**不跟 -OutDir 走**：keytool 每次生成的证书序列号与有效期都是新的，
# 换输出目录就换 keystore，等于换了一把钥匙，产物 sha 必然不同（这正是换目录重建对不上的原因之一）。
$keystore = Join-Path (Join-Path $repoRoot 'build') 'debug.jks'
$debugPass = 'android'
if ($KeystorePass) { $debugPass = $KeystorePass }
$sign = Resolve-SigningConfig -Release:$Release -KeystorePath $KeystorePath -KeystorePass $KeystorePass `
    -KeyPass $KeyPass -KeyAlias $KeyAlias -DebugKeystorePath $keystore -DebugPass $debugPass

if ($sign.Mode -eq 'debug') {
    # 本机调构建用调试签名没问题，但要装到"已装发布包"的手机上时会被签名检查拒掉，
    # 只能卸载重装（pos.txt 等数据一起清）。提醒一句，并指向能保数据的装包脚本。
    Write-Step '签名：调试签名（无法覆盖已装的发布包；要装到手机上请用 tools\install-apk.ps1，换签名时会备份并恢复 files/）'
} else {
    Write-Step "签名：发布 keystore $(Split-Path $sign.Keystore -Leaf)"
}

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

# 0. 第三方纯字节码依赖（libs/*.jar）
#    Shizuku 的 api/provider/aidl/shared 在 Maven 上只有 AAR，这里放的是从 AAR 里取出的
#    classes.jar（来源、版本与 sha256 见 libs/README.md）。javac 与 d8 都直接吃 jar，
#    不需要 Gradle，也不需要 androidx（这几个 jar 不引用 androidx 的任何类）。
#    开头已用 Get-ShizukuDepStatus 核对齐全且哈希一致，这里只负责收集。
$libJars = @(Get-ChildItem -LiteralPath $libsDir -Filter *.jar | Sort-Object Name | ForEach-Object { $_.FullName })
Write-Step "第三方 jar: $($libJars.Count) 个（libs/，SHA-256 已核对）"

# 1. javac
Write-Step 'javac 编译 Java 源码'
$sources = @(Get-ChildItem -LiteralPath (Join-Path $appDir 'src') -Recurse -Filter *.java |
             ForEach-Object { $_.FullName })
if ($sources.Count -eq 0) { throw 'app/src 下没有 .java 文件' }
$javacArgs = @('-nowarn', '-Xlint:none', '-encoding', 'UTF-8', '-source', '8', '-target', '8',
               '-bootclasspath', $androidJar, '-d', $classesDir)
if ($libJars.Count -gt 0) {
    $javacArgs += @('-cp', ($libJars -join [System.IO.Path]::PathSeparator))
}
& $javac @javacArgs @sources
if ($LASTEXITCODE -ne 0) { throw "javac 失败（退出码 $LASTEXITCODE）" }

# 2. d8 生成 dex（d8 不接受目录，只吃 .class / jar；libs 的 jar 一并作为程序输入，
#    否则用到的 Shizuku 类不会进 dex，装机后 NoClassDefFoundError）
#    输入清单走 @argfile：122 个 .class 全铺在命令行上约 13KB，加上 jar 与选项就超过
#    Windows cmd 的 8191 上限，build-tools 36 的 d8.bat 会直接报 "The command line is too long."
#    （34 的 d8.bat 恰好卡在线上）。argfile 里一行一个路径，**不能加引号**——d8 不剥引号，
#    会把 " 当成路径的一部分（InvalidPathException）。所以要求构建路径里没有空格。
Write-Step 'd8 生成 classes.dex'
$classFiles = @(Get-ChildItem -LiteralPath $classesDir -Recurse -Filter *.class | ForEach-Object { $_.FullName })
$argLines = @($classFiles) + @($libJars)
$spaced = @($argLines | Where-Object { $_ -match '\s' })
if ($spaced.Count -gt 0) { throw "d8 的 @argfile 不支持带空格的路径：$($spaced[0])" }
$argFile = Join-Path $dexDir 'd8-inputs.txt'
[System.IO.File]::WriteAllLines($argFile, $argLines, (New-Object System.Text.UTF8Encoding($false)))
& $d8 --release --min-api 26 --lib $androidJar --output $dexDir "@$argFile"
if ($LASTEXITCODE -ne 0) { throw "d8 失败（退出码 $LASTEXITCODE）" }
$dex = Join-Path $dexDir 'classes.dex'
if (-not (Test-Path -LiteralPath $dex)) { throw 'd8 没有产出 classes.dex' }

# 3. aapt2：res/ 有东西就先 compile 成 res.zip，再连同清单一起 link。
#    资源目前只有图标（mipmap-*/ 的 legacy PNG + mipmap-anydpi-v26 的自适应图）；
#    没有 res/ 时退化成"只打清单"，与旧版行为一致。
$resDir  = Join-Path $appDir 'res'
$resZip  = Join-Path $OutDir 'res.zip'
if (Test-Path -LiteralPath $resZip) { Remove-Item -LiteralPath $resZip -Force }
$linkArgs = @('link', '-o', $unsigned, '--manifest', $manifest, '-I', $androidJar)

# assets/：设备端脚本随包发出，供 App 用 Shizuku 免电脑部署（见 app/src/.../ShizukuBridge.java）。
# 源文件仍然是 scripts/ 一份，构建时复制到 build/assets/ —— 不在仓库里留第二份副本，
# 否则两边漂开时"手机跑的是哪一版脚本"就说不清了。没有 scripts/ 时退化为不带 assets。
#
# 刻意**平铺在 assets 根下**，不建 scripts/ 子目录：Windows 版 aapt2 用反斜杠拼子目录路径，
# 打出来的条目名是 `assets/scripts\fpsd.sh`，AssetManager 按 "scripts/fpsd.sh" 打不开
# （Linux/CI 上又是正斜杠，两边包内容不一致）。平铺之后没有分隔符可拼，两个平台产物同名。
$assetsDir = Join-Path $OutDir 'assets'
if (Test-Path -LiteralPath $assetsDir) { Remove-Item -LiteralPath $assetsDir -Recurse -Force }
$scriptsDir = Join-Path $repoRoot 'scripts'
if (Test-Path -LiteralPath $scriptsDir) {
    $assetFiles = @(Get-ChildItem -LiteralPath $scriptsDir -File | Where-Object { $_.Extension -in @('.sh', '.awk') })
    if ($assetFiles.Count -gt 0) {
        New-Item -ItemType Directory -Force -Path $assetsDir | Out-Null
        $assetFiles | ForEach-Object { Copy-Item -LiteralPath $_.FullName -Destination (Join-Path $assetsDir $_.Name) -Force }
        Write-Step "打包 scripts/ 到 assets（$($assetFiles.Count) 个文件）"
        $linkArgs += @('-A', $assetsDir)
    }
}
if (Test-Path -LiteralPath $resDir) {
    Write-Step 'aapt2 编译资源（res/）'
    & $aapt2 compile --dir $resDir -o $resZip
    if ($LASTEXITCODE -ne 0) { throw "aapt2 compile 失败（退出码 $LASTEXITCODE）" }
    $linkArgs += $resZip
}
Write-Step 'aapt2 打包清单与资源'
& $aapt2 @linkArgs
if ($LASTEXITCODE -ne 0) { throw "aapt2 link 失败（退出码 $LASTEXITCODE）" }

# 4. 把 classes.dex 塞进 apk（aapt2 不会自动带 dex）
Write-Step '注入 classes.dex'
Add-Type -AssemblyName System.IO.Compression.FileSystem
$zip = [System.IO.Compression.ZipFile]::Open($unsigned, [System.IO.Compression.ZipArchiveMode]::Update)
try {
    $existing = $zip.GetEntry('classes.dex')
    if ($existing) { $existing.Delete() }
    # 可复现的两处讲究：
    #   1) 时间戳固定成 zip 纪元（aapt2 产的两个条目就是这个值），否则每次构建都带当前时间；
    #   2) 不压缩（stored）。.NET 的 deflate 在 Windows 与 Linux 上不是同一份实现，
    #      压缩过的字节换个平台就对不上；stored 的字节只取决于 dex 本身。代价是体积多约 7.5KB。
    $e = [System.IO.Compression.ZipFileExtensions]::CreateEntryFromFile(
        $zip, $dex, 'classes.dex', [System.IO.Compression.CompressionLevel]::NoCompression)
    $e.LastWriteTime = [DateTimeOffset]::new(1980, 1, 1, 0, 0, 0, [TimeSpan]::Zero)
} finally {
    $zip.Dispose()
}

# 5. zipalign
Write-Step 'zipalign 对齐'
& $zipalign -f -p 4 $unsigned $aligned
if ($LASTEXITCODE -ne 0) { throw "zipalign 失败（退出码 $LASTEXITCODE）" }

# 6. 签名（调试模式下首次生成 keystore；发布模式用给定的固定 keystore）
# 口令不走命令行：`--ks-pass "pass:..."` 会把明文留在进程 argv 里，本机任何进程都能从
# 进程列表/WMI 的 CommandLine 读到它，构建日志里一抄也是明文。keytool 与 apksigner
# 都支持 `env:NAME` 修饰符，改成从本进程的环境变量取，签完立刻删掉。
$env:AFO_KS_PASS = $sign.StorePass
$env:AFO_KEY_PASS = $sign.KeyPass
try {
    if ($sign.Mode -eq 'debug' -and -not (Test-Path -LiteralPath $sign.Keystore)) {
        # keystore 固定在 <repo>\build 下，而 -OutDir 可以指到别处：那种情况下 build\ 还不存在，
        # keytool 不会自己建目录，直接 java.io.FileNotFoundException。先补上，别让干净检出 +
        # -OutDir 的组合撞在这里。
        $ksDir = Split-Path -Parent $sign.Keystore
        if ($ksDir -and -not (Test-Path -LiteralPath $ksDir)) {
            New-Item -ItemType Directory -Force -Path $ksDir | Out-Null
        }
        Write-Step "生成调试 keystore（$($sign.Keystore)，口令来自 -KeystorePass）"
        & $keytool -genkeypair -keystore $sign.Keystore -storepass:env AFO_KS_PASS -keypass:env AFO_KEY_PASS `
            -alias $sign.Alias -keyalg RSA -keysize 2048 -validity 10000 `
            -dname 'CN=FPS Overlay Debug, O=Debug, C=CN'
        if ($LASTEXITCODE -ne 0) { throw 'keytool 生成 keystore 失败' }
    }

    Write-Step "apksigner 签名（$($sign.Mode)）"
    # 只签 v2（minSdk 26，Android 7 起就支持），刻意不开 v1：v1 会在 META-INF 里写 PKCS#7，
    # 里面带 signingTime，同一份输入每次签名都不一样——这正是之前"同 tag 同提交重建 sha 不同"的主因。
    # 关掉 v1 之后签名只受 v2 签名块影响（RSA PKCS#1 v1.5 是确定性的），配合上面的固定时间戳即可复现。
    & $apksigner sign --ks $sign.Keystore --ks-key-alias $sign.Alias `
        --ks-pass env:AFO_KS_PASS --key-pass env:AFO_KEY_PASS `
        --v1-signing-enabled false `
        --out $finalApk $aligned
    if ($LASTEXITCODE -ne 0) { throw "apksigner 签名失败（退出码 $LASTEXITCODE）" }
} finally {
    Remove-Item Env:\AFO_KS_PASS, Env:\AFO_KEY_PASS -ErrorAction SilentlyContinue
}

Write-Step '校验签名'
$certOut = (& $apksigner verify --print-certs $finalApk 2>&1 | Out-String)
if ($LASTEXITCODE -ne 0) { throw '签名校验未通过' }
$certOut.Trim() -split "`r?`n" | Where-Object { $_ -match 'SHA-256|DN:' } | ForEach-Object { Write-Host "  $($_.Trim())" }

if ($sign.Mode -eq 'debug') {
    Write-Host '  [注意] 这是调试签名，只能本机自用；发布请加 -Release -KeystorePath <jks>。' -ForegroundColor Yellow
}

$sizeKb = [math]::Round((Get-Item -LiteralPath $finalApk).Length / 1KB, 1)
# 把 sha256 打出来：同输入重建应当完全一致，比对时不用再手工算
$sha256 = (Get-FileHash -LiteralPath $finalApk -Algorithm SHA256).Hash.ToLower()
Write-Host ''
Write-Host "构建完成: $finalApk ($sizeKb KB)" -ForegroundColor Green
Write-Host "sha256  : $sha256"
# 装包别直接 adb install：脚本要带 --no-incremental（Android 17 上卸载后增量装会挂），
# 换签名时还要先备份 files/ 再卸载。统一走 install-apk.ps1 一条命令。
Write-Host "安装: pwsh -File tools\install-apk.ps1 `"$finalApk`"" -ForegroundColor Green
