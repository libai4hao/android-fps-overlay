#Requires -Version 5.1
<#
.SYNOPSIS
    一键部署并启动手机端帧率浮层（PC 端入口，薄包装）。

.DESCRIPTION
    真正的逻辑只有一份，在 tools/start-mobile.ps1：设备探测、8 个设备端文件清单、
    pkill/pgrep 整行锚定、启动后自检都在那里。本脚本只保留历史文件名，以及
    start-mobile.ps1 没有的 -Wireless 便利参数，然后转调过去。

    以前这里是它的精简复制：文件清单和锚定写法各写一份，改一边漏一边，
    干净设备上少推 awk 之类的问题只有到这里才会暴露。1.8.12 起收成薄包装。

.EXAMPLE
    pwsh -File tools\pc-overlay\手机帧率显示_启动.ps1

.EXAMPLE
    pwsh -File tools\pc-overlay\手机帧率显示_启动.ps1 -Wireless 192.168.1.5:5555 -Package com.example.game
#>
[CmdletBinding()]
param(
    [string]$Adb,
    [string]$Wireless,
    [string]$Serial,
    [string]$Package
)

$ErrorActionPreference = 'Stop'

# -Wireless 是本入口独有的便利参数：先 adb connect 一次，再交给 start-mobile.ps1。
if ($Wireless) {
    $adbExe = $Adb
    if (-not $adbExe) {
        if ($env:ADB_PATH -and (Test-Path -LiteralPath $env:ADB_PATH)) { $adbExe = $env:ADB_PATH }
        else {
            $cmd = Get-Command adb -ErrorAction SilentlyContinue
            if ($cmd) { $adbExe = $cmd.Source }
        }
    }
    if (-not $adbExe) { throw '找不到 adb：请用 -Adb 指定路径，或设置 ADB_PATH 环境变量。' }
    & $adbExe connect $Wireless | Out-Null
    if (-not $Serial) { $Serial = $Wireless }
}

$startMobile = Join-Path (Split-Path -Parent $PSCommandPath) '..\start-mobile.ps1'
if (-not (Test-Path -LiteralPath $startMobile)) { throw "缺少 $startMobile：tools/ 目录不完整。" }

$forward = @{}
if ($Adb) { $forward['Adb'] = $Adb }
if ($Serial) { $forward['Serial'] = $Serial }
if ($Package) { $forward['Package'] = $Package }

& $startMobile @forward
exit $LASTEXITCODE
