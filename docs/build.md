# 构建 APK

项目不用 Gradle，也不用 Android Studio 工程——一组 Java 文件 + 一个清单 + 一份脚本，直接用 SDK 里的命令行工具链打包装包。

## 前置

- **JDK 11 或更高**（脚本按 `JAVA_HOME` → PATH 中的 `javac` → 常见安装目录顺序探测）
  实际建议直接用 **17**：`build/debug.jks` 一旦被 17 的 `keytool` 创建，就成了带
  `HmacPBESHA256` 的 PKCS12，11 的 `apksigner` 打不开（`Algorithm HmacPBESHA256 not
  available`，Java 12 才支持）。换用 11 时要先删掉这个 keystore 让它重新生成。CI 与
  发版用的一直是 17。
- **Android SDK**，需要：
  - `build-tools` ≥ 33（用其中的 `aapt2`、`d8`、`zipalign`、`apksigner`）
  - `platforms/android-34`（提供 `android.jar`）
  只装 platform-tools 不够，用 sdkmanager 补：
  ```
  sdkmanager "build-tools;34.0.0" "platforms;android-34"
  ```

## 一条命令

```powershell
pwsh -File tools\build-apk.ps1
```

缺第三方依赖时（不完整的源码包 / 归档包可能不带 `libs/*.jar`），先还原再构建：

```powershell
pwsh -File tools\restore-deps.ps1    # 从 Maven Central 取四个 Shizuku AAR，抽 classes.jar 并逐个校验 SHA-256
```

`build-apk.ps1` 开头会核对四个 jar 是否齐全且哈希一致，缺了直接停下并提示这一步（不会等到
`javac` 才报一堆"找不到符号"）。依赖清单与固定哈希见 [libs/README.md](../libs/README.md)。

可选参数：

| 参数 | 说明 |
| --- | --- |
| `-AndroidSdk` | 手动指定 SDK 根目录 |
| `-Jdk` | 手动指定 JDK 目录 |
| `-BuildTools` | 指定 build-tools 版本，例如 `34.0.0` |
| `-OutDir` | 产物目录，默认 `build/`；Windows 上请留在 `build\` 下（见文末排错表的 aapt2 那条） |
| `-KeystorePass` | 调试签名口令，默认 `android`；给了 `-KeystorePath` 时它是发布 keystore 的 storepass |
| `-Release` | 发布构建，必须同时给 `-KeystorePath` |
| `-KeystorePath` | 发布 keystore 路径，给了就按发布签名处理（不必再加 `-Release`） |
| `-KeyAlias` / `-KeyPass` | 发布 keystore 的别名与 keypass，默认 `fps` / 与 storepass 相同 |

产物：`build/app.apk`。首次运行会在 `build/debug.jks` 生成调试签名（已 gitignore，不要提交，也不要拿去发布）。构建结束会打印证书 DN、SHA-256 指纹和产物 sha256，便于比对两次构建是不是同一份字节。

## 字节可复现

同一份源码 + 同一把 keystore + 同一套 build-tools，重复构建得到**逐字节相同**的 APK（结尾打印的 `sha256` 一致）。为此脚本做了四件事，改动前先看这四条，别把它们改回去：

1. `classes.dex` 注入时用 **stored（不压缩）** 并固定时间戳 `1980-01-01`。`aapt2` 产出的条目（清单、`resources.arsc`、`res/` 下的图标）本来就是 zip 纪元时间；`.NET` 的 deflate 在 Windows 与 Linux 不是同一份实现，压缩过的字节换平台就对不上，代价是包体大约 +7.5KB。
2. `apksigner` 加 `--v1-signing-enabled false`，只签 v2/v3（minSdk 26 够用）。v1 会在 `META-INF/` 写带 `signingTime` 的 PKCS#7，同一份输入每签一次都不一样。
3. 调试 keystore 固定放 `build/debug.jks`，**不跟 `-OutDir` 走**。`keytool` 每次生成的证书序列号、有效期都不同，跟着输出目录走等于每次换一把钥匙。
4. 构建结束打印 `sha256`，比对不必再手工 `Get-FileHash`。

已知边界（都实测过，不是推测）：

- **同一个 tag 重跑发布，资产逐字节相同**：v1.4.3 的 `3623ef04…`（tag 触发）与 `workflow_dispatch` 补跑一致，size 都是 28876。
- **跨平台不一致**：Windows 本地出 19436 字节的 `classes.dex`，ubuntu CI 出 19448 字节（`AndroidManifest.xml` 与 `resources.arsc` 的 size/crc/时间戳完全相同）。差的 12 字节在 dex 里，来源是两边的 `javac` / `d8` 版本不同（本地 JDK 17.0.21.1，CI 用 `actions/setup-java` 装的 17）。要让两边一致得把 JDK 补丁版本与 build-tools 也钉死。
- 发布包用发布 keystore，与本地调试包永远不同 sha，比对只能拿同一个 tag 跑两次 CI 来对。
- **assets 不破坏可复现**：`assets/` 里的 4 个脚本（2 个 shell + 2 个 awk）由 `aapt2 link -A` 写进包，压缩用的是 aapt2 自己的实现（不是 `.NET` 的 deflate），同一份输入在 Windows 与 Linux 上字节相同；`libs/` 的 jar 只影响 dex，而 dex 本来就有"两侧 JDK 补丁版本不同 → 十几字节差异"的已知边界。

安装：

```powershell
adb install -r build\app.apk
```

## 发布签名

调试 keystore 只适合本机自用。它的口令是公开的、且在 CI 上每次运行都会重新生成，所以拿它发版的话，用户每升级一次都会被 `INSTALL_FAILED_UPDATE_INCOMPATIBLE` 挡住，只能卸载重装（等于清掉 `pos.txt` 和浮层设置）。

发布包用一把固定的、自己保管的 keystore：

```powershell
# 1. 生成（会交互提示输入口令；有效期按需要给，别提交到仓库）
& "$env:JAVA_HOME\bin\keytool.exe" -genkeypair -keystore fps-overlay.jks `
    -alias fps -keyalg RSA -keysize 2048 -validity 10000 `
    -dname "CN=FPS Overlay, O=Personal, C=CN"

# 2. 本地打发布包（口令按下面 1/2 两种方式给，不写在命令行上）
pwsh -File tools\build-apk.ps1 -Release -KeystorePath D:\keys\android-fps-overlay\fps-overlay.jks
```

`-Release` 缺 `-KeystorePath`、或 keystore 路径不存在时脚本直接报错退出——发布流程不允许悄悄退回调试签名。

口令不必写在命令行里（会留在 shell 历史和进程列表里）。给了 `-KeystorePath` 但没给 `-KeystorePass` 时，脚本按顺序取：

1. 环境变量 `FPS_KEYSTORE_PASS`（CI 就是这条）；
2. keystore 旁边的同名文件 `<keystore>.pass` 的首行，例如 `D:\keys\android-fps-overlay\fps-overlay.jks.pass`（放在 `D:\keys` 下，不随仓库走）。

两个都没有时直接报错，不会悄悄退回调试签名。有了 sidecar 文件，本机打发布包就是一条不含口令的命令：

```powershell
pwsh -File tools\build-apk.ps1 -Release -KeystorePath D:\keys\android-fps-overlay\fps-overlay.jks
```

### 一直用同一把，别换

能一直用，而且应当一直用。Android 只认「签名证书相同」这一条来判断是不是同一个应用的更新，所以同一把 keystore 贯穿所有版本时，`adb install -r` 永远是原地替换：数据在、权限在、设置也在。上面那条生成命令给的是 `-validity 10000`（约 27 年），对个人项目远超使用周期；实际有效期以 `keytool -list -v -keystore <路径>` 的输出为准（本机若没有 `.pass` sidecar，要手输口令才能查）。

反过来，换一次签名的代价是实打实的：系统报 `INSTALL_FAILED_UPDATE_INCOMPATIBLE`，只能卸载重装，于是 `pos.txt`、`overlay.state`、悬浮窗权限、后台白名单一起清零，用户还得手动重开一次悬浮窗。所以：

- **本地与 CI 用同一把**：CI 从 secrets 取，本机靠 `<keystore>.pass` sidecar，两边打出来的包签名一致，可以互相覆盖安装；
- **别为了省事把调试签名包装到日常机上**：那等于自己制造一次换签名，之后所有发布包都得走卸载路径；
- **keystore 与口令各存两份**：本机 `D:\keys` 一份，离线介质或密码管理器一份。签名校验没有找回机制，keystore 丢了或口令忘了，就只能换新签名重新开始（对所有用户而言就是一次卸载重装）。

**发布证书指纹写死在 App 里（1.8.2）**：`UpdatePolicy.RELEASE_CERT_SHA256` = `2357e8869fabf168020f52a0cf639f9738f18be27cb522a05bc173a3a24a8a29`（证书 DER 的 SHA-256，小写十六进制；可用 `keytool -list -v -keystore <路径> -alias fps` 的 `SHA256` 去冒号转小写核对）。应用内更新要求下载包的签名证书**恰好只有这一张**、且指纹等于它，再比对本机已装包的签名——这样即使本机装的是别人签的包，也不会把"与本机同签名"当成可信基准。**换发布 keystore 时必须同步改这个常量并出新版本**：旧版 App 内置的是旧指纹，无法应用内升级到新钥匙签的包，只能按上面的流程卸载重装。

到有效期之后系统会拒绝接受该签名的更新。真到那天，重新生成一把（等于换签名，按上面的代价处理），不必提前折腾。

## 更新流程（一条命令，不重装、不重授权、不重配置）

```powershell
pwsh -File tools\update.ps1          # 取最新 Release，覆盖安装，装完自检
pwsh -File tools\update.ps1 -Force   # 同版本也强装（改完脚本要重推时用）
```

它做的事：`gh release download` 取最新发布包（校验 `app.apk.sha256`）→ 版本相同就跳过 → 否则调 `install-apk.ps1` 覆盖安装 → 装完检查版本、悬浮窗权限、`pos.txt`、`overlay.state`，缺哪项就直说。

**为什么这样更新不会丢东西**：`adb install -r` 在**同签名**下是原地替换，不卸载、不清数据、不收回权限。所以：

| 会丢 | 什么时候丢 | 现在怎么避免 |
| --- | --- | --- |
| 悬浮窗权限 | 只有卸载重装才丢 | 一律走 `update.ps1` / `install-apk.ps1`，除了 1.7.5 换包名那一次（见本节末），永不手工 `adb uninstall` |
| 浮层位置（`pos.txt`） | 同上 | 同上；真要走卸载路径时脚本会读出位置再让 App 写回 |
| 历史 CSV（`files/history/`） | 同上 | 同上；走卸载路径时整个目录备份后 push 回去（1.7.7 起，之前会静默丢） |
| 显示形态（`mode.txt`） | 同上 | 同上；走卸载路径时 push 回去（1.7.7 起，之前会退回极简） |
| 电池/后台白名单等系统设置 | 同上 | 同上 |

只有两种情况仍然需要手机上点一次：**首次安装**，以及**换过签名**（比如中途装过本地调试包）。`update.ps1` 检测到权限不是 `allow` 会自动把系统的悬浮窗权限页打开，点一下「允许」即可，不用再找入口。

**想连"扫描"和"重新授权"也不再出现**，手机上做一次性设置就行（做完之后每次都只剩上面那一条命令）：

1. **USB 调试授权只问一次**：弹「允许 USB 调试吗」时勾 **「一律允许使用这台计算机进行调试」**。之后 `adb kill-server` / 重开终端都不会再问；只有换 USB 口、换线导致主机密钥变化时才会重新弹。
2. **关掉外部来源安装的扫描提示**：设置 → 安全 → 更多安全设置 → 安装外部来源应用（ColorOS 在「密码与安全 → 系统安全」下），把"安装前扫描/安全检测"关掉。`adb install` 本身不经过应用商店，看到"正在扫描"是厂商安全组件在拦，关掉后不再出现。
3. **别再手点每个权限**：悬浮窗权限在同签名更新下不会被收回；如果做过一次卸载，`update.ps1` 会替你打开设置页，点一次「允许」就永久保留。
4. **别让系统把浮层冻住**（和"重新配置"相关）：设置 → 电池 → 应用耗电管理 → 帧率浮层 → 允许后台活动；关闭"智能省电/应用速冻"对该应用的自动处理。否则每次切后台都要等 guard 唤醒（见 `docs/troubleshooting.md` 的冻结一节）。

## 装包：更新不该清数据

`adb install -r` 只在**同签名**时保留数据。调试签名与发布签名不同，混装会被 `INSTALL_FAILED_UPDATE_INCOMPATIBLE` 拒掉，只能卸载重装——而卸载会清掉 `/sdcard/Android/data/com.libai4hao.fpsoverlay/files`（`pos.txt` 里的浮层位置就在这）。

所以装包一律走 `tools\install-apk.ps1`（或 `install-apk.cmd`）：

```powershell
pwsh -File tools\install-apk.ps1 build\app.apk          # 能覆盖就覆盖，数据不动
pwsh -File tools\install-apk.ps1 app.apk -AllowDowngrade # versionCode 更低又确实要装
pwsh -File tools\install-apk.ps1 build\app.apk -UninstallLegacy  # 顺手卸掉换包名前的旧版
```

它先试 `adb install -r`；只有输出里出现签名不一致时才走「备份 → 卸载 → 安装 → 恢复」。备份清单如下，都是"卸载会清、App 也不会自己重建"的：

| 数据 | 处理 | 为什么 |
| --- | --- | --- |
| `pos.txt`（浮层位置） | 读出值 → `am broadcast -n <pkg>/.WakeReceiver --es pos <位置>` 让 App 自己写回 | 位置必须由 App 写：`adb push` 过去的 `pos.txt` 属主是 shell、权限 666，App 之后改名覆盖会被 FUSE 的属主检查拦掉（真机实测能读不能改）。命令只走 `WakeReceiver`（挂 `android.permission.DUMP`，只有 shell/root 发得进）；1.7.11 起 `MainActivity` 不再接受 `--es pos` |
| `files/history/`（历史 CSV） | 整个目录 `adb pull` 下来，装完 `adb push` 回去，权限补到 `2775` / `664` | App 历史页只读这一份；`Download/DFM-FPS/` 那份卸载不会删，但 App 不会从那边自愈，不备份就等于升一次丢一整个历史页 |
| `mode.txt`（显示形态） | `adb push` 回去（没有命令入口，只能这样写） | 属主是 shell，但 App 下次保存走 `PosFile.replace`（临时文件 + 旧目标挪 `.bak` 再换入），只需要目录写权限，能覆盖 |
| `collect.txt`（采集开关）/ `target.txt`（目标包名） | 校验取值合法后 `adb push` 回去（同样没有命令入口） | `collect=off` 是用户主动点了「停止采集」，丢了会被当成默认 `on`、看护又把采集拉起来；`target.txt` 是 `start-mobile.ps1 -Package` 写的自定义包名，丢了脚本退回默认包 |
| `overlay.state` / `fps.txt` | 只备份留档，**不恢复** | 过程文件，Service 和采集脚本起来就重写 |

结束时它会提示哪些东西没法用 adb 恢复（Android 17 上 `appops` / `pm grant` 都会以缺权限被拒，悬浮窗权限必须在手机上手动重开）。备份留在 `%TEMP%\fps-apk-backup-<时间戳>`，要回滚可以直接拿。

**一次性注意（两条）**：

- **包名换过一次**：1.7.5 起是 `com.libai4hao.fpsoverlay`，1.7.4 及更早是 `com.doubao.fpsoverlay`。这是两个互不相干的 App，从旧包升级必须 `adb uninstall com.doubao.fpsoverlay` 再装新鲜包。不卸载其实也能装上，但两版共用 `/data/local/tmp` 下的 `fpsd.sh`、`fpsd.pid`、`fpsd.beat`、`fps.txt`：后起的采集进程会被单实例自检让位，旧版浮层念的是自己目录里的旧文件，现场表现是"旧版点得开但没有数"，很容易被当成新版的 bug。`install-apk.ps1` 会先探旧包再决定是否提示，要连带卸载就加 `-UninstallLegacy`。
- **签名换过两次**：v1.2 及更早的发布包是 CI 当场生成的调试签名；**1.7.3 又换过一次**（旧 keystore 的口令确认找不回来，`keytool` 直接报 `keystore password was incorrect`）。所以 1.7.2 及更早 → 1.7.3 及以后，必须卸载一次再装。`install-apk.ps1` 会自动认出这条路径并备份/恢复 `pos.txt`、`history/`、`mode.txt`、`collect.txt`、`target.txt`（见上表）——但**1.7.3 当时还没有这层备份**，如果是从那个版本升上来的，历史 CSV 已经随卸载清掉了。之后同签名的版本都能直接覆盖安装；新 keystore 与口令务必离线存两份（`D:\keys` 一份、离线介质或密码管理器一份），**别再换第三次**。

### 补齐历史页（`tools/migrate-history.ps1`）

换包名、换签名卸载重装之后，App 的 `files/history/` 是从零开始的，历史页只剩重装之后的对局。数据其实没丢：采集脚本一直双写到 `Download/DFM-FPS/`，那份不受卸载影响。一条命令搬回去：

```powershell
pwsh -File tools\migrate-history.ps1 -DryRun          # 先看计划：哪些文件、每天多少行是新的
pwsh -File tools\migrate-history.ps1                  # 正式导入
pwsh -File tools\migrate-history.ps1 -IncludeLegacy   # 旧包还没卸载时，连它的 history/ 一起并
```

- 一律写成 `files/history/fps-YYYYMMDD-import.csv`（占用就 `-import-2`），**不碰**采集侧正在写的 `fps-YYYYMMDD.csv`，也不占用它的 `-v1` / `-2` 后缀（那两个是"老表头留档"和"2MB 换号"专用的，混用会让采集侧算错下一个可用序号）
- 按"同一拍"去重：key 是前五列 `time,fps,hz,sf_avg,note`，九列老文件和十列新文件的同一拍会得到同一个 key，所以两个目录重叠的那段时间不会写两遍，**重复跑不会越导越多**
- 九列的老文件（`-v1.csv`）原样保留表头，App 按表头解析，老对局的 `pkg` 列就是空的（历史页显示 `unknown`）
- 只读源目录、只往 App 的 `history/` 里加文件，不删任何东西；权限补到 `2775` / `664`（App 与脚本是两个 uid）
- 旧包目录只能在卸载前读到（卸载会连 `/sdcard/Android/data/<pkg>` 一起删），`install-apk.ps1 -UninstallLegacy` 会先数一下旧包还有几个 CSV 再提醒

真机实测（PKG110 / Android 17，1.7.6）：4 天、6 个文件、23546 行导入后，历史页"近 7 天"从 16 局变成 53 局，最早的 12-08 00:04 那局也在。

CI 发布（`release.yml`）从仓库 secret 里取同一把 keystore，需要配置四项：

| Secret | 内容 |
| --- | --- |
| `ANDROID_KEYSTORE_BASE64` | keystore 的 base64：`base64 -w0 fps-overlay.jks`（Windows：`[Convert]::ToBase64String([IO.File]::ReadAllBytes('fps-overlay.jks'))`） |
| `ANDROID_KEYSTORE_PASS` | storepass |
| `ANDROID_KEY_ALIAS` | 别名，例如 `fps`（不配则默认 `fps`） |
| `ANDROID_KEY_PASS` | keypass（不配则与 storepass 相同） |

缺 `ANDROID_KEYSTORE_BASE64` 或 `ANDROID_KEYSTORE_PASS` 时发布任务会直接失败并提示，不会产出一个调试签名的包。

## 一键安装（`tools/install.ps1`，1.8.0）

新手机或重装时不用再把「装包 → 开权限 → 部署脚本」拆成三步：

```powershell
pwsh -File tools\install.ps1                                   # 或双击 tools\install.cmd
pwsh -File tools\install.ps1 -Apk build\app.apk                # 用本地包（不下载）
pwsh -File tools\install.ps1 -Tag v1.8.0 -Serial emulator-5554 # 指定 Release 标签 / 设备
```

它按顺序做五件事（对应控制台的 1/5 – 5/5），任何一步失败退出码非 0：

1. 查找 adb 与设备（`-Serial` 指定设备，多台在线时必填）；
2. 获取安装包：不加 `-Apk` 时用 HTTPS 直链下载 GitHub Releases 最新正式版的 `app.apk` 与 `app.apk.sha256`（不需要 `gh` CLI），核对 SHA-256 一致才继续；`-Apk` 用本地包、跳过下载；
3. 调 `install-apk.ps1` 装包（同签名原地覆盖；换签名自动备份/恢复 `pos.txt`、`history/`、`mode.txt`、`collect.txt`、`target.txt`；同版本跳过，`-Force` 可重装；同版本但换过签名/来源不同时提示加 `-Force`）；装完若 aapt2 读得出包版本，会核对手机上的版本与安装包一致，对不上直接报错；
4. 查悬浮窗权限：没开就跳到手机的悬浮窗权限页并轮询等待（`-PermissionWaitSeconds`，默认 90 秒；`-NoOpenSettings` 不跳页）；
5. 调 `start-mobile.ps1` 推送 4 个设备端文件、恢复采集开关、拉起浮层并自检读数，最后打印汇总。悬浮窗权限没开时跳过第 5 步并退出码 1，在手机上打开后重跑即可（已装的包不会重装）。

`update.ps1` 仍是「已经部署过、只升级 APK」的路径（要 `gh` CLI）；首次安装 / 换电脑 / 重装走 `install.ps1`。悬浮窗权限在 Android 17 上仍必须手动开，脚本只负责把页面打开并等你。

## 应用内更新（1.8.0，1.8.2 起标为实验性）

> **实验性**：这条链路没有真机端到端跑过，Shizuku 路径在 Android 17 也被系统堵住；稳妥的升级路径仍是电脑端 `tools/update.ps1` / `tools/install.ps1`。

装好之后手机也能自己升级：设置 → **应用更新（实验性）** → 「检查更新」。只有点这个按钮才会联网（`INTERNET` 权限只给这一个用途）：取 `api.github.com` 的最新 Release → 显示版本 → 点「下载并安装」→ 下载 `app.apk` 到 `cache/update/` 并核对 `app.apk.sha256` → 核对安装包是否恰好由写死的官方发布证书签名（`UpdatePolicy.RELEASE_CERT_SHA256`）且与本机已装版本签名一致 → 通过只读的 `UpdateProvider` 交给系统安装器。首次会跳「安装未知应用」授权页（`REQUEST_INSTALL_PACKAGES`），允许后返回再点一次安装即可；系统安装器仍会再让用户确认一次。覆盖安装保留悬浮窗权限、位置与历史。调试签名、改过的包或多签名包会被签名校验拦下：进入终态提示并建议改用 PC 端 `tools/install.ps1`，离开设置页再回来也不会被缓存里的包盖成「可安装」，只有点「重新检查」才会清掉。

**信任模型要说清楚**：`app.apk.sha256` 与 `app.apk` 来自同一个 Release、同一条 HTTPS 链路，它**只防传输损坏，防不了发布源（仓库 / Release 资产）被篡改**。真正的防线是：App 内先要求下载包恰好由写死的官方发布证书签名（`releaseSignerProblem`，证书指纹见「发布签名」），再比对「下载包签名 == 本机已装包签名」，最后系统安装器还会做自己的同签名校验。写死指纹补上了"本机已装包是别人签的，比较基准就失效"的缺口；换发布 keystore 时要同步更新常量，否则旧版 App 无法应用内升级到新钥匙签的包。别把"sha256 对上了"当成"包一定来自官方"。

更新状态是**进程级**的：下载中退出设置页，下载继续在后台跑；再进设置页能看到实时进度，不会冒出一个空闲的「下载并安装」去跟原线程抢同一个 `.part`。已下载好新版时按钮是「安装 X」，旁边另有「重新检查」，期间要是又发了更新的 Release 可以直接下载新的。缓存里的包被系统清掉后再进来会退回「检查更新」。应用内更新**只换 APK**：`/data/local/tmp` 里的采集脚本要另行部署（Shizuku 启动采集或电脑端），设置页「采集脚本」一行会对比 `fpsd.ver` 与 App 版本，不一致时提示「采集脚本需重新部署」。

## 跨平台

同一份脚本在 Windows / Linux / macOS 上都能跑：工具名按平台补全（Windows 是 `aapt2.exe`、`d8.bat`、`apksigner.bat`，其他平台无扩展名），`java` 通过临时前置 `$JAVA_HOME/bin` 注入，dex 注入用 .NET 的 `ZipArchive`，不依赖任何 Windows 专有组件。

CI 的 `apk` job 就跑在 ubuntu 上，等于每次提交都在验证这条链路没退化——本地只在 Windows 上验过也不至于漏掉平台问题。

## 构建步骤在做什么

```
javac -source 8 -target 8 -bootclasspath android.jar -cp libs\*.jar -d build\classes app\src\**\*.java
d8 --release --min-api 26 --lib android.jar --output build\dex "@build\dex\d8-inputs.txt"
                                                     ← 输入（122 个 .class + libs/*.jar）走 @argfile；
                                                       全铺在命令行上会撞 Windows cmd 的 8191 上限
aapt2 compile --dir app\res -o build\res.zip          ← 只有图标资源；没有 res/ 时这一步跳过
把 scripts\*.sh、scripts\*.awk 复制到 build\assets\   ← 1.6.0 起：随包脚本，供 Shizuku 免电脑部署
aapt2 link -o build\unsigned.apk --manifest app\AndroidManifest.xml -I android.jar -A build\assets build\res.zip
   ↑ 到此 APK 里是 AndroidManifest.xml + resources.arsc + res/ 里的图标 + assets/ 下 4 个脚本（2 个 shell + 2 个 awk）
把 build\dex\classes.dex 以 Store/Optimal 方式写进 unsigned.apk
zipalign -f -p 4 unsigned.apk aligned.apk
apksigner sign --ks build\debug.jks --out app.apk aligned.apk
```

### 第三方依赖与 assets

`libs/` 里是 Shizuku 的四个 `classes.jar`（从 Maven 的 AAR 里取出，来源、版本与 sha256 见 [libs/README.md](../libs/README.md)）。`javac` 用 `-cp` 引用，`d8` 把它们当**程序输入**一并 dex 化——只放进 classpath 而不传给 d8，装机会 `NoClassDefFoundError`。

取 jar 而不是 AAR 是因为 `javac`/`d8` 都不读 AAR；不引 androidx 是因为这四个 jar 里没有任何 `androidx` 引用（`javap -c` 核过）。代价是 dex 变大：1.5.3 的 209KB → 1.6.0 的 298KB。

assets 从 `scripts/` 复制，仓库里只有一份真值。**刻意平铺在 assets 根下**：Windows 版 aapt2 用反斜杠拼子目录，会打出 `assets/scripts\fpsd.sh` 这种条目名（`AssetManager` 打不开），而 Linux/CI 上是正斜杠，两边包内容还不一致。平铺之后没有分隔符可拼。

图标是纯位图 + 两个 `adaptive-icon` XML，没有 Java 侧引用的资源 id，所以 `aapt2 link` 不需要 `--java` 生成 `R` 类。资源清单与前景/背景的取舍见 [architecture.md](architecture.md#11-图标资源与第三方依赖)。

`aapt2` 不会自动把 dex 打进包里，所以中间要用 `ZipArchive` 手动注入一次——这是整个流程里唯一"不标准"的地方，也是最容易踩坑的地方（见下）。

## 踩过的坑

| 现象 | 原因 | 处理 |
| --- | --- | --- |
| `aapt2 link` 报 `failed to create archive: 数据无效 (13)` | build-tools 36 的 aapt2 在 Windows 上有回归；而且**只要 `-OutDir` 不在本仓库的 `build\` 下就必现**（`%TEMP%`、`D:\dev\_out1`、另一个工作树的 `build\o2` 全部复现，`build\o3` 正常），同一版本换台机器/换 Linux 又能用 | 输出目录留在 `build\` 下（默认即可），或 `-BuildTools 34.0.0` 回退一版 |
| `d8` 报 `UnsupportedClassVersionError ... 52` | build-tools 34/35 的 d8 需要 JDK 11+，而 PATH 上是 JDK 8 | 用 JDK 11+，或改用 build-tools 28.0.2 的 d8 |
| `apksigner 签名失败` → `Integrity check failed: java.security.NoSuchAlgorithmException: Algorithm HmacPBESHA256 not available` | `build/debug.jks` 是 JDK 17 的 `keytool` 建的（PKCS12 + `HmacPBESHA256`），而签名用的是 JDK 11 的 `apksigner` | 换 JDK 17 构建（推荐），或删掉 `build/debug.jks` 让 11 重新生成；发布 keystore 同理，别混用两个 JDK 版本 |
| 装完启动崩溃 `ClassNotFoundException` | dex 没进包，或注入时覆盖了 `resources.arsc` | 只新增 `classes.dex` 条目，不要重建整个 zip |
| `INSTALL_FAILED_UPDATE_INCOMPATIBLE` | 新 keystore 与已装应用的签名不一致 | 先 `adb uninstall <pkg>` 再装；发布包请用固定的发布 keystore（见上一节） |
| 构建脚本报 `-Release 需要 -KeystorePath` | 有意为之：发布包不允许退回调试签名 | 补上 `-KeystorePath` 与 `-KeystorePass`，或去掉 `-Release` 打调试包 |
| `keystore 不存在：...` | `-KeystorePath` 路径写错，或 CI 里 secret 没配 | 检查路径与 `ANDROID_KEYSTORE_BASE64` 是否配好 |
| `INSTALL_FAILED_USER_RESTRICTED` | 部分国产 ROM 拦截侧载 | 打开"USB 安装 / 允许通过 USB 安装应用"，或把 APK 传到手机手动安装 |
| 签名后 `apksigner verify` 提示 v1 未启用 | 1.6.1 起 `build-apk.ps1` 显式 `--v1-signing-enabled false`，只签 v2/v3（minSdk 26 不需要 v1） | 正常现象，不用处理；v3 默认启用（`apksigner verify --verbose` 可看到 v2=true v3=true），保留了日后轮换密钥的余地（1.8.2 修正：此前写成"只签了 v1/v2"与之矛盾） |

## 改包名

`app/AndroidManifest.xml` 里的 `package=` 与三个 Java 文件的 `package` 声明要一起改；另外两处硬编码的路径也要同步：

- `scripts/fpsd.sh` 顶部 `APP_PKG`
- `scripts/fpsd_guard.sh` 顶部 `APP_PKG`
- `OverlayService.java` 中 `getExternalFilesDir(null)` 为 null 时的兜底路径

用 `com.libai4hao.fpsoverlay` 是为了和已装机版本保持一致，属于可替换的示例值。

## 不构建，直接用现成 APK

如果只是想用，不需要自己编：Release 页面附带了签名好的 `app.apk`，`adb install -r` 即可。自己构建的意义在于可审计（源码只有几百行）和可改包名。

## 发一次版本（checklist）

顺序别跳，2 和 6 是这次真踩到的：

1. 工作区干净；`app/AndroidManifest.xml` 的 `versionName` 与要打的 tag 一致（工作流会校验 `v$versionName == tag`）
2. 本地先跑 `pwsh -File tests/run-tests.ps1`，以及 `shellcheck -s sh -S warning scripts/*.sh`。CI 的 shellcheck 是 `-S warning`，`cmd $(...)` 这种会触发 SC2046 直接红
3. 本地出发布包并按上面「发布签名」核对证书 SHA-256
4. `adb install -r build\app.apk`，进游戏确认浮层出数字（这一步能挡住「空壳发版」）
5. 真机冒烟：`pwsh -File tools\verify-device.ps1` 全过，把结果与日期记进发版说明（最近一次 `verify-device.ps1` 结果与日期要和本次 tag 对应）。CI 没有设备，这一步进不了自动门禁，只能靠人记着跑
6. `git tag -a vX.Y -m "..."`、`git push`、`git push origin vX.Y`
7. 等 Release 工作流跑完（实测约 1 分钟：release.yml 拆成 `target` / `test` / `release` 三个 job——`test` 跑 shellcheck、shell 单测、Pester、Java 纯函数与文档一致性 `tests/docs/check.ps1`，全绿后 `release` 才还原 keystore 并签名；runner 缓存没命中、要现装 Pester 时会久一些），**顺手看一眼 CI 是不是绿的**——tag 指到红提交上等于没发完。第三方 actions 都固定到 40 位 commit SHA，Pester 锁 `6.2.0`
8. `gh release view vX.Y` 确认 `app.apk` 与 `app.apk.sha256`，下载后用 `apksigner verify --print-certs` 复核指纹

补发或重跑走 `workflow_dispatch` 时，输入框里的 tag 就是检出目标：工作流先校验格式、再按 `ref` 检出该标签，并比对 `HEAD` 与 `refs/tags/<tag>` 的 SHA。标签不存在或填错会直接失败，不会悄悄拿主分支的源码打出同版本号的包。

同一个 tag 重复跑发布（补发）产出的 APK 现在应当**逐字节相同**：tag 触发那次的 `app.apk.sha256` 和 `workflow_dispatch` 补跑的应当一字不差，这也是「可复现」在发布链路上的验证手段。本地调试包与 CI 发布包用的是两把不同的 keystore，sha 永远不同，只能对证书指纹。