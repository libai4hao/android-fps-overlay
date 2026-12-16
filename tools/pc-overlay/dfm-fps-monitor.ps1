#Requires -Version 5.1
<#
    三角洲行动 实时帧率 / 卡顿 / 温度 监视器（ADB，无需 root）

    原理：adb shell dumpsys SurfaceFlinger --timestats -dump
          读取游戏图层的累计帧数、丢帧数、抖动帧数，按秒做差分得到真实帧率。

    用法：
        pwsh -File .\dfm-fps-monitor.ps1                     # 控制台每秒一行
        pwsh -File .\dfm-fps-monitor.ps1 -Gui                # PC 置顶小窗（推荐边打边看）
        pwsh -File .\dfm-fps-monitor.ps1 -Gui -Csv .\fps.csv # 同时记录 CSV
        pwsh -File .\dfm-fps-monitor.ps1 -Seconds 120        # 只跑 120 秒

    停止：Ctrl+C。小窗模式下点右上角无法关闭，按 Ctrl+C 即可。
#>
[CmdletBinding()]
param(
    [string]$Package = 'com.tencent.tmgp.dfm',
    [int]$Seconds = 0,
    [int]$IntervalMs = 1000,
    [string]$Csv = '',
    [switch]$Gui,
    [string]$Adb = '',
    [string]$Serial = ''
)

$ErrorActionPreference = 'Stop'

function Resolve-AdbPath {
    # 与 tools/pc-overlay/手机帧率显示_启动.ps1 同一顺序：-Adb > ADB_PATH > PATH > 常见安装位置
    param([string]$Path)
    if ($Path) {
        if (-not (Test-Path -LiteralPath $Path)) { throw "指定的 adb 不存在: $Path" }
        return (Resolve-Path -LiteralPath $Path).Path
    }
    if ($env:ADB_PATH -and (Test-Path -LiteralPath $env:ADB_PATH)) { return (Resolve-Path -LiteralPath $env:ADB_PATH).Path }
    $c = Get-Command adb -ErrorAction SilentlyContinue
    if ($c) { return $c.Source }
    $cands = @(
        $(if ($env:LOCALAPPDATA) { Join-Path $env:LOCALAPPDATA 'Android\Sdk\platform-tools\adb.exe' }),
        'C:\platform-tools\adb.exe',
        'D:\platform-tools\adb.exe',
        'C:\Program Files\platform-tools\adb.exe'
    )
    foreach ($p in $cands) { if ($p -and (Test-Path -LiteralPath $p)) { return $p } }
    throw '未找到 adb.exe，请用 -Adb 参数指定完整路径'
}

$script:AdbExe = Resolve-AdbPath -Path $Adb

# 多设备时自动挑一个在线的（优先 USB），也可用 -Serial 指定
function Resolve-AdbSerial {
    param([string]$Explicit)
    if ($Explicit) { return $Explicit }
    $lines = & $script:AdbExe devices
    $online = @()
    foreach ($ln in $lines) {
        if ($ln -match '^(\S+)\s+device\b') { $online += $Matches[1] }
    }
    if ($online.Count -eq 0) { return '' }
    $usb = $online | Where-Object { $_ -notmatch ':\d+$' } | Select-Object -First 1
    if ($usb) { return $usb }
    return $online[0]
}

$script:AdbTarget = Resolve-AdbSerial -Explicit $Serial
$script:AdbPrefix = @()
if ($script:AdbTarget) { $script:AdbPrefix = @('-s', $script:AdbTarget) }

function Invoke-DeviceShell {
    param([string]$Command)
    $prefix = $script:AdbPrefix
    return ((& $script:AdbExe @prefix shell $Command 2>&1) -join "`n")
}

function Get-IntField {
    param([string]$Text, [string]$Name)
    $m = [regex]::Match($Text, "(?m)^\s*$Name\s*=\s*(-?\d+)")
    if ($m.Success) { return [int64]$m.Groups[1].Value }
    return $null
}

# 从 timestats 输出中挑出目标包名、累计帧数最大的图层
function Get-LayerStats {
    param([string]$Text, [string]$Pkg)

    $result = New-Object PSObject -Property @{
        Found = $false; Layer = ''; TotalFrames = 0; Dropped = 0; Janky = 0
        DisplayHz = 0; RenderRate = 0
    }

    $parts = $Text -split 'layerName = '
    $bestTotal = -1
    for ($i = 1; $i -lt $parts.Count; $i++) {
        $seg = $parts[$i]
        $name = ($seg -split "`n")[0].Trim()
        if ($name.IndexOf($Pkg, [System.StringComparison]::OrdinalIgnoreCase) -lt 0) { continue }

        $tf = Get-IntField -Text $seg -Name 'totalFrames'
        if ($null -eq $tf) { $tf = 0 }
        if ($tf -le $bestTotal) { continue }

        $dropped = Get-IntField -Text $seg -Name 'droppedFrames'
        $janky = Get-IntField -Text $seg -Name 'jankyFrames'
        $hz = Get-IntField -Text $seg -Name 'displayRefreshRate'
        $rate = Get-IntField -Text $seg -Name 'renderRate'

        $bestTotal = $tf
        $result.Found = $true
        $result.Layer = $name
        $result.TotalFrames = $tf
        $result.Dropped = $(if ($null -eq $dropped) { 0 } else { $dropped })
        $result.Janky = $(if ($null -eq $janky) { 0 } else { $janky })
        $result.DisplayHz = $(if ($null -eq $hz) { 0 } else { $hz })
        $result.RenderRate = $(if ($null -eq $rate) { 0 } else { $rate })
    }
    return $result
}

function Get-BatteryTemperature {
    $out = Invoke-DeviceShell -Command "dumpsys battery | grep -i 'temperature'"
    $m = [regex]::Match($out, 'temperature:\s*(\d+)')
    if ($m.Success) { return [math]::Round([int]$m.Groups[1].Value / 10.0, 1) }
    return $null
}

function Get-CpuMaxFreqGHz {
    $out = Invoke-DeviceShell -Command 'cat /sys/devices/system/cpu/cpufreq/policy7/scaling_cur_freq 2>/dev/null'
    $m = [regex]::Match($out, '(\d{5,})')
    if ($m.Success) { return [math]::Round([int64]$m.Groups[1].Value / 1000000.0, 2) }
    return $null
}

# ---------- 初始化：打开 timestats ----------
try {
    $null = Invoke-DeviceShell -Command 'dumpsys SurfaceFlinger --timestats -enable'
    $null = Invoke-DeviceShell -Command 'dumpsys SurfaceFlinger --timestats -clear'
}
catch {
    Write-Host "无法连接手机，请确认 USB 调试已打开且已授权：$($_.Exception.Message)" -ForegroundColor Red
    exit 1
}

# ---------- 置顶小窗 ----------
$form = $null
$lblFps = $null
$lblSub = $null
$lblExtra = $null

if ($Gui) {
    Add-Type -AssemblyName System.Windows.Forms
    Add-Type -AssemblyName System.Drawing

    $form = New-Object System.Windows.Forms.Form
    $form.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::None
    $form.StartPosition = [System.Windows.Forms.FormStartPosition]::Manual
    $form.TopMost = $true
    $form.ShowInTaskbar = $false
    $form.BackColor = [System.Drawing.Color]::Black
    $form.Opacity = 0.78
    $form.Width = 300
    $form.Height = 108

    $wa = [System.Windows.Forms.Screen]::PrimaryScreen.WorkingArea
    $form.Left = $wa.Right - $form.Width - 40
    $form.Top = $wa.Top + 40

    $lblFps = New-Object System.Windows.Forms.Label
    $lblFps.AutoSize = $false
    $lblFps.Left = 10; $lblFps.Top = 2; $lblFps.Width = 150; $lblFps.Height = 62
    $lblFps.Font = New-Object System.Drawing.Font('Segoe UI', 34, [System.Drawing.FontStyle]::Bold)
    $lblFps.ForeColor = [System.Drawing.Color]::Lime
    $lblFps.BackColor = [System.Drawing.Color]::Transparent
    $lblFps.Text = '--'

    $lblSub = New-Object System.Windows.Forms.Label
    $lblSub.AutoSize = $false
    $lblSub.Left = 155; $lblSub.Top = 12; $lblSub.Width = 140; $lblSub.Height = 26
    $lblSub.Font = New-Object System.Drawing.Font('Segoe UI', 12, [System.Drawing.FontStyle]::Bold)
    $lblSub.ForeColor = [System.Drawing.Color]::White
    $lblSub.BackColor = [System.Drawing.Color]::Transparent
    $lblSub.Text = '--Hz'

    $lblExtra = New-Object System.Windows.Forms.Label
    $lblExtra.AutoSize = $false
    $lblExtra.Left = 10; $lblExtra.Top = 62; $lblExtra.Width = 285; $lblExtra.Height = 40
    $lblExtra.Font = New-Object System.Drawing.Font('Segoe UI', 9.5)
    $lblExtra.ForeColor = [System.Drawing.Color]::Silver
    $lblExtra.BackColor = [System.Drawing.Color]::Transparent
    $lblExtra.Text = '等待数据...'

    $form.Controls.Add($lblFps)
    $form.Controls.Add($lblSub)
    $form.Controls.Add($lblExtra)

    # 拖动
    $script:drag = $false
    $script:dragPoint = New-Object System.Drawing.Point(0, 0)
    $onDown = {
        param($sender, $e)
        $script:drag = $true
        $script:dragPoint = $e.Location
    }
    $onMove = {
        param($sender, $e)
        if ($script:drag) {
            $p = $script:form.PointToScreen($e.Location)
            $script:form.Location = New-Object System.Drawing.Point(($p.X - $script:dragPoint.X), ($p.Y - $script:dragPoint.Y))
        }
    }
    $onUp = { param($sender, $e) $script:drag = $false }

    $script:form = $form
    foreach ($ctl in @($form, $lblFps, $lblSub, $lblExtra)) {
        $ctl.Add_MouseDown($onDown)
        $ctl.Add_MouseMove($onMove)
        $ctl.Add_MouseUp($onUp)
    }

    $form.Show()
    [System.Windows.Forms.Application]::DoEvents()
}

# ---------- 采样主循环 ----------
$csvRows = New-Object System.Collections.ArrayList
$csvPath = $null
if ($Csv) {
    $csvPath = $Csv
    if (-not [System.IO.Path]::IsPathRooted($csvPath)) {
        $csvPath = Join-Path (Get-Location).Path $csvPath
    }
    "时间,帧率,刷新率Hz,总帧数,抖动帧,电池温度C,大核GHz" | Out-File -LiteralPath $csvPath -Encoding UTF8
}

$prev = $null
$prevTime = $null
$startTime = Get-Date
$temp = $null
$cpuGHz = $null
$tick = 0
$fpsSamples = New-Object System.Collections.ArrayList
$jankTotal = 0
$frameTotal = 0
$lastMissingNotice = $false

Write-Host '开始采样，按 Ctrl+C 结束。' -ForegroundColor Cyan

while ($true) {
    $tick++
    $loopStart = Get-Date

    if ($Seconds -gt 0 -and ((Get-Date) - $startTime).TotalSeconds -ge $Seconds) { break }

    try {
        $dump = Invoke-DeviceShell -Command 'dumpsys SurfaceFlinger --timestats -dump'
    }
    catch {
        Write-Host "设备断开，等待重连... $($_.Exception.Message)" -ForegroundColor Yellow
        Start-Sleep -Seconds 2
        continue
    }

    $cur = Get-LayerStats -Text $dump -Pkg $Package
    $now = Get-Date

    if ($tick % 5 -eq 1) {
        try { $temp = Get-BatteryTemperature } catch { $temp = $null }
        try { $cpuGHz = Get-CpuMaxFreqGHz } catch { $cpuGHz = $null }
    }

    if (-not $cur.Found) {
        if (-not $lastMissingNotice) {
            Write-Host "未找到 $Package 的图层，请确认游戏已在前台运行。" -ForegroundColor Yellow
            $lastMissingNotice = $true
        }
        if ($Gui) {
            $lblFps.Text = '--'
            $lblSub.Text = '无游戏'
            $lblExtra.Text = '游戏未在前台'
            [System.Windows.Forms.Application]::DoEvents()
        }
        Start-Sleep -Milliseconds 800
        continue
    }
    $lastMissingNotice = $false

    $fps = $null
    $jankRate = $null
    if ($null -ne $prev -and $cur.TotalFrames -ge $prev.TotalFrames) {
        $dt = ($now - $prevTime).TotalSeconds
        if ($dt -gt 0.2) {
            $df = $cur.TotalFrames - $prev.TotalFrames
            $dj = $cur.Janky - $prev.Janky
            $fps = [math]::Round($df / $dt, 1)
            if ($df -gt 0) {
                $jankRate = [math]::Round(100.0 * $dj / $df, 1)
            }
            else {
                $jankRate = 0
            }
            $null = $fpsSamples.Add($fps)
            $jankTotal += $dj
            $frameTotal += $df
        }
    }

    $hz = $cur.DisplayHz
    $ts = (Get-Date).ToString('HH:mm:ss')

    if ($null -ne $fps) {
        $line = "[$ts] FPS {0,6} | 刷新 {1,3}Hz | 抖动 {2,5}% | CPU {3}GHz | 电池 {4}C | 帧累积 {5}" -f `
            $fps, $hz, $(if ($null -eq $jankRate) { '-' } else { $jankRate }), $cpuGHz, $temp, $cur.TotalFrames

        Write-Host $line

        if ($csvPath) {
            $row = "{0},{1},{2},{3},{4},{5},{6}" -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'), $fps, $hz, $cur.TotalFrames, $jankRate, $temp, $cpuGHz
            $row | Out-File -LiteralPath $csvPath -Encoding UTF8 -Append
        }
    }

    if ($Gui) {
        if ($null -ne $fps) {
            $lblFps.Text = [string]$fps
            if ($hz -ge 100 -and $fps -lt $hz * 0.8) { $lblFps.ForeColor = [System.Drawing.Color]::Orange }
            elseif ($fps -lt 40) { $lblFps.ForeColor = [System.Drawing.Color]::Red }
            else { $lblFps.ForeColor = [System.Drawing.Color]::Lime }

            $lblSub.Text = "$hz Hz"
            $parts = @()
            if ($null -ne $jankRate) { $parts += "抖动 $jankRate%" }
            if ($null -ne $temp) { $parts += "$temp°C" }
            if ($null -ne $cpuGHz) { $parts += "P $cpuGHz GHz" }
            $parts += "累计 $($cur.TotalFrames) 帧"
            $lblExtra.Text = ($parts -join '  ')
        }
        [System.Windows.Forms.Application]::DoEvents()
    }

    $prev = $cur
    $prevTime = $now

    $elapsedMs = ((Get-Date) - $loopStart).TotalMilliseconds
    $sleep = $IntervalMs - [int]$elapsedMs
    if ($sleep -lt 50) { $sleep = 50 }
    Start-Sleep -Milliseconds $sleep
}

# ---------- 汇总 ----------
$totalSeconds = ((Get-Date) - $startTime).TotalSeconds
""
Write-Host '===== 本次统计 =====' -ForegroundColor Cyan
"时长        : {0:N0} 秒" -f $totalSeconds
if ($fpsSamples.Count -gt 0) {
    $avg = ($fpsSamples | Measure-Object -Average).Average
    $min = ($fpsSamples | Measure-Object -Minimum).Minimum
    $max = ($fpsSamples | Measure-Object -Maximum).Maximum
    $sorted = $fpsSamples | Sort-Object
    $idx = [int][math]::Floor($sorted.Count * 0.05)
    if ($idx -ge $sorted.Count) { $idx = $sorted.Count - 1 }
    $low5 = $sorted[$idx]
    "平均帧率    : {0:N1}" -f $avg
    "最高 / 最低 : {0} / {1}" -f $max, $min
    "5% 低帧    : {0}" -f $low5
}
if ($frameTotal -gt 0) {
    "抖动帧占比  : {0:N1}%" -f (100.0 * $jankTotal / $frameTotal)
}
if ($csvPath) { "CSV 已保存  : $csvPath" }

if ($Gui -and $form) {
    $form.Close()
    $form.Dispose()
}
