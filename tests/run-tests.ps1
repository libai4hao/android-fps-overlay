#Requires -Version 5.1
<#
.SYNOPSIS
    本地跑全部测试（CI 里按同样的命令分组执行）。

.DESCRIPTION
    两组：
      Shell  - awk/sh 解析器单测（需要 bash；Windows 上用 Git Bash）
      Pester - tools/lib/Common.ps1 的纯函数单测
    任一失败即返回非零退出码。

.PARAMETER Only
    All（默认）/ Shell / Pester。

.EXAMPLE
    pwsh -File tests\run-tests.ps1

.EXAMPLE
    pwsh -File tests\run-tests.ps1 -Only Pester
#>
[CmdletBinding()]
param(
    [ValidateSet('All', 'Shell', 'Pester')]
    [string]$Only = 'All'
)

$ErrorActionPreference = 'Stop'

$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$failed = @()

function Find-Bash {
    $c = Get-Command bash.exe -ErrorAction SilentlyContinue
    if ($c -and $c.Source -notmatch 'system32') { return $c.Source }

    # Windows 自带的 system32\bash.exe 是 WSL 启动器，优先找 Git Bash
    $git = Get-Command git.exe -ErrorAction SilentlyContinue
    if ($git) {
        $cand = Join-Path (Split-Path (Split-Path $git.Source -Parent) -Parent) 'bin\bash.exe'
        if (Test-Path -LiteralPath $cand) { return $cand }
    }
    foreach ($p in @('C:\Program Files\Git\bin\bash.exe', 'C:\Program Files (x86)\Git\bin\bash.exe')) {
        if (Test-Path -LiteralPath $p) { return $p }
    }
    return $c
}

if ($Only -in @('All', 'Shell')) {
    Write-Host '== Shell 单测（awk / sh）==' -ForegroundColor Cyan
    $bash = Find-Bash
    if (-not $bash) {
        Write-Host '   跳过：找不到 bash（Windows 装 Git for Windows 即可）' -ForegroundColor Yellow
        $failed += 'Shell（未执行）'
    } else {
        $script = (Join-Path $PSScriptRoot 'shell\run.sh').Replace('\', '/')
        & $bash $script
        if ($LASTEXITCODE -ne 0) { $failed += 'Shell' }
    }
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

Write-Host ''
if ($failed.Count -gt 0) {
    Write-Host "失败：$($failed -join '、')" -ForegroundColor Red
    exit 1
}
Write-Host '全部通过。' -ForegroundColor Green
