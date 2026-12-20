#Requires -Version 5.1
<#
.SYNOPSIS
    构建环境：Android SDK / build-tools / android.jar / JDK 定位与版本解析（1.8.5 从 Common.ps1 拆出）。
#>#

function Get-AndroidSdkCandidateRoots {
    <#
    .SYNOPSIS SDK 候选根目录：ANDROID_SDK_ROOT > ANDROID_HOME > LOCALAPPDATA > 常见安装位置。
    .PARAMETER SearchRoots 额外搜索根，插在环境变量根与常见安装位置之间。
    #>
    [CmdletBinding()]
    param([string[]]$SearchRoots = @())

    $roots = @()
    if ($env:ANDROID_SDK_ROOT) { $roots += $env:ANDROID_SDK_ROOT }
    if ($env:ANDROID_HOME) { $roots += $env:ANDROID_HOME }
    if ($env:LOCALAPPDATA) { $roots += (Join-Path $env:LOCALAPPDATA 'Android\Sdk') }
    $roots += $SearchRoots
    $roots += @('/usr/local/lib/android/sdk', '/opt/android-sdk', 'C:\Android\Sdk')
    return $roots
}

function Get-AndroidSdkRoot {
    <#
    .SYNOPSIS 定位 Android SDK 根目录：参数 > ANDROID_SDK_ROOT > ANDROID_HOME > 常见安装位置。
    #>
    [CmdletBinding()]
    param([string]$Given)

    if ($Given) {
        if (-not (Test-Path -LiteralPath $Given)) { throw "指定的 SDK 目录不存在: $Given" }
        if (-not (Test-Path -LiteralPath (Join-Path $Given 'build-tools'))) {
            throw "目录里没有 build-tools，不像是 Android SDK: $Given"
        }
        return (Resolve-Path -LiteralPath $Given).Path
    }
    foreach ($c in (Get-AndroidSdkCandidateRoots)) {
        if ($c -and (Test-Path -LiteralPath (Join-Path $c 'build-tools'))) {
            return (Resolve-Path -LiteralPath $c).Path
        }
    }
    throw '找不到 Android SDK，请用 -AndroidSdk 指定，或设置环境变量 ANDROID_SDK_ROOT。'
}

function Get-BuildToolsDir {
    <#
    .SYNOPSIS 返回 build-tools 目录：指定版本 > SDK 内最高版本。
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$SdkRoot,
        [string]$Version
    )

    $root = Join-Path $SdkRoot 'build-tools'
    if ($Version) {
        $p = Join-Path $root $Version
        if (-not (Test-Path -LiteralPath $p)) { throw "build-tools $Version 不存在: $p" }
        return $p
    }
    $dirs = @(Get-ChildItem -LiteralPath $root -Directory -ErrorAction SilentlyContinue)
    if ($dirs.Count -eq 0) { throw 'SDK 里没有任何 build-tools，请用 sdkmanager 安装 build-tools;34.0.0' }

    # 版本号排序：34.0.0 > 33.0.2 > 30.0.3；带预览后缀的排在同版本正式版之前
    $sorted = $dirs | Sort-Object -Property @{
        Expression = {
            $v = $_.Name -replace '[^0-9.].*$', ''
            try { [version]$v } catch { [version]'0.0.0' }
        }
    }
    return $sorted[-1].FullName
}

function Get-AndroidJarPath {
    <#
    .SYNOPSIS 返回 android.jar：优先指定 API，否则取已安装的最高平台。
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$SdkRoot,
        [int]$PreferApi = 34
    )

    $platforms = Join-Path $SdkRoot 'platforms'
    $pref = Join-Path $platforms "android-$PreferApi\android.jar"
    if (Test-Path -LiteralPath $pref) { return $pref }

    $dirs = @(Get-ChildItem -LiteralPath $platforms -Directory -ErrorAction SilentlyContinue |
              Where-Object { Test-Path -LiteralPath (Join-Path $_.FullName 'android.jar') })
    if ($dirs.Count -eq 0) { throw 'SDK 里没有 platform（android.jar），请安装 platforms;android-34' }
    $pick = $dirs | Sort-Object -Property @{
        Expression = { try { [version]($_.Name -replace '[^\d.]', '') } catch { [version]'0.0.0' } }
    } | Select-Object -Last 1
    return (Join-Path $pick.FullName 'android.jar')
}

function ConvertFrom-JdkVersion {
    <#
    .SYNOPSIS 把 `javac -version` 的输出解析成主版本号。
    .DESCRIPTION 兼容 "javac 1.8.0_221"（-> 8）、"javac 17.0.21"（-> 17）、"javac 21"（-> 21）。
                 解析不出来返回 0，由调用方按"不满足"处理。
    #>
    [CmdletBinding()]
    param([string]$Text)

    if (-not $Text) { return 0 }
    $m = [regex]::Match($Text, 'javac\s+(\d+)(?:\.(\d+))?')
    if (-not $m.Success) { return 0 }
    $major = [int]$m.Groups[1].Value
    # 1.x 时代：真正的版本在第二段
    if ($major -eq 1 -and $m.Groups[2].Success) { return [int]$m.Groups[2].Value }
    return $major
}

function Get-JdkRoot {
    <#
    .SYNOPSIS 定位 JDK：参数 > JAVA_HOME > PATH 中的 javac > 常见安装位置。
    .DESCRIPTION 只接受 javac 主版本 >= 11 的 JDK；遇到 8 会跳过并继续找，
                 全部不满足时把找到的版本列进报错里，避免一路走到 d8 才炸。
    #>
    [CmdletBinding()]
    param([string]$Given)

    $javacName = if ($script:IsWindowsHost) { 'javac.exe' } else { 'javac' }
    $minMajor = 11

    $hasJavac = {
        param($dir)
        Test-Path -LiteralPath (Join-Path (Join-Path $dir 'bin') $javacName)
    }
    $versionOf = {
        param($dir)
        $out = & (Join-Path (Join-Path $dir 'bin') $javacName) -version 2>&1
        return (ConvertFrom-JdkVersion -Text ($out | Out-String))
    }

    if ($Given) {
        if (-not (& $hasJavac $Given)) {
            throw "指定的 JDK 目录无效（找不到 bin/$javacName）: $Given"
        }
        $v = & $versionOf $Given
        if ($v -lt $minMajor) { throw "指定的 JDK 版本过低（javac $v，需要 $minMajor+）: $Given" }
        return (Resolve-Path -LiteralPath $Given).Path
    }

    $candidates = @()
    if ($env:JAVA_HOME -and (& $hasJavac $env:JAVA_HOME)) { $candidates += (Resolve-Path -LiteralPath $env:JAVA_HOME).Path }
    $javac = Get-Command $javacName -ErrorAction SilentlyContinue
    if ($javac) { $candidates += (Split-Path (Split-Path $javac.Source -Parent) -Parent) }

    $roots = @('C:\Program Files\Java', 'C:\Program Files\Eclipse Adoptium',
               'C:\Program Files\Microsoft', '/usr/lib/jvm', '/Library/Java/JavaVirtualMachines')
    foreach ($r in $roots) {
        if (-not (Test-Path -LiteralPath $r)) { continue }
        $dirs = @(Get-ChildItem -LiteralPath $r -Directory -ErrorAction SilentlyContinue |
                  Where-Object { & $hasJavac $_.FullName } |
                  Sort-Object Name -Descending)
        foreach ($d in $dirs) { $candidates += $d.FullName }
    }

    $rejected = @()
    foreach ($c in ($candidates | Select-Object -Unique)) {
        $v = & $versionOf $c
        if ($v -ge $minMajor) { return $c }
        $rejected += "$c（javac $v）"
    }

    if ($rejected.Count -gt 0) {
        throw "只找到低于 $minMajor 的 JDK：$($rejected -join '；')。请装 JDK 11+ 并用 -Jdk 指定，或改 JAVA_HOME。"
    }
    throw "找不到 JDK（需要 $minMajor+），请用 -Jdk 指定，或设置 JAVA_HOME。"
}

function Find-AndroidTool {
    <#
    .SYNOPSIS 在指定目录里找命令行工具，按平台补全扩展名。
    .DESCRIPTION Windows 上是 aapt2.exe / d8.bat / apksigner.bat；Linux/macOS 上无扩展名。
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Dir,
        [Parameter(Mandatory)][string]$Name
    )

    $cands = if ($script:IsWindowsHost) { @("$Name.exe", "$Name.bat", $Name) } else { @($Name) }
    foreach ($c in $cands) {
        $p = Join-Path $Dir $c
        if (Test-Path -LiteralPath $p) { return $p }
    }
    return $null
}

