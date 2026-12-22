#Requires -Version 5.1
<#
.SYNOPSIS
    把已发布的 GitHub Release 资产镜像到蓝奏云，并把分享链接写回该 Release 的正文。

.DESCRIPTION
    与 release.yml 的分工：
      release.yml      主链路只管 GitHub Releases：固定签名、版本号对账、SHA-256、补发覆盖；
      publish-lanzou   只做"国内镜像"：从 Release 取资产 → 传蓝奏云 → 回写正文。

    为什么不塞进 release.yml：
      1. 蓝奏云没有官方 API，走的是逆向出来的网页接口，接口一变就失效。塞进主链路
         等于"镜像坏了整个发版失败"，这个耦合不能要。
      2. 上传要账号 cookie（大约两周过期），属于凭据，不该和发布签名共用一条流水线。
      3. 同一份逻辑要能被两个入口调用：本地手动（当前没有自托管 runner）与 CI（runner 就绪后）。

    幂等：同名文件先删再传；正文只替换 <!-- lanzou:start --> 与 <!-- lanzou:end -->
    之间的区块，重跑不会堆出多份链接。

    退出码：0 成功（含 DryRun），1 执行失败，2 参数或环境缺失。

    接口说明：用的是蓝奏云网页版接口（pc.woozooo.com/doupload.php 与
    up.woozooo.com/html5up.php），免费账号单文件上限 100MB。接口将来失效时，
    改下面这几个调用点即可，其余逻辑不用动。

.PARAMETER Tag
    要镜像的标签，例如 v1.4.6。省略时取最新 Release。

.PARAMETER Repo
    owner/name。省略时用当前目录的 gh 仓库。

.PARAMETER FolderName
    蓝奏云里的目录名，默认 android-fps-overlay，不存在会自动在根目录下建。

.PARAMETER Cookie
    蓝奏云网页 cookie，形如 "ylogin=...; phpdisk_info=..."。
    省略时依次取 $env:LANZOU_COOKIE、%USERPROFILE%\.config\lanzou-cookie.txt。

.PARAMETER AssetName
    只镜像指定资产，可多个。省略时镜像 Release 的全部资产。

.PARAMETER DryRun
    只校验 cookie、探查目录与已有文件，不下载、不上传、不改正文。换新 cookie 后先跑这个。

.PARAMETER NoReleaseEdit
    不写回 Release 正文，只在终端打印链接。

.PARAMETER KeepWork
    保留临时下载目录，便于手工核对。

.EXAMPLE
    pwsh -File tools\publish-lanzou.ps1 -Tag v1.4.6 -DryRun

.EXAMPLE
    pwsh -File tools\publish-lanzou.ps1 -Tag v1.4.6
#>
[CmdletBinding()]
param(
    [string]$Tag,
    [string]$Repo,
    [string]$FolderName = 'android-fps-overlay',
    [string]$Cookie,
    [string]$CookieFile,
    [string[]]$AssetName,
    [switch]$DryRun,
    [switch]$NoReleaseEdit,
    [switch]$KeepWork
)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false
try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }

# 蓝奏云网页接口（2024 年行为基准）。域名分工：pc 管账号与文件列表，up 管上传。
$PcBase = 'https://pc.woozooo.com'
$UpBase = 'https://up.woozooo.com'
$MarkerStart = '<!-- lanzou:start -->'
$MarkerEnd = '<!-- lanzou:end -->'
$MaxFileSize = 100MB

function Write-Step([string]$Text) { Write-Host "==> $Text" -ForegroundColor Cyan }
function Write-Note([string]$Text) { Write-Host "    $Text" }
function Write-Warn([string]$Text) { Write-Host "!!  $Text" -ForegroundColor Yellow }
function Stop-WithError([string]$Text, [int]$Code = 1) {
    Write-Host "FAIL  $Text" -ForegroundColor Red
    exit $Code
}

# 脚本级兜底：网络/接口异常最终都以一行 FAIL 收尾，不吐整段堆栈
trap {
    Write-Host ("FAIL  " + $_.Exception.Message) -ForegroundColor Red
    exit 1
}

function Get-LegacyEncoding {
    # 蓝奏云的个别响应是 GB18030，.NET Core 需要显式注册代码页提供程序
    if (-not $script:EncodingsReady) {
        try { [System.Text.Encoding]::RegisterProvider([System.Text.CodePagesEncodingProvider]::Instance) } catch { }
        $script:EncodingsReady = $true
    }
    return [System.Text.Encoding]::GetEncoding('GB18030')
}

function Resolve-LanzouCookie([string]$Value, [string]$File) {
    if ($Value) { return $Value }
    if ($env:LANZOU_COOKIE) { return $env:LANZOU_COOKIE }
    if (-not $File) { $File = Join-Path $env:USERPROFILE '.config\lanzou-cookie.txt' }
    if (Test-Path -LiteralPath $File) { return (Get-Content -LiteralPath $File -Raw).Trim() }
    return $null
}

function New-LanzouClient([string]$CookieHeader) {
    Add-Type -AssemblyName System.Net.Http | Out-Null
    $jar = New-Object System.Net.CookieContainer
    foreach ($pair in ($CookieHeader -split ';\s*')) {
        if (-not $pair) { continue }
        $i = $pair.IndexOf('=')
        if ($i -lt 1) { continue }
        $name = $pair.Substring(0, $i).Trim()
        $value = $pair.Substring($i + 1).Trim()
        try { $jar.Add([System.Net.Cookie]::new($name, $value, '/', '.woozooo.com')) } catch { }
    }
    $handler = New-Object System.Net.Http.HttpClientHandler
    $handler.CookieContainer = $jar
    $handler.AllowAutoRedirect = $true
    $client = [System.Net.Http.HttpClient]::new($handler)
    $client.Timeout = [TimeSpan]::FromMinutes(30)
    [void]$client.DefaultRequestHeaders.TryAddWithoutValidation('User-Agent', 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0 Safari/537.36')
    [void]$client.DefaultRequestHeaders.TryAddWithoutValidation('Referer', 'https://pc.woozooo.com/mydisk.php')
    [void]$client.DefaultRequestHeaders.TryAddWithoutValidation('Accept', 'application/json, text/javascript, */*; q=0.01')
    return $client
}

function Invoke-LanzouRequest {
    # 所有接口共用：multipart 表单 + cookie jar，5xx/超时重试三次
    param(
        [Parameter(Mandatory)][string]$Uri,
        [hashtable]$Fields = @{},
        [string]$FilePath,
        [int]$MaxAttempt = 3
    )
    Add-Type -AssemblyName System.Net.Http | Out-Null
    $attempt = 0
    while ($true) {
        $attempt++
        try {
            $form = New-Object System.Net.Http.MultipartFormDataContent
            foreach ($key in $Fields.Keys) {
                $sc = [System.Net.Http.StringContent]::new([string]$Fields[$key], [System.Text.Encoding]::UTF8)
                $form.Add($sc, [string]$key)
            }
            if ($FilePath) {
                $bytes = [System.IO.File]::ReadAllBytes($FilePath)
                $fc = [System.Net.Http.ByteArrayContent]::new($bytes)
                $fc.Headers.ContentType = [System.Net.Http.Headers.MediaTypeHeaderValue]::Parse('application/octet-stream')
                $form.Add($fc, 'file', [System.IO.Path]::GetFileName($FilePath))
            }
            $resp = $script:LanzouClient.PostAsync($Uri, $form).GetAwaiter().GetResult()
            $raw = $resp.Content.ReadAsByteArrayAsync().GetAwaiter().GetResult()
            if (-not $resp.IsSuccessStatusCode) {
                throw ("HTTP {0} {1}" -f [int]$resp.StatusCode, $resp.ReasonPhrase)
            }
            $text = [System.Text.Encoding]::UTF8.GetString($raw)
            if ($text.IndexOf([char]0xFFFD) -ge 0) {
                $gb = Get-LegacyEncoding
                $text = $gb.GetString($raw)
            }
            return [pscustomobject]@{ Uri = $Uri; Text = $text }
        } catch {
            if ($attempt -ge $MaxAttempt) { throw }
            Write-Warn ("请求失败（第 {0}/{1} 次）：{2} —— 2 秒后重试" -f $attempt, $MaxAttempt, $_.Exception.Message)
            Start-Sleep -Seconds 2
        }
    }
}

function ConvertFrom-LanzouText([string]$Text) {
    # 登录态失效时返回的是 HTML 登录页，不是 JSON —— 这里统一按 JSON 解析，失败返回 $null
    $t = "$Text".Trim()
    if (-not $t.StartsWith('{')) { return $null }
    try { return ($t | ConvertFrom-Json) } catch { return $null }
}

function Test-LanzouLogin {
    $r = Invoke-LanzouRequest -Uri "$PcBase/doupload.php" -Fields @{ task = 47; folder_id = -1 }
    $j = ConvertFrom-LanzouText $r.Text
    if (-not $j) {
        Stop-WithError "cookie 无效：接口返回的不是 JSON（多半是登录页）。浏览器重新登录蓝奏云后取 ylogin + phpdisk_info。" 2
    }
    if ("$($j.zt)" -ne '1') {
        Stop-WithError "登录校验失败：zt=$($j.zt) info=$($j.info)" 2
    }
    Write-Host "PASS  cookie 有效" -ForegroundColor Green
}

function Get-LanzouFolders {
    $r = Invoke-LanzouRequest -Uri "$PcBase/doupload.php" -Fields @{ task = 47; folder_id = -1 }
    $j = ConvertFrom-LanzouText $r.Text
    if (-not $j -or "$($j.zt)" -ne '1' -or -not $j.text) { return @() }
    return @($j.text)
}

function Resolve-LanzouFolderId([string]$Name) {
    $existing = @(Get-LanzouFolders | Where-Object { $_.folder_name -eq $Name })
    if ($existing.Count -gt 0) {
        $id = $existing[0].folder_id
        Write-Note "使用现有目录 $Name（id=$id）"
        return [string]$id
    }
    Write-Note "目录 $Name 不存在，创建中…"
    $null = Invoke-LanzouRequest -Uri "$PcBase/doupload.php" -Fields @{
        task               = 2
        parent_id          = -1
        folder_name        = $Name
        folder_description = 'android-fps-overlay 国内镜像'
    }
    $created = @(Get-LanzouFolders | Where-Object { $_.folder_name -eq $Name })
    if ($created.Count -eq 0) { Stop-WithError "目录创建后在列表里找不到：$Name（接口可能变了）" }
    $id = $created[0].folder_id
    Write-Note "已创建目录 $Name（id=$id）"
    return [string]$id
}

function Get-LanzouFileItem {
    # task=5 分页列文件；找到同名条目就返回，返回 $null 表示不存在
    param([string]$FolderId, [string]$Name, [int]$MaxPage = 20)
    for ($pg = 1; $pg -le $MaxPage; $pg++) {
        $r = Invoke-LanzouRequest -Uri "$PcBase/doupload.php" -Fields @{ task = 5; folder_id = $FolderId; pg = $pg }
        $j = ConvertFrom-LanzouText $r.Text
        if (-not $j -or "$($j.zt)" -ne '1') { return $null }
        $hit = @($j.text | Where-Object { $_.name_all -eq $Name -or $_.name -eq $Name })
        if ($hit.Count -gt 0) { return $hit[0] }
        $pages = 1
        if ($j.info) { $pages = [int]$j.info }
        if ($pg -ge $pages) { return $null }
    }
    return $null
}

function Remove-LanzouFile([string]$FileId) {
    $r = Invoke-LanzouRequest -Uri "$PcBase/doupload.php" -Fields @{ task = 6; file_id = $FileId }
    $j = ConvertFrom-LanzouText $r.Text
    if (-not $j -or "$($j.zt)" -ne '1') { Write-Warn "删除旧文件失败（file_id=$FileId），继续上传" }
}

function Get-LanzouMime([string]$Extension) {
    switch ($Extension.ToLowerInvariant()) {
        '.apk' { return 'application/vnd.android.package-archive' }
        '.txt' { return 'text/plain' }
        '.sha256' { return 'text/plain' }
        '.zip' { return 'application/zip' }
        default { return 'application/octet-stream' }
    }
}

function Publish-LanzouFile([string]$Path, [string]$FolderId) {
    $f = Get-Item -LiteralPath $Path
    if ($f.Length -gt $MaxFileSize) {
        Stop-WithError ("{0} 有 {1:N1} MB，超过蓝奏云免费账号单文件 100MB 上限" -f $f.Name, ($f.Length / 1MB))
    }
    $fields = @{
        task             = 1
        folder_id        = $FolderId
        id               = 'WU_FILE_0'
        name             = $f.Name
        type             = (Get-LanzouMime $f.Extension)
        lastModifiedDate = $f.LastWriteTime.ToString('yyyy-MM-dd HH:mm:ss')
        size             = $f.Length
    }
    $r = Invoke-LanzouRequest -Uri "$UpBase/html5up.php" -Fields $fields -FilePath $f.FullName
    $j = ConvertFrom-LanzouText $r.Text
    if (-not $j) { Stop-WithError "上传 $($f.Name) 失败：响应不是 JSON（cookie 可能中途失效）" }
    if ("$($j.zt)" -ne '1') { Stop-WithError "上传 $($f.Name) 失败：zt=$($j.zt) info=$($j.info)" }
    Write-Host ("PASS  已上传 {0}（{1:N1} KB）" -f $f.Name, ($f.Length / 1KB)) -ForegroundColor Green
}

function Get-LanzouShareLink([string]$FolderId, [string]$Name) {
    # 上传后立刻查列表拿 is_newd（当前分享域名）与 f_id，拼出分享链接
    for ($i = 0; $i -lt 5; $i++) {
        $item = Get-LanzouFileItem -FolderId $FolderId -Name $Name
        if ($item) {
            if ($item.is_newd -and $item.f_id) {
                return [pscustomobject]@{
                    Link  = ("{0}/{1}" -f ([string]$item.is_newd).TrimEnd('/'), $item.f_id)
                    FileId = [string]$item.f_id
                    Pwd   = [string]$item.pwd
                    Raw   = $item
                }
            }
            return [pscustomobject]@{ Link = $null; FileId = [string]$item.f_id; Pwd = [string]$item.pwd; Raw = $item }
        }
        Start-Sleep -Seconds 2
    }
    return $null
}

function Update-ReleaseBody {
    param([string]$TagName, [string]$RepoSlug, [string]$Block)
    $body = (& gh release view $TagName --repo $RepoSlug --json body --jq .body)
    if ($LASTEXITCODE -ne 0) { Stop-WithError "读取 Release 正文失败：$TagName" }
    $body = [string]::Join("`n", @($body))
    $pattern = '(?s)' + [regex]::Escape($MarkerStart) + '.*?' + [regex]::Escape($MarkerEnd)
    if ($body -match $pattern) {
        $evaluator = [System.Text.RegularExpressions.MatchEvaluator] { param($m) $Block }
        $newBody = [regex]::Replace($body, $pattern, $evaluator)
        Write-Note '替换正文里已有的蓝奏云区块'
    } else {
        $newBody = $body.TrimEnd() + "`n`n" + $Block
        Write-Note '在正文末尾追加蓝奏云区块'
    }
    $tmp = Join-Path ([System.IO.Path]::GetTempPath()) ("lanzou-notes-" + [guid]::NewGuid().ToString('N') + '.md')
    [System.IO.File]::WriteAllText($tmp, $newBody, [System.Text.UTF8Encoding]::new($false))
    try {
        & gh release edit $TagName --repo $RepoSlug --notes-file $tmp
        if ($LASTEXITCODE -ne 0) { Stop-WithError "写回 Release 正文失败：$TagName" }
        Write-Host "PASS  正文已更新 $TagName" -ForegroundColor Green
    } finally {
        Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
    }
}

# ---------------------------------------------------------------- 主流程

Write-Step '检查凭据'
$cookieValue = Resolve-LanzouCookie -Value $Cookie -File $CookieFile
if (-not $cookieValue) {
    Stop-WithError @'
没拿到蓝奏云 cookie。三种给法，任选一种：
  1) 命令行  -Cookie "ylogin=...; phpdisk_info=..."
  2) 环境变量 $env:LANZOU_COOKIE
  3) 文件 %USERPROFILE%\.config\lanzou-cookie.txt（内容为整行 cookie，勿提交）
取法见 docs/mirror-lanzou.md。
'@ 2
}
if ($cookieValue -notmatch 'ylogin' -or $cookieValue -notmatch 'phpdisk_info') {
    Stop-WithError 'cookie 里缺 ylogin 或 phpdisk_info，取错了字段' 2
}
Write-Note 'cookie 已就位'

if (-not (Get-Command gh -ErrorAction SilentlyContinue)) {
    Stop-WithError '未找到 gh（GitHub CLI），请先安装并 gh auth login' 2
}

$RepoSlug = $Repo
if (-not $RepoSlug) {
    $RepoSlug = (& gh repo view --json nameWithOwner --jq .nameWithOwner)
    if ($LASTEXITCODE -ne 0) { Stop-WithError '无法确定仓库，请用 -Repo owner/name 指定' 2 }
    $RepoSlug = "$RepoSlug".Trim()
}

Write-Step "确定发布版本（$RepoSlug）"
if (-not $Tag) {
    $Tag = (& gh release view --repo $RepoSlug --json tagName --jq .tagName)
    if ($LASTEXITCODE -ne 0) { Stop-WithError '没有任何 Release，先发一版' 2 }
    $Tag = "$Tag".Trim()
}
Write-Note "标签：$Tag"
if ($Tag -notmatch '^v[0-9]+\.[0-9]+') { Write-Warn "标签格式不常见：$Tag（发版约定是 v1.4.6 这种）" }

$script:LanzouClient = New-LanzouClient -CookieHeader $cookieValue
Test-LanzouLogin
$FolderId = Resolve-LanzouFolderId -Name $FolderName

if ($DryRun) {
    Write-Step 'DryRun：列出本次会镜像的资产'
    $assets = (& gh release view $Tag --repo $RepoSlug --json assets --jq '.assets[] | [.name, .size] | @tsv')
    if ($LASTEXITCODE -ne 0) { Stop-WithError "读不到 $Tag 的资产列表" }
    foreach ($line in @($assets)) {
        if (-not "$line".Trim()) { continue }
        $parts = "$line".Trim() -split "`t"
        $name = $parts[0]
        $sizeKb = 0
        if ($parts.Count -ge 2) { $sizeKb = [double]$parts[1] / 1KB }
        $exists = Get-LanzouFileItem -FolderId $FolderId -Name $name
        $state = '待上传'
        if ($exists) { $state = "已存在（id=$($exists.id)），正式跑会先删后传" }
        Write-Note ("{0}  {1:N1} KB  →  {2}" -f $name, $sizeKb, $state)
    }
    Write-Host "PASS  DryRun 结束，没有改动任何东西" -ForegroundColor Green
    exit 0
}

Write-Step "下载 Release 资产（$Tag）"
$work = Join-Path ([System.IO.Path]::GetTempPath()) ("lanzou-" + $Tag + '-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
New-Item -ItemType Directory -Path $work -Force | Out-Null
try {
    & gh release download $Tag --repo $RepoSlug --dir $work --clobber
    if ($LASTEXITCODE -ne 0) { Stop-WithError "下载失败：$Tag" }

    $files = @(Get-ChildItem -LiteralPath $work -File)
    if ($AssetName) {
        $files = @($files | Where-Object { $AssetName -contains $_.Name })
        if ($files.Count -eq 0) { Stop-WithError "指定的资产在 $Tag 里不存在：$($AssetName -join ', ')" }
    }
    Write-Note ("拿到 {0} 个文件：{1}" -f $files.Count, (($files | ForEach-Object { $_.Name }) -join ', '))

    Write-Step '校验 SHA-256'
    $checked = 0
    foreach ($sha in @(Get-ChildItem -LiteralPath $work -Filter '*.sha256' -File)) {
        $line = (Get-Content -LiteralPath $sha.FullName -Raw).Trim()
        $parts = @($line -split '\s+')
        if ($parts.Count -lt 2) { continue }
        $expect = $parts[0].ToUpperInvariant()
        $targetName = $parts[1]
        $target = Join-Path $work $targetName
        if (-not (Test-Path -LiteralPath $target)) { Write-Warn "校验和指向的 $targetName 不在本次资产里"; continue }
        $actual = (Get-FileHash -LiteralPath $target -Algorithm SHA256).Hash
        if ($actual -ne $expect) { Stop-WithError "SHA-256 不匹配：$targetName（本地 $actual，期望 $expect）" }
        Write-Host "PASS  $targetName $($actual.Substring(0, 12))…" -ForegroundColor Green
        $checked++
    }
    if ($checked -lt $files.Count) {
        # 校验和是唯一的完整性判断：缺了就不能上传，否则用户按 sha256 下载反而校验不了
        Stop-WithError "有 $($files.Count - $checked) 个资产缺少 .sha256 校验文件，拒绝上传"
    }

    Write-Step '上传到蓝奏云'
    $links = @()
    foreach ($f in $files) {
        $old = Get-LanzouFileItem -FolderId $FolderId -Name $f.Name
        if ($old) {
            Write-Note "同名文件已存在（id=$($old.id)），先删再传"
            Remove-LanzouFile -FileId ([string]$old.id)
        }
        Publish-LanzouFile -Path $f.FullName -FolderId $FolderId
        $share = Get-LanzouShareLink -FolderId $FolderId -Name $f.Name
        $fileId = ''
        $link = $null
        $pwd = ''
        if ($share) { $fileId = [string]$share.FileId; $link = $share.Link; $pwd = [string]$share.Pwd }
        if (-not $link) {
            Write-Warn "拿不到 $($f.Name) 的分享链接（接口字段可能变了），只记下 file_id=$fileId"
        }
        $links += [pscustomobject]@{ Name = $f.Name; Link = $link; FileId = $fileId; Pwd = $pwd; Size = $f.Length }
    }

    Write-Step '汇总'
    foreach ($l in $links) {
        $shown = $l.Link
        if (-not $shown) { $shown = "（无链接，file_id=$($l.FileId)）" }
        if ($l.Link -and $l.Pwd) { $shown = $shown + "（提取码：$($l.Pwd)）" }
        Write-Note ("{0}  →  {1}" -f $l.Name, $shown)
    }

    if (-not $NoReleaseEdit) {
        $blockLines = New-Object System.Collections.Generic.List[string]
        $blockLines.Add($MarkerStart)
        $blockLines.Add('### 国内镜像（蓝奏云）')
        $blockLines.Add('')
        foreach ($l in $links) {
            $sizeText = '{0:N1} KB' -f ($l.Size / 1KB)
            if ($l.Link) {
                $suffix = ''
                if ($l.Pwd) { $suffix = "（提取码：$($l.Pwd)）" }
                $blockLines.Add(("- ``{0}``（{1}）：{2}{3}" -f $l.Name, $sizeText, $l.Link, $suffix))
            } else {
                $blockLines.Add(("- ``{0}``（{1}）：链接待补（file_id={2}）" -f $l.Name, $sizeText, $l.FileId))
            }
        }
        $blockLines.Add('')
        $blockLines.Add(("> 蓝奏云是第三方镜像，只是下载更快；校验仍以本页的 ``*.sha256`` 为准（{0}）。" -f $Tag))
        $blockLines.Add('> 链接失效请提 issue。')
        $blockLines.Add($MarkerEnd)
        Update-ReleaseBody -TagName $Tag -RepoSlug $RepoSlug -Block ($blockLines -join "`n")
    } else {
        Write-Note '按 -NoReleaseEdit，没有改 Release 正文'
    }

    Write-Host "PASS  完成：$Tag 已镜像到蓝奏云目录 $FolderName" -ForegroundColor Green
} finally {
    if (-not $KeepWork -and (Test-Path -LiteralPath $work)) {
        Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
    } elseif ($KeepWork) {
        Write-Note "临时目录保留在：$work"
    }
}
