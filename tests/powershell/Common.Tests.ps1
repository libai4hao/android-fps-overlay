#Requires -Version 5.1
<#
.SYNOPSIS
    tools/lib/Common.ps1 的单元测试（Pester 5 / 6 通用）。
.DESCRIPTION
    不在真机上跑：设备列表、CSV 行、目录结构全部用字符串与临时目录构造。
    运行：pwsh -File tests/run-tests.ps1 -Only Pester
#>

BeforeAll {
    $root = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
    . (Join-Path $root 'tools\lib\Common.ps1')
    $script:IsWin = [System.IO.Path]::DirectorySeparatorChar -eq '\'
}

Describe 'ConvertFrom-AdbDevices' {
    It '解析在线 / 离线 / 未授权设备，跳过表头与守护进程日志' {
        $lines = @(
            '* daemon not running; starting now at tcp:5037',
            '* daemon started successfully',
            'List of devices attached',
            "ABC123`tdevice",
            "192.0.2.10:5555`tdevice",
            "OFFLINE1`toffline",
            "UNAUTH1`tunauthorized",
            ''
        )
        $d = ConvertFrom-AdbDevices -Lines $lines
        $d.Count | Should -Be 4
        ($d | Where-Object Serial -EQ 'ABC123').State | Should -Be 'device'
        ($d | Where-Object Serial -EQ 'OFFLINE1').State | Should -Be 'offline'
        ($d | Where-Object Serial -EQ 'UNAUTH1').State | Should -Be 'unauthorized'
    }

    It '忽略无法识别的行' {
        $d = ConvertFrom-AdbDevices -Lines @('random noise', 'adb server version mismatch')
        $d.Count | Should -Be 0
    }
}

Describe 'Select-AdbDevice' {
    BeforeAll {
        $script:one = @([pscustomobject]@{ Serial = 'A1'; State = 'device' })
        $script:two = @(
            [pscustomobject]@{ Serial = 'A1'; State = 'device' },
            [pscustomobject]@{ Serial = 'B2'; State = 'device' }
        )
        $script:mixed = @(
            [pscustomobject]@{ Serial = 'A1'; State = 'device' },
            [pscustomobject]@{ Serial = 'C3'; State = 'offline' }
        )
    }

    It '唯一在线设备直接返回' {
        Select-AdbDevice -Devices $script:one | Should -Be 'A1'
    }

    It '指定序列号时返回该设备' {
        Select-AdbDevice -Devices $script:two -Serial 'B2' | Should -Be 'B2'
    }

    It '指定了离线设备时报错' {
        { Select-AdbDevice -Devices $script:mixed -Serial 'C3' } | Should -Throw '*不在线*'
    }

    It '没有在线设备时报错' {
        { Select-AdbDevice -Devices @() } | Should -Throw '*没有在线设备*'
    }

    It '多台在线且未指定时报错，避免误操作' {
        { Select-AdbDevice -Devices $script:two } | Should -Throw '*多台设备*'
    }
}

Describe 'ConvertFrom-FpsCsvLines' {
    It '跳过表头、exit_game 与非法行' {
        $lines = @(
            'time,fps,hz,sf_avg,note',
            '21:03:44,118,120,122.8,ok',
            '21:03:45,119,120,122.5,ok',
            '21:03:46,,,,exit_game',
            '21:03:47,--,0,-,-',
            'truncated,123'
        )
        $r = ConvertFrom-FpsCsvLines -Lines $lines
        $r.Count | Should -Be 2
        $r[0].Fps | Should -Be 118
        $r[0].Hz | Should -Be '120'
        $r[1].Note | Should -Be 'ok'
    }

    It 'v1 五列文件的新增列为空（不是 0）' {
        $r = ConvertFrom-FpsCsvLines -Lines @('21:00:01,120,120,121.0,ok')
        $r[0].Dropped | Should -BeNullOrEmpty
        $r[0].IntervalP95 | Should -BeNullOrEmpty
    }

    It 'v2 表头按列名取丢帧与 P95，空字段保留为 $null' {
        $lines = @(
            'time,fps,hz,sf_avg,note,dropped,jank,interval_p95,latency_p95',
            '21:00:01,120,120,121.0,ok,0,0,17,23',
            '21:00:02,110,120,120.0,ok,3,1,33,41',
            '21:00:03,0,0,-,stall,,,,',
            '21:00:04,,,,exit_game,,,,'
        )
        $r = ConvertFrom-FpsCsvLines -Lines $lines
        $r.Count | Should -Be 3
        $r[1].Dropped | Should -Be 3
        $r[1].Jank | Should -Be 1
        $r[1].IntervalP95 | Should -Be 33
        $r[2].Dropped | Should -BeNullOrEmpty
        $r[2].LatencyP95 | Should -BeNullOrEmpty
    }

    It 'v4 表头追加 mono_ms / session，老文件这两列为空' {
        $r = ConvertFrom-FpsCsvLines -Lines @(
            'time,fps,hz,sf_avg,note,dropped,jank,interval_p95,latency_p95,pkg,mono_ms,session',
            '21:00:01,120,120,121.0,ok,0,0,17,23,com.a.game,3000000000,1700000000-42',
            '21:00:02,110,120,120.0,ok,1,0,33,41,com.a.game,3000001000,1700000000-42'
        )
        $r.Count | Should -Be 2
        $r[0].IntervalP95 | Should -Be 17
        $r[0].MonoMs | Should -Be '3000000000'
        $r[0].Session | Should -Be '1700000000-42'
        $r[1].MonoMs | Should -Be '3000001000'
        $old = ConvertFrom-FpsCsvLines -Lines @('21:00:01,120,120,121.0,ok')
        $old[0].MonoMs | Should -BeNullOrEmpty
        $old[0].Session | Should -BeNullOrEmpty
    }
}

Describe 'Get-FpsSummary' {
    BeforeAll {
        $script:rows = ConvertFrom-FpsCsvLines -Lines @(
            'time,fps,hz,sf_avg,note',
            '21:00:01,120,120,121.0,ok',
            '21:00:02,118,120,120.5,ok',
            '21:00:03,30,60,29.6,ok',
            '21:00:04,0,0,-,-'
        )
    }

    It '统计均值 / 极值 / 占比，0 值样本被排除' {
        $s = Get-FpsSummary -Rows $script:rows
        $s.Count | Should -Be 3
        $s.Average | Should -Be 89.3
        $s.Min | Should -Be 30
        $s.Max | Should -Be 120
        $s.PctHigh | Should -Be 66.7
        $s.PctLow | Should -Be 33.3
    }

    It '空输入返回零值而不是除零' {
        $s = Get-FpsSummary -Rows @()
        $s.Count | Should -Be 0
        $s.Average | Should -Be 0
        $s.LowRows.Count | Should -Be 0
    }

    It 'Top 限制低帧样本条数' {
        $many = ConvertFrom-FpsCsvLines -Lines @(
            'time,fps,hz,sf_avg,note',
            '1,10,120,10,ok', '2,20,120,20,ok', '3,30,120,30,ok'
        )
        $s = Get-FpsSummary -Rows $many -Top 2
        $s.LowRows.Count | Should -Be 2
    }

    It 'stall（0 帧）计入条数与低帧占比，并排在低帧列表最前' {
        $rows = ConvertFrom-FpsCsvLines -Lines @(
            'time,fps,hz,sf_avg,note',
            '21:00:01,120,120,121.0,ok',
            '21:00:02,0,0,-,stall',
            '21:00:03,3,60,3.0,stall',
            '21:00:04,90,120,90.2,ok'
        )
        $s = Get-FpsSummary -Rows $rows
        $s.Count | Should -Be 4
        $s.Min | Should -Be 0
        @($s.LowRows)[0].Fps | Should -Be 0
        @($s.LowRows)[1].Fps | Should -Be 3
    }

    It '汇总 v2 列：丢帧/卡顿合计与 P95 中位' {
        $rows = ConvertFrom-FpsCsvLines -Lines @(
            'time,fps,hz,sf_avg,note,dropped,jank,interval_p95,latency_p95',
            '1,120,120,121,ok,0,0,17,23',
            '2,110,120,120,ok,3,1,33,41',
            '3,90,120,100,ok,1,0,25,31'
        )
        $s = Get-FpsSummary -Rows $rows
        $s.DroppedTotal | Should -Be 4
        $s.JankTotal | Should -Be 1
        $s.IntervalP95Median | Should -Be 25
        $s.LatencyP95Median | Should -Be 31
    }

    It 'v1 文件没有丢帧列时汇总为 $null，不能报成 0' {
        $rows = ConvertFrom-FpsCsvLines -Lines @(
            'time,fps,hz,sf_avg,note',
            '1,120,120,121,ok'
        )
        $s = Get-FpsSummary -Rows $rows
        $s.DroppedTotal | Should -BeNullOrEmpty
        $s.IntervalP95Median | Should -BeNullOrEmpty
    }
}

Describe 'Find-AndroidTool' {
    It '按平台补全扩展名后能找到工具' {
        $dir = Join-Path $TestDrive 'bt'
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
        $name = if ($script:IsWin) { 'aapt2.exe' } else { 'aapt2' }
        Set-Content -LiteralPath (Join-Path $dir $name) -Value 'stub'
        Find-AndroidTool -Dir $dir -Name 'aapt2' | Should -Not -BeNullOrEmpty
    }

    It '找不到时返回空' {
        $dir = Join-Path $TestDrive 'empty'
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
        Find-AndroidTool -Dir $dir -Name 'd8' | Should -BeNullOrEmpty
    }
}

Describe 'Get-BuildToolsDir' {
    BeforeAll {
        $script:sdk = Join-Path $TestDrive 'sdk'
        foreach ($v in @('30.0.3', '33.0.2', '34.0.0')) {
            New-Item -ItemType Directory -Force -Path (Join-Path $script:sdk "build-tools\$v") | Out-Null
        }
    }

    It '默认取最高版本' {
        (Get-BuildToolsDir -SdkRoot $script:sdk) | Split-Path -Leaf | Should -Be '34.0.0'
    }

    It '指定版本时返回该目录' {
        (Get-BuildToolsDir -SdkRoot $script:sdk -Version '33.0.2') | Split-Path -Leaf | Should -Be '33.0.2'
    }

    It '版本不存在时报错' {
        { Get-BuildToolsDir -SdkRoot $script:sdk -Version '99.0.0' } | Should -Throw '*不存在*'
    }
}

Describe 'Get-AndroidJarPath' {
    BeforeAll {
        $script:sdk2 = Join-Path $TestDrive 'sdk2'
        foreach ($api in @(33, 34)) {
            $p = Join-Path $script:sdk2 "platforms\android-$api"
            New-Item -ItemType Directory -Force -Path $p | Out-Null
            Set-Content -LiteralPath (Join-Path $p 'android.jar') -Value ''
        }
    }

    It '优先 android-34' {
        (Get-AndroidJarPath -SdkRoot $script:sdk2 -PreferApi 34) | Should -Match 'android-34'
    }

    It '偏好版本缺失时回退到已安装的最高版本' {
        (Get-AndroidJarPath -SdkRoot $script:sdk2 -PreferApi 31) | Should -Match 'android-34'
    }
}

Describe 'ConvertFrom-JdkVersion' {
    It '解析 1.x 老版本写法' {
        ConvertFrom-JdkVersion -Text 'javac 1.8.0_221' | Should -Be 8
    }

    It '解析现代版本号' {
        ConvertFrom-JdkVersion -Text 'javac 17.0.21' | Should -Be 17
        ConvertFrom-JdkVersion -Text 'javac 21' | Should -Be 21
    }

    It '解析不了时返回 0' {
        ConvertFrom-JdkVersion -Text 'openjdk version "17.0.1"' | Should -Be 0
        ConvertFrom-JdkVersion -Text '' | Should -Be 0
    }
}

Describe 'SDK / JDK 参数校验' {
    It 'SDK 目录不存在时报错' {
        { Get-AndroidSdkRoot -Given (Join-Path $TestDrive 'nope') } | Should -Throw '*不存在*'
    }

    It '目录里没有 build-tools 时判为非 SDK' {
        $d = Join-Path $TestDrive 'notsdk'
        New-Item -ItemType Directory -Force -Path $d | Out-Null
        { Get-AndroidSdkRoot -Given $d } | Should -Throw '*build-tools*'
    }

    It 'JDK 目录缺少 javac 时报错' {
        $d = Join-Path $TestDrive 'notjdk'
        New-Item -ItemType Directory -Force -Path (Join-Path $d 'bin') | Out-Null
        { Get-JdkRoot -Given $d } | Should -Throw '*javac*'
    }
}

Describe 'Resolve-AdbPath' {
    It '指定了不存在的路径时报错' {
        { Resolve-AdbPath -Given (Join-Path $TestDrive 'no-adb') } | Should -Throw '*不存在*'
    }
}

Describe 'Get-SmokeCheckState' {
    It '进程/窗口/守护/读数齐全且新鲜时通过' {
        $s = Get-SmokeCheckState -ProcLine '2' -WinLine '1' -GuardLine '1' -Reading '-- 0' -AgeSec 0
        $s.ProcOk | Should -BeTrue
        $s.WinOk | Should -BeTrue
        $s.GuardOk | Should -BeTrue
        $s.ReadOk | Should -BeTrue
        $s.FreshOk | Should -BeTrue
        $s.Passed | Should -BeTrue
    }

    It '进程行为空时失败' {
        (Get-SmokeCheckState -ProcLine '' -WinLine '7f2' -Reading '119 120').ProcOk | Should -BeFalse
    }

    It '进程计数为 0 时失败（计数须大于 0）' {
        (Get-SmokeCheckState -ProcLine '0' -WinLine '7f2' -Reading '119 120').ProcOk | Should -BeFalse
    }

    It '窗口行为空时失败' {
        (Get-SmokeCheckState -ProcLine '2' -WinLine '' -Reading '119 120').WinOk | Should -BeFalse
    }

    It '守护进程计数为 0 时失败' {
        $s = Get-SmokeCheckState -ProcLine '1' -WinLine '1' -GuardLine '0' -Reading '119 120' -AgeSec 1
        $s.GuardOk | Should -BeFalse
        $s.Passed | Should -BeFalse
    }

    It '没传 GuardLine 时不把守护进程算进结论' {
        (Get-SmokeCheckState -ProcLine '1' -WinLine '1' -Reading '119 120' -AgeSec 1).Passed | Should -BeTrue
    }

    It '读数为空串时失败且不抛异常' {
        $s = Get-SmokeCheckState -ProcLine '2' -WinLine '7f2' -Reading ''
        $s.ReadOk | Should -BeFalse
        $s.Passed | Should -BeFalse
    }

    It '读数格式不合法（缺 hz / 半截写入）时失败' {
        (Get-SmokeCheckState -ProcLine '1' -WinLine '1' -Reading '119').ReadOk | Should -BeFalse
        (Get-SmokeCheckState -ProcLine '1' -WinLine '1' -Reading '11').ReadOk | Should -BeFalse
        (Get-SmokeCheckState -ProcLine '1' -WinLine '1' -Reading 'abc 120').ReadOk | Should -BeFalse
    }

    It 'fps 超过 180 时失败' {
        (Get-SmokeCheckState -ProcLine '1' -WinLine '1' -Reading '220 240').ReadOk | Should -BeFalse
        (Get-SmokeCheckState -ProcLine '1' -WinLine '1' -Reading '180 240').ReadOk | Should -BeTrue
    }

    It '读数超过 6 秒没更新时判为过期（旧文件不能让自检假通过）' {
        $s = Get-SmokeCheckState -ProcLine '1' -WinLine '1' -Reading '119 120' -AgeSec 7
        $s.FreshOk | Should -BeFalse
        $s.Passed | Should -BeFalse
        (Get-SmokeCheckState -ProcLine '1' -WinLine '1' -Reading '119 120' -AgeSec 6).Passed | Should -BeTrue
    }

    It '读数第三列是帧间隔 P95：数字或 - 合法，其它内容失败' {
        (Get-SmokeCheckState -ProcLine '1' -WinLine '1' -Reading '119 120 16' -AgeSec 1).ReadOk | Should -BeTrue
        (Get-SmokeCheckState -ProcLine '1' -WinLine '1' -Reading '119 120 16.5' -AgeSec 1).ReadOk | Should -BeTrue
        (Get-SmokeCheckState -ProcLine '1' -WinLine '1' -Reading '119 120 -' -AgeSec 1).ReadOk | Should -BeTrue
        (Get-SmokeCheckState -ProcLine '1' -WinLine '1' -Reading '119 120 abc' -AgeSec 1).ReadOk | Should -BeFalse
        # 老采集脚本只写两列，必须继续算合法
        (Get-SmokeCheckState -ProcLine '1' -WinLine '1' -Reading '119 120' -AgeSec 1).ReadOk | Should -BeTrue
        # 1.6.0 起采集侧写五列（卡顿% + 电池℃）：装上新脚本后自检不能因此报"格式非法"
        (Get-SmokeCheckState -ProcLine '1' -WinLine '1' -Reading '119 120 16.5 1.2 27' -AgeSec 1).ReadOk | Should -BeTrue
        (Get-SmokeCheckState -ProcLine '1' -WinLine '1' -Reading '119 120 - - -' -AgeSec 1).ReadOk | Should -BeTrue
        # 多出第六列、或列里塞了非数字，仍要判非法（否则半截写入/串行文件会被当成有效读数）
        (Get-SmokeCheckState -ProcLine '1' -WinLine '1' -Reading '119 120 16.5 1.2 27 junk' -AgeSec 1).ReadOk | Should -BeFalse
    }

    It '读数是 --（不在游戏）时不拿 6 秒新鲜度卡它（采集侧只写一拍）' {
        # 真机上踩过：部署完不在游戏里，fpsd 的 idle 分支写完 "-- 0" 就不再刷新，
        # 自检跑到第 7 秒必然报"读数已 7 秒没更新"，把正常状态判成失败。
        $s = Get-SmokeCheckState -ProcLine '2' -WinLine '1' -GuardLine '1' -Reading '-- 0' -AgeSec 120
        $s.Idle | Should -BeTrue
        $s.FreshOk | Should -BeTrue
        $s.Passed | Should -BeTrue
        # 探针完全取不到时间时仍然是 Unknown
        (Get-SmokeCheckState -ProcLine '2' -WinLine '1' -GuardLine '1' -Reading '-- 0' -AgeSec -1).Passed | Should -BeFalse
        # 有数字的读数不受影响，照旧按 6 秒判
        (Get-SmokeCheckState -ProcLine '1' -WinLine '1' -Reading '119 120' -AgeSec 120).Passed | Should -BeFalse
    }

    It '探针没取到时间（AgeSec -1）判为 Unknown，不能算通过' {
        $s = Get-SmokeCheckState -ProcLine '1' -WinLine '1' -Reading '119 120' -AgeSec -1
        $s.FreshKnown | Should -BeFalse
        $s.FreshOk | Should -BeFalse
        $s.Passed | Should -BeFalse
    }
}

Describe 'ConvertFrom-DaemonProbe' {
    It '正常输出解析出两个计数' {
        $p = ConvertFrom-DaemonProbe -Text "2 1`n"
        $p.Known | Should -BeTrue
        $p.Fpsd | Should -Be 2
        $p.Guard | Should -Be 1
    }

    It '计数为 0 是"确认没有"，与"查不到"区分开' {
        $p = ConvertFrom-DaemonProbe -Text '0 1'
        $p.Known | Should -BeTrue
        $p.Fpsd | Should -Be 0
    }

    It 'adb 失败（$null）是 Unknown' {
        $p = ConvertFrom-DaemonProbe -Text $null
        $p.Known | Should -BeFalse
        $p.Reason | Should -Match 'adb'
    }

    It '空输出与无法解析的输出都是 Unknown，而不是 0 个进程' {
        $p = ConvertFrom-DaemonProbe -Text ''
        $p.Known | Should -BeFalse
        $p.Fpsd | Should -BeNullOrEmpty
        $p.Reason | Should -Match '空'
        (ConvertFrom-DaemonProbe -Text 'error: device offline').Known | Should -BeFalse
        (ConvertFrom-DaemonProbe -Text '2').Known | Should -BeFalse
    }
}

Describe 'Resolve-SigningConfig' {
    BeforeAll {
        $script:dbg = Join-Path ([System.IO.Path]::GetTempPath()) 'debug.jks'
    }

    It '没给 keystore 时返回调试签名配置' {
        $s = Resolve-SigningConfig -DebugKeystorePath $script:dbg
        $s.Mode | Should -Be 'debug'
        $s.Alias | Should -Be 'fps'
        $s.Keystore | Should -Be $script:dbg
        $s.StorePass | Should -Be 'android'
        $s.KeyPass | Should -Be 'android'
    }

    It '调试口令可由 -DebugPass 覆盖' {
        (Resolve-SigningConfig -DebugKeystorePath $script:dbg -DebugPass 'other').StorePass | Should -Be 'other'
    }

    It '-Release 缺 -KeystorePath 直接报错（不允许退回调试签名）' {
        { Resolve-SigningConfig -Release -DebugKeystorePath $script:dbg } |
            Should -Throw '*Release*KeystorePath*'
    }

    It '给了 keystore 路径但缺口令时报错' {
        $ks = Join-Path $TestDrive 'r.jks'
        Set-Content -LiteralPath $ks -Value 'x' -NoNewline
        { Resolve-SigningConfig -KeystorePath $ks } | Should -Throw '*KeystorePass*'
    }

    It 'keystore 不存在时报错并带上路径' {
        { Resolve-SigningConfig -KeystorePath (Join-Path $TestDrive 'nope.jks') -KeystorePass 'p' } |
            Should -Throw '*keystore 不存在*'
    }

    It '完整发布参数返回 release 配置，keypass 默认跟随 storepass' {
        $ks = Join-Path $TestDrive 'rel.jks'
        Set-Content -LiteralPath $ks -Value 'x' -NoNewline
        $s = Resolve-SigningConfig -Release -KeystorePath $ks -KeystorePass 'sp'
        $s.Mode | Should -Be 'release'
        $s.Alias | Should -Be 'fps'
        $s.StorePass | Should -Be 'sp'
        $s.KeyPass | Should -Be 'sp'
        $s.Keystore | Should -Be ([System.IO.Path]::GetFullPath($ks))
    }

    It '单独给 -KeyPass 时优先使用它' {
        $ks = Join-Path $TestDrive 'rel2.jks'
        Set-Content -LiteralPath $ks -Value 'x' -NoNewline
        $s = Resolve-SigningConfig -KeystorePath $ks -KeystorePass 'sp' -KeyPass 'kp' -KeyAlias 'game'
        $s.Mode | Should -Be 'release'
        $s.Alias | Should -Be 'game'
        $s.KeyPass | Should -Be 'kp'
    }
}

Describe 'Resolve-KeystorePass' {
    It '命令行给的口令优先' {
        Resolve-KeystorePass -KeystorePath (Join-Path $TestDrive 'k.jks') -Given 'fromArg' -EnvName '' | Should -Be 'fromArg'
    }

    It '没给参数时读环境变量' {
        [System.Environment]::SetEnvironmentVariable('FPS_TEST_PASS_X', 'fromEnv')
        try {
            Resolve-KeystorePass -KeystorePath (Join-Path $TestDrive 'k.jks') -EnvName 'FPS_TEST_PASS_X' | Should -Be 'fromEnv'
        } finally {
            [System.Environment]::SetEnvironmentVariable('FPS_TEST_PASS_X', $null)
        }
    }

    It '环境变量也没有时读 keystore 旁的 .pass 首行' {
        $ks = Join-Path $TestDrive 'side.jks'
        Set-Content -LiteralPath $ks -Value 'x' -NoNewline
        Set-Content -LiteralPath ($ks + '.pass') -Value "  fromFile  `nsecond line" -Encoding utf8
        Resolve-KeystorePass -KeystorePath $ks -EnvName '' | Should -Be 'fromFile'
    }

    It '三个来源都没有时返回空串（由调用方报错）' {
        Resolve-KeystorePass -KeystorePath (Join-Path $TestDrive 'none.jks') -EnvName '' | Should -Be ''
    }
}

Describe 'ConvertFrom-AdbInstallFailure' {
    It '签名不一致（两种常见文案）都归到 SignatureMismatch' {
        ConvertFrom-AdbInstallFailure -Text 'adb: failed to install app.apk: Failure [INSTALL_FAILED_UPDATE_INCOMPATIBLE: Package com.libai4hao.fpsoverlay signatures do not match previously installed version; ignoring!]' |
            Should -Be 'SignatureMismatch'
        ConvertFrom-AdbInstallFailure -Text 'install failed: signatures do not match' | Should -Be 'SignatureMismatch'
    }

    It 'versionCode 更低归到 VersionDowngrade' {
        ConvertFrom-AdbInstallFailure -Text 'Failure [INSTALL_FAILED_VERSION_DOWNGRADE]' | Should -Be 'VersionDowngrade'
    }

    It '其它失败原样归到 Other，不瞎猜成"要卸载"' {
        ConvertFrom-AdbInstallFailure -Text 'Failure [INSTALL_FAILED_INSUFFICIENT_STORAGE]' | Should -Be 'Other'
        ConvertFrom-AdbInstallFailure -Text 'error: no devices/emulators found' | Should -Be 'Other'
        ConvertFrom-AdbInstallFailure -Text '' | Should -Be 'Other'
    }
}

Describe 'Compare-VersionString' {
    It '相同版本返回 0，缺的段按 0 补齐' {
        Compare-VersionString -Left '1.4.8' -Right '1.4.8' | Should -Be 0
        Compare-VersionString -Left '1.4' -Right '1.4.0' | Should -Be 0
    }

    It '按数字比大小，不按字符串' {
        Compare-VersionString -Left '1.10' -Right '1.9' | Should -Be 1
        Compare-VersionString -Left '1.4.7' -Right '1.4.10' | Should -Be -1
    }

    It '解析不出来时返回 0（比不出来，不能拿它跳过安装）' {
        Compare-VersionString -Left '' -Right '1.4.8' | Should -Be 0
        Compare-VersionString -Left '1.4.8-beta' -Right '1.4.8' | Should -Be 0
    }
}

Describe 'Test-AndroidPackageName' {
    It '接受常见包名' {
        Test-AndroidPackageName -Name 'com.tencent.tmgp.dfm' | Should -BeTrue
        Test-AndroidPackageName -Name 'com.example.game_2' | Should -BeTrue
        Test-AndroidPackageName -Name 'a.b' | Should -BeTrue
    }

    It '拒绝单段、数字开头、空串' {
        Test-AndroidPackageName -Name 'game' | Should -BeFalse
        Test-AndroidPackageName -Name 'com.2game.app' | Should -BeFalse
        Test-AndroidPackageName -Name '' | Should -BeFalse
        Test-AndroidPackageName -Name '  ' | Should -BeFalse
    }

    It '拒绝能拼出 shell 命令的字符' {
        Test-AndroidPackageName -Name 'com.example.game; reboot' | Should -BeFalse
        Test-AndroidPackageName -Name 'com.example.game && rm -rf /data/local/tmp/x' | Should -BeFalse
        Test-AndroidPackageName -Name "com.example.game`nreboot" | Should -BeFalse
        Test-AndroidPackageName -Name 'com.example.$(reboot)' | Should -BeFalse
        Test-AndroidPackageName -Name 'com.example.`game' | Should -BeFalse
    }
}

Describe 'ConvertFrom-OverlayState' {
    It '解析完整的五行' {
        $s = ConvertFrom-OverlayState -Text 'beat=1765400000 attached=1 retry=0 stopping=0 pos=top_right'
        $s.Beat | Should -Be 1765400000
        $s.Attached | Should -BeTrue
        $s.Retry | Should -Be 0
        $s.Stopping | Should -BeFalse
        $s.Pos | Should -Be 'top_right'
    }

    It '关闭中：stopping=1、未挂载、重试 7 次' {
        $s = ConvertFrom-OverlayState -Text 'beat=1765400005 attached=0 retry=7 stopping=1 pos=bottom_left'
        $s.Attached | Should -BeFalse
        $s.Retry | Should -Be 7
        $s.Stopping | Should -BeTrue
        $s.Pos | Should -Be 'bottom_left'
    }

    It '末尾换行、缺 pos 也能解析（Pos 为空串）' {
        $s = ConvertFrom-OverlayState -Text "beat=42 attached=1 retry=0 stopping=0`n"
        $s.Beat | Should -Be 42
        $s.Pos | Should -Be ''
    }

    It '缺 beat 视为没有状态，返回 $null' {
        ConvertFrom-OverlayState -Text 'attached=1 retry=0 stopping=0 pos=top_left' | Should -BeNullOrEmpty
    }

    It 'beat 不是整数返回 $null（不能当成 0）' {
        ConvertFrom-OverlayState -Text 'beat=abc attached=1 retry=0 stopping=0 pos=top_left' | Should -BeNullOrEmpty
    }

    It '空串与 $null 返回 $null' {
        ConvertFrom-OverlayState -Text '' | Should -BeNullOrEmpty
        ConvertFrom-OverlayState -Text $null | Should -BeNullOrEmpty
    }
}

Describe 'Get-HistoryCsvDate' {
    It '认 fps- + 8 位数字 + .csv，后缀不限' {
        Get-HistoryCsvDate -Name 'fps-20261212.csv' | Should -Be '20261212'
        Get-HistoryCsvDate -Name 'fps-20261212-2.csv' | Should -Be '20261212'
        Get-HistoryCsvDate -Name 'fps-20261212-v1.csv' | Should -Be '20261212'
        Get-HistoryCsvDate -Name 'fps-20261212-v1-2.csv' | Should -Be '20261212'
        Get-HistoryCsvDate -Name 'fps-20261212-import.csv' | Should -Be '20261212'
        Get-HistoryCsvDate -Name 'fps-20261212-import-2.csv' | Should -Be '20261212'
    }

    It '不是历史文件的一律 $null（不能靠名字猜日期）' {
        Get-HistoryCsvDate -Name 'fps-2026.csv' | Should -BeNullOrEmpty
        Get-HistoryCsvDate -Name 'fps-2026121.csv' | Should -BeNullOrEmpty
        Get-HistoryCsvDate -Name 'fps-20261212.txt' | Should -BeNullOrEmpty
        Get-HistoryCsvDate -Name 'notes-fps-20261212.csv' | Should -BeNullOrEmpty
        Get-HistoryCsvDate -Name 'fps-2026121x.csv' | Should -BeNullOrEmpty
        Get-HistoryCsvDate -Name '' | Should -BeNullOrEmpty
        Get-HistoryCsvDate -Name $null | Should -BeNullOrEmpty
    }
}

Describe 'Get-HistoryImportName' {
    It '默认 fps-YYYYMMDD-import.csv' {
        Get-HistoryImportName -Date '20261212' | Should -Be 'fps-20261212-import.csv'
    }

    It '占用就顺延 -import-2、-import-3' {
        $taken = @('fps-20261212-import.csv', 'fps-20261212-import-2.csv')
        Get-HistoryImportName -Date '20261212' -Taken $taken | Should -Be 'fps-20261212-import-3.csv'
    }

    It '不占用采集侧的 -v1 / -2 后缀' {
        $taken = @('fps-20261212.csv', 'fps-20261212-v1.csv', 'fps-20261212-2.csv')
        Get-HistoryImportName -Date '20261212' -Taken $taken | Should -Be 'fps-20261212-import.csv'
    }
}

Describe 'Get-HistoryImportPlan' {
    It '每天一个导入名，跳过非历史文件' {
        $files = @(
            [pscustomobject]@{ Name = 'fps-20261210.csv'; Size = 100 },
            [pscustomobject]@{ Name = 'fps-20261210-v1.csv'; Size = 50 },
            [pscustomobject]@{ Name = 'readme.txt'; Size = 1 }
        )
        $p = Get-HistoryImportPlan -Files $files -ExistingNames @()
        $p.Count | Should -Be 2
        $p[0].Target | Should -Be 'fps-20261210-import.csv'
        $p[1].Target | Should -Be 'fps-20261210-import-2.csv'
        $p[1].Date | Should -Be '20261210'
    }

    It '目标里已有的名字不重用' {
        $files = @([pscustomobject]@{ Name = 'fps-20261212.csv'; Size = 10 })
        $p = Get-HistoryImportPlan -Files $files -ExistingNames @('fps-20261212-import.csv')
        $p[0].Target | Should -Be 'fps-20261212-import-2.csv'
    }
}

Describe 'Get-HistoryLineKey' {
    It '前五列拼 key：九列老文件与十列新文件的同一拍得到同一个 key' {
        $v1 = Get-HistoryLineKey -Line '12:00:00,118,120,120.0,ok'
        $v3 = Get-HistoryLineKey -Line '12:00:00,118,120,120.0,ok,0,0,16,20,com.a.game'
        $v1 | Should -Be '12:00:00|118|120|120.0|ok'
        $v3 | Should -Be $v1
    }

    It '表头、空行、列数不够返回 $null' {
        Get-HistoryLineKey -Line 'time,fps,hz,sf_avg,note' | Should -BeNullOrEmpty
        Get-HistoryLineKey -Line '   ' | Should -BeNullOrEmpty
        Get-HistoryLineKey -Line '12:00:00,118' | Should -BeNullOrEmpty
        Get-HistoryLineKey -Line $null | Should -BeNullOrEmpty
    }
}

Describe 'Select-HistoryFreshLines' {
    It '剔除目标目录已有的拍，保留表头' {
        $src = @(
            'time,fps,hz,sf_avg,note',
            '12:00:00,118,120,120.0,ok',
            '12:00:01,119,120,120.0,ok'
        )
        $exist = @('12:00:01,119,120,120.0,ok,,,,,com.a.game')
        $r = Select-HistoryFreshLines -Lines $src -ExistingLines $exist
        $r.Header | Should -Be 'time,fps,hz,sf_avg,note'
        @($r.Lines).Count | Should -Be 1
        $r.Lines[0] | Should -Be '12:00:00,118,120,120.0,ok'
        $r.Dropped | Should -Be 1
    }

    It '源文件内部重复也去重（同一拍写了两遍只留一条）' {
        $src = @('12:00:00,118,120,120.0,ok', '12:00:00,118,120,120.0,ok')
        $r = Select-HistoryFreshLines -Lines $src -ExistingLines @()
        @($r.Lines).Count | Should -Be 1
        $r.Dropped | Should -Be 1
    }

    It '全都已存在时返回 0 行（重复跑导入不会写重）' {
        $src = @('12:00:00,118,120,120.0,ok')
        $r = Select-HistoryFreshLines -Lines $src -ExistingLines $src
        @($r.Lines).Count | Should -Be 0
    }

    It '坏行（列不够）丢掉，不算新数据' {
        $r = Select-HistoryFreshLines -Lines @('12:00:00,118') -ExistingLines @()
        @($r.Lines).Count | Should -Be 0
        $r.Dropped | Should -Be 1
    }
}

Describe 'Get-GitHubReleaseAssetUrl' {
    It 'latest 用 /releases/latest/download/<asset>' {
        Get-GitHubReleaseAssetUrl -Repo 'o/r' -Asset 'app.apk' |
            Should -Be 'https://github.com/o/r/releases/latest/download/app.apk'
    }

    It '指定标签用 /releases/download/<tag>/<asset>' {
        Get-GitHubReleaseAssetUrl -Repo 'o/r' -Asset 'app.apk.sha256' -Tag 'v1.8.0' |
            Should -Be 'https://github.com/o/r/releases/download/v1.8.0/app.apk.sha256'
    }

    It '空标签按 latest 处理' {
        Get-GitHubReleaseAssetUrl -Repo 'o/r' -Asset 'app.apk' -Tag '' |
            Should -Be 'https://github.com/o/r/releases/latest/download/app.apk'
    }

    It '仓库名带 .. 或不是 owner/repo 直接拒绝' {
        { Get-GitHubReleaseAssetUrl -Repo 'o/r/../evil' -Asset 'app.apk' } | Should -Throw
        { Get-GitHubReleaseAssetUrl -Repo '../evil' -Asset 'app.apk' } | Should -Throw
        { Get-GitHubReleaseAssetUrl -Repo 'o r' -Asset 'app.apk' } | Should -Throw
    }

    It '标签或资产名想拼路径直接拒绝' {
        { Get-GitHubReleaseAssetUrl -Repo 'o/r' -Asset 'app.apk' -Tag '../../x' } | Should -Throw
        { Get-GitHubReleaseAssetUrl -Repo 'o/r' -Asset 'a b.apk' } | Should -Throw
        { Get-GitHubReleaseAssetUrl -Repo 'o/r' -Asset '..' } | Should -Throw
    }
}

Describe 'ConvertFrom-Sha256Text' {
    It 'sha256sum 格式取首 token 并转小写' {
        $h = 'BA7816BF8F01CFEA414140DE5DAE2223B00361A396177A9CB410FF61F20015AD'
        ConvertFrom-Sha256Text -Text "$h  app.apk`n" | Should -Be $h.ToLowerInvariant()
    }

    It '只有哈希本身也认' {
        $h = 'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad'
        ConvertFrom-Sha256Text -Text $h | Should -Be $h
    }

    It '太短、含非十六进制、空与 null 一律空串（调用方必须拒装）' {
        ConvertFrom-Sha256Text -Text 'abc  app.apk' | Should -Be ''
        ConvertFrom-Sha256Text -Text ('0' * 63 + 'g  app.apk') | Should -Be ''
        ConvertFrom-Sha256Text -Text '   ' | Should -Be ''
        ConvertFrom-Sha256Text -Text $null | Should -Be ''
    }
}

Describe 'Test-OverlayPermissionAllowed' {
    It 'allow 输出为已授权' {
        Test-OverlayPermissionAllowed -AppOpsOutput 'SYSTEM_ALERT_WINDOW: allow' | Should -BeTrue
        Test-OverlayPermissionAllowed -AppOpsOutput 'SYSTEM_ALERT_WINDOW: allow; time=+1s' | Should -BeTrue
    }

    It 'deny / ignore / 空 / 无此权限项都算未授权' {
        Test-OverlayPermissionAllowed -AppOpsOutput 'SYSTEM_ALERT_WINDOW: deny' | Should -BeFalse
        Test-OverlayPermissionAllowed -AppOpsOutput 'SYSTEM_ALERT_WINDOW: ignore' | Should -BeFalse
        Test-OverlayPermissionAllowed -AppOpsOutput 'No operations.' | Should -BeFalse
        Test-OverlayPermissionAllowed -AppOpsOutput '' | Should -BeFalse
        Test-OverlayPermissionAllowed -AppOpsOutput $null | Should -BeFalse
    }
}

Describe 'Shizuku 依赖还原（Get-ShizukuDeps / Get-ShizukuDepStatus）' {
    It '清单固定四个 13.1.5 jar，URL / SHA-256 与 libs/README.md 表格逐项一致' {
        $deps = @(Get-ShizukuDeps)
        $deps.Count | Should -Be 4
        (@($deps | ForEach-Object { $_.Artifact }) -join ',') | Should -Be 'api,provider,aidl,shared'
        $readme = Get-Content (Join-Path $root 'libs\README.md') -Raw -Encoding UTF8
        foreach ($d in $deps) {
            $d.JarName | Should -Be "shizuku-$($d.Artifact)-13.1.5.jar"
            $d.Url | Should -Be "https://repo1.maven.org/maven2/dev/rikka/shizuku/$($d.Artifact)/13.1.5/$($d.Artifact)-13.1.5.aar"
            $d.AarSha256 | Should -Match '^[0-9a-f]{64}$'
            $d.JarSha256 | Should -Match '^[0-9a-f]{64}$'
            $readme | Should -Match ([regex]::Escape('`' + $d.JarName + '`'))
            $readme | Should -Match ([regex]::Escape($d.AarSha256))
            $readme | Should -Match ([regex]::Escape($d.JarSha256))
        }
    }

    It '空目录：四个 jar 都报 Missing，Ok=false' {
        $tmp = Join-Path ([IO.Path]::GetTempPath()) ('deps-empty-' + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Force -Path $tmp | Out-Null
        try {
            $st = Get-ShizukuDepStatus -LibsDir $tmp
            $st.Ok | Should -BeFalse
            $st.Missing.Count | Should -Be 4
            $st.BadHash.Count | Should -Be 0
        } finally { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue }
    }

    It '内容不对：记为 BadHash 而不是 Missing' {
        $tmp = Join-Path ([IO.Path]::GetTempPath()) ('deps-bad-' + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Force -Path $tmp | Out-Null
        try {
            Set-Content -LiteralPath (Join-Path $tmp 'shizuku-api-13.1.5.jar') -Value 'not a jar' -Encoding Ascii
            $st = Get-ShizukuDepStatus -LibsDir $tmp
            $st.Ok | Should -BeFalse
            $st.BadHash | Should -Contain 'shizuku-api-13.1.5.jar'
            $st.Missing.Count | Should -Be 3
        } finally { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue }
    }

    It '仓库 libs/ 四个 jar 齐全且 SHA-256 对得上' {
        $st = Get-ShizukuDepStatus -LibsDir (Join-Path $root 'libs')
        $st.Ok | Should -BeTrue
    }

    It 'Get-FileSha256Hex：缺失 / 空路径返回空串，正常文件返回 64 位小写十六进制' {
        Get-FileSha256Hex -Path (Join-Path $root 'no_such_file.bin') | Should -Be ''
        Get-FileSha256Hex -Path '' | Should -Be ''
        Get-FileSha256Hex -Path $null | Should -Be ''
        $hash = Get-FileSha256Hex -Path (Join-Path $root 'libs\README.md')
        $hash | Should -Match '^[0-9a-f]{64}$'
    }
}

Describe 'Resolve-OverlayServiceStart（1.8.5 启动失败分类）' {
    It '正常启动：exit 0 且无失败特征 → none' {
        $r = Resolve-OverlayServiceStart -ExitCode 0 -Output 'Starting service: Intent { cmp=com.libai4hao.fpsoverlay/.OverlayService }'
        $r.Ok | Should -BeTrue
        $r.Action | Should -Be 'none'
        $r.OldService | Should -BeFalse
    }

    It '旧版本服务未导出（not exported）→ silent_activity，且标记 OldService' {
        $r = Resolve-OverlayServiceStart -ExitCode 0 -Output "java.lang.SecurityException: Permission Denial: startForegroundService() not exported from uid 10234`n`trequires android.permission.START_SERVICES"
        $r.Ok | Should -BeFalse
        $r.Action | Should -Be 'silent_activity'
        $r.OldService | Should -BeTrue
    }

    It '权限拒绝 / SecurityException / Requires permission 也归旧服务' {
        foreach ($out in @('Permission Denial: starting Intent', 'java.lang.SecurityException: denied', 'Requires permission: FOREGROUND_SERVICE_SPECIAL_USE')) {
            $r = Resolve-OverlayServiceStart -ExitCode 1 -Output $out
            $r.Action | Should -Be 'silent_activity'
            $r.OldService | Should -BeTrue
        }
    }

    It '进程冻结/服务找不到（Not found; no service started）归 fail，不回退静默 Activity' {
        $r = Resolve-OverlayServiceStart -ExitCode 0 -Output 'Starting service: Intent ... Not found; no service started'
        $r.Ok | Should -BeFalse
        $r.Action | Should -Be 'fail'
        $r.OldService | Should -BeFalse
    }

    It '空输出、非零退出码或普通 Error 归 fail' {
        (Resolve-OverlayServiceStart -ExitCode 0 -Output '').Action | Should -Be 'fail'
        (Resolve-OverlayServiceStart -ExitCode 1 -Output '').Action | Should -Be 'fail'
        (Resolve-OverlayServiceStart -ExitCode 0 -Output 'Error: Activity not started').Action | Should -Be 'fail'
        (Resolve-OverlayServiceStart -ExitCode 0 -Output 'Exception occurred').Action | Should -Be 'fail'
    }

    It 'Trimmed 压成单行并去掉首尾空白' {
        $r = Resolve-OverlayServiceStart -ExitCode 0 -Output "  Starting service:`n`tIntent { cmp=x }  "
        $r.Trimmed | Should -Be 'Starting service: Intent { cmp=x }'
        ($r.Trimmed -match "`n") | Should -BeFalse
    }
}