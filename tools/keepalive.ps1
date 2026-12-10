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

    探测结果分三种：Running（确认在跑）、Missing（确认没有）、Unknown（adb 失败/结果无法解析）。
    只有 Missing 才自动拉起：把"查不到"当成"不存在"会在设备忙、adb 抖动时不断堆出新的
    guard 和采集进程，而进程数观察本身又会因为抖动继续误判。

.PARAMETER Serial
    指定设备序列号。多设备在线时必填。

.PARAMETER Adb
    adb 路径，默认自动探测。

.PARAMETER IntervalSec
    巡检间隔，默认 15 秒。设备端 guard 每 20 秒自己会兜一次，这里再快也只是多开 adb shell；
    每轮本来要跑 2 条 adb shell（各扫一遍设备上的 /proc），合成一条之后才敢把间隔放缓。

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
    [int]$IntervalSec = 15,
    [switch]$Once
)

$ErrorActionPreference = 'Continue'
. (Join-Path $PSScriptRoot 'lib\Common.ps1')

# 单实例锁：两个看门狗各看各的，会同时发现"少一个采集进程"、同时拉起一份；
# 设备端去重又要花几十秒收拾，期间 CSV 会出现重复时间戳。拿不到锁就退出，不抢。
$lockPath = Join-Path ([System.IO.Path]::GetTempPath()) 'fps-overlay-keepalive.lock'
$script:lock = $null
try {
    $script:lock = [System.IO.File]::Open(
        $lockPath,
        [System.IO.FileMode]::OpenOrCreate,
        [System.IO.FileAccess]::ReadWrite,
        [System.IO.FileShare]::None)
} catch {
    Write-Host "已有一个看门狗在运行（$lockPath 被占用），本实例退出。" -ForegroundColor Yellow
    exit 1
}

$adb = Resolve-AdbPath -Given $Adb
# 锚定匹配：只认 "sh /data/local/tmp/fpsd.sh" 这一条命令行。
# 宽匹配会命中任何命令行里带这个路径的进程——包括本脚本自己发出的
# `setsid sh /data/local/tmp/fpsd.sh ...`，那会被数成"多了一个采集进程"。
# 采集进程计数 + guard 计数，一次 adb shell 取回（输出 "<fpsd> <guard>"）。
# 原来每轮发 2 条 shell，每条都在设备上跑一遍 `pgrep -f`（扫整个 /proc），而 USB 往返
# 本身就要几百毫秒——5 秒一轮时这两条占了看门狗开销的大头。合成一条后：
#   1) pgrep 的候选只算一次，ppid 过滤也只需要一小段 shell；
#   2) 间隔就能从 5 秒放到 15 秒（设备端 guard 每 20 秒还有一次兜底）。
# `pgrep -f` 还会命中采集进程自己的管道子 shell（argv 与父进程完全相同，fpsd 每拍都有一两个），
# 按 ppid 排掉：父进程也在候选里就是子 shell，不是第二个采集进程。
$probeAll = @'
d=$(pgrep -f '^sh /data/local/tmp/fpsd\.sh$' | sort -u)
dsp=$(printf '%s ' $d)
n=0
for p in $d; do
  pp=$(awk '{print $4}' "/proc/$p/stat" 2>/dev/null)
  case " $dsp " in *" $pp "*) continue ;; esac
  n=$((n + 1))
done
g=$(pgrep -f '^sh /data/local/tmp/fpsd_guard\.sh$' | wc -l)
echo "$n $g"
'@
$startDaemon = 'setsid sh /data/local/tmp/fpsd.sh >/data/local/tmp/fpsd.out 2>&1 < /dev/null & echo ok'
$startGuard  = 'setsid sh /data/local/tmp/fpsd_guard.sh >/data/local/tmp/guard.out 2>&1 < /dev/null & echo ok'
# 两个采集进程会同时写 CSV，产生重复行：只保留一个。
# 选谁：优先 /data/local/tmp/fpsd.pid 里那个自己写的单实例指针（命令行对得上、心跳 10 秒内），
# 否则取 /proc/PID/stat 第 22 列（starttime）排最后的一个——不是 pid 最大的：
# pid 会复用，`sort -u` 下 "10000 9999" 的最后一行还是 9999，正好杀错新进程。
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
    st=$(awk '{print $22}' "/proc/$p/stat" 2>/dev/null)
    case "$st" in ''|*[!0-9]*) st=0 ;; esac
    printf '%s %s\n' "$st" "$p"
  done | sort -n -k1,1 -k2,2 | awk '{print $2}'
}
keep=''
cand=$(cat /data/local/tmp/fpsd.pid 2>/dev/null)
if [ -n "$cand" ] && kill -0 "$cand" 2>/dev/null; then
  cb=$(tr '\0' ' ' < "/proc/$cand/cmdline" 2>/dev/null)
  beat=$(date -r /data/local/tmp/fpsd.beat +%s 2>/dev/null)
  case "$cb" in
    "sh /data/local/tmp/fpsd.sh "*)
      if [ -n "$beat" ] && [ $(( $(date +%s) - beat )) -le 10 ]; then keep=$cand; fi
      ;;
  esac
fi
[ -n "$keep" ] || keep=$(d | tail -n 1)
for p in $(d); do
  [ "$p" = "$keep" ] && continue
  kill -CONT "$p" 2>/dev/null; kill "$p" 2>/dev/null
done
sleep 1
for p in $(d); do
  [ "$p" = "$keep" ] && continue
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

try {
    while ($true) {
        $stamp = Get-Date -Format 'HH:mm:ss'
        try {
            $dev = Get-Dev -Want $Serial
            if (-not $dev) {
                Write-Host "[$stamp] 设备不在线，等待重连…" -ForegroundColor Yellow
            } else {
                $script:dev = $dev
                # 一条 shell 取两个计数；拿不到（adb 超时/设备忙）时两个都是 Unknown，本轮不拉起
                $probeState = ConvertFrom-DaemonProbe -Text (Invoke-Dev $probeAll)

                if (-not $probeState.Known) {
                    # 无法确认 ≠ 进程不存在：这里盲目拉起只会堆进程，等下一轮重新探测
                    Write-Host "[$stamp] 状态未知（$($probeState.Reason)），本轮不自动拉起" -ForegroundColor Yellow
                } else {
                    $nD = $probeState.Fpsd
                    $nG = $probeState.Guard
                    $restarted = @()
                    if ($nD -lt 1) {
                        if ((Invoke-Dev $startDaemon) -ne $null) { $restarted += 'fpsd' }
                    } elseif ($nD -gt 1) {
                        $left = Invoke-Dev $dedupeDaemon
                        if ($null -eq $left) {
                            Write-Host "[$stamp] 去重命令执行失败（fpsd=$nD），下一轮再试" -ForegroundColor Yellow
                        } else {
                            $restarted += "去重(fpsd=$nD → $left)"
                        }
                    }
                    if ($nG -lt 1) {
                        if ((Invoke-Dev $startGuard) -ne $null) { $restarted += 'guard' }
                    }
                    if ($restarted.Count -gt 0) {
                        Write-Host "[$stamp] 已重启：$($restarted -join ' / ')" -ForegroundColor Green
                    } else {
                        Write-Host "[$stamp] 进程都在（fpsd=$nD guard=$nG）"
                    }
                }
            }
        } catch {
            Write-Host "[$stamp] 异常：$($_.Exception.Message)" -ForegroundColor Yellow
        }

        if ($Once) { break }
        Start-Sleep -Seconds $IntervalSec
    }
} finally {
    if ($script:lock) { $script:lock.Dispose() }
}
