#Requires -Version 5.1
<#
.SYNOPSIS
    文档与代码的一致性检查：把"两处必须相同、但没人校验"的常量与表述钉在一起。

.DESCRIPTION
    只查机械可判的几项，不评判文字好坏（55 条，顺序与下面的 Check 调用一致）：
      1. AndroidManifest 的 versionName 必须等于 CHANGELOG 顶部那一段的版本号
      2. versionCode 必须是正整数
      3. 读数协议必须写成三列（`<fps> <hz>` 后面必须跟 ` <`），README 与 docs 都不许只写两列
      4. README 与 data-format 都必须写全 `<fps> <hz> <帧间隔P95>`
      5. fpsd.sh 里那条读数发布（publish）的列数必须与文档一致（6 列：卡顿% + 温度℃ + 温度来源）
      6. 温度节点的挑法与单位换算必须脚本与文档一致（电池白名单优先、越界或没有就退 dumpsys battery，再没有才退 SoC / CPU 并标来源）
      7. overlay.state 的字段说明必须与 App 实际写的一致（beat/attached/retry/stopping/pos）
      8. README 里链接的 docs/*.md 必须存在
      9. README 与 docs 里引用的 docs/images/*.png 必须存在，该目录也不许有没人引用的图
     10. 守护脚本的几个阈值必须与文档里的数字一致（30 / 120 / 2 / 6）
     11. testing.md 必须写明 shell / Pester / Java 三组的条数，Java 与用例数比对
     12. fpsd.sh 的 CSV_HEADER 必须是十二列（v4 追加 mono_ms/session），且与 data-format.md 里的示例逐字一致
     13. App 解析用的 HistoryStore.HEADER 必须与脚本写出的 CSV_HEADER 逐字相同
     14. 低帧与切局常量（45 / 30 / 3）必须与 data-format.md 写的一致
     15. 汇总表头必须是 16 列（含对局/前台双口径与大厅时长）、以 max_interval_p95 结尾，且 data-format.md 逐字出现
     16. Shizuku 的清单四件套与 libs/ 里必需的 jar 必须都在
     17. 包名必须在清单 / 采集脚本 / 守护脚本 / 两个 tools 脚本 / 源码目录间一致，
         且仓库里不许再有旧包名残留（1.7.5 换过一次：com.doubao.* → com.libai4hao.*）
     18. 位置命令只许走 WakeReceiver：MainActivity 不许再投递 pos，接收器必须落盘并转发
     19. architecture.md 里"N 条单测"必须等于 tests/java 的实际用例条数
     20. Shizuku 启动命令里 TERM → 等 3 秒 → KILL 兜底 → 确认 1 秒 → 起守护的顺序，
         与两个等待上限都必须保留，且与 architecture.md 7.5 的数字一致
     21. PC 端浮窗启动脚本（tools/pc-overlay/手机帧率显示_启动.ps1）必须是转调 start-mobile.ps1
         的薄包装（不许自带 pkill/pgrep/am start/adb push 设备逻辑），README 必须提到 tools/pc-overlay
     22. tools/、tests/ 下所有 .ps1 必须以 UTF-8 BOM 开头（Windows PowerShell 5.1 读无 BOM 的
          UTF-8 会按 ANSI 解码，中文乱码后直接解析报错）
     23. tools/pc-overlay/ 目录里的每个 .ps1/.cmd 都要在 README 里出现，README「PC 端替代方案」
         一节里点名的 .ps1 也必须真实存在（防删了旧监视器、文档还留着引用）
     24. 应用内更新（1.8.0）：清单必须有 INTERNET / REQUEST_INSTALL_PACKAGES 与只读的 UpdateProvider
         （exported=false + grantUriPermissions），AppUpdate 走 HTTPS + sha256 校验，文档有说明
     25. 一键安装 tools/install.ps1（+ install.cmd）存在，串起 install-apk.ps1 / start-mobile.ps1，
         下载走带 sha256 校验的 GitHub 直链，README 与 docs/build.md 都有说明
     26. workflow 的第三方 actions 固定到 40 位 SHA，release.yml 拆出 test job（跑文档一致性、
         Pester 锁 6.2.0），ci.yml 同样锁 Pester
     27. fpsd.sh 的 SCRIPT_VER 必须等于 manifest versionName，写 /data/local/tmp/fpsd.ver，
         设置页读它并在不一致时提示「采集脚本需重新部署」，data-format.md 有该文件说明
     28. Shizuku 脚本投递必须经 stdin 直写（getOutputStream + cat > .new + mv），
         不许再出现 scriptsDir / syncScripts / cp -f 中转，architecture.md 同步
     29. pos 白名单（PosFile.isValidPos 被 WakeReceiver 调用，六个位置名两边一致）、
         UPD_BLOCKED 终态不被 syncUpdateCache 覆盖、version.txt 写失败删包、
         应用内更新标「实验性」且三处文档/文案写明 sha256 只防传输损坏
     30. 发布证书指纹写死（UpdatePolicy.RELEASE_CERT_SHA256 出现在 build.md / architecture.md，
         AppUpdate.signatureProblem 先调 releaseSignerProblem(b)）+ 历史回拨按文件内行序解析
     31. 历史统计双口径：对局口径排除局首/局尾大厅、前台口径含整段前台，大厅时长按时间跨度，
         data-format.md 有口径表，SessionActivity / HistoryActivity 标注对局 / 前台
     32. 连续零帧：fpsd.sh 的 update_zeros 在无效采样时清零且调用在合法基线分支外（zarg），shell 单测覆盖
         函数序列 0,0,unknown,0 / 0,0,0 与真实主循环"冻结—丢图层—恢复"不触发 need_clear
     33. 配置原子覆盖：PosFile 备份 .bak + 失败恢复、不再删旧目标，OverlayService 复用，三文件失败用例在
     34. 更新包身份校验：UpdatePolicy.packageProblem 核对包名 / versionName / versionCode，AppUpdate 接入
     35. Android 17 Shizuku 降级提示：ShizukuPolicy SDK 37 门槛、状态行「当前系统不支持授权」、点击提示电脑端
     36. 依赖还原：tools/restore-deps.ps1 按固定 SHA-256 还原四个 jar，build-apk 在 javac 前自检并提示恢复
     37. 设计边界：文档写明不采集触摸 / 传感器 / 网络，不能单凭 FPS 日志判断角色漂移根因
     38. 不抢焦点防冻结（1.8.4）：OverlayService 导出 + DUMP 权限、无读数保持 1×1 可见占位不再 GONE，
         窗口几何（位置+紧凑）统一走 OverlayLayout/syncWindowLayout、失败退避重试；guard 只有空闲兜底那一处
         静默拉 MainActivity，对局分支只走 start-foreground-service
    39. 1.8.7-C：TimeStats 生命周期（启动不无条件 -enable、进入/回退才 stats_enable、离开/collect=off/cleanup
        只在持有时 -disable 且 cleanup 校验 PID 租约、空闲 /proc 快路径 2s 探测）；CSV v4（mono_ms/session）
        解析/导出/工具链同步；历史页完整率/缺失秒/采集异常/低帧区间；HistorySource 单线程执行器+取消旧任务
    40. 1.8.8：标准/图表档主行带当拍刷新率（极简单数字、hz 无效不拼 0Hz），第二行前缀为 帧P95 ；
        Reading.mainText / metaText 纯函数 + Java 单测，README/architecture/testing 同步
    41. 1.8.9：CSV 表头核对缓存与双目标独立大小检查（csv_hdr_dl/hist、csv_sz_dl/hist）、发布成败分路径计数
        （pub_tmp_ok / pub_ext_ok / pub_all_fail）、TimeStats 状态按返回码记账（ts_enable_ok / ts_clear_ok /
        ts_ready / stats_disable）、文档写明 TimeStats 是共享资源不是独占锁，shell 单测与文档同步
      42. 1.8.10 采集热路径减负：mksh 无内建 printf，publish/CSV/心跳改用内建 echo + rename（mvf）与
        umask 022 去每拍 chmod，external 原地覆盖仅新建时 chmod 664；timestats_select.awk 先识别 `__end`
        管道标记再预过滤非图层行；dump 不再落 fpsd-dump.tmp（/data 不是 tmpfs）直接进管道；CI 装 mksh
        跑稳态每拍外部命令数用例（≤ 7），文档同步
      43. 1.8.11 浮层定宽与 guard 小项：Reading.fpsMinWidthDp / metaMinWidthDp（极简 24 / 标准图表 64、
        第二行 140dp），OverlayWindowController.applyMode 设 setMinWidth，OverlayService 切档调用且第二行
        无内容时 INVISIBLE 占位；guard list_daemons 不再有 printf、主循环单次快照；Java 单测 overlayMinWidth，
        文档同步
     44. update.ps1 缺少 app.apk.sha256 时拒绝安装（不再静默装未校验的包）
     45. publish-lanzou.ps1 有资产缺 sha256 时拒绝上传
     46. 卸载重装备份清单集中在 Get-ApkBackupList 且六项齐全，恢复侧覆盖 pos/mode/collect/target/history
     47. 导出 CSV 在后台线程渲染与落盘（HistoryActivity 不再直接拼串传给 start）
     48. CSV 导出：后台线程只读 shown 快照，make() 异常收口为 staged=false
     49. 历史页 render() 末尾重设状态条（切换筛选后 N 局同步）
     50. fpsd TimeStats：ts_owned 只增不减，nolayer 重试成功补归属标记
     51. README / testing.md 的当前版本标签与 Manifest versionName 一致
     52. architecture.md / testing.md 的 WakeActivity 回退描述与 guard 一致
     53. 设备端 awk 脚本清单与文档一致（2 个 .sh + 2 个 .awk）
     54. 1.8.20 P0 超时/残缺 dump 整拍跳过（dump_ok 门禁 + 截断夹具 + 文档口径）
     55. 1.8.20 P2 dumpsys -t 5 代替 timeout（AOSP 超时哨兵在 awk 预过滤前识别并改写成 124；1.8.21 复审补老 ROM 探测与 timeout 5 回退）
     56. 1.8.21 外审性能补丁（awk 预过滤前置并放行 _/* + 读线程 alignedIntervalMs 对齐 + 开关文件内建 read）
     57. 1.8.21 守护脚本减负（guard 的 /proc 字段、Uid、cgroup.freeze、collect/pos 全改内建 read）

     退出码：0 全过，1 有失败（CI 与 `tests/run-tests.ps1` 都据此判红）。

.EXAMPLE
    pwsh -File tests\docs\check.ps1
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

$repoRoot = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
$failed = 0
$passed = 0

function Check([string]$Name, [bool]$Ok, [string]$Detail) {
    if ($Ok) {
        $script:passed++
        Write-Host "PASS  $Name" -ForegroundColor Green
    } else {
        $script:failed++
        Write-Host "FAIL  $Name" -ForegroundColor Red
        if ($Detail) { Write-Host "        $Detail" -ForegroundColor Yellow }
    }
}

# 一律用 '/' 拼相对路径：CI 在 Linux 上跑，反斜杠会被当成文件名的一部分
# 一律按 UTF-8 读：Windows PowerShell 5.1 的 Get-Content 默认按 ANSI，中文会变乱码，
# 后面所有中文匹配都会假失败（本机 5.1 实测过）。
function Read-Text([string]$Rel) {
    $p = Join-Path $repoRoot $Rel
    if (-not (Test-Path -LiteralPath $p)) { throw "缺文件：$Rel" }
    return [System.IO.File]::ReadAllText($p, [System.Text.Encoding]::UTF8)
}

$manifest = Read-Text 'app/AndroidManifest.xml'
$changelog = Read-Text 'CHANGELOG.md'
$readme = Read-Text 'README.md'
$arch = Read-Text 'docs/architecture.md'
$dataFmt = Read-Text 'docs/data-format.md'
$testing = Read-Text 'docs/testing.md'
$guard = Read-Text 'scripts/fpsd_guard.sh'
$svc = Read-Text 'app/src/com/libai4hao/fpsoverlay/OverlayService.java'

# ---------- 1–2 版本号 ----------
$mVer = if ($manifest -match 'android:versionName="([^"]+)"') { $Matches[1] } else { '' }
$cVer = if ($changelog -match '(?m)^##\s+([0-9]+\.[0-9]+\.[0-9]+)') { $Matches[1] } else { '' }
Check 'Manifest versionName 与 CHANGELOG 顶部一致' ($mVer -ne '' -and $mVer -eq $cVer) `
    "manifest=[$mVer] changelog=[$cVer]"

$mCode = if ($manifest -match 'android:versionCode="(\d+)"') { [int]$Matches[1] } else { 0 }
Check 'versionCode 是正整数' ($mCode -gt 0) "versionCode=$mCode"

# ---------- 3–6 读数协议与温度节点：前三列必需，后两列是 1.6.0 起的可选列 ----------
$bothBad = @()
foreach ($doc in @(@('README.md', $readme), @('docs/architecture.md', $arch), @('docs/data-format.md', $dataFmt))) {
    foreach ($m in [regex]::Matches($doc[1], '<fps> <hz>(?! <)')) {
        $bothBad += "$($doc[0]) 出现两列写法"
    }
}
Check '文档里的读数协议都是三列以上' ($bothBad.Count -eq 0) ($bothBad -join '；')

$hasProto = ($readme -match '<fps> <hz> <帧间隔P95>') -and ($dataFmt -match '<fps> <hz> <帧间隔P95>')
Check 'README 与 data-format 都写明第三列' $hasProto ''

# 脚本实际发布几列，必须与文档声明一致：一边加列、另一边没改，浮层就会把温度读成卡顿。
# 1.8.10 起读数由 publish 直接发布（不再先 printf 到 $TMP 中间文件）；只认三种形态（3 / 5 / 6 列），
# 别的写法直接算 0，逼着改这里。
$fpsd = Read-Text 'scripts/fpsd.sh'
$colCount = if ($fpsd -match 'publish "\$fpsv \$hzv \$ip95 \$jpct \$TEMP_VAL \$TEMP_SRC"') { 6 }
            elseif ($fpsd -match 'publish "\$fpsv \$hzv \$ip95 \$jpct \$TEMP_VAL"') { 5 }
            elseif ($fpsd -match 'publish "\$fpsv \$hzv \$ip95"') { 3 }
            else { 0 }
$docOptional = ($dataFmt -match '<卡顿%>') -and ($dataFmt -match '<温度℃>') -and ($dataFmt -match '<温度来源>')
Check '读数协议列数与文档一致（6 列：卡顿% + 温度℃ + 温度来源）' `
    ($colCount -eq 6 -and $docOptional) "publish 列数=[$colCount] 文档可选列=[$docOptional]"

# 温度节点怎么挑（白名单 + *batt* 兜底 + 1–120℃）直接决定换机型后这一列是不是垃圾值，
# 脚本与 data-format 必须写同一套规则
$tempDoc = ($dataFmt -match '\*batt\*') -and ($dataFmt -match '1[–-]120') -and ($dataFmt -match 'BAT') -and ($dataFmt -match 'SOC')
$tempCode = ($fpsd -match '(?m)^TEMP_TYPES="') -and ($fpsd -match '\*batt\*') -and ($fpsd -match 'TEMP_ROOT') -and ($fpsd -match 'TEMP_SRC=')
Check '温度节点选择规则在脚本与文档里一致' ($tempDoc -and $tempCode) "文档=$tempDoc 脚本=$tempCode"

# ---------- 7 overlay.state 字段 ----------
$stateFields = @('beat=', 'attached=', 'retry=', 'stopping=', 'pos=')
$missing = @()
foreach ($doc in @(@('docs/architecture.md', $arch), @('docs/data-format.md', $dataFmt))) {
    $line = ($doc[1] -split "`r?`n") | Where-Object { $_ -match 'overlay\.state' -and $_ -match 'beat=' } | Select-Object -First 1
    if (-not $line) { $missing += "$($doc[0]) 没有字段行"; continue }
    foreach ($f in $stateFields) { if ($line -notmatch [regex]::Escape($f)) { $missing += "$($doc[0]) 缺 $f" } }
}
# 代码侧必须真的写这五个字段（1.8.5 起由 OverlayStateStore 负责格式化与写入）
$stateSrc = Read-Text 'app/src/com/libai4hao/fpsoverlay/OverlayStateStore.java'
$svcMissing = @()
foreach ($f in @('beat=', 'attached=', 'retry=', 'stopping=', 'pos=')) {
    if ($stateSrc -notmatch [regex]::Escape($f)) { $svcMissing += "OverlayStateStore 没写 $f" }
}
Check 'overlay.state 字段在文档与代码里一致' (($missing.Count + $svcMissing.Count) -eq 0) `
    (($missing + $svcMissing) -join '；')

# ---------- 8 README 链接的 docs 文件 ----------
$links = [regex]::Matches($readme, 'docs/([A-Za-z0-9_\-/]+\.md)') | ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique
$lost = @()
foreach ($l in $links) {
    if (-not (Test-Path -LiteralPath (Join-Path $repoRoot "docs/$l"))) { $lost += $l }
}
Check 'README 引用的 docs 文件都存在' ($lost.Count -eq 0) ("缺：" + ($lost -join '、'))

# ---------- 9 文档里引用的截图 ----------
# 图片引用写成 Markdown 的 `](docs/images/x.png)` 或 HTML 的 `<img src="docs/images/x.png">` 都算。
# 两个方向都查：引用了但文件不在（README 上挂一张破图），文件在但没人引用（仓库里堆用不上的图）。
$docsText = @{}
foreach ($md in Get-ChildItem -LiteralPath (Join-Path $repoRoot 'docs') -Filter '*.md') {
    $docsText["docs/$($md.Name)"] = [System.IO.File]::ReadAllText($md.FullName, [System.Text.Encoding]::UTF8)
}
$docsText['README.md'] = $readme
$imgRefs = @()
foreach ($kv in $docsText.GetEnumerator()) {
    # 允许子目录（images/子目录/x.png）与常见位图/矢量后缀，免得以后加一张 jpg 就漏检
    foreach ($m in [regex]::Matches($kv.Value, 'images/([A-Za-z0-9_\-/]+\.(?:png|jpe?g|svg|webp))')) {
        $imgRefs += $m.Groups[1].Value
    }
}
$imgRefs = @($imgRefs | Sort-Object -Unique)
$imgBad = @()
foreach ($i in $imgRefs) {
    if (-not (Test-Path -LiteralPath (Join-Path $repoRoot "docs/images/$i"))) { $imgBad += "缺图 $i" }
}
$imgDir = Join-Path $repoRoot 'docs/images'
if (Test-Path -LiteralPath $imgDir) {
    $imgExt = @('.png', '.jpg', '.jpeg', '.svg', '.webp')
    foreach ($f in Get-ChildItem -LiteralPath $imgDir -Recurse -File) {
        if ($imgExt -notcontains $f.Extension.ToLowerInvariant()) { continue }
        $rel = $f.FullName.Substring($imgDir.Length + 1).Replace('\', '/')
        if ($imgRefs -notcontains $rel) { $imgBad += "没人引用 $rel" }
    }
}
Check '文档引用的截图都存在，且没有孤儿图' ($imgBad.Count -eq 0) ($imgBad -join '；')

# ---------- 10 阈值与文档一致 ----------
$pairs = @(
    @('SERVICE_STALE=(\d+)', '心跳 ≤ (\d+) 秒', '服务失联阈值'),
    @('SERVICE_RETRY_GAP=(\d+)', '至少间隔 (\d+) 秒', '恢复退避间隔'),
    @('STATE_EVERY_MS = (\d+)', '每 (\d+) 秒往 `files/overlay.state`', '状态心跳间隔')
)
$drift = @()
foreach ($p in $pairs) {
    $codeVal = if ($guard -match $p[0] -or $svc -match $p[0]) { $Matches[1] } else { '' }
    if ($p[0] -like 'STATE_EVERY_MS*') {
        $codeVal = if ($svc -match $p[0]) { [string]([int]$Matches[1] / 1000) } else { '' }
    }
    $docVal = if ($arch -match $p[1]) { $Matches[1] } else { '' }
    if ($codeVal -eq '' -or $docVal -eq '' -or $codeVal -ne $docVal) {
        $drift += "$($p[2])：代码=[$codeVal] 文档=[$docVal]"
    }
}
# 读数过期阈值：代码 6000ms，文档写 6 秒
$staleMs = if ($svc -match 'STALE_MS = (\d+)') { [int]$Matches[1] / 1000 } else { 0 }
if ($staleMs -ne 6 -or $arch -notmatch '6 秒') { $drift += "读数过期阈值：代码=[${staleMs}s] 文档 6 秒=$($arch -match '6 秒')" }
Check '阈值数字与文档一致（30/120/10/6）' ($drift.Count -eq 0) ($drift -join '；')

# ---------- 11 测试条数声明 ----------
$hasShellN = $testing -match 'shell 侧（\d+ 条'
$hasPesterN = $testing -match 'Pester 侧（\d+ 条'
# Java 用例是逐条字面量（一条 eq/ok 一行），条数可以静态数出来，就直接与文档比对；
# shell / Pester 的条数要跑起来才知道，只能查"写了没有"。
$javaSrc = Read-Text 'tests/java/src/com/libai4hao/fpsoverlay/Tests.java'
$javaCount = ([regex]::Matches($javaSrc, '(?m)^\s*(?:eq|ok)\("')).Count
$docJava = if ($testing -match 'Java 侧（(\d+) 条') { [int]$Matches[1] } else { -1 }
Check 'testing.md 写明三组条数（Java 与用例数一致）' `
    ($hasShellN -and $hasPesterN -and $docJava -eq $javaCount) `
    "shell=$hasShellN pester=$hasPesterN java 文档=[$docJava] 用例=[$javaCount]"

# ---------- 12 架构文档里那句"N 条单测" ----------
# architecture.md 4.x 的数据链路一节会写"…164 条单测在 tests/java"，几年下来只会越来越离谱：
# 用例加了没人回头改它，读的人拿它当覆盖率依据。这里直接与 tests/java 的条数比对。
# 锚定到"条单测在 `tests/java`"这个后缀：只 match "(\d+) 条单测" 会拿到全文第一处，
# 日后别处再出现一个"N 条单测"就会校验错对象，护栏在真实数字漂移时仍然绿灯。
$archJava = if ($arch -match '(\d+) 条单测在 `tests/java`') { [int]$Matches[1] } else { -1 }
Check 'architecture.md 的单测条数与 tests/java 一致' ($archJava -eq $javaCount) `
    "architecture=[$archJava] 用例=[$javaCount]"

# ---------- 13 CSV 表头 ----------
# 表头即版本：脚本里的 CSV_HEADER 与 data-format.md 的示例必须逐字一致（十二列、末尾 mono_ms,session），
# 否则"文档说的列"和"实际写出来的列"会悄悄漂开，App 与导出按表头取列就会读错。
$fpsd = Read-Text 'scripts/fpsd.sh'
$csvHeader = if ($fpsd -match '(?m)^CSV_HEADER="([^"]+)"') { $Matches[1] } else { '' }
$csvCols = if ($csvHeader) { ($csvHeader -split ',').Count } else { 0 }
Check 'CSV 表头十二列且与文档示例一致' `
    ($csvCols -eq 12 -and $csvHeader -match ',pkg,mono_ms,session$' -and $dataFmt.Contains($csvHeader)) `
    "CSV_HEADER=[$csvHeader] 列数=$csvCols 文档含该行=$($dataFmt.Contains($csvHeader))"

# ---------- 14 App 解析表头 == 脚本写出表头 ----------
# 两边各写一份"十二列的字符串"是刻意的（App 不能读 shell 脚本的变量），但也正是最容易
# 一边加列、另一边忘掉的地方。列名漂一个字符，App 就按错的列取 fps，页面上全是 0。
$store = Read-Text 'app/src/com/libai4hao/fpsoverlay/HistoryStore.java'
$appHeader = if ($store -match '(?s)String HEADER\s*=\s*"([^"]+)"') { $Matches[1] } else { '' }
Check 'App 解析表头与脚本写出表头一致' `
    ($appHeader -ne '' -and $appHeader -eq $csvHeader) `
    "HistoryStore.HEADER=[$appHeader] fpsd.CSV_HEADER=[$csvHeader]"

# ---------- 15 低帧、场外与切局常量 ----------
# 口径在代码里是几个常量，在 data-format.md 里是几句中文；改一处忘另一处，UI 与导出就会
# 各按各的阈值算（1.5.0 之前就讨论过这个坑）。1.7.9 起：低帧线 =
# 0.75×对局段P90，只夹下限 LOW_MIN_FPS（LOW_FPS 上限已删除）；另有一组场外阈值。
$lowMin = if ($store -match 'LOW_MIN_FPS\s*=\s*(\d+)') { [int]$Matches[1] } else { 0 }
$gapSec = if ($store -match 'GAP_SEC\s*=\s*(\d+)') { [int]$Matches[1] } else { 0 }
$segSec = if ($store -match 'SEG_MIN_SEC\s*=\s*(\d+)') { [int]$Matches[1] } else { 0 }
$offMin = if ($store -match 'OFF_MIN_SEC\s*=\s*(\d+)') { [int]$Matches[1] } else { 0 }
$offFps = if ($store -match 'OFF_FPS_RATIO\s*=\s*([\d.]+)') { $Matches[1] } else { '' }
$offHz = if ($store -match 'OFF_HZ_RATIO\s*=\s*([\d.]+)') { $Matches[1] } else { '' }
$offSplit = if ($store -match 'OFF_SPLIT_SEC\s*=\s*(\d+)') { [int]$Matches[1] } else { 0 }
$docLow = $dataFmt -match 'fps < lowTh'
$docFormula = $dataFmt -match ('0\.75 × 本局对局段 P90')
$docGap = $dataFmt -match ('> ' + $gapSec + ' 秒')
$docSeg = $dataFmt -match ('≥ ' + $segSec + ' 秒')
$docOff = ($dataFmt -match ('连续 ≥ ' + $offMin + ' 秒')) -and
          ($dataFmt -match ('× 0\.5')) -and ($dataFmt -match ('× 0\.75'))
$docOffSplit = $dataFmt -match ('≥ ' + $offSplit + ' 秒')
Check '低帧、场外与切局常量与 data-format 一致' `
    ($lowMin -gt 0 -and $gapSec -gt 0 -and $segSec -gt 0 -and $offMin -gt 0 -and
     $offFps -and $offHz -and $offSplit -gt 0 -and $docLow -and $docFormula -and $docGap -and $docSeg -and $docOff -and $docOffSplit) `
    "代码 $lowMin/$gapSec/$segSec/off=$offMin,$offFps,$offHz/split=$offSplit，文档命中 公式=$docFormula 判决=$docLow 断档=$docGap 成段=$docSeg 场外=$docOff 长场外=$docOffSplit"

# ---------- 16 汇总表头 ----------
# 列名里带 max_ 就是为了不让人把"局内 interval_p95 的最大值"误读成重算的全局分位数；
# 名字被改回 interval_p95 就等于把那个歧义又放回文档里。
# SUMMARY_HEADER 在 Java 里是多行字符串拼接（多个字面量用 + 相连）：先把 `= ...;` 里的
# 字符串字面量按顺序拼起来，再按逗号数算列数（只抓第一个字面量会把 16 列误算成 12 列）。
$summaryHeader = ''
$sm = [regex]::Match($store, '(?s)String SUMMARY_HEADER\s*=\s*(.*?);')
if ($sm.Success) {
    $summaryHeader = ((@([regex]::Matches($sm.Groups[1].Value, '"([^"]*)"') | ForEach-Object { $_.Groups[1].Value })) -join '')
}
$summaryCols = if ($summaryHeader) { ($summaryHeader -split ',').Count } else { 0 }
Check '汇总表头 16 列（含对局/前台双口径与大厅时长）且以 max_interval_p95 结尾' `
    ($summaryCols -eq 16 -and $summaryHeader -eq 'date,start,end,pkg,frames,game_frames,avg_fps,min_fps,fg_avg_fps,fg_min_fps,off_seconds,jank,dropped,low_segments,low_seconds,max_interval_p95' -and
     $dataFmt.Contains($summaryHeader) -and $dataFmt.Contains('max_interval_p95')) `
    "SUMMARY_HEADER=[$summaryHeader] 列数=$summaryCols 文档逐字含=$($dataFmt.Contains($summaryHeader))"

# ---------- 17 Shizuku：清单四件套 + libs 依赖 ----------
# 没有 Gradle 的清单合并，provider / V3_SUPPORT / 权限 / queries 全靠手写：
# 少任何一条，编译照样过、装机后 pingBinder 永远 false，且现象只是"Shizuku 未运行"。
$shzManifest = ($manifest -match 'rikka\.shizuku\.ShizukuProvider') -and
               ($manifest -match 'moe\.shizuku\.client\.V3_SUPPORT') -and
               ($manifest -match 'moe\.shizuku\.manager\.permission\.API_V23') -and
               ($manifest -match 'moe\.shizuku\.privileged\.api')
$shzLibs = (Test-Path -LiteralPath (Join-Path $repoRoot 'libs/shizuku-api-13.1.5.jar')) -and
           (Test-Path -LiteralPath (Join-Path $repoRoot 'libs/shizuku-provider-13.1.5.jar'))
Check 'Shizuku 清单四件套与 libs/ 依赖都在' ($shzManifest -and $shzLibs) `
    "清单齐=$shzManifest libs在=$shzLibs"

# ---------- 18 包名：1.7.5 换过一次，这条就是那次留下的护栏 ----------
# 为什么必须钉死：采集脚本往 /sdcard/Android/data/<pkg>/files 写，App 从同一个路径读。
# 任何一处漏改都不会报错——测试全绿、装机后浮层照常出数（它读 /data/local/tmp 那份），
# 只是历史页永远空着，和 1.7.3 那个 bug 的症状一模一样。
$fpsd = Read-Text 'scripts/fpsd.sh'
$installPs = Read-Text 'tools/install-apk.ps1'
$verifyPs = Read-Text 'tools/verify-device.ps1'

$pkgManifest = if ($manifest -match 'package="([^"]+)"') { $Matches[1] } else { '' }
$pkgFpsd = if ($fpsd -match '(?m)^APP_PKG=(\S+)') { $Matches[1] } else { '' }
$pkgGuard = if ($guard -match 'APP_PKG=(\S+)') { $Matches[1] } else { '' }
$pkgInstall = if ($installPs -match '\$appPkg\s*=\s*''([^'']+)''') { $Matches[1] } else { '' }
$pkgVerify = if ($verifyPs -match '\$appPkg\s*=\s*''([^'']+)''') { $Matches[1] } else { '' }
# 源码目录必须就是包名的路径形式：包改了目录没改，javac 照样编得过（package 声明说了算）
$pkgDir = 'app/src/' + ($pkgManifest -replace '\.', '/')
$pkgDirOk = $pkgManifest -ne '' -and (Test-Path -LiteralPath (Join-Path $repoRoot $pkgDir))
# OverlayService 里那条硬编码的 external files 回退路径（getExternalFilesDir 返回 null 时用）
$pkgFallbackOk = $pkgManifest -ne '' -and $svc.Contains("/sdcard/Android/data/$pkgManifest/files")

# 旧包名残留：只扫会真的跑到设备上的那几块（App 源码、采集脚本、tools、测试、CI），
# 跳过二进制（res 里的 png 之类）。docs 与 CHANGELOG 不在范围内——它们本来就要讲
# "旧包名 → 新包名"这段迁移，提旧名是正常的；本文件自己也在正则里写着旧名，一并跳过。
$legacy = @()
$textExt = @('.java', '.sh', '.ps1', '.md', '.xml', '.awk', '.cmd', '.yml', '.yaml', '.json', '.txt', '.pro')
foreach ($root in @('app', 'scripts', 'tools', 'tests', '.github')) {
    $p = Join-Path $repoRoot $root
    if (-not (Test-Path -LiteralPath $p)) { continue }
    $files = if (Test-Path -LiteralPath $p -PathType Leaf) { @(Get-Item -LiteralPath $p) }
             else { @(Get-ChildItem -LiteralPath $p -Recurse -File -ErrorAction SilentlyContinue) }
    foreach ($f in $files) {
        if ($textExt -notcontains $f.Extension.ToLower()) { continue }
        if ($f.Length -gt 4MB) { continue }
        $rel = $f.FullName.Substring($repoRoot.Length + 1) -replace '\\', '/'
        # 三个文件合法地写着旧包名，跳过：
        #   tests/docs/check.ps1     —— 本规则自己的正则里就有旧名
        #   tools/install-apk.ps1    —— -LegacyPkg 的默认值 + 帮助文本，它要拿这个名字去探手机
        #   tools/migrate-history.ps1 —— -IncludeLegacy 的默认源目录，迁移就是去读旧包的 files/history
        # docs 与 CHANGELOG 不在扫描范围，它们本来就要讲这段迁移
        if ($rel -eq 'tests/docs/check.ps1' -or $rel -eq 'tools/install-apk.ps1' -or $rel -eq 'tools/migrate-history.ps1') { continue }
        if ([System.IO.File]::ReadAllText($f.FullName, [System.Text.Encoding]::UTF8) -match 'com\.doubao|com/doubao|com\\doubao') {
            $legacy += $rel
        }
    }
}

$pkgNames = @($pkgManifest, $pkgFpsd, $pkgGuard, $pkgInstall, $pkgVerify)
$pkgSame = ($pkgNames | Select-Object -Unique).Count -eq 1 -and $pkgManifest -ne ''
Check '包名在清单/脚本/工具/源码目录间一致且无旧包残留' `
    ($pkgSame -and $pkgDirOk -and $pkgFallbackOk -and $legacy.Count -eq 0) `
    "manifest=$pkgManifest fpsd=$pkgFpsd guard=$pkgGuard install=$pkgInstall verify=$pkgVerify 目录=$pkgDirOk 回退=$pkgFallbackOk 旧包残留=[$($legacy -join '; ')]"

# ---------- 19 命令通道：位置命令只许走 WakeReceiver ----------
# MainActivity 是 exported 的 launcher 入口，任何应用都能显式启动它。它一旦再接受 --es pos，
# 第三方应用传一个 pos=off 就能关掉浮层、改掉位置（1.7.10 复查发现，1.7.11 收口）。
# 这条护栏只查代码形状：MainActivity 不再往服务塞 pos，WakeReceiver 既落盘又转给服务。
$mainSrc = Read-Text 'app/src/com/libai4hao/fpsoverlay/MainActivity.java'
$wakeSrc = Read-Text 'app/src/com/libai4hao/fpsoverlay/WakeReceiver.java'
$mainTakesPos = $mainSrc -match 'putExtra\("pos"'
$wakeOk = ($wakeSrc -match 'PosFile\.save') -and ($wakeSrc -match 'putExtra\("pos", pos\)')
Check '位置命令只走 WakeReceiver（MainActivity 不接受 pos）' `
    ((-not $mainTakesPos) -and $wakeOk) `
    "MainActivity 仍投递 pos=$mainTakesPos WakeReceiver 落盘/转发=$wakeOk"

# ---------- 20 Shizuku 启动命令：TERM → 等 3 秒 → KILL 兜底 → 确认 1 秒 → 起守护 ----------
# 这条命令是一串用 `;` 连起来的 sh：谁被顺手删一行、谁被挪到 setsid 后面，编译和单测都看不出来，
# 只有真机点「启动采集」时表现为"6 秒没心跳"（1.7.11 复审就漏删过一次 `pkill -9`）。顺序与
# 那两个等待上限都钉住，数字还得与 architecture.md 7.5 写的一致。
$shz = Read-Text 'app/src/com/libai4hao/fpsoverlay/ShizukuBridge.java'
$shzSteps = @(
    'n=0; while pgrep',                            # 等旧 fpsd 自己退出（TERM 生效）
    'pkill -9 -f',                                 # 等不到就 KILL 兜底
    'm=0; while pgrep',                            # KILL 之后再确认它真的消失
    'setsid sh /data/local/tmp/fpsd_guard.sh'       # 最后才起守护
)
$shzPos = @($shzSteps | ForEach-Object { $shz.IndexOf($_) })
$shzOrder = -not ($shzPos -contains -1)
if ($shzOrder) {
    for ($k = 1; $k -lt $shzPos.Count; $k++) {
        if ($shzPos[$k] -le $shzPos[$k - 1]) { $shzOrder = $false }
    }
}
# 两个等待上限：3 秒（15 × 0.2）、1 秒（5 × 0.2）
$shzWaits = $shz.Contains('[ $n -lt 15 ]') -and $shz.Contains('[ $m -lt 5 ]')
$shzDoc = ($arch -match 'pkill -9') -and ($arch -match '15 × 0\.2') -and ($arch -match '1 秒确认')
Check 'Shizuku 启动命令 TERM→KILL→确认 的顺序与等待上限和文档一致' `
    ($shzOrder -and $shzWaits -and $shzDoc) `
    "顺序对=$shzOrder 命中位置=[$($shzPos -join ',')] 等待上限=$shzWaits 文档=$shzDoc"

# ---------- 21 PC 端浮窗启动脚本：必须是转调 start-mobile.ps1 的薄包装 ----------
# 1.8.12 外审：这里曾把 start-mobile.ps1 的部署逻辑复制了一份精简版，文件清单与
# pkill/pgrep 锚定各写一份，只在一处修就会漂移。现在只许转调，不许自己写设备逻辑。
$pcLaunch = Read-Text 'tools/pc-overlay/手机帧率显示_启动.ps1'
$pcDelegates = $pcLaunch -match 'start-mobile\.ps1'
$pcNoDeviceLogic = ($pcLaunch -notmatch 'pkill -f') -and
                   ($pcLaunch -notmatch 'pgrep -f') -and
                   ($pcLaunch -notmatch 'am start') -and
                   ($pcLaunch -notmatch 'adb.*\bpush\b')
$pcDoc = $readme -match 'tools/pc-overlay'
Check 'PC 端浮窗启动脚本转调 start-mobile.ps1、不自带设备逻辑，README 有说明' `
    ($pcDelegates -and $pcNoDeviceLogic -and $pcDoc) `
    "转调=$pcDelegates 无设备逻辑=$pcNoDeviceLogic README=$pcDoc"

# ---------- 22 所有 .ps1 必须带 UTF-8 BOM ----------
# Windows PowerShell 5.1 读无 BOM 的 UTF-8 脚本会按 ANSI 解码，中文注释 / 字符串乱码后直接
# 解析报错（check.ps1 自己与 migrate-history.ps1 都踩过：pwsh 7 下正常，5.1 下 45 / 11 个
# parse error）。这里统一钉住，新加的脚本别再漏。
$ps1NoBom = @()
foreach ($dir in @('tools', 'tests')) {
    $dirPath = Join-Path $repoRoot $dir
    if (-not (Test-Path -LiteralPath $dirPath)) { continue }
    foreach ($f in Get-ChildItem -LiteralPath $dirPath -Recurse -Filter '*.ps1') {
        $b = [System.IO.File]::ReadAllBytes($f.FullName)
        if (-not ($b.Length -ge 3 -and $b[0] -eq 0xEF -and $b[1] -eq 0xBB -and $b[2] -eq 0xBF)) {
            $ps1NoBom += $f.FullName.Substring($repoRoot.Length).TrimStart('\', '/')
        }
    }
}
Check '所有 .ps1 以 UTF-8 BOM 开头（Windows PowerShell 5.1 能解析中文）' ($ps1NoBom.Count -eq 0) `
    "缺 BOM: $($ps1NoBom -join ', ')"

# ---------- 23 README 与 tools/pc-overlay 实际文件一致 ----------
# 12-16 把旧版 dfm-fps-monitor.ps1 并进 dfm-fps-overlay.ps1 后删除，顺手钉住双向一致：
# 目录里每个 .ps1/.cmd 都要在 README 被提到，README「PC 端替代方案」一节里点名的 .ps1 必须存在。
$pcDir = Join-Path $repoRoot 'tools/pc-overlay'
$pcActual = @(Get-ChildItem -LiteralPath $pcDir | Where-Object { $_.Name -match '\.(ps1|cmd)$' } | ForEach-Object { $_.Name })
$pcNotInReadme = @($pcActual | Where-Object { -not $readme.Contains($_) })
$pcSection = if ($readme -match '(?s)## PC 端替代方案.*?(?=\r?\n## )') { $Matches[0] } else { '' }
$pcMentioned = @([regex]::Matches($pcSection, '[\w\u4e00-\u9fff.-]+\.ps1') | ForEach-Object { $_.Value } | Select-Object -Unique)
$pcDangling = @($pcMentioned | Where-Object { -not (Test-Path -LiteralPath (Join-Path $pcDir $_)) })
Check 'README 与 tools/pc-overlay 的脚本清单双向一致' `
    (($pcNotInReadme.Count -eq 0) -and ($pcDangling.Count -eq 0)) `
    "README 没提到=[$($pcNotInReadme -join ',')] 文档里不存在=[$($pcDangling -join ',')]"

# ---------- 24 应用内更新（1.8.0）：清单权限 / 只读 provider / HTTPS + sha256 / 文档 ----------
# 应用内更新要下载并拉起系统安装器，最容易悄悄回退的三件事：少了 INTERNET 或
# REQUEST_INSTALL_PACKAGES（真机点了没反应）、UpdateProvider 被改成 exported=true 或
# 放开写（任意应用能读/替换更新包）、下载不再核对 sha256（网络被劫持时装进改过的包）。
$updManifestOk = ($manifest -match 'android\.permission\.INTERNET') -and
                 ($manifest -match 'android\.permission\.REQUEST_INSTALL_PACKAGES') -and
                 ($manifest -match '(?s)<provider[^>]*UpdateProvider.*?android:authorities="com\.libai4hao\.fpsoverlay\.update".*?android:exported="false".*?android:grantUriPermissions="true"')
$updApp = Read-Text 'app/src/com/libai4hao/fpsoverlay/AppUpdate.java'
$updPolicy = Read-Text 'app/src/com/libai4hao/fpsoverlay/UpdatePolicy.java'
$updProvider = Read-Text 'app/src/com/libai4hao/fpsoverlay/UpdateProvider.java'
$updHttpsOk = ($updApp -match '"https"') -and ($updApp -match '只允许 https') -and
              ($updApp -match 'parseSha256') -and
              (($updApp -match 'expected\.equals\(actual\)') -or ($updApp -match 'UpdatePolicy\.sha256Matches\('))
$updProviderOk = ($updProvider -match '"r"\.equals\(mode\)') -and ($updProvider -match 'getCanonicalFile')
# 版本号一致性由上面第 1 条（manifest versionName == 最新 CHANGELOG 标题）保证，这里不再钉死某个版本号
$updRepoOk = ($updPolicy -match 'libai4hao/android-fps-overlay')
$updDoc = ($readme -match '检查更新') -and ($arch -match '应用内更新') -and
          (-not ($readme -match '应用不申请网络权限'))
Check '应用内更新：清单权限/只读 provider/HTTPS+sha256/文档一致' `
    ($updManifestOk -and $updHttpsOk -and $updProviderOk -and $updRepoOk -and $updDoc) `
    "清单=$updManifestOk HTTPS+sha=$updHttpsOk provider=$updProviderOk 仓库=$updRepoOk 文档=$updDoc"

# ---------- 25 一键安装：tools/install.ps1（+ install.cmd）串起装包/权限/部署 ----------
# 一键安装的价值就在"一步到位"：少调 install-apk（换签名丢数据）、少调 start-mobile
# （装完没脚本没浮层）、忘了校验 sha256（装到坏包/被改的包）任何一处都不算装好。
$instPs1 = Read-Text 'tools/install.ps1'
$instCmdOk = Test-Path -LiteralPath (Join-Path $repoRoot 'tools/install.cmd')
$instChainOk = $instPs1.Contains("'install-apk.ps1'") -and $instPs1.Contains("'start-mobile.ps1'") -and
               $instPs1.Contains('Get-GitHubReleaseAssetUrl') -and $instPs1.Contains('ConvertFrom-Sha256Text') -and
               $instPs1.Contains('Test-OverlayPermissionAllowed') -and $instPs1.Contains('Get-FileHash')
$buildText = Read-Text 'docs/build.md'
$instDoc = ($readme -match 'tools\\install\.ps1|tools/install\.ps1') -and ($buildText -match 'install\.ps1')
Check '一键安装 tools/install.ps1 串起下载校验/装包/权限/部署，文档有说明' `
    ($instCmdOk -and $instChainOk -and $instDoc) `
    "install.cmd=$instCmdOk 串接=$instChainOk 文档=$instDoc"

# ---------- 26 发布流水线加固（1.8.2）：actions 锁 SHA / release 拆 job / 锁 Pester / docs check ----------
# 2026-12 review：release.yml 的 testing 步骤与 keystore 还原曾在同一个 job，装了未锁版本的
# Pester 之后同一台 runner 上就能读到后面写出的 release.jks；所有 actions 也只按 tag 引用。
# 这里钉住：任何 workflow 的远程 uses 必须是 40 位 SHA；release.yml 有独立 test job（跑
# 文档一致性、锁 Pester 6.2.0），release job 通过 needs 依赖 test。
$wfDir = Join-Path $repoRoot '.github/workflows'
$wfDeps = @()
foreach ($f in @(Get-ChildItem -LiteralPath $wfDir -Filter '*.yml')) {
    $txt = [System.IO.File]::ReadAllText($f.FullName, [System.Text.Encoding]::UTF8)
    foreach ($m in [regex]::Matches($txt, '(?m)^\s*(?:-\s+)?uses:\s*([^\s#]+)')) {
        $u = $m.Groups[1].Value
        if ($u -match '^\./') { continue }   # 仓库内复合 action，不需要钉 SHA
        if ($u -notmatch '@[0-9a-f]{40}$') { $wfDeps += "$($f.Name): $u" }
    }
}
$relYml = Read-Text '.github/workflows/release.yml'
$ciYml = Read-Text '.github/workflows/ci.yml'
$relSplit = ($relYml -match '(?m)^  test:') -and ($relYml -match 'tests/docs/check\.ps1') -and
            ($relYml -match '(?s)\n  release:.*?needs:[^\n]*\btest\b')
$pesterPin = ($relYml -match '-RequiredVersion\s+6\.2\.0') -and ($ciYml -match '-RequiredVersion\s+6\.2\.0')
Check 'workflow 的 actions 固定到 40 位 SHA，release.yml 拆出 test job 且锁 Pester' `
    (($wfDeps.Count -eq 0) -and $relSplit -and $pesterPin) `
    "未固定 SHA=[$($wfDeps -join '; ')] release 拆 job=$relSplit Pester 锁版本=$pesterPin"

# ---------- 27 采集脚本版本与 App 对齐（1.8.2）：fpsd.sh SCRIPT_VER == manifest / fpsd.ver ----------
# 应用内更新只换 APK，/data/local/tmp 里的脚本要另行部署。没有版本标记时两边跑的是哪一版
# 只能靠猜：设置页「采集脚本」一行读 fpsd.ver 对比 App 版本，不一致就提示「采集脚本需重新部署」。
$scriptVer = if ($fpsd -match '(?m)^SCRIPT_VER=([0-9.]+)') { $Matches[1] } else { '' }
$settingsSrc = Read-Text 'app/src/com/libai4hao/fpsoverlay/SettingsActivity.java'
$verOk = ($scriptVer -ne '' -and $scriptVer -eq $mVer) -and
         ($fpsd -match '/data/local/tmp/fpsd\.ver') -and
         ($settingsSrc -match 'fpsd\.ver') -and
         ($settingsSrc -match '采集脚本需重新部署') -and
         ($dataFmt -match 'fpsd\.ver')
Check '脚本版本 SCRIPT_VER 与 App versionName 对齐，设置页读 fpsd.ver 并提示重新部署' $verOk `
    "SCRIPT_VER=[$scriptVer] manifest=[$mVer] 设置页读 ver=$($settingsSrc -match 'fpsd\.ver') 提示=$($settingsSrc -match '采集脚本需重新部署')"

# ---------- 28 Shizuku 脚本投递不经 external files（1.8.2） ----------
# 1.8.0–1.8.1 先释放到 external files/scripts 再由 shell cp：Android 10 及以下任何持存储
# 权限的应用都能换掉脚本，借本 App 的 Shizuku 授权以 shell 身份执行。现在必须经 stdin 直写
# （p.getOutputStream() + cat > … .new + chmod + mv），代码里不许再出现中转目录与 cp。
$shzStdin = ($shz -notmatch 'scriptsDir|syncScripts') -and ($shz -notmatch 'cp -f') -and
            ($shz -match 'getOutputStream\(\)') -and ($shz -match 'cat > ') -and ($shz -match '\.new')
$archStdin = ($arch -match 'stdin') -and ($arch -match '\.new') -and ($arch -match '不经 external files')
Check 'Shizuku 脚本经 stdin 直写 /data/local/tmp（不经 external files 中转）' ($shzStdin -and $archStdin) `
    "代码 stdin/无中转=$shzStdin 文档=$archStdin"

# ---------- 29 自检与更新边界（1.8.2）：pos 白名单 / UPD_BLOCKED 不被覆盖 / version.txt / 实验性 ----------
# (a) WakeReceiver 的 pos 必须过 PosFile.isValidPos 白名单，六个位置名在设置页与 PosFile 里一致；
# (b) 签名校验失败进终态 UPD_BLOCKED，syncUpdateCache 的条件不得包含它（否则回到设置页就被盖掉）；
# (c) version.txt 写失败必须删包报错；(d) 应用内更新标「实验性」，文档写明 sha256 只防传输损坏。
$posSrc = Read-Text 'app/src/com/libai4hao/fpsoverlay/PosFile.java'
$posNames = @('top_left', 'top_right', 'bottom_left', 'bottom_right', 'top_center', 'mid_right')
$posMiss = @($posNames | Where-Object { -not ($posSrc.Contains('"' + $_ + '"') -and $settingsSrc.Contains('"' + $_ + '"')) })
$posOk = ($posSrc -match 'isValidPos') -and ($wakeSrc -match 'PosFile\.isValidPos\(pos\)') -and ($posMiss.Count -eq 0)
$updCoordSrc = Read-Text 'app/src/com/libai4hao/fpsoverlay/UpdateCoordinator.java'
$blockedOk = ($settingsSrc -match 'UPD_BLOCKED\s*=\s*UpdateCoordinator\.BLOCKED') -and
             ($settingsSrc -match 'updState = UPD_BLOCKED') -and
             # 缓存同步只在 IDLE/LATEST/ERROR（或已 DOWNLOADED）间迁移，BLOCKED 不进这些分支
             ($updCoordSrc -match 'state == IDLE \|\| state == LATEST \|\| state == ERROR') -and
             ($updCoordSrc -match 'else if \(state == DOWNLOADED\)') -and
             ($updCoordSrc -match 'if \(state == DOWNLOADED\)')
$saveOk = $updApp -match 'PosFile\.save\(dir, "version\.txt", r\.version\)\s*!=\s*PosFile\.Result\.OK'
$trustDoc = ($readme -match '只防传输损坏') -and ($buildText -match '只防传输损坏') -and
            ($settingsSrc -match '只防传输损坏') -and ($readme -match '实验性') -and ($settingsSrc -match '实验性')
Check 'pos 白名单 / UPD_BLOCKED 终态 / version.txt 写失败删包 / 实验性与信任模型文案' `
    ($posOk -and $blockedOk -and $saveOk -and $trustDoc) `
    "白名单=$posOk 缺=$($posMiss -join ',') UPD_BLOCKED=$blockedOk version.txt=$saveOk 文案=$trustDoc"

# ---------- 30 发布证书指纹写死 + 历史回拨按文件内行序（1.8.2） ----------
# (a) 应用内更新的签名校验必须先要求下载包恰好由写死的官方发布证书签名（防"本机装的就是别人签的包"），
#     指纹必须与 docs/build.md 里写给发版人核对的 64 位小写十六进制一致；
# (b) 历史解析必须按文件内行序顺延大幅回拨（parseDay），代码里不许再出现按原始 tod 全局排序；
#     HistorySource 必须把一个文件一个行列表传给 parseDay，不能退回调 parse(lines)。
$updPolicy = Read-Text 'app/src/com/libai4hao/fpsoverlay/UpdatePolicy.java'
$certPin = if ($updPolicy -match 'RELEASE_CERT_SHA256\s*=\s*"([0-9a-f]{64})"') { $Matches[1] } else { '' }
$certPinOk = ($certPin -ne '') -and
             ($updPolicy -match 'releaseSignerProblem\s*\(\s*List<String>\s+digests\s*\)') -and
             ($updApp -match 'UpdatePolicy\.checkDownloadedApk\(') -and
             $buildText.Contains($certPin) -and ($buildText -match 'RELEASE_CERT_SHA256') -and
             ($arch -match 'RELEASE_CERT_SHA256')
$hsSrc = Read-Text 'app/src/com/libai4hao/fpsoverlay/HistoryStore.java'
$hsParseSrc = $hsSrc + "`n" + (Read-Text 'app/src/com/libai4hao/fpsoverlay/HistoryParser.java')
$histSrc = Read-Text 'app/src/com/libai4hao/fpsoverlay/HistorySource.java'
$historyOk = ($hsParseSrc -match 'static List<Row> parseDay\(List<List<String>>\s+files\)') -and
             ($hsParseSrc -match 'r\.sec = prev \+ 1') -and ($hsParseSrc -match 'r\.time = fmtHms\(r\.sec\)') -and
             ($hsParseSrc -notmatch 'a\.tod\s*-\s*b\.tod') -and
             ($histSrc -match 'HistoryStore\.parseDay\(dayFiles\)') -and
             ($histSrc -notmatch 'HistoryStore\.parse\s*\(\s*lines\s*\)')
Check '发布证书指纹写死（与文档一致）+ 历史回拨按文件内行序解析' ($certPinOk -and $historyOk) `
    "指纹=[$certPin] pin/文档=$certPinOk 回拨解析/调用=$historyOk"

# ---------- 31 历史统计双口径（1.8.2 外审复核） ----------
# 对局口径 = 排除局首/局尾大厅（avg_fps / min_fps），前台口径 = 含整段前台（fg_avg_fps / fg_min_fps）；
# 低帧线 / 低帧段 / 告警色都按对局口径；大厅时长按时间跨度累计（不是样本条数）。
# 文档、纯函数、两个界面、汇总表头五处必须说同一套话。
$hsStatsSrc = $hsSrc + "`n" + (Read-Text 'app/src/com/libai4hao/fpsoverlay/HistoryAnalyzer.java')
$histStatsOk = ($hsStatsSrc -match 'double fgAvg') -and ($hsStatsSrc -match 'gameN\+\+') -and
               ($hsStatsSrc -match 'offEnd - offStart \+ period') -and
               ($hsStatsSrc -match 'durationSec = last\.sec - first\.sec \+ period') -and
               ($hsStatsSrc -match 'this\.fgAvgFps = fgAvgFps') -and ($hsStatsSrc -match 'this\.gameFrames = gameFrames') -and
               ($dataFmt.Contains('对局平均')) -and ($dataFmt.Contains('前台平均')) -and ($dataFmt.Contains('大厅时长')) -and
               ($dataFmt -match '末秒 − 首秒 \+ 周期')
$sessSrc = Read-Text 'app/src/com/libai4hao/fpsoverlay/SessionActivity.java'
$histUiSrc = Read-Text 'app/src/com/libai4hao/fpsoverlay/HistoryActivity.java'
$histUiOk = ($sessSrc.Contains('对局平均帧率')) -and ($sessSrc.Contains('对局最低帧率')) -and
            ($sessSrc.Contains('前台平均帧率')) -and ($sessSrc.Contains('前台最低帧率')) -and
            ($sessSrc.Contains('大厅时长')) -and ($histUiSrc.Contains('对局均')) -and
            ($histUiSrc -notmatch 's\.frames \+ " 秒"')
Check '历史统计双口径（对局/前台）+ 大厅按时长 + 界面标注一致' ($histStatsOk -and $histUiOk) `
    "HistoryStore=$histStatsOk UI=$histUiOk"

# ---------- 32 连续零帧无效采样清零（1.8.2 外审复核，1.8.5 复审接线） ----------
# 无效 df（空串 / "-" / 非数字）不是"仍然零帧"：必须打断连续计数，否则 0,0,unknown,0 会被拼成 3 秒冻结。
# 1.8.5 复审发现调用仍留在合法基线分支内、无效采样走不到，改为 zarg 在分支外喂给 update_zeros。
$zeroFn = $fpsd -match '(?ms)^update_zeros\(\)\s*\{.*?\n\}'
$zeroCall = ($fpsd -match '(?m)^\s*zarg=""') -and ($fpsd -match '(?m)^\s*zarg=\$df') -and
            ($fpsd -match 'update_zeros "\$zarg"') -and ($fpsd -notmatch 'update_zeros "\$df"') -and
            ($fpsd -notmatch '\[ "\$df" -eq 0 \]')
$shellTest = Read-Text 'tests/shell/run.sh'
$zeroTest = $shellTest.Contains('0 0 unknown 0') -and $shellTest.Contains('0 0 0') -and
            $shellTest.Contains("update_zeros()") -and $shellTest.Contains('zerosinvalid') -and
            $shellTest.Contains("NOLAYER_AT")
Check '连续零帧：无效采样清零（分支外调用）+ shell 单测覆盖函数与真实主循环' ($zeroFn -and $zeroCall -and $zeroTest) `
    "函数=$zeroFn 调用=$zeroCall 单测=$zeroTest"

# ---------- 33 配置原子覆盖不丢旧值（1.8.2 外审复核） ----------
# PosFile 覆盖失败时先把旧文件挪到 .bak、失败再挪回；不再有"删掉旧目标再试"的写法；
# OverlayService 写 overlay.state 复用 PosFile.replace。
$posSafe = ($posSrc -match 'interface Ops') -and ($posSrc -match 'static Result replace\(File tmp, File dst, Ops ops\)') -and
           ($posSrc -match 'ops\.rename\(dst, bak\)') -and ($posSrc -match 'ops\.rename\(bak, dst\)') -and
           ($posSrc -notmatch 'dst\.delete\(\)') -and ($posSrc -match 'bakOf\(dst\)')
$svcSafe = (($stateSrc -match 'PosFile\.replace\(tmp, dst, PosFile\.REAL_OPS\)') -and
            ($stateSrc -notmatch 'dst\.delete\(\)'))
$javaTestSrc = Read-Text 'tests/java/src/com/libai4hao/fpsoverlay/Tests.java'
$posTest = $javaTestSrc.Contains('posReplace/fail_second_rename/pos.txt') -and
           $javaTestSrc.Contains('posReplace/fail_second_rename/mode.txt') -and
           $javaTestSrc.Contains('posReplace/fail_second_rename/collect.txt')
Check '配置原子覆盖：备份+恢复、不删旧目标，OverlayService 复用，三文件失败用例在' ($posSafe -and $svcSafe -and $posTest) `
    "PosFile=$posSafe OverlayService=$svcSafe 用例=$posTest"

# ---------- 34 更新包身份校验（1.8.2 外审复核） ----------
# 同签名不代表同一个应用 / 同一版本：交系统安装器前还要核对包名、versionName 与发布声明一致、
# versionCode 严格大于本机。
$pkgPolicy = ($updPolicy -match 'static String packageProblem\(') -and ($updPolicy -match '!expectedPkg\.equals\(apkPkg\)') -and
             ($updPolicy -match '!apkVersion\.equals\(expectedVersion\)') -and ($updPolicy -match 'apkCode <= currentCode')
$pkgApp = ($updApp -match 'UpdatePolicy\.checkDownloadedApk\(c\.getPackageName\(\)') -and
          ($updApp -match 'downloadedVersion\(c\)') -and ($updApp -match 'getLongVersionCode\(\)')
$pkgDoc = ($arch -match '包名') -and ($arch -match 'versionName') -and ($arch -match 'versionCode') -and
          ($testing -match 'packageProblem')
$pkgTest = $javaTestSrc.Contains('update/pkg_wrong_pkg') -and $javaTestSrc.Contains('update/pkg_wrong_version') -and
           $javaTestSrc.Contains('update/pkg_downgrade_code')
Check '更新包校验包名 + versionName 与发布声明一致 + versionCode 严格升级' ($pkgPolicy -and $pkgApp -and $pkgDoc -and $pkgTest) `
    "Policy=$pkgPolicy App=$pkgApp 文档=$pkgDoc 用例=$pkgTest"

# ---------- 35 Android 17 Shizuku 降级提示（1.8.2 外审复核） ----------
# Android 17（SDK 37）起 shell 的 GRANT_RUNTIME_PERMISSIONS 被收回：未就绪时设置页必须明说
# 「当前系统不支持授权」，点击不再反复弹授权 / 打开 Shizuku，而是提示走电脑端 start-mobile。
$shzPolicySrc = Read-Text 'app/src/com/libai4hao/fpsoverlay/ShizukuPolicy.java'
$shzUiOk = ($shzPolicySrc -match 'AUTH_BLOCKED_SDK\s*=\s*37') -and
           ($shzPolicySrc.Contains('当前系统不支持授权')) -and ($shzPolicySrc -match 'static String clickHint\(') -and
           ($settingsSrc -match 'ShizukuPolicy\.stateText') -and ($settingsSrc -match 'ShizukuPolicy\.clickHint') -and
           ($settingsSrc -match 'shzText\(') -and
           (($readme + $arch + $settingsSrc).Contains('当前系统不支持授权')) -and
           ($javaTestSrc.Contains('shizuku/blocked_no_permission') -and $javaTestSrc.Contains('shizuku/click_blocked_hint'))
Check 'Android 17 Shizuku 降级提示（状态标明不支持授权 + 点击指引电脑端）' $shzUiOk `
    "Policy=$($shzPolicySrc -match 'AUTH_BLOCKED_SDK\s*=\s*37') 设置页=$($settingsSrc -match 'ShizukuPolicy\.clickHint') 测试=$($javaTestSrc.Contains('shizuku/blocked_no_permission'))"

# ---------- 36 依赖还原与构建前检查（1.8.2 外审复核） ----------
# 源码归档包可能不带 libs/*.jar：tools/restore-deps.ps1 按固定 SHA-256 从 Maven 还原；
# build-apk.ps1 在 javac 之前就核对依赖，缺了立刻停并提示 restore-deps.ps1。
$restoreSrc = Read-Text 'tools/restore-deps.ps1'
$buildSrc = Read-Text 'tools/build-apk.ps1'
$commonSrc = Read-Text 'tools/lib/ShizukuDependencies.ps1'
$depGateIdx = $buildSrc.IndexOf('Get-ShizukuDepStatus')
$javacIdx = $buildSrc.IndexOf('Write-Step ''javac 编译 Java 源码''')
$depsOk = ($commonSrc -match 'function Get-ShizukuDeps') -and ($commonSrc -match 'function Get-ShizukuDepStatus') -and
          ($restoreSrc -match 'Get-ShizukuDeps') -and ($restoreSrc -match 'AarSha256') -and ($restoreSrc -match 'JarSha256') -and
          ($restoreSrc -match 'classes\.jar') -and ($depGateIdx -ge 0) -and ($javacIdx -gt $depGateIdx) -and
          ($buildSrc -match 'restore-deps\.ps1') -and
          ((Read-Text 'libs/README.md') -match 'restore-deps\.ps1') -and ($buildText -match 'restore-deps\.ps1') -and
          ($readme -match 'restore-deps\.ps1')
Check '依赖还原 restore-deps.ps1 + build-apk 在 javac 前核对依赖并提示恢复' $depsOk `
    "Common 清单/自检=$($commonSrc -match 'Get-ShizukuDepStatus') restore=$($restoreSrc.Length -gt 0) gateBeforeJavac=$($depGateIdx -ge 0 -and $javacIdx -gt $depGateIdx) 文档=$($buildText -match 'restore-deps\.ps1')"

# ---------- 37 设计边界写进文档（外审复核：不扩采集） ----------
# FPS 工具只测渲染侧（帧率 / 刷新率 / 帧间隔 / 卡顿 / 温度），不采集触摸、传感器、网络，
# 不能单凭 FPS 日志判断角色漂移的根因——扩采集前先守好现有数据的可靠性。
$boundaryOk = ($arch -match '不采集触摸') -and ($arch -match '陀螺仪') -and ($arch -match '网络') -and
              ($arch -match '不能单凭') -and ($readme -match '不采集触摸')
Check '设计边界：文档写明不采集触摸/传感器/网络，不能定位漂移根因' $boundaryOk `
    "architecture=$($arch -match '不采集触摸') README=$($readme -match '不采集触摸')"

# ---------- 38 不抢焦点防冻结（1.8.4） ----------
# 对局中 proc 缺失/冻结/服务失联只能无焦点拉起 OverlayService；旧版 am start MainActivity 会把
# App 任务拉到前台、切走游戏并清 TimeStats。无读数时窗口必须保持可见占位（1×1），不能再 GONE。
# 窗口几何（位置 + 紧凑/展开）统一走 OverlayLayout + syncWindowLayout，失败退避重试
# （1.8.4 外审复核：旧 applyPos 失败后 curPos 已变，同位置样本被相等判断挡掉，窗口停在旧位置）。
$manifestSrc = Read-Text 'app/AndroidManifest.xml'
$svcNode = [regex]::Match($manifestSrc, '(?s)<service\s+android:name="\.OverlayService".*?</service>').Value
$layoutSrc = Read-Text 'app/src/com/libai4hao/fpsoverlay/OverlayLayout.java'
$winSrc = Read-Text 'app/src/com/libai4hao/fpsoverlay/OverlayWindowController.java'
$geomSrc = $svc + "`n" + $winSrc
$layoutOk = ($layoutSrc -match 'markFailed') -and
            ($layoutSrc -match 'RETRY_MAX_MS = 4000') -and
            ($layoutSrc -match 'static Geometry geometry\(') -and
            ($svc -match 'syncWindowLayout') -and ($svc -match 'ensureWindowSynced') -and
            ($geomSrc -match 'layout\.wantPos') -and ($geomSrc -match 'layout\.wantCompact') -and
            ($svc -notmatch 'applyPos') -and
            ($javaTestSrc -match 'overlayLayout/retry_applies_new_pos') -and
            ($javaTestSrc -match 'overlayLayout/backoff_cap_stays')
$anchorOk = ($svcNode -match 'android:exported="true"') -and
            ($svcNode -match 'android:permission="android\.permission\.DUMP"') -and
            ($svc -match 'startReader\(\);') -and ($svc -match 'h\.post\(tick\);') -and
            ($svc -match 'new OverlayReader\(dir\(\), new File\("/data/local/tmp/fps\.txt"\), STALE_MS\)') -and
            ($svc -match 'setCompactWindow') -and ($winSrc -match 'lp\.width = 1') -and
            ($geomSrc -notmatch 'root\.setVisibility\(View\.GONE\)') -and
            $layoutOk
$guardSrc = Read-Text 'scripts/fpsd_guard.sh'
$gSvcOk = ($guardSrc -match 'am start-foreground-service') -and
          ($guardSrc -match 'start_overlay_service')
$wakeSrc = Read-Text 'app/src/com/libai4hao/fpsoverlay/WakeActivity.java'
$wakeNode = [regex]::Match($manifestSrc, '(?s)<activity\s+android:name="\.WakeActivity".*?/>').Value
$wakeOk = ($wakeNode -match 'android:exported="true"') -and
          ($wakeNode -match 'android:permission="android\.permission\.DUMP"') -and
          ($wakeSrc -match 'startForegroundService\(') -and ($wakeSrc -match 'finish\(\)')
# 唯一允许直接拉 Activity 的位置：进程缺失且不在对局（reading_active 为假）的 else 兜底，
# 且必须走 DUMP 权限保护的透明 WakeActivity，不再是 MainActivity
$amStartCount = ([regex]::Matches($guardSrc, 'am start -n \$APP_PKG/\.WakeActivity')).Count
$gNoStealOk = ($amStartCount -eq 1) -and
              ($guardSrc -match '(?s)elif reading_active; then.*?else.*?am start -n \$APP_PKG/\.WakeActivity') -and
              ($guardSrc -notmatch '\.MainActivity')
# start-mobile 只在旧版本服务未导出的错误特征下才回退静默 Activity，其它失败不得拉界面
$smSrc = Read-Text 'tools/start-mobile.ps1'
$androidDevSrc = Read-Text 'tools/lib/AndroidDevice.ps1'
$smOk = ($androidDevSrc -match 'not exported\|Permission Denial\|SecurityException\|Requires permission') -and
        ($smSrc -match 'Resolve-OverlayServiceStart') -and
        ($smSrc -match '不退回 WakeActivity') -and
        ($smSrc -match '\.WakeActivity')
# verify-device 不是对局中链路：前台服务因冻结失败（输出为空或报错）时必须回退静默 Activity 解冻
$vdSrc = Read-Text 'tools/verify-device.ps1'
$vdOk = ($vdSrc -match 'if \(-not \$out -or \$out -match') -and
        ($vdSrc -match '\.WakeActivity') -and
        ($vdSrc -notmatch 'MainActivity --ez silent true')
# 安装/位置恢复链同样走 WakeActivity，不得再以 MainActivity 当命令通道
$installSrc = Read-Text 'tools/install-apk.ps1'
$wakeCallersOk = ($installSrc -match '\.WakeActivity') -and
                 ($installSrc -notmatch 'MainActivity --ez silent true') -and
                  ($wakeSrc -notmatch 'getIntent|getStringExtra|WAKE_ACTION|--es |pos=')
Check '不抢焦点防冻结（1.8.4）：OverlayService 导出+DUMP、无读数可见占位，guard 对局中不拉界面' `
    ($anchorOk -and $gSvcOk -and $gNoStealOk -and $smOk -and $vdOk -and $wakeOk -and $wakeCallersOk) `
    "导出+DUMP=$($svcNode -match 'android:exported="true"') 占位=$($svc -match 'setCompactWindow') 几何同步重试=$layoutOk guard服务=$gSvcOk amStart次数=$amStartCount start-mobile回退=$smOk verify-device解冻回退=$vdOk WakeActivity=$wakeOk 调用方=$wakeCallersOk"

# ---------- 39 1.8.7-C：TimeStats 生命周期 / CSV v4 / 历史完整率 / 单线程加载 ----------
# 生命周期：启动不无条件 -enable；进入/切换/首轮探测失败回退才 stats_enable（-enable+-clear）；
# 离开只 -disable 一次；collect=off 只关一次；cleanup 只在仍持有且 PIDF 指向自己时才关。
$lifeOk = ($fpsd -match '(?m)^stats_enable\(\)') -and
          ($fpsd -notmatch '(?m)^timeout 5 dumpsys SurfaceFlinger --timestats -enable') -and
          ($fpsd -match 'if \[ "\$ts_enable_ok" = "1" \]; then ts_owned=1; fi') -and
          ($fpsd -match '(?s)cleanup\(\) \{.*?cat "\$PIDF".*?ts_owned.*?stats_disable') -and
          ($fpsd -match 'proc_probe_ok=1') -and
          ($fpsd -match 'probe_every=2000') -and
          $shellTest.Contains('离开游戏：退出时 -disable 恰好一次') -and
          $shellTest.Contains('首轮探测失败回退：显式 -enable 恰好一次') -and
          $shellTest.Contains('空闲探测提速：/proc 可用时 2s 内重新进入游戏') -and
          $shellTest.Contains('cleanup：pid 已被新进程接管时不误关 TimeStats、不动 pid')
# CSV v4：脚本写 mono_ms/session，解析器按表头读成长整型/会话串，导出补齐 12 列，PowerShell 工具原样带出。
$histParserSrc = Read-Text 'app/src/com/libai4hao/fpsoverlay/HistoryParser.java'
$histCsvSrc = Read-Text 'tools/lib/HistoryCsv.ps1'
$v4Ok = ($histParserSrc -match '"mono_ms"') -and ($histParserSrc -match '"session"') -and
        ($histParserSrc -match 'longOf\(') -and
        ($store -match 'long monoMs') -and ($store -match 'String session') -and
        ($histCsvSrc -match 'mono_ms\s*=\s*-1') -and
        ($histCsvSrc -match 'MonoMs\s*=') -and ($histCsvSrc -match 'Session\s*=') -and
        $javaTestSrc.Contains('history/v4_mono_long') -and
        $javaTestSrc.Contains('history/v4_session') -and
        $shellTest.Contains('v4：mono_ms 是数字毫秒、session 同一进程内一致') -and
        $dataFmt.Contains('mono_ms') -and $dataFmt.Contains('session')
# 完整率：缺失秒 / 零帧 / 恢复 / 采集重启 / 设备重启 / 改时 + 界面展示完整率、采集异常、低帧区间。
$histAnalyzerSrc = Read-Text 'app/src/com/libai4hao/fpsoverlay/HistoryAnalyzer.java'
$compOk = ($histAnalyzerSrc -match 'missingSec = durationSec - uniqueSecs') -and
          ($histAnalyzerSrc -match 'sessionRestarts') -and ($histAnalyzerSrc -match 'deviceReboots') -and
          ($histAnalyzerSrc -match 'clockAdjusts') -and
          $histUiSrc.Contains('完整率') -and $histUiSrc.Contains('低帧区间') -and
          $sessSrc.Contains('完整率') -and $sessSrc.Contains('采集异常') -and
          $dataFmt.Contains('完整率') -and $dataFmt.Contains('缺失') -and
          $javaTestSrc.Contains('history/completeness_missing') -and
          $javaTestSrc.Contains('history/device_reboot') -and
          $javaTestSrc.Contains('history/clock_adjust')
# HistorySource：单线程执行器串行读，新请求取消旧任务并让过期结果作废（不再每次 load 新建线程）。
# 1.8.12 起"谁算过期"从 loadGeneration 计数器挪进 LoadGate（按 lane 计代次，历史页与当日页互不作废），
# 这里钉住 seam 仍在：单线程池 + cancel(true) + 中断/代次双检。
$histSourceSrc = Read-Text 'app/src/com/libai4hao/fpsoverlay/HistorySource.java'
$loaderOk = ($histSourceSrc -match 'newSingleThreadExecutor') -and
            ($histSourceSrc -notmatch 'new Thread\(new Runnable') -and
            ($histSourceSrc -match 'cancel\(true\)') -and
            ($histSourceSrc -match 'GATE\.accepts\(lane, gen\)') -and
            ($histSourceSrc -match 'LANE_HISTORY') -and
            ($histSourceSrc -match 'isInterrupted\(\)')
Check '1.8.7-C：TimeStats 生命周期 / CSV v4 / 历史完整率 / HistorySource 单线程' `
    ($lifeOk -and $v4Ok -and $compOk -and $loaderOk) `
    "生命周期=$lifeOk CSVv4=$v4Ok 完整率=$compOk 单线程=$loaderOk"

# ---------- 40 1.8.8：标准/图表档主行带 Hz，第二行前缀 帧P95 ----------
$mainOk = ($svc -match 'Reading\.mainText\(s\.fps, s\.hz, appliedMode\)') -and
          ($svc -match 'Reading\.metaText\(s\.ft, s\.jank, s\.temp, s\.tempSrc\)') -and
          ($javaTestSrc.Contains('displayText/main_minimal')) -and
          ($javaTestSrc.Contains('displayText/main_standard')) -and
          ($javaTestSrc.Contains('displayText/meta_full')) -and
          ($readme -match '118 120Hz') -and ($readme -match '帧P95 ') -and
          ($arch -match '118 120Hz') -and ($arch -match '帧P95 ') -and
          ($testing -match 'Reading\.mainText')
Check '1.8.8 浮层主行 Hz 与第二行 帧P95 前缀' $mainOk `
    "mainText=$($svc -match 'Reading\.mainText') metaText=$($svc -match 'Reading\.metaText') readme=$($readme -match '帧P95 ') arch=$($arch -match '帧P95 ')"

# ---------- 41 1.8.9：采集侧减负与观测修正 ----------
# 表头核对缓存 + 双目标独立大小检查 + 发布分路径计数 + TimeStats 状态记账；文档说明共享资源非独占锁。
$obsOk = ($fpsd -match 'csv_hdr_dl') -and ($fpsd -match 'csv_hdr_hist') -and
         ($fpsd -match 'csv_sz_dl') -and ($fpsd -match 'csv_sz_hist') -and
         ($fpsd -match 'pub_tmp_ok') -and ($fpsd -match 'pub_ext_ok') -and
         ($fpsd -match 'pub_all_fail=\$st_pub_allfail') -and
         ($fpsd -notmatch 'pub_fail') -and
         ($fpsd -match '(?m)^stats_disable\(\)') -and
         ($fpsd -match 'ts_enable_ok') -and ($fpsd -match 'ts_clear_ok') -and ($fpsd -match 'ts_ready') -and
         ($fpsd -match '不是系统资源独占锁') -and
         $dataFmt.Contains('pub_tmp_ok') -and $dataFmt.Contains('各管各的') -and
         $arch.Contains('pub_all_fail') -and $arch.Contains('不是独占锁') -and
         $testing.Contains('1.8.9 采集侧减负与观测修正') -and
         $shellTest.Contains('发布统计：两路都失败时 valid 只记采样有效，pub_all_fail=7') -and
         $shellTest.Contains('CSV 表头缓存：常规拍不读首行，分钟级复核发现老表头才留档重建') -and
         $shellTest.Contains('history CSV 独立检查大小，超过 2MB 同样换号成 -2.csv（1.8.9）') -and
         $shellTest.Contains('TimeStats 状态：-enable 失败不算持有/就绪，写部分失败日志')
Check '1.8.9：CSV 表头缓存 / 双目标独立轮转 / 发布分路径计数 / TimeStats 状态记账' $obsOk `
    "csv缓存=$($fpsd -match 'csv_hdr_dl') 双目标=$($fpsd -match 'csv_sz_hist') pub计数=$($fpsd -match 'pub_all_fail=\$st_pub_allfail') ts状态=$($fpsd -match 'stats_disable') 非独占锁=$($arch -match '不是独占锁')"

# ---------- 42 1.8.10：采集热路径减负（mksh 内建 / awk 预过滤 / dump 直进管道） ----------
# 根因：Android /system/bin/sh 是 mksh，没有内建 printf（echo / rename / read 才是内建），旧 publish 的
# printf/chmod/mv 每拍多 fork 好几个进程；dump 落 /data/local/tmp（/data 是 f2fs 不是 tmpfs）每秒约 1MB
# 写在 flash 上。这里钉住：umask 022 + mvf（mksh 内建 rename 优先）+ 内建 echo 发布/CSV/心跳 +
# external 原地覆盖；awk 先认 `__end` 再预过滤；不再有 DUMPT/fpsd-dump.tmp；CI 装 mksh 跑进程数用例。
$tsAwk = Read-Text 'scripts/timestats_select.awk'
$ciYml = Read-Text '.github/workflows/ci.yml'
$hotOk = ($fpsd -match '(?m)^umask 022') -and
         ($fpsd -match 'KSH_VERSION') -and ($fpsd -match 'rename "\$1" "\$2"') -and
         ($fpsd -match 'mvf\(\) \{ rename "\$1" "\$2"') -and
         ($fpsd -match 'echo "\$1" > "\$TMP2"') -and ($fpsd -match 'echo "\$1" > "\$OUT"') -and
         ($fpsd -match 'csv_append_line\(\) \{') -and ($fpsd -match 'echo "\$2" >> "\$1"') -and
         ($fpsd -match 'echo "\$wall_epoch" > "\$BEAT"') -and
         ($fpsd -match 'mvf "\$SNAPT" "\$SNAP"') -and
         ($fpsd -notmatch 'printf -- ') -and
         ($fpsd -cnotmatch 'DUMPT') -and
         ($fpsd -match '__end \$_drc') -and
         ($tsAwk -match '(?m)^/\^__end / \{') -and
         ($tsAwk -match '!in_layer && !/\^\[ld_\*\]\|DUMP TIMEOUT/ \{ next \}') -and
         ($tsAwk -match 'if \(has_end\) \{') -and
         ($tsAwk -match 'print "__end", end_rc, end_ms') -and
         ($ciYml -match 'mksh') -and
         ($shellTest.Contains('管道标记：__end 在预过滤前识别并换算成毫秒')) -and
         ($shellTest.Contains('mksh 模拟：稳态每拍外部进程 ≤ 4.5')) -and
         ($shellTest.Contains('mksh 模拟：稳态窗口里没有外部 printf / mv / chmod')) -and
         ($arch -match '1\.8\.10') -and ($arch -match '内建 `echo`') -and ($arch -match '__end') -and
         ($dataFmt -notmatch 'fpsd-dump\.tmp') -and ($dataFmt -match '__end') -and
         ($testing -match '1\.8\.10 采集热路径减负')
Check '1.8.10：mksh 内建 echo/rename + awk 预过滤 + dump 直进管道 + CI mksh 用例，文档同步' $hotOk `
    "umask/mvf=$($fpsd -match 'umask 022') echo发布=$($fpsd -match 'echo "\$1" > "\$OUT"') 无printf=$($fpsd -notmatch 'printf -- ') 无DUMPT=$($fpsd -cnotmatch 'DUMPT') __end=$($tsAwk -match '(?m)^/\^__end / \{') 预过滤=$($tsAwk -match '!in_layer && !/\^\[ld_\*\]/') CI-mksh=$($ciYml -match 'mksh') arch=$($arch -match '1\.8\.10') dataFmt=$($dataFmt -match '__end') testing=$($testing -match '1\.8\.10')"

# ---------- 43 1.8.11：浮层文字定宽/占位高度 + guard list_daemons 减负 ----------
# P1-5：窗口仍是 WRAP_CONTENT，但两行 TextView 按档位设固定 minWidth，文字每秒变化不再带动 relayout；
# 标准/图表档第二行无内容时 INVISIBLE 占位，避免高度跳一次。guard：list_daemons 不再有外部 printf，
# 主循环健康轮一轮只取一次快照并用内建循环计数（kill_dups 仍回读真实进程）。
$readingSrc = Read-Text 'app/src/com/libai4hao/fpsoverlay/Reading.java'
$minwOk = ($readingSrc -match 'FPS_MIN_WIDTH_MINIMAL_DP = 24') -and
          ($readingSrc -match 'FPS_MIN_WIDTH_WITH_HZ_DP = 64') -and
          ($readingSrc -match 'META_MIN_WIDTH_DP = 140') -and
          ($readingSrc -match 'static int fpsMinWidthDp\(String mode\)') -and
          ($readingSrc -match 'static int metaMinWidthDp\(String mode\)') -and
          ($winSrc -match 'void applyMode\(String mode\)') -and
          ($winSrc -match 'tvFps\.setMinWidth\(dp\(Reading\.fpsMinWidthDp\(mode\)\)\)') -and
          ($winSrc -match 'tvMeta\.setMinWidth\(dp\(Reading\.metaMinWidthDp\(mode\)\)\)') -and
          ($svc -match 'win\.applyMode\(mode\)') -and
          ($svc -match 'win\.tvMeta\(\)\.setVisibility\(View\.INVISIBLE\)') -and
          $javaTestSrc.Contains('private static void overlayMinWidth()') -and
          $javaTestSrc.Contains('minWidth/fps_minimal') -and
          $javaTestSrc.Contains('minWidth/meta_chart') -and
          $guardSrc.Contains('list_daemons') -and $guardSrc.Contains('daemons=$(list_daemons)') -and
          ($guardSrc -notmatch 'printf') -and
          ($arch -match '1\.8\.11') -and ($arch -match 'fpsMinWidthDp') -and
          ($testing -match '1\.8\.11 浮层文字定宽')
Check '1.8.11：浮层两行固定 minWidth + 第二行 INVISIBLE 占位 + guard 内建 echo/单次快照，文档同步' $minwOk `
    "Reading=$($readingSrc -match 'fpsMinWidthDp') applyMode=$($winSrc -match 'void applyMode') svc调用=$($svc -match 'win\.applyMode\(mode\)') INVISIBLE=$($svc -match 'View\.INVISIBLE') Java单测=$($javaTestSrc -match 'overlayMinWidth') guard无printf=$($guardSrc -notmatch 'printf') guard快照=$($guardSrc -match 'daemons=\$\(list_daemons\)') arch=$($arch -match '1\.8\.11') testing=$($testing -match '1\.8\.11 浮层文字定宽')"

# ---------- 44–49 外审修复（1.8.12）与 1.8.17 导出健壮性：缺 sha256 拒绝 / 备份清单 / 导出后台线程 / 状态条 ----------
# 外审发现 gh release download 对不存在的 --pattern 既不报错也不下载，于是 update.ps1 在没有
# .sha256 资产时会直接装未校验的包；publish-lanzou 同理只 Write-Warn 继续上传。校验和是唯一的
# 完整性判断，缺了必须停。
$updTool = Read-Text 'tools/update.ps1'
$updShaOk = ($updTool -match '缺少校验文件 \$shaFile') -and ($updTool -match '拒绝安装未校验的包')
Check 'update.ps1 缺少 app.apk.sha256 时拒绝安装（不再静默装未校验的包）' $updShaOk `
    "缺『缺少校验文件 → throw』分支"

$lzTool = Read-Text 'tools/publish-lanzou.ps1'
# 校验门按"资产↔同名 .sha256"文件对文件配对（不解析第二段 build/ 路径），缺了/不符直接 Stop
$lzShaOk = ($lzTool -match 'Get-ReleaseChecksumErrors -WorkDir \$work') -and ($lzTool -match '拒绝上传')
Check 'publish-lanzou.ps1 有资产缺 sha256 时拒绝上传' $lzShaOk `
    "校验门未接入 Get-ReleaseChecksumErrors 或不再拒绝上传"

# 卸载重装的备份清单必须只有一处，且恢复侧覆盖每个用户自己的选择：
# 清单漏一个文件，用户升一次包就丢一个设置；两处各写一份迟早走散。
$apkTool = Read-Text 'tools/install-apk.ps1'
$bkList = [regex]::Match($apkTool, '(?s)function Get-ApkBackupList \{.*?\@\((.*?)\)\s*\}').Groups[1].Value
$bkNames = @([regex]::Matches($bkList, "'([^']+)'") | ForEach-Object { $_.Groups[1].Value })
$bkWant = @('pos.txt', 'mode.txt', 'collect.txt', 'target.txt', 'overlay.state', 'fps.txt')
$bkMissing = @($bkWant | Where-Object { $bkNames -notcontains $_ })
$bkLoop = $apkTool -match 'foreach \(\$name in \(Get-ApkBackupList\)\)'
$bkNoDup = @([regex]::Matches($apkTool, "'target\.txt'")).Count -eq 2   # 清单里一次 + 恢复侧一次
$bkRestore = ($apkTool -match 'foreach \(\$cfgName in \@\(''collect\.txt'',\s*''target\.txt''\)\)') -and
             ($apkTool -match 'history/') -and ($apkTool -match "--es pos")
Check '卸载重装备份清单集中在 Get-ApkBackupList 且六项齐全，恢复侧覆盖 pos/mode/collect/target/history' `
    (($bkMissing.Count -eq 0) -and $bkLoop -and $bkNoDup -and $bkRestore) `
    "缺=[$($bkMissing -join '、')] 循环用清单=$bkLoop 无第二份硬编码=$bkNoDup 恢复侧齐全=$bkRestore"

$histAct = Read-Text 'app/src/com/libai4hao/fpsoverlay/HistoryActivity.java'
$csvExp = Read-Text 'app/src/com/libai4hao/fpsoverlay/CsvExport.java'
$exportOffUi = ($histAct -notmatch 'CsvExport\.start\(this,\s*\w+,\s*HistoryStore\.(detailCsv|summaryCsv)') -and
               ($csvExp -match '(?s)new Thread\(.*?stage\(')
$histDirect = $histAct -match 'CsvExport\.start\(this,\s*\w+,\s*HistoryStore\.'
$csvNoThread = $csvExp -notmatch '(?s)new Thread\(.*?stage\('
Check '导出 CSV 在后台线程渲染与落盘（HistoryActivity 不再直接拼串传给 start）' $exportOffUi `
    "HistoryActivity 直接传串=$histDirect CsvExport 无线程=$csvNoThread"

# 1.8.17：后台线程只读 shown 的快照（shown 由主线程 render() clear+重填，直接传会并发修改），
# make() 阶段抛异常也必须收口成 staged=false，否则 csv-export 线程静默死掉、点了导出没反应。
$exportSnap = ($histAct -match 'new ArrayList<HistoryStore\.Session>\(shown\)') -and
              ($histAct -match 'HistoryStore\.detailCsv\(snap,') -and
              ($histAct -match 'HistoryStore\.summaryCsv\(snap\)') -and
              ($histAct -notmatch 'HistoryStore\.(detailCsv|summaryCsv)\(shown')
$csvTryMake = $csvExp -match '(?s)try \{\s*ok = stage\(a, text\.make\(\)\);'
Check 'CSV 导出：后台线程只读 shown 快照，make() 异常收口为 staged=false' ($exportSnap -and $csvTryMake) `
    "快照=$exportSnap make 包 try=$csvTryMake"

# 1.8.17：切换筛选也走 render()，状态条「N 局」要在 render() 末尾重设并沿用上次的 collecting
$renderBody = [regex]::Match($histAct, '(?s)private void render\(\) \{.*?\n    \}').Value
$stFresh = ($renderBody -match 'status\.setText\(statusText\(lastCollecting\)\)') -and
           ($histAct -match 'lastCollecting = r\.collecting')
Check '历史页 render() 末尾重设状态条（切换筛选后 N 局同步）' $stFresh `
    "render 内刷新=$($renderBody -match 'status\.setText')"

# ---------- 50 1.8.17：TimeStats 归属只增不减 / nolayer 重试补归属标记 ----------
# 1.8.17：TimeStats 持有只增不减（再次 -enable 失败不能清掉此前已开着的持有）；
# nolayer 重试开启成功要补归属标记（进入那拍 -enable 失败时没建过，kill -9 后靠它补 -disable）。
$tsOwnGrow = ($fpsd -match 'if \[ "\$ts_enable_ok" = "1" \]; then ts_owned=1; fi') -and
             ($fpsd -notmatch 'ts_owned=\$ts_enable_ok')
$reBody = [regex]::Match($fpsd, '(?s)ts_reenable\(\) \{.*?\n\}').Value
$reMark = ($reBody -match 'ts_owned=1; ts_ready=1') -and ($reBody -match ': > "\$TSMARK"') -and
          ($fpsd -match '(?m)^\s+ts_reenable$')
Check 'fpsd TimeStats：ts_owned 只增不减，nolayer 重试成功补归属标记' ($tsOwnGrow -and $reMark) `
    "只增不减=$tsOwnGrow 重试建标记=$reMark"

# ---------- 51 当前批次版本标签与 Manifest 对齐（1.8.20）----------
# 源码注释 / README / testing.md 若先宣称了尚未发布的版本号，发版时容易漏 bump Manifest / SCRIPT_VER。
$readmeVer = if ($readme -match '(?:\d+\.\d+\.\d+\s*/\s*)(\d+\.\d+\.\d+)\s*起') { $Matches[1] } else { '' }
$testingVer = if ($testing -match '（(\d+\.\d+\.\d+) 起[^）]*`MainActivity` 不再接受') { $Matches[1] } else { '' }
$batchVerOk = ($readmeVer -ne '') -and ($readmeVer -eq $mVer) -and ($testingVer -eq $mVer)
Check 'README / testing.md 的当前版本标签与 Manifest versionName 一致' $batchVerOk `
    "README=[$readmeVer] testing=[$testingVer] manifest=[$mVer]"

# ---------- 52 WakeActivity 回退描述与 guard 一致（1.8.20）----------
# MainActivity 已不再接受 --ez silent true，guard 回退的是 .WakeActivity（1.8.20+ 才有该 Activity）。
$wakeOk = ($arch -notmatch 'am start --ez silent true') -and ($arch -match '\.WakeActivity') -and
          ($guard -match 'am start -n \$APP_PKG/\.WakeActivity') -and
          ($testing -notmatch '旧版(?:本)?退回 `\.WakeActivity`')
Check 'architecture.md / testing.md 的 WakeActivity 回退描述与 guard 一致' $wakeOk `
    "arch无旧参数=$($arch -notmatch 'am start --ez silent true') arch含WakeActivity=$($arch -match '\.WakeActivity') testing无误导=$($testing -notmatch '旧版(?:本)?退回 `\.WakeActivity`')"

# ---------- 53 设备端部署清单与文档一致（1.8.16 删了 hist_stats.awk）----------
$awkFiles = @(Get-ChildItem (Join-Path $repoRoot 'scripts') -Filter '*.awk' -File)
$trouble = Read-Text 'docs/troubleshooting.md'
$manifestOk = ($awkFiles.Count -eq 2) -and ($arch -notmatch '6 个 \.awk') -and ($trouble -notmatch '6 个 \.awk')
Check '设备端脚本清单与文档一致（2 个 .sh + 2 个 .awk）' $manifestOk `
    "awk实际=$($awkFiles.Count) arch=$($arch -notmatch '6 个 \.awk') troubleshooting=$($trouble -notmatch '6 个 \.awk')"

# ---------- 54 1.8.20 P0：超时/残缺 dump 整拍跳过（坏拍不提交残缺基线、不走无图层分支）----------
# 判据三条：带 __end 标记（drc 非空）、drc=0、awk 退出码 0；坏拍只 update_zeros "" 保留 SNAP/HIST/prevt。
$truncFix = Test-Path (Join-Path $repoRoot 'tests/fixtures/timestats_trunc.txt')
$p0Ok = ($fpsd -match 'if \[ -n "\$drc" \] && \[ "\$drc" = "0" \] && \[ "\$prc" = "0" \]; then dump_ok=1; fi') -and
        ($fpsd -match 'if \[ "\$dump_ok" = "1" \]; then') -and
        ($fpsd -match '# 坏拍（超时/失败/截断）[^\n]*\n\s*update_zeros ""') -and
        $truncFix -and
        ($shellTest.Contains('超时截断夹具：对上拍 1500 帧仍算出正帧差 88')) -and
        ($shellTest.Contains('超时残缺 dump（帧差仍为正）：这一拍不出读数')) -and
        ($shellTest.Contains('超时截断到无图层：不走无图层分支')) -and
        ($arch.Contains('超时/残缺 dump 整拍跳过（1.8.20 P0）')) -and
        ($dataFmt.Contains('整拍跳过')) -and
        ($testing.Contains('1.8.20 P0 超时/残缺 dump 整拍跳过'))
Check '1.8.20 P0：超时/残缺 dump 整拍跳过（门禁 + 截断夹具 + 文档口径）' $p0Ok `
    "门禁=$($fpsd -match 'then dump_ok=1; fi') 分支=$($fpsd -match 'if \[ "\$dump_ok" = "1" \]; then') 保留基线=$($fpsd -match '保留 SNAP/HIST/prevt') 夹具=$truncFix arch=$($arch.Contains('超时/残缺 dump 整拍跳过（1.8.20 P0）')) dataFmt=$($dataFmt.Contains('整拍跳过')) testing=$($testing.Contains('1.8.20 P0 超时/残缺 dump 整拍跳过'))"

# ---------- 55 1.8.20 P2：dumpsys -t 5 代替 timeout（AOSP 超时哨兵由 awk 改写成 124）----------
# -t 到点时 dumpsys 只打哨兵行、退出码仍为 0；awk 必须在预过滤前识别并改写 end_rc=124，
# 下游才能按 P0 整拍跳过并计入 dump_to。1.8.21 复审补老 ROM 回退：启动用 `dumpsys -t 1 -l`
# 探测，不认 -t 时主 dump（dump_main）回退外层 timeout 5，口径不变。
$p2Ok = ($fpsd -match 'dumpsys -t 5 SurfaceFlinger --timestats -dump') -and
        ($fpsd -match 'timeout 5 dumpsys SurfaceFlinger --timestats -dump') -and
        ($fpsd -match 'dumpsys -t 1 -l') -and
        ($tsAwk -match '/SERVICE \.\*DUMP TIMEOUT/') -and
        ($tsAwk -match '\|DUMP TIMEOUT/ \{ next \}') -and
        ($tsAwk -match 'if \(timed_out\) end_rc = 124') -and
        ($shellTest.Contains('dumpsys -t 哨兵：预过滤前识别并改写成 rc=124')) -and
        ($shellTest.Contains('P2：主 dump 每拍都用 dumpsys -t 5 限时')) -and
        ($shellTest.Contains('老 ROM 不支持 dumpsys -t：启动探测后不再带 -t 5 调 dumpsys')) -and
        ($shellTest.Contains('老 ROM 不支持 dumpsys -t：主 dump 回退 timeout 5')) -and
        ($shellTest.Contains('old_dumpsys')) -and
        ($arch.Contains('dumpsys -t 5` 代替 `timeout 5')) -and
        ($arch.Contains('dumpsys -t 1 -l')) -and
        ($arch.Contains('timeout 5 dumpsys SurfaceFlinger --timestats -dump')) -and
        ($dataFmt.Contains('dumpsys -t')) -and
        ($dataFmt.Contains('timeout 5 dumpsys SurfaceFlinger --timestats -dump'))
Check '1.8.20 P2：dumpsys -t 5 代替 timeout（哨兵改写 124 + 整拍跳过口径）' $p2Ok `
    "脚本=$($fpsd -match 'dumpsys -t 5 SurfaceFlinger') 回退=$($fpsd -match 'timeout 5 dumpsys SurfaceFlinger --timestats -dump') 探测=$($fpsd -match 'dumpsys -t 1 -l') awk哨兵=$($tsAwk -match 'timed_out = 1') awk改写=$($tsAwk -match 'end_rc = 124') shell=$($shellTest.Contains('dumpsys -t 哨兵')) arch=$($arch.Contains('dumpsys -t 5')) dataFmt=$($dataFmt.Contains('dumpsys -t'))"

# ---------- 56 1.8.21 外审性能补丁（预过滤前置 / 读线程对齐 / 开关文件内建 read） ----------
# awk 预过滤必须在 /^__end / 规则之前（第一道规则）且放行 _ 与 *，旧写法 !/^[ld]/ 不得残留；
# 浮层读线程走 Reading.alignedIntervalMs（+ Java 单测）；fpsd.sh 的 collect/rate 检查点改内建 read
# 并用 ${_x%"$CR"} 去 CRLF（shell 用例含 rate.txt 带 CRLF）；文档与测试条数同步。
$preAt = $tsAwk.IndexOf('!in_layer && !/^[ld_*]|DUMP TIMEOUT/ { next }')
$endAt = $tsAwk.IndexOf('/^__end / {')
$alignOk = ($readingSrc -match 'READ_ALIGN_LEAD_MS = 150') -and
           ($readingSrc -match 'static long alignedIntervalMs\(int fps, long age\)') -and
           ($svc -match 'Reading\.alignedIntervalMs\(s != null \? s\.fps : -1') -and
           $javaTestSrc.Contains('private static void alignedInterval()') -and
           $javaTestSrc.Contains('aligned/active_phase150') -and
           $javaTestSrc.Contains('aligned/bounds_min') -and
           ($preAt -ge 0) -and ($endAt -gt $preAt) -and
           ($tsAwk -notmatch '!/\^\[ld\]/') -and
           ($fpsd -match 'IFS= read -r _co < "\$COLLECT"') -and
           ($fpsd -match 'IFS= read -r _rt < "\$RATEFILE"') -and
           ($fpsd -match '\$\{_co%"\$CR"\}') -and ($fpsd -match '\$\{_rt%"\$CR"\}') -and
           $shellTest.Contains('rate.txt 带 CRLF 也按 2 秒档折算') -and
           ($arch -match '1\.8\.21') -and ($arch -match 'alignedIntervalMs') -and
           ($testing -match '1\.8\.21 外审性能补丁')
Check '1.8.21 外审性能补丁：awk 预过滤前置放行 _/* + 读线程对齐 + 内建 read（文档与单测同步）' $alignOk `
    "awk前置=$preAt<${endAt} 旧正则=$($tsAwk -match '!/\^\[ld\]/') lead=$($readingSrc -match 'READ_ALIGN_LEAD_MS = 150') 对齐=$($readingSrc -match 'alignedIntervalMs') 服务调用=$($svc -match 'Reading\.alignedIntervalMs') Java=$($javaTestSrc.Contains('alignedInterval()')) read=$($fpsd -match 'IFS= read -r _co') shellCRLF=$($shellTest.Contains('rate.txt 带 CRLF')) arch=$($arch -match '1\.8\.21') testing=$($testing -match '1\.8\.21 外审性能补丁')"

# ---------- 57 1.8.21 守护脚本减负（/proc 字段全改内建 read，不再每轮 awk / tr / cat） ----------
# list_daemons 同一份 stat 行剥到最后一个 ") " 后 set -- 切词（ppid=$2、starttime=$20）；
# is_frozen 的 Uid: 用 while read 扫 status、cgroup.freeze 用 read 代替 cat；
# collect.txt 的 tr -d 与 pos.txt 的 cat 改内建 read；shell 用假 awk 记录 0 次调用并覆盖 comm 带空格排序。
$gNoAwk = ($guardSrc -notmatch "awk '\{print")
$gNoUidAwk = ($guardSrc -notmatch 'Uid:/\{print')
$gNoTrd = (-not $guardSrc.Contains("tr -d '\r' < "))
$gNoCat = (-not $guardSrc.Contains('cat "$POSFILE"')) -and (-not $guardSrc.Contains('cat "$f"'))
$gStripComm = $guardSrc.Contains("*') '*) _sl=`${_sl##*') '}")
$gSetDash = $guardSrc.Contains('set -- $_sl')
$gUidRead = $guardSrc.Contains('while read -r _fk _fv _fr; do')
$gFzRead = $guardSrc.Contains('{ IFS= read -r _fz < "$f"; } 2>/dev/null')
$gCollectRead = $guardSrc.Contains('{ IFS= read -r collect < "$COLLECTFILE"; } 2>/dev/null')
$gPosRead = $guardSrc.Contains('{ IFS= read -r pos < "$POSFILE"; } 2>/dev/null')
$g57 = $gNoAwk -and $gNoUidAwk -and $gNoTrd -and $gNoCat -and
       $gStripComm -and $gSetDash -and $gUidRead -and $gFzRead -and $gCollectRead -and $gPosRead -and
       $guardSrc.Contains('daemons=$(list_daemons)') -and
       $shellTest.Contains('1.8.21 守护每轮 0 次 awk 调用') -and
       $shellTest.Contains('comm 带空格时 starttime 仍排对') -and
       $shellTest.Contains('guard：collect.txt 带 CRLF 仍认成 off') -and
       ($arch.Contains('④ `fpsd_guard.sh` 一轮减负')) -and
       ($testing -match '1\.8\.21 守护脚本减负')
Check '1.8.21 守护脚本减负：/proc 内建 read + 去 tr/cat（假 awk 0 次调用、comm 带空格排序、collect CRLF）' $g57 `
    "无awk=$gNoAwk 无UidAwk=$gNoUidAwk 无trd=$gNoTrd 无cat=$gNoCat 剥comm=$gStripComm set--=$gSetDash uid=$gUidRead fz=$gFzRead collect=$gCollectRead pos=$gPosRead shell=$($shellTest.Contains('1.8.21 守护每轮 0 次 awk 调用')) arch=$($arch.Contains('④ `fpsd_guard.sh` 一轮减负')) testing=$($testing -match '1\.8\.21 守护脚本减负')"

Write-Host ''
if ($failed -gt 0) {
    Write-Host "文档一致性：通过 $passed，失败 $failed" -ForegroundColor Red
    exit 1
}
Write-Host "文档一致性：通过 $passed，失败 0" -ForegroundColor Green
# 必须显式 exit 0：不写的话被 run-tests.ps1 用 & 调用时 $LASTEXITCODE 会保留上一条外部命令的值，
# 于是"检查通过"也会被当成失败（本机踩过）。
exit 0
