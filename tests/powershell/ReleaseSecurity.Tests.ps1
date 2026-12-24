#Requires -Version 5.1
<#
.SYNOPSIS
    tools/lib/ReleaseSecurity.ps1 的单元测试（发布校验门 / 版本判等）。
.DESCRIPTION
    纯函数单测：不联网、不碰设备，用临时目录构造资产。
    运行：pwsh -File tests/run-tests.ps1 -Only Pester
#>

BeforeAll {
    $root = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
    . (Join-Path $root 'tools\lib\Common.ps1')
}

Describe 'Get-ReleaseChecksumErrors' {
    It '标准发布（app.apk + app.apk.sha256，sha 第二段带 build/ 路径）应无错误' {
        $d = Join-Path $TestDrive 'ok'
        New-Item -ItemType Directory -Path $d -Force | Out-Null
        $apk = Join-Path $d 'app.apk'
        [System.IO.File]::WriteAllBytes($apk, [byte[]](1..64))
        $h = (Get-FileHash -LiteralPath $apk -Algorithm SHA256).Hash.ToLowerInvariant()
        Set-Content -LiteralPath (Join-Path $d 'app.apk.sha256') -Value ("$h  build/app.apk")
        @(Get-ReleaseChecksumErrors -WorkDir $d).Count | Should -Be 0
    }

    It '缺少 .sha256 时报错' {
        $d = Join-Path $TestDrive 'nosha'
        New-Item -ItemType Directory -Path $d -Force | Out-Null
        [System.IO.File]::WriteAllBytes((Join-Path $d 'app.apk'), [byte[]](1..32))
        $errs = @(Get-ReleaseChecksumErrors -WorkDir $d)
        $errs.Count | Should -Be 1
        $errs[0] | Should -Match 'app\.apk.*\.sha256'
    }

    It '哈希不符时报错' {
        $d = Join-Path $TestDrive 'bad'
        New-Item -ItemType Directory -Path $d -Force | Out-Null
        [System.IO.File]::WriteAllBytes((Join-Path $d 'app.apk'), [byte[]](1..32))
        Set-Content -LiteralPath (Join-Path $d 'app.apk.sha256') -Value (('0' * 64) + '  build/app.apk')
        $errs = @(Get-ReleaseChecksumErrors -WorkDir $d)
        $errs.Count | Should -Be 1
        $errs[0] | Should -Match '不匹配'
    }

    It '只有 .sha256 没有任何可上传资产时报错' {
        $d = Join-Path $TestDrive 'onlysha'
        New-Item -ItemType Directory -Path $d -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $d 'app.apk.sha256') -Value (('0' * 64) + '  build/app.apk')
        @(Get-ReleaseChecksumErrors -WorkDir $d).Count | Should -Be 1
    }
}

Describe 'Test-VersionStringEqual' {
    It '相同版本为真' { Test-VersionStringEqual -Left '1.8.17' -Right '1.8.17' | Should -BeTrue }
    It '段数不同按 0 补齐后相等为真' { Test-VersionStringEqual -Left '1.8' -Right '1.8.0' | Should -BeTrue }
    It '不同版本为假' { Test-VersionStringEqual -Left '1.8.17' -Right '1.8.18' | Should -BeFalse }
    It '任一侧含非数字（1.8.12-beta）为假' { Test-VersionStringEqual -Left '1.8.12-beta' -Right '1.8.12' | Should -BeFalse }
    It '空串为假' { Test-VersionStringEqual -Left '' -Right '1.8.17' | Should -BeFalse }
}
