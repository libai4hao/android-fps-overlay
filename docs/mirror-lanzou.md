# 蓝奏云国内镜像

GitHub Releases 在国内下载慢，蓝奏云快得多。这条镜像链把 Release 里的 `app.apk` 与 `app.apk.sha256` 再传一份到蓝奏云，并把链接写回该 Release 的正文，用户从 Releases 页就能看到"国内镜像"。

**蓝奏云只是镜像，不是发布源**：签名、版本号、校验和只认 GitHub Releases 那一份。蓝奏云这边坏了不影响发版，发版失败也不会去动蓝奏云。

## 为什么不塞进 release.yml

- 蓝奏云没有官方 API，走的是逆向出来的网页接口，接口一变就失效。放进主链路等于"镜像坏了整个发版失败"。
- 上传要账号 cookie（约两周过期），属于凭据，不该和发布签名共用一条流水线。
- 蓝奏云对境外 IP 的登录/上传感风控，GitHub 托管 runner 自动上传会时好时坏。

所以是独立的一份逻辑、独立的工作流，主链路一行没改。

## 组成

| 文件 | 作用 |
| --- | --- |
| `tools/publish-lanzou.ps1` | 全部逻辑：取 Release 资产 → 校验 SHA-256 → 传蓝奏云 → 回写正文 |
| `tools/publish-lanzou.cmd` | 双击/命令行入口，自动挑 pwsh 7 或 Windows PowerShell |
| `.github/workflows/mirror-lanzou.yml` | CI 入口，`workflow_run` 挂在 Release 后面，默认关闭 |

## 一次性准备：拿 cookie

1. 浏览器登录 <https://pc.woozooo.com>。
2. F12 → Application（应用）→ Cookies → `https://pc.woozooo.com`。
3. 取 `ylogin` 和 `phpdisk_info` 两个值，拼成一行：`ylogin=...; phpdisk_info=...`。
4. 找个地方存，脚本按下面顺序找：

| 优先级 | 位置 | 用途 |
| --- | --- | --- |
| 1 | 命令行 `-Cookie "ylogin=...; phpdisk_info=..."` | 临时调试 |
| 2 | 环境变量 `LANZOU_COOKIE` | CI（workflow secret 注进来） |
| 3 | `%USERPROFILE%\.config\lanzou-cookie.txt`（整行 cookie） | 本地日常，这个文件不要提交 |

cookie 大约两周过期，换浏览器/退出登录也会立即失效；失效后重取一遍即可，脚本会明确报 `zt=9 login not` 或"返回的不是 JSON"。

## 第一次：先 DryRun

```powershell
pwsh -File tools\publish-lanzou.ps1 -Tag v1.4.8 -DryRun
```

只读不写：校验 cookie、探查蓝奏云目录、列出这次要传的资产和它们的体积，已存在的会标出"正式跑会先删后传"。预期输出里的关键行：

```
PASS  cookie 有效
    使用现有目录 android-fps-overlay（id=...）      # 或者"已创建目录"
    app.apk  15.8 KB  →  待上传
```

网络能通、cookie 有效、接口字段没变，这三件事 DryRun 一次就能确认。**换新 cookie 后先跑这个**，别直接上正式上传。

## 正式上传

```powershell
pwsh -File tools\publish-lanzou.ps1 -Tag v1.4.8
# 或者
.\tools\publish-lanzou.cmd -Tag v1.4.8
```

做的事，按顺序：

1. `gh release download` 把该标签的资产下到临时目录；
2. 用 `app.apk.sha256` 复核 `app.apk` —— 不一致直接失败，不会把坏包传上去；
3. 登录态校验 → 找/建蓝奏云目录（默认 `android-fps-overlay`）；
4. 每个文件：同名先删（幂等），再上传，再回查列表拿分享链接；
5. 把链接写回 Release 正文里 `<!-- lanzou:start -->` 与 `<!-- lanzou:end -->` 之间的区块。

写回后正文长这样：

```markdown
<!-- lanzou:start -->
### 国内镜像（蓝奏云）

- `app.apk`（15.8 KB）：https://xxx.lanzou*.com/xxxxxx
- `app.apk.sha256`（0.1 KB）：https://xxx.lanzou*.com/yyyyyy

> 蓝奏云是第三方镜像，只是下载更快；校验仍以本页的 `*.sha256` 为准（v1.4.8）。
> 链接失效请提 issue。
<!-- lanzou:end -->
```

想先看链接、不写正文：加 `-NoReleaseEdit`。

## CI 自动跑（需要自托管 runner）

工作流默认是**关的**：仓库变量 `LANZOU_MIRROR` 不等于 `1` 时，job 级 `if` 直接为假，任务被跳过，不会挂在队列里等机器。

前置：

- 一台国内网络的机器注册成 self-hosted runner，带 `self-hosted`、`windows` 两个标签；
- 机器上有 `gh`（已 `gh auth login`，或者靠 workflow 注入的 `GH_TOKEN`）、`git`、`pwsh`；
- 能直连 `github.com` 与 `pc.woozooo.com`。

启用：

```bash
gh variable set LANZOU_MIRROR --body 1 --repo libai4hao/android-fps-overlay
gh secret set LANZOU_COOKIE --repo libai4hao/android-fps-overlay   # 粘贴整行 cookie
```

停用把变量改成 `0` 即可，工作流本身不用动。

触发链：推 `v*` 标签 → `release.yml` 构建并发布 → `mirror-lanzou.yml` 通过 `workflow_run` 接上。

为什么不是 `on: release: published`：Release 是 `release.yml` 用 `GITHUB_TOKEN` 建的，而 `GITHUB_TOKEN` 产生的事件不会再拉起新工作流（GitHub 的防递归规则），`release: published` 收不到。`workflow_run` 不受这条限制。

## 幂等与清理

- 同名文件先删后传，重跑不会在蓝奏云堆出 `app(1).apk`。
- 正文按标记块整体替换，重跑不会堆出多份"国内镜像"。
- 旧版本文件**不会**自动删：蓝奏云目录里会同时留着几个历史版本，方便用户回退；要清理就上网页手工删，脚本不碰未点名的文件。

## 失败排查

| 现象 | 原因 | 处理 |
| --- | --- | --- |
| `zt=9 info=login not` | cookie 过期或被顶掉 | 重新登录取 cookie |
| `cookie 无效：接口返回的不是 JSON` | 同上，返回的是登录页 | 同上 |
| 提示超过 100MB | 蓝奏云免费账号单文件上限 | 分卷，或换有 API 的对象存储 |
| 上传成功但"拿不到分享链接" | 列表接口字段变了（`is_newd` / `f_id`） | 改 `Get-LanzouShareLink`，先用终端打印的 `file_id` 手工拼链接 |
| `HTTP 403` / 要滑块 | IP 被风控 | 换国内网络；托管 runner 不适合 |
| CI 里 job 一直 skipped | `LANZOU_MIRROR` 没开或不为 `1` | `gh variable set` |
| CI 里 job 一直 queued | 没有自托管 runner 接单 | 先注册 runner，或本地手动跑 |

## 接口变了怎么办

全部端点集中在 `tools/publish-lanzou.ps1` 顶部（`$PcBase`、`$UpBase`）和 `Invoke-LanzouRequest` 的调用点，业务动作靠 `task` 编号区分：

| task | 动作 | 调用点 |
| --- | --- | --- |
| 47 | 目录树（兼登录校验） | `Test-LanzouLogin`、`Get-LanzouFolders` |
| 2 | 建目录 | `Resolve-LanzouFolderId` |
| 5 | 分页列文件 | `Get-LanzouFileItem` |
| 6 | 删文件 | `Remove-LanzouFile` |
| 1 | 上传（`up.woozooo.com/html5up.php`） | `Publish-LanzouFile` |

蓝奏云改版时只改这几处，SHA-256 校验、幂等、正文回写都不用动。

## 安全

- **用专号**，不要拿主号：cookie 等价于账号密码，且自动化调用违反蓝奏云条款，封号风险只落在专号上。
- cookie 只放本地文件和 workflow secret，不写进仓库、issue、日志。
- 工作流的权限只有 `contents: write`（改 Release 正文），不给别的。
