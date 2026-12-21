#Requires -Version 5.1
<#
.SYNOPSIS
    历史 CSV：fps 日志汇总、历史文件日期/导入/去重计划（1.8.5 从 Common.ps1 拆出）。
#>#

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
        dropped,jank,interval_p95,latency_p95；v3 再加 pkg；v4 再加 mono_ms,session
        （单调毫秒与会话标识，本函数原样带出，不参与汇总计算）。
        列按表头取，老文件（五列、甚至没有表头）仍按五列解析，新增列给 $null。
    #>
    [CmdletBinding()]
    param([string[]]$Lines)

    $rows = @()
    $idx = @{ time = 0; fps = 1; hz = 2; sf_avg = 3; note = 4
              dropped = -1; jank = -1; interval_p95 = -1; latency_p95 = -1
              mono_ms = -1; session = -1 }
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
            MonoMs      = Get-CsvField $p $idx.mono_ms
            Session     = Get-CsvField $p $idx.session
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
        前五列在九列老文件、十列 v3 与十二列 v4 文件里位置完全一样，所以同一拍会得到同一个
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

