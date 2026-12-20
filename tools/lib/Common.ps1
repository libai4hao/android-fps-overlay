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
    $roots = @(Get-AndroidSdkCandidateRoots -SearchRoots $SearchRoots)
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

function Get-CsvField {
    <#
    .SYNOPSIS 按列下标取字段；下标为负（该版本没有这一列）或越界时返回 $null。
    .DESCRIPTION
        不能用 $p[-1]：PowerShell 会把它解释成"最后一个元素"，老格式文件就会被读成
        新列的值。
    #>
    [CmdletBinding()]
    param(
        [string[]]$Parts = @(),
        [int]$Index = -1
    )
    if ($Index -ge 0 -and $Index -lt $Parts.Count) { return $Parts[$Index] }
    return $null
}

function ConvertTo-CsvInt {
    <#
    .SYNOPSIS 把 CSV 字段转成整数；空、"-"、非数字都返回 $null。
    .DESCRIPTION
        空表示"这一列这一秒没有数据"（换层、老 ROM 缺字段），与真实的 0 必须区分开：
        丢帧 0 和"不知道"在汇总里是两回事。
    #>
    [CmdletBinding()]
    param([string]$Text)
    if ([string]::IsNullOrWhiteSpace($Text)) { return $null }
    if ($Text.Trim() -match '^\d+$') { return [int]$Text.Trim() }
    return $null
}

function ConvertFrom-FpsCsvLines {
    <#
    .SYNOPSIS 解析 fpsd.sh 写出的 CSV 行，跳过表头与非法样本。
    .DESCRIPTION
        表头即版本：v1 是 time,fps,hz,sf_avg,note；v2 在尾部追加
        dropped,jank,interval_p95,latency_p95；v3 再加 pkg（本函数不读，忽略即可）。
        列按表头取，老文件（五列、甚至没有表头）仍按五列解析，新增列给 $null。
    #>
    [CmdletBinding()]
    param([string[]]$Lines)

    $rows = @()
    $idx = @{ time = 0; fps = 1; hz = 2; sf_avg = 3; note = 4
              dropped = -1; jank = -1; interval_p95 = -1; latency_p95 = -1 }
    # 没有表头时按 v1 五列走
    $need = 4

    foreach ($line in $Lines) {
        if (-not $line) { continue }
        if ($line -match '^\s*time\s*,') {
            $cols = $line -split ','
            for ($i = 0; $i -lt $cols.Count; $i++) {
                $k = $cols[$i].Trim()
                if ($idx.ContainsKey($k)) { $idx[$k] = $i }
            }
            $need = @($idx.time, $idx.fps, $idx.hz, $idx.sf_avg, $idx.note) |
                    Measure-Object -Maximum | ForEach-Object { $_.Maximum }
            continue
        }
        $p = $line -split ','
        if ($p.Count -le $need) { continue }
        if ($p[$idx.fps] -notmatch '^\d+$') { continue }
        $rows += [pscustomobject]@{
            Time        = $p[$idx.time]
            Fps         = [int]$p[$idx.fps]
            Hz          = $p[$idx.hz]
            SfAvg       = $p[$idx.sf_avg]
            Note        = $p[$idx.note]
            Dropped     = ConvertTo-CsvInt (Get-CsvField $p $idx.dropped)
            Jank        = ConvertTo-CsvInt (Get-CsvField $p $idx.jank)
            IntervalP95 = ConvertTo-CsvInt (Get-CsvField $p $idx.interval_p95)
            LatencyP95  = ConvertTo-CsvInt (Get-CsvField $p $idx.latency_p95)
        }
    }
    return $rows
}

function Get-Median {
    <#
    .SYNOPSIS 中位数；空集合返回 $null，偶数个取中间两个的平均后四舍五入到整数。
    #>
    [CmdletBinding()]
    param([int[]]$Values = @())
    if ($Values.Count -eq 0) { return $null }
    $s = @($Values | Sort-Object)
    $n = $s.Count
    if ($n % 2 -eq 1) { return [int]$s[($n - 1) / 2] }
    return [int][math]::Round(($s[$n / 2 - 1] + $s[$n / 2]) / 2.0)
}

function Get-FpsSummary {
    <#
    .SYNOPSIS 汇总帧率样本：均值/极值/高帧占比/低帧占比/最低若干条，以及 v2 的丢帧与 P95。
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

    # stall（0–4 帧）也是真实样本，必须计入条数与低帧占比；只丢掉无效读数
    $valid = @($Rows | Where-Object { $_.Fps -gt 0 -or $_.Note -eq 'stall' })
    if ($valid.Count -eq 0) {
        return [pscustomobject]@{
            Count = 0; Average = 0; Min = 0; Max = 0
            PctHigh = 0; PctLow = 0; LowRows = @()
            ThresholdHigh = $High; ThresholdLow = $Low
            DroppedTotal = $null; JankTotal = $null
            IntervalP95Median = $null; LatencyP95Median = $null
        }
    }

    $fps = @($valid | ForEach-Object { $_.Fps })
    $stats = $fps | Measure-Object -Average -Minimum -Maximum

    # v2 列可能整列缺失（老文件、老 ROM），此时这些汇总保持 $null 而不是 0
    $drops = @($valid | Where-Object { $null -ne $_.Dropped } | ForEach-Object { $_.Dropped })
    $janks = @($valid | Where-Object { $null -ne $_.Jank } | ForEach-Object { $_.Jank })
    $int95 = @($valid | Where-Object { $null -ne $_.IntervalP95 } | ForEach-Object { $_.IntervalP95 })
    $lat95 = @($valid | Where-Object { $null -ne $_.LatencyP95 } | ForEach-Object { $_.LatencyP95 })

    return [pscustomobject]@{
        Count             = $fps.Count
        Average           = [math]::Round($stats.Average, 1)
        Min               = [int]$stats.Minimum
        Max               = [int]$stats.Maximum
        PctHigh           = [math]::Round(100.0 * (@($fps | Where-Object { $_ -ge $High }).Count) / $fps.Count, 1)
        PctLow            = [math]::Round(100.0 * (@($fps | Where-Object { $_ -lt $Low }).Count) / $fps.Count, 1)
        LowRows           = @($valid | Where-Object { $_.Fps -lt $Low } | Sort-Object Fps | Select-Object -First $Top)
        ThresholdHigh     = $High
        ThresholdLow      = $Low
        DroppedTotal      = if ($drops.Count -gt 0) { [int](($drops | Measure-Object -Sum).Sum) } else { $null }
        JankTotal         = if ($janks.Count -gt 0) { [int](($janks | Measure-Object -Sum).Sum) } else { $null }
        IntervalP95Median = Get-Median -Values $int95
        LatencyP95Median  = Get-Median -Values $lat95
    }
}

function Test-AndroidPackageName {
    <#
    .SYNOPSIS 校验 Android 包名，用于把包名写进设备端脚本前拦截注入。
    .DESCRIPTION
        只接受点分标识符：字母开头，段内字母/数字/下划线，至少两段。
        空格、分号、换行、$() 这类字符一律不通过——它们能拼出额外的 shell 命令。
    #>
    [CmdletBinding()]
    param([string]$Name)

    if ([string]::IsNullOrWhiteSpace($Name)) { return $false }
    return ($Name -match '^[A-Za-z][A-Za-z0-9_]*(\.[A-Za-z][A-Za-z0-9_]*)+$')
}

function Get-SmokeCheckState {
    <#
    .SYNOPSIS 把启动自检的原始输出归一成布尔状态。
    .DESCRIPTION
        adb 输出经 Invoke-Shell 失败时是空串，这里集中判空。
        ProcLine / GuardLine / WinLine 是 grep -c 或 pgrep | wc -l 的计数；
        Reading 是 fps.txt 的首行；AgeSec 是这份读数距今的秒数（-1 表示没测到）。
    .PARAMETER AgeSec
        读数新鲜度。采集侧每秒（不在游戏时 2 秒）覆盖写一次，App 的过期阈值是 6 秒，
        这里用同一个阈值：文件存在 ≠ 数字在刷新，上一轮留下的 fps.txt 能让自检假通过。
    #>
    [CmdletBinding()]
    param(
        [string]$ProcLine,
        [string]$WinLine,
        [string]$Reading,
        [string]$GuardLine,
        [int]$AgeSec = -1,
        [int]$MaxAgeSec = 6
    )

    $countOk = { param($s) ($s.Trim() -match '^\d+$') -and ([int]$s.Trim() -gt 0) }
    $procOk = & $countOk $ProcLine
    $winOk  = & $countOk $WinLine

    # 没传 GuardLine 视为"不检查"，保持只测三项的调用方可用
    $guardOk = $true
    if ($PSBoundParameters.ContainsKey('GuardLine')) { $guardOk = & $countOk $GuardLine }

    # 协议是 "<fps> <hz> [帧间隔P95] [卡顿%] [温度℃] [温度来源]"，游戏不在前台时 "-- 0"。只看非空
    # 会把半截写入、上一轮的旧格式（如只剩一个数）都当成有效读数。第 3–5 列都可缺省（老采集脚本），
    # 出现时必须是数字或 "-"（算不出来）。1.6.0 起采集侧写满五列，1.7.7 起再追加第 6 列温度来源
    # （BAT / SOC / CPU / -），正则要一起放宽，否则装上新脚本后 start-mobile 的自检会报"读数格式
    # 非法"——部署明明成功，却显示失败。
    $readOk = $false
    if ($Reading -match '^(--|\d{1,3})\s+\d{1,3}(?:\s+(?:\d+(?:\.\d+)?|-)){0,3}(?:\s+(?:BAT|SOC|CPU|-))?\s*$') {
        if ($Matches[1] -eq '--') { $readOk = $true }
        else { $readOk = ([int]$Matches[1] -le 180) }
    }

    # AgeSec < 0 表示探针没取到时间：这是 Unknown，不是"新鲜"。旧实现默认 true，
    # 时间探测失败时自检照样打印"完成"，而部署文档要求"确认 6 秒内有新读数"。
    # 例外：读数是 "--"（游戏不在前台）时采集侧只 publish 一拍就停（fpsd.sh 的 idle 分支），
    # 文件不会再变新，拿 6 秒卡它必然假失败。这种读数只要求探针取得到时间，
    # "采集还活着"由进程/守护那几项负责；有数字的读数照旧要新鲜。
    $freshKnown = ($AgeSec -ge 0)
    $idle = ($Reading -match '^\s*--')
    $freshOk = if ($idle) { $freshKnown } else { $freshKnown -and ($AgeSec -le $MaxAgeSec) }

    return [pscustomobject]@{
        ProcOk     = $procOk
        WinOk      = $winOk
        GuardOk    = $guardOk
        ReadOk     = $readOk
        FreshOk    = $freshOk
        FreshKnown = $freshKnown
        Idle       = $idle
        AgeSec     = $AgeSec
        Passed     = ($procOk -and $winOk -and $guardOk -and $readOk -and $freshOk)
    }
}

function ConvertFrom-DaemonProbe {
    <#
    .SYNOPSIS 把设备端 "nD nG" 探测结果归一成"确认 / 未知"，避免把查询失败当成进程不存在。
    .DESCRIPTION
        看门狗每轮只发一条 adb shell，拿回 "<fpsd 数> <guard 数>"。三种情况必须分开：
          - Known=$true：拿到了计数，0 才是"确实没有"，可以拉起；
          - Known=$false：adb 失败 / 结果为空 / 解析不了，是 Unknown，只能等下一轮。
        旧实现把 $null 和 0 混在一起，设备一忙就不断拉起新的采集进程和 guard。
    .PARAMETER Text
        探测输出；$null 表示 adb 命令失败。
    #>
    [CmdletBinding()]
    param(
        # 不声明成 [string]：$null 会被静默转成空串，就分不出"adb 命令失败"和"命令成功但没输出"
        [AllowNull()][AllowEmptyString()]$Text
    )

    if ($null -eq $Text) {
        return [pscustomobject]@{ Known = $false; Fpsd = $null; Guard = $null; Reason = 'adb 查询失败' }
    }
    if ($Text -match '^\s*(\d+)\s+(\d+)\s*$') {
        return [pscustomobject]@{
            Known  = $true
            Fpsd   = [int]$Matches[1]
            Guard  = [int]$Matches[2]
            Reason = ''
        }
    }
    $reason = if ([string]::IsNullOrWhiteSpace($Text)) { '查询结果为空' } else { "无法解析：$Text" }
    return [pscustomobject]@{ Known = $false; Fpsd = $null; Guard = $null; Reason = $reason }
}

function ConvertFrom-OverlayState {
    <#
    .SYNOPSIS 解析 OverlayService 写的 files/overlay.state（一行 key=value）。
    .DESCRIPTION
        字段：beat（秒级时间戳）/ attached（0|1）/ retry（int）/ stopping（0|1）/ pos。
        beat 缺失或不是整数时返回 $null：那是"没有状态"，不能当成"心跳为 0"去比较，
        否则设备一忙、cat 读失败会把"查不到"误判成"服务刚重启"。
    .PARAMETER Text
        cat overlay.state 的输出；$null / 空串表示设备上还没有这个文件。
    #>
    [CmdletBinding()]
    param(
        [AllowNull()][AllowEmptyString()][string]$Text
    )

    if ([string]::IsNullOrWhiteSpace($Text)) { return $null }
    $map = @{}
    foreach ($m in [regex]::Matches($Text, '([A-Za-z_]+)=([^\s]*)')) {
        $map[$m.Groups[1].Value] = $m.Groups[2].Value
    }
    $beat = 0
    if (-not $map.ContainsKey('beat') -or -not [int]::TryParse($map['beat'], [ref]$beat)) { return $null }
    $retry = 0
    if ($map.ContainsKey('retry')) { [void][int]::TryParse($map['retry'], [ref]$retry) }
    return [pscustomobject]@{
        Beat     = $beat
        Attached = ($map['attached'] -eq '1')
        Retry    = $retry
        Stopping = ($map['stopping'] -eq '1')
        Pos      = if ($map.ContainsKey('pos')) { $map['pos'] } else { '' }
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

function Resolve-KeystorePass {
    <#
    .SYNOPSIS 取发布 keystore 的 storepass：命令行 > 环境变量 > 同目录的 sidecar 文件。
    .DESCRIPTION
        发布包的签名钥匙必须在每台机器上都一样，但口令不该写进命令行（会进 shell 历史和
        进程列表），也不该进仓库。约定两种本机来源：
          1. 环境变量（默认 FPS_KEYSTORE_PASS）；
          2. keystore 旁边的同名文件 `<keystore>.pass`（首行，UTF-8），放在 D:\keys 下不随仓库走。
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

function ConvertFrom-AdbInstallFailure {
    <#
    .SYNOPSIS 把 adb install 的失败输出归成三类，决定是"换签名要卸载"还是"真失败"。
    .DESCRIPTION
        INSTALL_FAILED_UPDATE_INCOMPATIBLE：已装的包与这个 APK 签名不同，只能卸载重装——
        这一步会清掉 files/ 下的 pos.txt 等数据，所以调用方要先备份、装完再恢复。
        INSTALL_FAILED_VERSION_DOWNGRADE：versionCode 更低，需要显式允许降级。
        其余原样当失败抛出，不要猜。
    #>
    [CmdletBinding()]
    param([string]$Text)

    if ($Text -match 'INSTALL_FAILED_UPDATE_INCOMPATIBLE' -or $Text -match 'signatures do not match') {
        return 'SignatureMismatch'
    }
    if ($Text -match 'INSTALL_FAILED_VERSION_DOWNGRADE') { return 'VersionDowngrade' }
    return 'Other'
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

function Get-HistoryCsvDate {
    <#
    .SYNOPSIS 从历史 CSV 文件名里取日期（YYYYMMDD）；不是历史文件返回 $null。
    .DESCRIPTION
        规则与 App 侧 HistorySource.dateOf 一致：`fps-` 开头、紧跟 8 位数字、`.csv` 结尾。
        后缀不限制是有意的——`-2.csv`（2MB 换号）、`-v1.csv`（老表头留档）、`-import.csv`
        （迁移导入）都得被 App 读懂，否则导入进来的文件它根本不会扫到。
    #>
    [CmdletBinding()]
    param([string]$Name)
    if ([string]::IsNullOrEmpty($Name)) { return $null }
    if (-not $Name.StartsWith('fps-')) { return $null }
    if (-not $Name.EndsWith('.csv')) { return $null }
    if ($Name.Length -lt 12) { return $null }
    $d = $Name.Substring(4, 8)
    if ($d -notmatch '^\d{8}$') { return $null }
    return $d
}

function Get-HistoryImportName {
    <#
    .SYNOPSIS 给导入文件挑一个不撞车的名字：`fps-YYYYMMDD-import.csv`，占用就 `-import-2`、`-import-3`。
    .DESCRIPTION
        不用 `-v1` / `-2` 这两个后缀：`-v1` 是采集侧"老表头留档"专用的，`-2` 是 2MB 换号
        专用，混用会让 csv_ensure 的下一个可用序号算错，也可能被当成老格式再挪一次。
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Date,
        [string[]]$Taken = @()
    )
    $base = "fps-$Date-import"
    $name = "$base.csv"
    $n = 2
    while ($Taken -contains $name) {
        $name = "$base-$n.csv"
        $n++
    }
    return $name
}

function Get-HistoryImportPlan {
    <#
    .SYNOPSIS 源文件清单 → 每个历史文件该 push 成什么名字（非历史文件直接跳过）。
    .PARAMETER Files
        源目录里的文件，元素带 Name 与 Size（Size 只用于打印，不参与决策）。
    .PARAMETER ExistingNames
        App 历史目录里已有的文件名，只用来避开重名。
    .DESCRIPTION
        不做"同名就跳过"：同一天的两份文件内容并不相同（旧包那份是迁移前写下的，
        App 那份是装完之后写的），跳过就等于丢数据。统一改名成 `-import.csv` 之后，
        多出来的重复行由 Select-HistoryFreshLines 按"同一拍"剔掉，所以重复跑也不会写重。
    #>
    [CmdletBinding()]
    param(
        [object[]]$Files = @(),
        [string[]]$ExistingNames = @()
    )
    $plan = @()
    $taken = @($ExistingNames)
    foreach ($f in $Files) {
        $date = Get-HistoryCsvDate -Name $f.Name
        if (-not $date) { continue }
        $target = Get-HistoryImportName -Date $date -Taken $taken
        $taken += $target
        $plan += [pscustomobject]@{ Source = $f.Name; Target = $target; Date = $date; Size = $f.Size }
    }
    return $plan
}

function Get-HistoryLineKey {
    <#
    .SYNOPSIS 一行 CSV 的"同一拍"标识：前五列（time,fps,hz,sf_avg,note）拼起来。
    .DESCRIPTION
        前五列在九列老文件与十列新文件里位置完全一样，所以两种格式的同一拍会得到同一个
        key —— 迁移时用它去重，格式不同也能对上。表头行、空行、列数不够的行返回 $null。
    #>
    [CmdletBinding()]
    param([string]$Line)
    if ([string]::IsNullOrWhiteSpace($Line)) { return $null }
    $s = $Line.Trim()
    if ($s.StartsWith('time,')) { return $null }
    $p = $s.Split(',')
    if ($p.Length -lt 5) { return $null }
    return ($p[0..4] -join '|')
}

function Select-HistoryFreshLines {
    <#
    .SYNOPSIS 从源文件里挑出目标目录"还没有"的行，表头另带。
    .DESCRIPTION
        两条去重：与目标目录已有行比（同一天其它文件全算），以及源文件内部自比。
        所以重复跑同一个导入不会写出第二份数据，上一轮导了一半的文件也能自愈。
    .OUTPUTS
        Header（源文件表头，可能为 $null）、Lines（新行）、Dropped（被去重/丢弃的行数）。
    #>
    [CmdletBinding()]
    param(
        [string[]]$Lines = @(),
        [string[]]$ExistingLines = @()
    )
    $seen = New-Object 'System.Collections.Generic.HashSet[string]'
    foreach ($l in $ExistingLines) {
        $k = Get-HistoryLineKey -Line $l
        if ($k) { [void]$seen.Add($k) }
    }
    $out = New-Object 'System.Collections.Generic.List[string]'
    $header = $null
    $dropped = 0
    foreach ($l in $Lines) {
        if ([string]::IsNullOrWhiteSpace($l)) { continue }
        $s = $l.Trim()
        if ($s.StartsWith('time,')) { if (-not $header) { $header = $s }; continue }
        $k = Get-HistoryLineKey -Line $s
        if (-not $k) { $dropped++; continue }
        if (-not $seen.Add($k)) { $dropped++; continue }
        [void]$out.Add($s)
    }
    return [pscustomobject]@{ Header = $header; Lines = $out.ToArray(); Dropped = $dropped }
}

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
