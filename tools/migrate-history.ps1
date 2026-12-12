#Requires -Version 5.1
<#
.SYNOPSIS
    把更早的历史 CSV 并进 App 的 files/history，历史页就能看到换包名 / 换签名之前的对局。
.DESCRIPTION
    采集脚本一直双写到两个地方：
      /sdcard/Download/DFM-FPS/                       公开目录，人看，卸载重装都不受影响
      /sdcard/Android/data/<包名>/files/history/      App 历史页唯一的数据源，卸载会连目录一起清

    所以"历史页只有最近几天"通常不是数据丢了，是 App 那份起点晚（换包名 1.7.5、或换签名
    卸载重装），而公开目录里那份一直全着。这个脚本把公开目录（可再加旧包目录）里的 CSV
    按天并进 App 目录：

      - 一律改名成 `fps-YYYYMMDD-import.csv`（占用就 `-import-2`），不碰采集侧正在写的
        `fps-YYYYMMDD.csv`，也不占用它的 `-v1` / `-2` 后缀；
      - 按"同一拍"（前五列 time,fps,hz,sf_avg,note）去重，所以两个目录重叠的那段时间
        不会写两遍，重复跑也不会越导越多；
      - 九列的老文件（`-v1.csv`）原样保留表头，App 按表头解析，老数据照样能算出对局；
      - 权限补到 2775 / 664，App 与脚本是两个 uid，缺了这两行历史页读不到。

    只读源目录、只往 App 的 history/ 里加新文件；不动 App 数据之外的东西，也不删任何文件。
.PARAMETER Serial
    指定设备序列号。多台在线时必填。
.PARAMETER Adb
    adb 可执行文件路径，默认自动探测。
.PARAMETER Source
    源目录，默认 /sdcard/Download/DFM-FPS。
.PARAMETER IncludeLegacy
    同时把旧包名（com.doubao.fpsoverlay）的 files/history 算进来。
    旧包卸载之后那个目录会被系统删掉，要迁就趁没卸载前跑。
.PARAMETER DryRun
    只打印计划（哪些文件、多少行是新的），不往手机上写。
.EXAMPLE
    pwsh -File tools\migrate-history.ps1 -DryRun
.EXAMPLE
    pwsh -File tools\migrate-history.ps1
.EXAMPLE
    pwsh -File tools\migrate-history.ps1 -IncludeLegacy -Serial 3d3426d2
#>
[CmdletBinding()]
param(
    [string]$Serial,
    [string]$Adb,
    [string]$Source = '/sdcard/Download/DFM-FPS',
    [switch]$IncludeLegacy,
    [switch]$DryRun
)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false
. (Join-Path $PSScriptRoot 'lib\Common.ps1')

$appPkg = 'com.libai4hao.fpsoverlay'
$legacyPkg = 'com.doubao.fpsoverlay'
$destDir = "/sdcard/Android/data/$appPkg/files/history"

function Write-Step([string]$Msg) { Write-Host "[migrate] $Msg" -ForegroundColor Cyan }

function Invoke-Adb([string[]]$AdbArgs) {
    $out = & $script:adb -s $script:dev @AdbArgs 2>&1 | Out-String
    return [pscustomobject]@{ Ok = ($LASTEXITCODE -eq 0); Text = $out.Trim() }
}

# `stat -c '%s %n' <dir>/*.csv`：一次调用拿到名字与字节数，不解析 ls 的日期列
# （toybox ls 的时间格式随 locale 变，玩具机与真机还不一样）。
function Get-DeviceCsv([string]$Dir) {
    $r = Invoke-Adb @('shell', "stat -c '%s %n' $Dir/*.csv 2>/dev/null")
    $items = @()
    foreach ($line in ($r.Text -split "`r?`n")) {
        if ($line -match '^(\d+)\s+(.+)$') {
            $items += [pscustomobject]@{
                Name = ($Matches[2].Trim() -split '/')[-1]
                Size = [int64]$Matches[1]
                Path = $Matches[2].Trim()
            }
        }
    }
    return $items
}

function Get-DeviceFile([string]$Remote, [string]$LocalDir) {
    $p = Invoke-Adb @('pull', $Remote, $LocalDir)
    if (-not $p.Ok) { throw "拉取失败：$Remote`n$($p.Text)" }
    return (Join-Path $LocalDir (($Remote -split '/')[-1]))
}

$adb = Resolve-AdbPath -Given $Adb
$dev = Select-AdbDevice -Devices (Get-AdbDeviceList -AdbPath $adb) -Serial $Serial

$pkg = Invoke-Adb @('shell', "pm list packages $appPkg 2>/dev/null")
if (-not ($pkg.Text -match [regex]::Escape("package:$appPkg"))) {
    throw "手机上没装 $appPkg。history/ 由 App 建，先装 App 再迁移。"
}

$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ("fps-migrate-" + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Path $tmp -Force | Out-Null
Write-Step "设备 $dev，工作目录 $tmp"

# ---- 源与目标：先把各目录的文件清点出来 ----
$srcs = @()
$srcs += [pscustomobject]@{ Label = '公开目录'; Dir = $Source }
if ($IncludeLegacy) {
    $srcs += [pscustomobject]@{ Label = '旧包目录'; Dir = "/sdcard/Android/data/$legacyPkg/files/history" }
}

$destItems = @(Get-DeviceCsv $destDir)
$destNames = @($destItems | ForEach-Object { $_.Name })
Write-Step "App 历史目录：$(@($destItems).Count) 个文件"

$sources = @()
foreach ($s in $srcs) {
    $exists = Invoke-Adb @('shell', "ls -d $($s.Dir) 2>/dev/null")
    if (-not $exists.Ok -or -not $exists.Text.Trim()) {
        Write-Host "   跳过 $($s.Label)（$($s.Dir) 不存在）" -ForegroundColor Yellow
        continue
    }
    $items = @(Get-DeviceCsv $s.Dir)
    Write-Step "$($s.Label)：$($s.Dir) → $(@($items).Count) 个 CSV"
    $sources += [pscustomobject]@{ Label = $s.Label; Dir = $s.Dir; Items = $items }
}

if (@($sources).Count -eq 0) { throw '没有可迁移的源目录。' }

# ---- 计划：每个源文件挑一个不撞车的导入名 ----
$plan = @()
$taken = @($destNames)
foreach ($src in $sources) {
    $files = @($src.Items | ForEach-Object { [pscustomobject]@{ Name = $_.Name; Size = $_.Size } })
    foreach ($p in (Get-HistoryImportPlan -Files $files -ExistingNames $taken)) {
        $taken += $p.Target
        $plan += [pscustomobject]@{
            Label = $src.Label
            Dir = $src.Dir
            Source = $p.Source
            Target = $p.Target
            Date = $p.Date
            Size = $p.Size
        }
    }
}

if (@($plan).Count -eq 0) {
    Write-Step '源目录里没有历史 CSV（fps-YYYYMMDD*.csv），没什么可迁的。'
    Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
    exit 0
}

# ---- 每天"已经有哪些拍"：目标目录当天的所有文件（-2 / -v1 / 之前导过的）都算 ----
$dayKnown = @{}
foreach ($d in @($plan | ForEach-Object { $_.Date } | Sort-Object -Unique)) {
    $lines = New-Object 'System.Collections.Generic.List[string]'
    foreach ($it in $destItems) {
        if ((Get-HistoryCsvDate -Name $it.Name) -ne $d) { continue }
        $local = Get-DeviceFile $it.Path $tmp
        foreach ($l in [System.IO.File]::ReadAllLines($local)) { [void]$lines.Add($l) }
    }
    $dayKnown[$d] = $lines
}

$written = @()
$skipped = @()
foreach ($item in $plan) {
    $known = $dayKnown[$item.Date]
    $local = Get-DeviceFile (($item.Dir) + '/' + $item.Source) $tmp
    $all = [System.IO.File]::ReadAllLines($local)
    $fresh = Select-HistoryFreshLines -Lines $all -ExistingLines $known.ToArray()
    if (@($fresh.Lines).Count -eq 0) {
        $skipped += $item
        Write-Host ("   {0} ← {1}：{2} 行全部已存在，跳过" -f $item.Target, $item.Source, $fresh.Dropped) -ForegroundColor DarkGray
        continue
    }
    Write-Host ("   {0} ← {1}：新 {2} 行，重复 {3} 行" -f $item.Target, $item.Source, @($fresh.Lines).Count, $fresh.Dropped)
    $written += [pscustomobject]@{ Item = $item; Fresh = $fresh }
    foreach ($l in $fresh.Lines) { [void]$known.Add($l) }
}

if ($DryRun) {
    Write-Step '（-DryRun，没有写入手机）'
    Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
    exit 0
}

if (@($written).Count -eq 0) {
    Write-Step '没有新数据要导入。'
    Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
    exit 0
}

# ---- 写入：先 push 成同目录的隐藏临时名，再改名；权限补到 664 / 2775 ----
$mk = Invoke-Adb @('shell', "mkdir -p $destDir")
if (-not $mk.Ok) { throw "建目录失败：$($mk.Text)" }
Invoke-Adb @('shell', "chmod 2775 $destDir 2>/dev/null") | Out-Null

$okCount = 0
foreach ($w in $written) {
    $item = $w.Item
    $fresh = $w.Fresh
    $text = ''
    if ($fresh.Header) { $text = $fresh.Header + "`n" }
    foreach ($l in $fresh.Lines) { $text += ($l + "`n") }
    $localOut = Join-Path $tmp $item.Target
    [System.IO.File]::WriteAllText($localOut, $text, (New-Object System.Text.UTF8Encoding($false)))

    $tmpRemote = "$destDir/.$($item.Target).tmp"
    $push = Invoke-Adb @('push', $localOut, $tmpRemote)
    if (-not $push.Ok) { throw "push 失败：$($item.Target)`n$($push.Text)" }
    $mv = Invoke-Adb @('shell', "mv -f $tmpRemote $destDir/$($item.Target)")
    if (-not $mv.Ok) { throw "改名失败：$($item.Target)`n$($mv.Text)" }
    Invoke-Adb @('shell', "chmod 664 $destDir/$($item.Target) 2>/dev/null") | Out-Null

    $stat = (Invoke-Adb @('shell', "stat -c '%s' $destDir/$($item.Target) 2>/dev/null")).Text.Trim()
    if (-not $stat -or [int64]$stat -le 0) { throw "写入后文件是空的：$($item.Target)" }
    $okCount++
    Write-Step ("写入 {0}（{1} 字节，新 {2} 行）" -f $item.Target, $stat, @($fresh.Lines).Count)
}

Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue

Write-Host ''
$days = @($written | ForEach-Object { $_.Item.Date } | Sort-Object -Unique)
Write-Host ("完成：导入 $okCount 个文件，覆盖 $(@($days).Count) 天（{0}），跳过 $(@($skipped).Count) 个。" -f ($days -join ', ')) -ForegroundColor Green
Write-Host '到手机上打开 App 的历史页即可看到；页面在读数据时会自动刷新，不用重启。' -ForegroundColor Green
exit 0
