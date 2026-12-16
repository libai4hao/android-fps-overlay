#Requires -Version 5.1
<#
    三角洲行动 · 稳定帧率浮窗（PC 端置顶，完全不遮挡手机屏幕）

    特点：
      - 1 秒采样一次，读取 SurfaceFlinger 真实帧数，不装 App、不改游戏
      - 显示 FPS / 刷新率 / 5% 低帧 / 抖动% / 大核频率 / 电池温度 + 最近 180 秒曲线
        （原 dfm-fps-monitor.ps1 的抖动%、大核 GHz 已并进来，旧监视器 2026-12-16 删除）
      - 断线自恢复：USB / 无线调试掉线后自动重连，不用管
      - 锁定游戏图层，避免图层切换导致的读数跳变
      - 断点续跑：长时间挂着即可，CSV 按天写（跨午夜自动换新一天的文件）
      - 托盘图标可显示/隐藏，位置会记住

    用法：
        pwsh -File .\dfm-fps-overlay.ps1                  # 浮窗（默认）
        pwsh -File .\dfm-fps-overlay.ps1 -Console         # 纯命令行
        pwsh -File .\dfm-fps-overlay.ps1 -IntervalMs 2000 # 想更省资源就 2 秒一次
        pwsh -File .\dfm-fps-overlay.ps1 -Csv out.csv     # 指定 CSV（默认 fps-logs\fps-YYYYMMDD.csv）
#>
[CmdletBinding()]
param(
    [string]$Package = 'com.tencent.tmgp.dfm',
    [string]$Serial = '',
    [string]$Adb = '',
    [int]$IntervalMs = 1000,
    [string]$Csv = '',
    [switch]$Console,
    [switch]$NoTray,
    [int]$Seconds = 0
)

$ErrorActionPreference = 'Continue'

$script:Dir = $PSScriptRoot
if (-not $script:Dir) { $script:Dir = (Get-Location).Path }
$script:CfgPath = Join-Path $script:Dir 'fps-overlay.config.json'
$script:ExitRequested = $false
$script:History = New-Object System.Collections.ArrayList
$script:MaxHistory = 180
$script:Layer = ''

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
    throw '未找到 adb.exe，请用 -Adb 指定路径'
}

$script:AdbExe = Resolve-AdbPath -Path $Adb

function Get-OnlineDevices {
    $lines = & $script:AdbExe devices 2>$null
    $list = @()
    foreach ($ln in $lines) {
        if ($ln -match '^(\S+)\s+device\b') { $list += $Matches[1] }
    }
    return $list
}

function Resolve-Serial {
    param([string]$Explicit)
    if ($Explicit) { return $Explicit }
    $online = Get-OnlineDevices
    if ($online.Count -eq 0) { return '' }
    $usb = $online | Where-Object { $_ -notmatch ':\d+$' } | Select-Object -First 1
    if ($usb) { return $usb }
    return $online[0]
}

$script:Serial = Resolve-Serial -Explicit $Serial

function Invoke-Shell {
    param([string]$Command)
    $pfx = @()
    if ($script:Serial) { $pfx = @('-s', $script:Serial) }
    $r = (& $script:AdbExe @pfx shell $Command 2>&1) -join "`n"
    return $r
}

function Repair-Device {
    $online = Get-OnlineDevices
    if ($online.Count -eq 0) {
        $null = & $script:AdbExe reconnect offline 2>&1
        Start-Sleep -Milliseconds 800
        $online = Get-OnlineDevices
    }
    if ($online.Count -gt 0) {
        $prefer = $online | Where-Object { $_ -like '192.168.*' -or $_ -like '10.*' } | Select-Object -First 1
        if (-not $prefer) { $prefer = $online[0] }
        $script:Serial = $prefer
        $script:Layer = ''
        return $true
    }
    # 尝试用上次的无线端口重连
    if ($script:Serial -match '^([\d\.]+):(\d+)$') {
        $null = & $script:AdbExe connect $script:Serial 2>&1
        Start-Sleep -Milliseconds 800
        $online = Get-OnlineDevices
        if ($online.Count -gt 0) { return $true }
    }
    return $false
}

function Get-IntField {
    param([string]$Text, [string]$Name)
    $m = [regex]::Match($Text, "(?m)^\s*$Name\s*=\s*(-?\d+)")
    if ($m.Success) { return [int64]$m.Groups[1].Value }
    return $null
}

function Get-LayerStats {
    param([string]$Text, [string]$Pkg, [string]$Preferred)

    $out = New-Object PSObject -Property @{
        Found = $false; Layer = ''; TotalFrames = 0; Janky = 0; DisplayHz = 0
    }

    if ($Preferred) {
        $m = [regex]::Match($Text, "(?s)layerName = " + [regex]::Escape($Preferred) + "\s*\r?\n(.*?)(?=layerName = |\z)")
        if ($m.Success) {
            $seg = $m.Groups[1].Value
            $tf = Get-IntField -Text $seg -Name 'totalFrames'
            if ($null -ne $tf) {
                $out.Found = $true
                $out.Layer = $Preferred
                $out.TotalFrames = $tf
                $j = Get-IntField -Text $seg -Name 'jankyFrames'; if ($null -eq $j) { $j = 0 }
                $out.Janky = $j
                $hz = Get-IntField -Text $seg -Name 'displayRefreshRate'; if ($null -eq $hz) { $hz = Get-IntField -Text $seg -Name 'renderRate' }; if ($null -eq $hz) { $hz = 0 }
                $out.DisplayHz = $hz
                return $out
            }
        }
    }

    $parts = $Text -split 'layerName = '
    $bestTotal = -1
    for ($i = 1; $i -lt $parts.Count; $i++) {
        $seg = $parts[$i]
        $name = ($seg -split "`n")[0].Trim()
        if ($name.IndexOf($Pkg, [System.StringComparison]::OrdinalIgnoreCase) -lt 0) { continue }
        $tf = Get-IntField -Text $seg -Name 'totalFrames'
        if ($null -eq $tf) { continue }
        if ($tf -le $bestTotal) { continue }
        $bestTotal = $tf
        $out.Found = $true
        $out.Layer = $name
        $out.TotalFrames = $tf
        $j = Get-IntField -Text $seg -Name 'jankyFrames'; if ($null -eq $j) { $j = 0 }
        $out.Janky = $j
        $hz = Get-IntField -Text $seg -Name 'displayRefreshRate'; if ($null -eq $hz) { $hz = 0 }
        $out.DisplayHz = $hz
    }
    return $out
}

function Get-BatteryTemp {
    $out = Invoke-Shell -Command "dumpsys battery | grep -i temperature"
    $m = [regex]::Match($out, 'temperature:\s*(\d+)')
    if ($m.Success) { return [math]::Round([int]$m.Groups[1].Value / 10.0, 1) }
    return $null
}

function Get-CpuGHz {
    # 大核当前频率（GHz）：不写死 policy7，取所有 cpufreq 策略当前频率的最大值；
    # 没有 policy 目录的老内核退回 cpu*/cpufreq。读不到返回 $null
    $out = Invoke-Shell -Command 'cat /sys/devices/system/cpu/cpufreq/policy*/scaling_cur_freq /sys/devices/system/cpu/cpu*/cpufreq/scaling_cur_freq 2>/dev/null | sort -n | tail -1'
    $m = [regex]::Match($out, '(\d{4,})')
    if ($m.Success) {
        $ghz = [math]::Round([int64]$m.Groups[1].Value / 1000000.0, 2)
        if ($ghz -gt 0) { return $ghz }
    }
    return $null
}

# ---------------- 配置 ----------------
$cfg = @{ Left = -1; Top = -1 }
if (Test-Path -LiteralPath $script:CfgPath) {
    try {
        $loaded = Get-Content -LiteralPath $script:CfgPath -Raw | ConvertFrom-Json
        if ($null -ne $loaded.Left) { $cfg.Left = [int]$loaded.Left }
        if ($null -ne $loaded.Top) { $cfg.Top = [int]$loaded.Top }
    }
    catch { Write-Verbose "读取窗口位置配置失败，用默认位置: $($_.Exception.Message)" }
}

# ---------------- 初始化采集 ----------------
$null = Invoke-Shell -Command 'dumpsys SurfaceFlinger --timestats -enable'
$null = Invoke-Shell -Command 'dumpsys SurfaceFlinger --timestats -clear'

# ---------------- CSV ----------------
$csvPath = $Csv
$csvAuto = -not $csvPath
$csvHeader = '时间,帧率,刷新率,5%低帧,电池温度C'
if ($csvAuto) {
    $logDir = Join-Path $script:Dir 'fps-logs'
    if (-not (Test-Path -LiteralPath $logDir)) { $null = New-Item -ItemType Directory -Path $logDir }
    $csvPath = Join-Path $logDir ("fps-" + (Get-Date).ToString('yyyyMMdd') + ".csv")
}
elseif (-not [System.IO.Path]::IsPathRooted($csvPath)) {
    $csvPath = Join-Path $script:Dir $csvPath
}
if (-not (Test-Path -LiteralPath $csvPath)) {
    $csvHeader | Out-File -LiteralPath $csvPath -Encoding UTF8
}

# ---------------- 浮窗 ----------------
$form = $null; $lblFps = $null; $lblUnit = $null; $lblHz = $null; $lblInfo = $null; $pic = $null; $status = $null; $tray = $null

if (-not $Console) {
    Add-Type -AssemblyName System.Windows.Forms
    Add-Type -AssemblyName System.Drawing

    $form = New-Object System.Windows.Forms.Form
    $form.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::None
    $form.StartPosition = [System.Windows.Forms.FormStartPosition]::Manual
    $form.TopMost = $true
    $form.ShowInTaskbar = $false
    $form.BackColor = [System.Drawing.Color]::FromArgb(18, 18, 18)
    $form.Opacity = 1.0
    $form.Width = 340
    $form.Height = 152

    $wa = [System.Windows.Forms.Screen]::PrimaryScreen.WorkingArea
    if ($cfg.Left -ge 0 -and $cfg.Top -ge 0 -and $cfg.Left -lt $wa.Right - 100 -and $cfg.Top -lt $wa.Bottom - 50) {
        $form.Left = $cfg.Left
        $form.Top = $cfg.Top
    }
    else {
        $form.Left = $wa.Right - $form.Width - 40
        $form.Top = $wa.Top + 40
    }

    $lblFps = New-Object System.Windows.Forms.Label
    $lblFps.AutoSize = $false
    $lblFps.SetBounds(12, 0, 168, 60)
    $lblFps.Font = New-Object System.Drawing.Font('Segoe UI', 32, [System.Drawing.FontStyle]::Bold)
    $lblFps.ForeColor = [System.Drawing.Color]::FromArgb(80, 230, 120)
    $lblFps.BackColor = [System.Drawing.Color]::Transparent
    $lblFps.Text = '--'

    $lblUnit = New-Object System.Windows.Forms.Label
    $lblUnit.AutoSize = $false
    $lblUnit.SetBounds(150, 42, 32, 18)
    $lblUnit.Font = New-Object System.Drawing.Font('Segoe UI', 8)
    $lblUnit.ForeColor = [System.Drawing.Color]::FromArgb(150, 150, 150)
    $lblUnit.BackColor = [System.Drawing.Color]::Transparent
    $lblUnit.Text = 'fps'

    $lblHz = New-Object System.Windows.Forms.Label
    $lblHz.AutoSize = $false
    $lblHz.SetBounds(206, 6, 126, 26)
    $lblHz.Font = New-Object System.Drawing.Font('Segoe UI', 11, [System.Drawing.FontStyle]::Bold)
    $lblHz.ForeColor = [System.Drawing.Color]::White
    $lblHz.BackColor = [System.Drawing.Color]::Transparent
    $lblHz.Text = '-- Hz'

    $status = New-Object System.Windows.Forms.Label
    $status.AutoSize = $false
    $status.SetBounds(206, 32, 126, 18)
    $status.Font = New-Object System.Drawing.Font('Segoe UI', 8)
    $status.ForeColor = [System.Drawing.Color]::FromArgb(160, 160, 160)
    $status.BackColor = [System.Drawing.Color]::Transparent
    $status.Text = '连接中'

    $pic = New-Object System.Windows.Forms.PictureBox
    $pic.SetBounds(10, 62, 320, 56)
    $pic.BackColor = [System.Drawing.Color]::FromArgb(26, 26, 26)

    $lblInfo = New-Object System.Windows.Forms.Label
    $lblInfo.AutoSize = $false
    $lblInfo.SetBounds(12, 122, 318, 24)
    $lblInfo.Font = New-Object System.Drawing.Font('Segoe UI', 8.5)
    $lblInfo.ForeColor = [System.Drawing.Color]::FromArgb(170, 170, 170)
    $lblInfo.BackColor = [System.Drawing.Color]::Transparent
    $lblInfo.Text = '等待数据'

    $form.Controls.AddRange(@($lblFps, $lblUnit, $lblHz, $status, $pic, $lblInfo))

    $form.Add_Paint({
            param($s, $e)
            $pen = New-Object System.Drawing.Pen ([System.Drawing.Color]::FromArgb(75, 255, 255, 255)), 1
            $e.Graphics.DrawRectangle($pen, 0, 0, ($s.Width - 1), ($s.Height - 1))
            $pen.Dispose()
        })

    $pic.Add_Paint({
            param($sender, $e)
            $g = $e.Graphics
            $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
            $w = $sender.Width
            $h = $sender.Height
            $scaleMax = 135.0
            $penRef = New-Object System.Drawing.Pen ([System.Drawing.Color]::FromArgb(60, 255, 255, 255)), 1
            $penRef.DashStyle = [System.Drawing.Drawing2D.DashStyle]::Dash
            $yRef = $h - [int](60.0 / $scaleMax * $h)
            $g.DrawLine($penRef, 0, $yRef, $w, $yRef)
            $penRef.Dispose()

            $data = $script:History
            if ($data.Count -ge 2) {
                $pts = New-Object 'System.Drawing.PointF[]' $data.Count
                $step = ($w - 2) / [double]([math]::Max(1, $data.Count - 1))
                $n = $data.Count
                for ($i = 0; $i -lt $n; $i++) {
                    $x = [single](($w - 1) - ($n - 1 - $i) * $step)
                    $v = [double]$data[$i]
                    if ($v -gt $scaleMax) { $v = $scaleMax }
                    $y = [single]($h - 2 - ($v / $scaleMax * ($h - 4)))
                    $pts[$i] = New-Object System.Drawing.PointF($x, $y)
                }
                $pen = New-Object System.Drawing.Pen ([System.Drawing.Color]::FromArgb(80, 230, 120)), 1.6
                $g.DrawLines($pen, $pts)
                $pen.Dispose()
            }
        })

    $script:drag = $false
    $script:dragPoint = New-Object System.Drawing.Point(0, 0)
    $onDown = { param($s, $e) $script:drag = $true; $script:dragPoint = $e.Location }
    $onMove = {
        param($s, $e)
        if ($script:drag) {
            $p = $script:form.PointToScreen($e.Location)
            $script:form.Location = New-Object System.Drawing.Point(($p.X - $script:dragPoint.X), ($p.Y - $script:dragPoint.Y))
        }
    }
    $onUp = {
        param($s, $e)
        $script:drag = $false
        $c = @{ Left = $script:form.Left; Top = $script:form.Top }
        try { $c | ConvertTo-Json | Out-File -LiteralPath $script:CfgPath -Encoding UTF8 } catch { Write-Verbose "保存窗口位置失败: $($_.Exception.Message)" }
    }

    $script:form = $form
    foreach ($ctl in @($form, $lblFps, $lblUnit, $lblHz, $status, $lblInfo, $pic)) {
        $ctl.Add_MouseDown($onDown)
        $ctl.Add_MouseMove($onMove)
        $ctl.Add_MouseUp($onUp)
    }

    if (-not $NoTray) {
        $tray = New-Object System.Windows.Forms.NotifyIcon
        $tray.Icon = [System.Drawing.SystemIcons]::Application
        $tray.Text = '三角洲 | 帧率浮窗'
        $tray.Visible = $true
        $menu = New-Object System.Windows.Forms.ContextMenuStrip
        $miToggle = $menu.Items.Add('显示 / 隐藏')
        $miExit = $menu.Items.Add('退出')
        $tray.ContextMenuStrip = $menu
        $miToggle.add_Click({
                if ($script:form.Visible) { $script:form.Hide() }
                else { $script:form.Show(); $script:form.TopMost = $true }
            })
        $miExit.add_Click({ $script:ExitRequested = $true })
        $tray.add_MouseDoubleClick({
                if ($script:form.Visible) { $script:form.Hide() }
                else { $script:form.Show(); $script:form.TopMost = $true }
            })
    }

    $form.Show()
    $form.TopMost = $true
    $form.Activate()
    [System.Windows.Forms.Application]::DoEvents()
}

# ---------------- 主循环 ----------------
$prevTotal = $null
$prevJank = $null
$prevTime = $null
$temp = $null
$cpuGHz = $null
$tick = 0
$failStreak = 0
$low5 = $null
$fps = $null
$jankRate = $null
$hz = 0
$lastClear = Get-Date
$zeroStreak = 0
$ResetIntervalSec = 110

$runStart = Get-Date
while (-not $script:ExitRequested) {
  try {
    $tick++
    $loopStart = Get-Date
    if ($Seconds -gt 0 -and ((Get-Date) - $runStart).TotalSeconds -ge $Seconds) { break }

    if ($failStreak -ge 3) {
        $null = Repair-Device
    }

    $dump = $null
    try {
        $dump = Invoke-Shell -Command 'dumpsys SurfaceFlinger --timestats -dump'
    }
    catch {
        $dump = $null
    }

    if (-not $dump -or $dump -match 'device offline|not found|error:') {
        $failStreak++
        if ($Console) { Write-Host "[$((Get-Date).ToString('HH:mm:ss'))] 设备离线，重试中..." -ForegroundColor Yellow }
        if (-not $Console) {
            $status.Text = '设备离线'
            $status.ForeColor = [System.Drawing.Color]::FromArgb(230, 140, 90)
            [System.Windows.Forms.Application]::DoEvents()
        }
        Start-Sleep -Milliseconds 1200
        continue
    }

    $failStreak = 0
    $cur = Get-LayerStats -Text $dump -Pkg $Package -Preferred $script:Layer
    $now = Get-Date

    if ($cur.Found) {
        if ($cur.Layer -ne $script:Layer) { $script:Layer = $cur.Layer; $prevTotal = $null }
        if ($cur.DisplayHz -ge 24) { $hz = $cur.DisplayHz }
        if ($tick % 5 -eq 1) {
            $t = Get-BatteryTemp
            if ($null -ne $t) { $temp = $t }
            $c = Get-CpuGHz
            if ($null -ne $c) { $cpuGHz = $c }
        }

        $deltaNow = -1
        if ($null -ne $prevTotal) { $deltaNow = $cur.TotalFrames - $prevTotal }

        if ($null -ne $prevTotal -and $cur.TotalFrames -ge $prevTotal) {
            $dt = ($now - $prevTime).TotalSeconds
            if ($dt -gt 0.25) {
                $df = $cur.TotalFrames - $prevTotal
                $dj = $cur.Janky - $prevJank
                $fpsCand = [math]::Round($df / $dt, 1)
                $sampleOk = ($dt -ge 0.4 -and $dt -le 4.0 -and $fpsCand -ge 5 -and $fpsCand -le 180)
                if ($sampleOk) {
                    $fps = $fpsCand
                    # 抖动帧占比（原 dfm-fps-monitor.ps1 的"抖动%"）：这一拍 jankyFrames 增量 / 新增帧数
                    $jankRate = if ($dj -ge 0) { [math]::Round(100.0 * $dj / $df, 1) } else { $null }
                    $null = $script:History.Add([double]$fps)
                    while ($script:History.Count -gt $script:MaxHistory) { $script:History.RemoveAt(0) }

                    $recent = @()
                    $take = [math]::Min(60, $script:History.Count)
                    for ($k = $script:History.Count - $take; $k -lt $script:History.Count; $k++) { $recent += [double]$script:History[$k] }
                    if ($recent.Count -ge 3) {
                        $rs = $recent | Sort-Object
                        $idx = [int][math]::Floor($rs.Count * 0.05)
                        if ($idx -ge $rs.Count) { $idx = $rs.Count - 1 }
                        $low5 = [math]::Round($rs[$idx], 1)
                    }
                }
                else {
                    $fps = $null
                }
            }
        }
        $prevTotal = $cur.TotalFrames
        $prevJank = $cur.Janky
        $prevTime = $now

        # 计数冻结 / 缓冲写满时，清空统计并重新建基线（Android 16 的 timestats 会停更）
        if ($null -ne $deltaNow -and $deltaNow -le 0) { $zeroStreak++ } else { $zeroStreak = 0 }
        if ($zeroStreak -ge 2 -or ((Get-Date) - $lastClear).TotalSeconds -ge $ResetIntervalSec) {
            $null = Invoke-Shell -Command 'dumpsys SurfaceFlinger --timestats -clear'
            $null = Invoke-Shell -Command 'dumpsys SurfaceFlinger --timestats -enable'
            $script:Layer = ''
            $prevTotal = $null
            $prevJank = $null
            $prevTime = $null
            $zeroStreak = 0
            $lastClear = Get-Date
            # 立刻重取一次基线，避免重置后出现 1 秒空档
            $d2 = Invoke-Shell -Command 'dumpsys SurfaceFlinger --timestats -dump'
            if ($d2 -and $d2 -notmatch 'device offline') {
                $c2 = Get-LayerStats -Text $d2 -Pkg $Package -Preferred ''
                if ($c2.Found) {
                    $script:Layer = $c2.Layer
                    $prevTotal = $c2.TotalFrames
                    $prevJank = $c2.Janky
                    $prevTime = Get-Date
                }
            }
        }

        if ($null -ne $fps) {
            if ($Console) {
                $jankText = if ($null -eq $jankRate) { '-' } else { "$jankRate%" }
                $cpuText = if ($null -eq $cpuGHz) { '-' } else { "$cpuGHz GHz" }
                Write-Host ("[{0}] FPS {1,6} | {2,3}Hz | 5%低 {3,6} | 抖动 {4,6} | 大核 {5} | 电池 {6}C" -f (Get-Date).ToString('HH:mm:ss'), $fps, $hz, $low5, $jankText, $cpuText, $temp)
            }
            $rowTime = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
            if ($csvAuto) {
                # 默认按天写：跨午夜切到新一天的文件。路径只在启动时算一次的话，整晚都会追加进昨天的文件
                $dayPath = Join-Path $logDir ("fps-" + (Get-Date).ToString('yyyyMMdd') + ".csv")
                if ($dayPath -ne $csvPath) {
                    $csvPath = $dayPath
                    if (-not (Test-Path -LiteralPath $csvPath)) { $csvHeader | Out-File -LiteralPath $csvPath -Encoding UTF8 }
                }
            }
            if ($rowTime -ne $script:lastRowTime) {
                $script:lastRowTime = $rowTime
                $row = "{0},{1},{2},{3},{4}" -f $rowTime, $fps, $hz, $low5, $temp
                $row | Out-File -LiteralPath $csvPath -Encoding UTF8 -Append
            }

            if (-not $Console) {
                $lblFps.Text = [string]$fps
                if ($fps -lt 40) { $lblFps.ForeColor = [System.Drawing.Color]::FromArgb(240, 90, 90) }
                elseif ($hz -gt 0 -and $fps -lt $hz * 0.9) { $lblFps.ForeColor = [System.Drawing.Color]::FromArgb(250, 190, 80) }
                else { $lblFps.ForeColor = [System.Drawing.Color]::FromArgb(80, 230, 120) }

                $lblHz.Text = "$hz Hz"
                $status.Text = '运行中'
                $status.ForeColor = [System.Drawing.Color]::FromArgb(140, 200, 150)
                $info = "5%低帧 $low5"
                if ($null -ne $jankRate) { $info += "   抖动 $jankRate%" }
                if ($null -ne $cpuGHz) { $info += "   大核 $cpuGHz GHz" }
                if ($null -ne $temp) { $info += "   电池 $temp°C" }
                $lblInfo.Text = $info
            }
        }
    }
    else {
        if (-not $Console) {
            $lblFps.Text = '--'
            $lblHz.Text = '未运行'
            $status.Text = '游戏未在前台'
            $lblInfo.Text = '等待游戏启动'
        }
        $prevTotal = $null
        $prevJank = $null
        if ($null -ne $fps -and $fps -gt 0) {
            $null = $script:History.Add([double]$fps)
            while ($script:History.Count -gt $script:MaxHistory) { $script:History.RemoveAt(0) }
        }
    }

    if (-not $Console) {
        $pic.Invalidate()
        [System.Windows.Forms.Application]::DoEvents()
    }

    $elapsed = ((Get-Date) - $loopStart).TotalMilliseconds
    $sleep = $IntervalMs - [int]$elapsed
    if ($sleep -lt 60) { $sleep = 60 }
    Start-Sleep -Milliseconds $sleep
  }
  catch {
    try {
      ("[{0}] {1}" -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'), $_.Exception.Message) |
        Out-File -LiteralPath (Join-Path $script:Dir 'overlay-error.log') -Encoding UTF8 -Append
    }
    catch { Write-Verbose "写 overlay-error.log 失败: $($_.Exception.Message)" }
    Start-Sleep -Milliseconds 1000
  }
}

if ($tray) { $tray.Visible = $false; $tray.Dispose() }
if ($form) {
    $c = @{ Left = $form.Left; Top = $form.Top }
    try { $c | ConvertTo-Json | Out-File -LiteralPath $script:CfgPath -Encoding UTF8 } catch { Write-Verbose "保存窗口位置失败: $($_.Exception.Message)" }
    $form.Close(); $form.Dispose()
}
if ($Console) { "CSV: $csvPath" }
