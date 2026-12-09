#Requires -Version 5.1
<#
.SYNOPSIS
    电脑侧看门狗：手机上的采集/看护进程被 ROM 清掉时，立刻通过 adb 重新拉起。

.DESCRIPTION
    设备端 fpsd_guard.sh 每 20 秒自检一次，但它自己也是 shell 进程——真机上出现过
    游戏启动后 shell 进程连同 guard 一起被清理的情况（load 10+，16:02 之后 CSV 直接断掉）。
    这个脚本跑在电脑上，不依赖设备端任何常驻进程：
      - 每 N 秒检查 fpsd.sh / fpsd_guard.sh 是否在跑，缺了就 setsid 拉起
      - adb 掉线时自动 reconnect，避免整轮检查白跑
    手机重启后也可以用它代替手动重跑 start-mobile（脚本已推送过的话）。

.PARAMETER Serial
    指定设备序列号。多设备在线时必填。

.PARAMETER Adb
    adb 路径，默认自动探测。

.PARAMETER IntervalSec
    巡检间隔，默认 5 秒。

.PARAMETER Once
    只检查并补齐一次，不进入循环。

.EXAMPLE
    pwsh -File tools\keepalive.ps1

.EXAMPLE
    pwsh -File tools\keepalive.ps1 -IntervalSec 10 -Once
#>
[CmdletBinding()]
param(
    [string]$Serial,
    [string]$Adb,
    # 0 会让循环变成无间隔的 adb 轮询，直接把设备和 adb server 打满
    [ValidateRange(1, 3600)]
    [int]$IntervalSec = 5,
    [switch]$Once
)

$ErrorActionPreference = 'Continue'
. (Join-Path $PSScriptRoot 'lib\Common.ps1')

$adb = Resolve-AdbPath -Given $Adb
# 锚定匹配：只认 "sh /data/local/tmp/fpsd.sh" 这一条命令行。
# 宽匹配会命中任何命令行里带这个路径的进程——包括本脚本自己发出的
# `setsid sh /data/local/tmp/fpsd.sh ...`，那会被数成"多了一个采集进程"。
# 真正的采集进程计数。`pgrep -f` 还会命中采集进程自己的管道子 shell（argv 与父进程完全相同，
# fpsd 每拍都有一两个），按 ppid 排掉：父进程也在候选里就是子 shell，不是第二个采集进程。
$probeDaemon = @'
all=$(pgrep -f '^sh /data/local/tmp/fpsd\.sh$' | sort -u)
allsp=$(printf '%s ' $all)
n=0
for p in $all; do
  pp=$(awk '{print $4}' "/proc/$p/stat" 2>/dev/null)
  case " $allsp " in *" $pp "*) continue ;; esac
  n=$((n + 1))
done
echo $n
'@
$probeGuard  = 'pgrep -f ''^sh /data/local/tmp/fpsd_guard\.sh$'' | wc -l'
$startDaemon = 'setsid sh /data/local/tmp/fpsd.sh >/data/local/tmp/fpsd.out 2>&1 < /dev/null & echo ok'
$startGuard  = 'setsid sh /data/local/tmp/fpsd_guard.sh >/data/local/tmp/guard.out 2>&1 < /dev/null & echo ok'
# 两个采集进程会同时写 CSV，产生重复行：只保留最新的那个（pgrep 按 pid 升序，旧的在前面）。
# `pgrep -f` 还会命中采集进程自己的管道子 shell（argv 与父进程完全相同，fpsd 每拍都有一两个），
# 按 ppid 排掉：父进程也在候选里就是子 shell，不是第二个采集进程。不排的话这里"保留最新的"
# 保留的正是刚 fork 出来的子 shell，会把真进程杀掉。
# 先 CONT 再 TERM：被 SIGSTOP/freezer 挂住的进程收不到 TERM，不先放它跑一下会一直留在进程表里。
# 发完信号要回读：真机上出现过 TERM 不生效、guard 连记 7 拍"保留最新"却始终两个进程并存
# 半小时、CSV 写进 139 个重复时间戳，所以这里 TERM 之后确认，仍有残留就补 KILL。
$dedupeDaemon = @'
d() {
  all=$(pgrep -f '^sh /data/local/tmp/fpsd\.sh$' | sort -u)
  allsp=$(printf '%s ' $all)
  for p in $all; do
    pp=$(awk '{print $4}' "/proc/$p/stat" 2>/dev/null)
    case " $allsp " in *" $pp "*) continue ;; esac
    echo "$p"
  done
}
for p in $(d | awk 'NR>1{print p} {p=$1}'); do
  kill -CONT "$p" 2>/dev/null; kill "$p" 2>/dev/null
done
sleep 1
new=$(d | tail -n 1)
for p in $(d); do
  [ "$p" = "$new" ] && continue
  kill -CONT "$p" 2>/dev/null; kill -9 "$p" 2>/dev/null
done
d | wc -l
'@

function Get-Dev {
    param([string]$Want)
    $devices = Get-AdbDeviceList -AdbPath $script:adb
    if ($devices.Count -eq 0) {
        & $script:adb reconnect offline 2>$null | Out-Null
        Start-Sleep -Seconds 2
        $devices = Get-AdbDeviceList -AdbPath $script:adb
    }
    return (Select-AdbDevice -Devices $devices -Serial $Want)
}

function Invoke-Dev([string]$cmd) {
    # 这个文件是 CRLF：多行命令原样发过去，每行末尾都带 \r，设备端 sh 会把 \r 当成命令的一部分
    # （表现得像"什么都没做"——之前去重命令就是这么静默失效的）。发之前统一换成 LF。
    $cmd = $cmd -replace "`r`n", "`n"
    $r = & $script:adb -s $script:dev shell $cmd 2>$null
    if ($LASTEXITCODE -ne 0) { return $null }
    return ($r | Out-String).Trim()
}

Write-Host "看门狗启动：间隔 ${IntervalSec}s，Ctrl+C 结束" -ForegroundColor Cyan

while ($true) {
    $stamp = Get-Date -Format 'HH:mm:ss'
    try {
        $dev = Get-Dev -Want $Serial
        if (-not $dev) {
            Write-Host "[$stamp] 设备不在线，等待重连…" -ForegroundColor Yellow
        } else {
            $script:dev = $dev
            $nD = Invoke-Dev $probeDaemon
            $nG = Invoke-Dev $probeGuard
            $restarted = @()
            if ($nD -eq $null -or [int]$nD -lt 1) {
                if ((Invoke-Dev $startDaemon) -ne $null) { $restarted += 'fpsd' }
            } elseif ([int]$nD -gt 1) {
                $left = Invoke-Dev $dedupeDaemon
                $restarted += "去重(fpsd=$nD → ${left})"
            }
            if ($nG -eq $null -or [int]$nG -lt 1) {
                if ((Invoke-Dev $startGuard) -ne $null) { $restarted += 'guard' }
            }
            if ($restarted.Count -gt 0) {
                Write-Host "[$stamp] 已重启：$($restarted -join ' / ')" -ForegroundColor Green
            } else {
                Write-Host "[$stamp] 进程都在（fpsd=$nD guard=$nG）"
            }
        }
    } catch {
        Write-Host "[$stamp] 异常：$($_.Exception.Message)" -ForegroundColor Yellow
    }

    if ($Once) { break }
    Start-Sleep -Seconds $IntervalSec
}
