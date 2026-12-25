#Requires -Version 5.1
<#
.SYNOPSIS
    Android 设备：adb 发现、设备选择、包名校验、冒烟自检与守护状态解析（1.8.5 从 Common.ps1 拆出）。
#>#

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


function Resolve-OverlayServiceStart {
    <#
    .SYNOPSIS
        把 `am start-foreground-service` 的退出码/输出分类成启动结果（1.8.5 外审治理）。
    .DESCRIPTION
        返回对象：
          Ok          = 退出码 0 且输出不含失败特征
          Action      = 'none'（成功）| 'silent_activity'（服务未导出/权限拒绝，退回 WakeActivity，1.8.20+ 才含该入口）| 'fail'（其它失败，绝不拉界面）
          OldService  = 输出命中服务未导出/权限拒绝特征（并非指 APK 版本老）
          Trimmed     = 压成单行、供日志展示的输出
        锁屏 Doze / 进程冻结时的 "Not found; no service started"、空输出或其它异常都归 fail；
        对局中 am start WakeActivity 会抢焦点切走游戏，所以不能回退。
    #>
    [CmdletBinding()]
    param(
        [int]$ExitCode = 0,
        [string]$Output = ''
    )

    $trimmed = (($Output | Out-String) -replace '\s+', ' ').Trim()
    $ok = ($ExitCode -eq 0) -and ($trimmed.Length -gt 0) -and -not ($trimmed -match 'Error|Exception|Permission Denial|not exported|Not found|no service started|Failure')
    $oldService = $trimmed -match 'not exported|Permission Denial|SecurityException|Requires permission'
    $action = if ($ok) { 'none' } elseif ($oldService) { 'silent_activity' } else { 'fail' }
    return [pscustomobject]@{
        Ok         = $ok
        Action     = $action
        OldService = $oldService
        Trimmed    = $trimmed
    }
}
