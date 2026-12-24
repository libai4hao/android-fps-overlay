#Requires -Version 5.1
<#
.SYNOPSIS
    Java 纯函数单测：javac 编译 Reading / PosFile / HistoryStore / UpdatePolicy / ShizukuPolicy 与用例，然后在普通 JVM 上跑。

.DESCRIPTION
    只编译下面列出的文件（不是整个 app/src），被测的类都不 import android.*，
    所以既不需要 android.jar，也不需要设备。JDK 依次探测：JAVA_HOME、
    PATH 里的 javac、本机常见安装目录（与 tools/build-apk.ps1 同思路）。
    退出码：0 全过，非零有失败（run-tests.ps1 与 CI 据此判红）。

.EXAMPLE
    pwsh -NoProfile -File tests\java\run.ps1
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

$repoRoot = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
$isWin = ($env:OS -eq 'Windows_NT')

function Find-JavaTool([string]$Name) {
    $file = if ($isWin) { "$Name.exe" } else { $Name }
    if ($env:JAVA_HOME) {
        $p = Join-Path (Join-Path $env:JAVA_HOME 'bin') $file
        if (Test-Path -LiteralPath $p) { return $p }
    }
    $c = Get-Command $Name -ErrorAction SilentlyContinue
    if ($c) { return $c.Source }
    $bases = @('C:\Program Files\Java', 'C:\Program Files\Eclipse Adoptium', '/usr/lib/jvm')
    foreach ($base in $bases) {
        if (-not (Test-Path -LiteralPath $base)) { continue }
        $dirs = Get-ChildItem -LiteralPath $base -Directory -ErrorAction SilentlyContinue | Sort-Object Name -Descending
        foreach ($d in $dirs) {
            foreach ($rel in @('bin', 'Contents/Home/bin', 'Home/bin')) {
                $p = Join-Path (Join-Path $d.FullName $rel) $file
                if (Test-Path -LiteralPath $p) { return $p }
            }
        }
    }
    return $null
}

$javac = Find-JavaTool 'javac'
$java = Find-JavaTool 'java'
if (-not $javac -or -not $java) {
    Write-Host 'Java 单测：找不到 javac / java（装 JDK 11+，或设置 JAVA_HOME）' -ForegroundColor Red
    exit 1
}

# 路径统一用 '/'：CI 在 Linux 上跑，反斜杠会被当成文件名的一部分
$sources = @(
    'app/src/com/libai4hao/fpsoverlay/Reading.java',
    'app/src/com/libai4hao/fpsoverlay/OverlayLayout.java',
    'app/src/com/libai4hao/fpsoverlay/OverlaySample.java',
    'app/src/com/libai4hao/fpsoverlay/OverlayReader.java',
    'app/src/com/libai4hao/fpsoverlay/OverlayStateStore.java',
    'app/src/com/libai4hao/fpsoverlay/OverlayLifecycle.java',
    'app/src/com/libai4hao/fpsoverlay/PosFile.java',
    'app/src/com/libai4hao/fpsoverlay/HistoryStore.java',
    'app/src/com/libai4hao/fpsoverlay/HistoryParser.java',
    'app/src/com/libai4hao/fpsoverlay/HistoryAnalyzer.java',
    'app/src/com/libai4hao/fpsoverlay/HistoryExporter.java',
    'app/src/com/libai4hao/fpsoverlay/HistoryNaming.java',
    'app/src/com/libai4hao/fpsoverlay/HistorySelect.java',
    'app/src/com/libai4hao/fpsoverlay/LoadGate.java',
    'app/src/com/libai4hao/fpsoverlay/SettingsRepository.java',
    'app/src/com/libai4hao/fpsoverlay/UpdatePolicy.java',
    'app/src/com/libai4hao/fpsoverlay/UpdateCoordinator.java',
    'app/src/com/libai4hao/fpsoverlay/ShizukuPolicy.java',
    'tests/java/src/com/libai4hao/fpsoverlay/Tests.java'
) | ForEach-Object { Join-Path $repoRoot $_ }

$out = Join-Path ([System.IO.Path]::GetTempPath()) ('fpsoverlay-java-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $out -Force | Out-Null
$code = 1
try {
    Write-Host "   编译：$javac" -ForegroundColor DarkGray
    & $javac -nowarn -Xlint:none -encoding UTF-8 -source 8 -target 8 -d $out @sources
    if ($LASTEXITCODE -ne 0) {
        Write-Host 'Java 单测：编译失败' -ForegroundColor Red
    } else {
        & $java "-Dfpsoverlay.root=$repoRoot" -cp $out com.libai4hao.fpsoverlay.Tests
        $code = $LASTEXITCODE
    }
} finally {
    Remove-Item -LiteralPath $out -Recurse -Force -ErrorAction SilentlyContinue
}

if ($code -ne 0) {
    Write-Host 'Java 单测：失败' -ForegroundColor Red
    exit 1
}
Write-Host 'Java 单测：通过' -ForegroundColor Green
# 显式 exit 0：被 run-tests.ps1 用 & 调用时，不写会保留上一条外部命令的 $LASTEXITCODE
exit 0
