#Requires -Version 5.1
<#
.SYNOPSIS
    本地跑全部测试（CI 里按同样的命令分组执行）。

.DESCRIPTION
    四组：
      Shell  - awk/sh 解析器单测（需要 bash；Windows 优先 WSL，不可用时退回 Git Bash）
      Pester - tools/lib/Common.ps1 的纯函数单测
      Java   - Reading / PosFile 的纯函数单测（需要 JDK，不需要 android.jar 与设备）
      Docs   - 文档与代码的一致性（版本号、协议列数、状态字段、阈值）
    任一失败即返回非零退出码。

.PARAMETER Only
    All（默认）/ Shell / Pester / Java / Docs。

.EXAMPLE
    pwsh -File tests\run-tests.ps1

.EXAMPLE
    pwsh -File tests\run-tests.ps1 -Only Pester
#>
[CmdletBinding()]
param(
    [ValidateSet('All', 'Shell', 'Pester', 'Java', 'Docs')]
    [string]$Only = 'All'
)

$ErrorActionPreference = 'Stop'

$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$failed = @()

function Find-GitBash {
    $c = Get-Command bash.exe -ErrorAction SilentlyContinue
    if ($c -and $c.Source -notmatch 'system32') { return $c.Source }

    # Windows 自带的 system32\bash.exe 是 WSL 启动器，这里只找 Git Bash
    $git = Get-Command git.exe -ErrorAction SilentlyContinue
    if ($git) {
        $cand = Join-Path (Split-Path (Split-Path $git.Source -Parent) -Parent) 'bin\bash.exe'
        if (Test-Path -LiteralPath $cand) { return $cand }
    }
    foreach ($p in @('C:\Program Files\Git\bin\bash.exe', 'C:\Program Files (x86)\Git\bin\bash.exe')) {
        if (Test-Path -LiteralPath $p) { return $p }
    }
    return $null
}

function Convert-ToWslPath([string]$winPath) {
    $wsl = Get-Command wsl.exe -ErrorAction SilentlyContinue
    if (-not $wsl) { return $null }
    # PowerShell 5.1 会把原生命令写到 stderr 的提示当成错误；这里只看退出码和输出
    $oldEap = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        $p = & $wsl.Source -e wslpath -u ($winPath -replace '\\', '/') 2>$null
        $rc = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $oldEap
    }
    if ($rc -ne 0 -or -not $p) { return $null }
    $first = @($p)[0].ToString().Trim()
    if ($first.StartsWith('/')) { return $first }
    return $null
}

if ($Only -in @('All', 'Shell')) {
    Write-Host '== Shell 单测（awk / sh）==' -ForegroundColor Cyan
    $scriptWin = Join-Path $PSScriptRoot 'shell\run.sh'
    $onWindows = [System.IO.Path]::DirectorySeparatorChar -eq '\'
    $ran = $false
    $shellRc = 1
    if ($onWindows) {
        # Windows 上 Git Bash 的 chmod/stat 退化且整轮很慢，优先用 WSL 跑同一份 run.sh
        $wslScript = Convert-ToWslPath $scriptWin
        if ($wslScript) {
            $oldEap = $ErrorActionPreference
            try {
                $ErrorActionPreference = 'Continue'
                & wsl.exe -e bash $wslScript
                $shellRc = $LASTEXITCODE
            } finally {
                $ErrorActionPreference = $oldEap
            }
            $ran = $true
        }
    }
    if (-not $ran) {
        $bash = if ($onWindows) { Find-GitBash } else { $c = Get-Command bash -ErrorAction SilentlyContinue; if ($c) { $c.Source } else { $null } }
        if (-not $bash) {
            Write-Host '   跳过：找不到 bash（Windows 请启用 WSL，或安装 Git for Windows）' -ForegroundColor Yellow
            $failed += 'Shell（未执行）'
        } else {
            $script = if ($onWindows) { $scriptWin.Replace('\', '/') } else { $scriptWin }
            & $bash $script
            $shellRc = $LASTEXITCODE
            $ran = $true
        }
    }
    if ($ran -and $shellRc -ne 0) { $failed += 'Shell' }
}

if ($Only -in @('All', 'Pester')) {
    Write-Host ''
    Write-Host '== Pester 单测（tools/lib/Common.ps1）==' -ForegroundColor Cyan
    $pester = Get-Module -ListAvailable Pester | Sort-Object Version -Descending | Select-Object -First 1
    if (-not $pester) {
        Write-Host '   跳过：没有 Pester，先 Install-Module Pester -Scope CurrentUser' -ForegroundColor Yellow
        $failed += 'Pester（未执行）'
    } else {
        Import-Module Pester -MinimumVersion $pester.Version
        $path = Join-Path $PSScriptRoot 'powershell'
        $result = Invoke-Pester -Path $path -PassThru
        if ($result.FailedCount -gt 0) { $failed += "Pester（失败 $($result.FailedCount)）" }
    }
}

if ($Only -in @('All', 'Java')) {
    Write-Host ''
    Write-Host '== Java 单测（Reading / PosFile，纯函数）==' -ForegroundColor Cyan
    # 同样直接 & 调用：由子脚本的 exit 码经 $LASTEXITCODE 带回
    & (Join-Path $PSScriptRoot 'java/run.ps1')
    if ($LASTEXITCODE -ne 0) { $failed += 'Java' }
}

if ($Only -in @('All', 'Docs')) {
    Write-Host ''
    Write-Host '== 文档一致性（版本号 / 协议 / 状态字段 / 阈值）==' -ForegroundColor Cyan
    # 直接 & 调用，不写 `pwsh`：5.1 机器上可能没有 pwsh；脚本里的 exit 只结束子脚本，
    # 由 $LASTEXITCODE 把结果带回来
    & (Join-Path $PSScriptRoot 'docs/check.ps1')
    if ($LASTEXITCODE -ne 0) { $failed += 'Docs' }
}

Write-Host ''
if ($failed.Count -gt 0) {
    Write-Host "失败：$($failed -join '、')" -ForegroundColor Red
    exit 1
}
Write-Host '全部通过。' -ForegroundColor Green
