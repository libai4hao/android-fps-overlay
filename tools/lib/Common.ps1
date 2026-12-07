#Requires -Version 5.1
<#
.SYNOPSIS
    三个工具脚本共用的纯函数：设备发现、日志汇总、SDK/JDK 定位。
.DESCRIPTION
    这里只放"可被单测直接调用、不依赖真实设备"的函数；
    adb 调用与进程执行留在各脚本里，测试时用 mock 数据喂参数。
    跨平台：Windows 与 Linux/macOS 都可用（CI 在 ubuntu 上跑同一套）。
#>

$script:IsWindowsHost = [System.IO.Path]::DirectorySeparatorChar -eq '\'

function Resolve-AdbPath {
    <#
    .SYNOPSIS 返回 adb 可执行文件路径：参数 > PATH > SDK 根目录下的 platform-tools。
    #>
    [CmdletBinding()]
    param(
        [string]$Given,
        [string[]]$SearchRoots = @()
    )
    if ($Given) {
        if (-not (Test-Path -LiteralPath $Given)) { throw "指定的 adb 不存在: $Given" }
        return (Resolve-Path -LiteralPath $Given).Path
    }
    foreach ($name in @('adb.exe', 'adb')) {
        $c = Get-Command $name -ErrorAction SilentlyContinue
        if ($c) { return $c.Source }
    }
    $roots = @()
    if ($env:ANDROID_SDK_ROOT) { $roots += $env:ANDROID_SDK_ROOT }
    if ($env:ANDROID_HOME) { $roots += $env:ANDROID_HOME }
    if ($env:LOCALAPPDATA) { $roots += (Join-Path $env:LOCALAPPDATA 'Android\Sdk') }
    $roots += $SearchRoots
    $roots += @('/usr/local/lib/android/sdk', '/opt/android-sdk', 'C:\Android\Sdk')
    $adbName = if ($script:IsWindowsHost) { 'adb.exe' } else { 'adb' }
    foreach ($r in $roots) {
        if (-not $r) { continue }
        $cand = Join-Path (Join-Path $r 'platform-tools') $adbName
        if (Test-Path -LiteralPath $cand) { return $cand }
    }
    throw '找不到 adb，请安装 platform-tools 或用 -Adb 指定路径。'
}

function ConvertFrom-AdbDevices {
    <#
    .SYNOPSIS 解析 `adb devices` 输出为对象数组（Serial / State）。
    .DESCRIPTION 跳过表头、守护进程日志与空行；只认 adb 已知的几种状态。
    #>
    [CmdletBinding()]
    param([string[]]$Lines)

    $result = @()
    foreach ($line in $Lines) {
        if (-not $line) { continue }
        if ($line -match '^\s*List of devices attached') { continue }
        if ($line -match '^\s*\*') { continue }
        $m = [regex]::Match($line, '^(\S+)\s+(device|offline|unauthorized|recovery|sideload|bootloader)\s*$')
        if ($m.Success) {
            $result += [pscustomobject]@{
                Serial = $m.Groups[1].Value
                State  = $m.Groups[2].Value
            }
        }
    }
    return $result
}

function Get-AdbDeviceList {
    <#
    .SYNOPSIS 调用 adb devices 并返回解析后的设备列表。
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$AdbPath)

    $lines = & $AdbPath devices 2>$null
    return ConvertFrom-AdbDevices -Lines $lines
}

function Select-AdbDevice {
    <#
    .SYNOPSIS 从设备列表里选定一台：指定序列号 > 唯一在线设备。
    .DESCRIPTION 离线 / 未授权设备不算在线；多台在线且未指定时报错，避免误操作。
    #>
    [CmdletBinding()]
    param(
        [object[]]$Devices = @(),
        [string]$Serial
    )

    $online = @($Devices | Where-Object { $_.State -eq 'device' })
    $onlineSerials = @($online | ForEach-Object { $_.Serial })

    if ($Serial) {
        if ($onlineSerials -contains $Serial) { return $Serial }
        throw "设备 $Serial 不在线。当前在线: $($onlineSerials -join ', ')"
    }
    if ($online.Count -eq 1) { return $onlineSerials[0] }
    if ($online.Count -eq 0) {
        throw '没有在线设备。请开 USB 调试，或用 adb connect <ip:port> 连一次无线调试。'
    }
    throw "有多台设备在线（$($onlineSerials -join ', ')），请用 -Serial 指定。"
}

function ConvertFrom-FpsCsvLines {
    <#
    .SYNOPSIS 解析 fpsd.sh 写出的 CSV 行，跳过表头与非法样本。
    #>
    [CmdletBinding()]
    param([string[]]$Lines)

    $rows = @()
    foreach ($line in $Lines) {
        if (-not $line) { continue }
        if ($line -match '^\s*time,') { continue }
        $p = $line -split ','
        if ($p.Count -lt 5) { continue }
        if ($p[1] -notmatch '^\d+$') { continue }
        $rows += [pscustomobject]@{
            Time  = $p[0]
            Fps   = [int]$p[1]
            Hz    = $p[2]
            SfAvg = $p[3]
            Note  = $p[4]
        }
    }
    return $rows
}

function Get-FpsSummary {
    <#
    .SYNOPSIS 汇总帧率样本：均值/极值/高帧占比/低帧占比/最低若干条。
    .PARAMETER Rows    ConvertFrom-FpsCsvLines 的输出
    .PARAMETER Top     返回多少条低帧样本
    .PARAMETER High    高帧阈值，默认 110
    .PARAMETER Low     低帧阈值，默认 60
    #>
    [CmdletBinding()]
    param(
        [object[]]$Rows = @(),
        [int]$Top = 15,
        [int]$High = 110,
        [int]$Low = 60
    )

    $valid = @($Rows | Where-Object { $_.Fps -gt 0 })
    if ($valid.Count -eq 0) {
        return [pscustomobject]@{
            Count = 0; Average = 0; Min = 0; Max = 0
            PctHigh = 0; PctLow = 0; LowRows = @()
            ThresholdHigh = $High; ThresholdLow = $Low
        }
    }

    $fps = @($valid | ForEach-Object { $_.Fps })
    $stats = $fps | Measure-Object -Average -Minimum -Maximum
    return [pscustomobject]@{
        Count         = $fps.Count
        Average       = [math]::Round($stats.Average, 1)
        Min           = [int]$stats.Minimum
        Max           = [int]$stats.Maximum
        PctHigh       = [math]::Round(100.0 * (@($fps | Where-Object { $_ -ge $High }).Count) / $fps.Count, 1)
        PctLow        = [math]::Round(100.0 * (@($fps | Where-Object { $_ -lt $Low }).Count) / $fps.Count, 1)
        LowRows       = @($valid | Where-Object { $_.Fps -lt $Low } | Select-Object -First $Top)
        ThresholdHigh = $High
        ThresholdLow  = $Low
    }
}

# ---------------- Android SDK / JDK 定位（构建脚本用） ----------------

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
    $cands = @()
    if ($env:ANDROID_SDK_ROOT) { $cands += $env:ANDROID_SDK_ROOT }
    if ($env:ANDROID_HOME) { $cands += $env:ANDROID_HOME }
    if ($env:LOCALAPPDATA) { $cands += (Join-Path $env:LOCALAPPDATA 'Android\Sdk') }
    $cands += @('/usr/local/lib/android/sdk', '/opt/android-sdk', 'C:\Android\Sdk')
    foreach ($c in $cands) {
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

function Get-JdkRoot {
    <#
    .SYNOPSIS 定位 JDK：参数 > JAVA_HOME > PATH 中的 javac > 常见安装位置。
    #>
    [CmdletBinding()]
    param([string]$Given)

    $javacName = if ($script:IsWindowsHost) { 'javac.exe' } else { 'javac' }

    if ($Given) {
        if (-not (Test-Path -LiteralPath (Join-Path (Join-Path $Given 'bin') $javacName))) {
            throw "指定的 JDK 目录无效（找不到 bin/$javacName）: $Given"
        }
        return (Resolve-Path -LiteralPath $Given).Path
    }
    if ($env:JAVA_HOME -and (Test-Path -LiteralPath (Join-Path (Join-Path $env:JAVA_HOME 'bin') $javacName))) {
        return (Resolve-Path -LiteralPath $env:JAVA_HOME).Path
    }
    $javac = Get-Command $javacName -ErrorAction SilentlyContinue
    if ($javac) { return (Split-Path (Split-Path $javac.Source -Parent) -Parent) }

    $roots = @('C:\Program Files\Java', 'C:\Program Files\Eclipse Adoptium',
               'C:\Program Files\Microsoft', '/usr/lib/jvm', '/Library/Java/JavaVirtualMachines')
    foreach ($r in $roots) {
        if (-not (Test-Path -LiteralPath $r)) { continue }
        $hit = Get-ChildItem -LiteralPath $r -Directory -ErrorAction SilentlyContinue |
               Where-Object { Test-Path -LiteralPath (Join-Path (Join-Path $_.FullName 'bin') $javacName) } |
               Sort-Object Name -Descending | Select-Object -First 1
        if ($hit) { return $hit.FullName }
    }
    throw '找不到 JDK（需要 11+），请用 -Jdk 指定，或设置 JAVA_HOME。'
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

    $cands = if ($script:IsWindowsHost) { @("$Name.exe", "$Name.bat", $Name) } else { @($Name, "$Name.sh") }
    foreach ($c in $cands) {
        $p = Join-Path $Dir $c
        if (Test-Path -LiteralPath $p) { return $p }
    }
    return $null
}
