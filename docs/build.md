# 构建 APK

项目不用 Gradle，也不用 Android Studio 工程——只有 3 个 Java 文件、一个清单，直接用 SDK 里的命令行工具链打包装包，产物约 10 KB。

## 前置

- **JDK 11 或更高**（脚本按 `JAVA_HOME` → PATH 中的 `javac` → 常见安装目录顺序探测）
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

可选参数：

| 参数 | 说明 |
| --- | --- |
| `-AndroidSdk` | 手动指定 SDK 根目录 |
| `-Jdk` | 手动指定 JDK 目录 |
| `-BuildTools` | 指定 build-tools 版本，例如 `34.0.0` |
| `-OutDir` | 产物目录，默认 `build/` |
| `-KeystorePass` | 调试签名口令，默认 `android` |

产物：`build/app.apk`。首次运行会在 `build/debug.jks` 生成调试签名（已 gitignore，不要提交，也不要拿去发布）。

安装：

```powershell
adb install -r build\app.apk
```

## 跨平台

同一份脚本在 Windows / Linux / macOS 上都能跑：工具名按平台补全（Windows 是 `aapt2.exe`、`d8.bat`、`apksigner.bat`，其他平台无扩展名），`java` 通过临时前置 `$JAVA_HOME/bin` 注入，dex 注入用 .NET 的 `ZipArchive`，不依赖任何 Windows 专有组件。

CI 的 `apk` job 就跑在 ubuntu 上，等于每次提交都在验证这条链路没退化——本地只在 Windows 上验过也不至于漏掉平台问题。

## 构建步骤在做什么

```
javac -source 8 -target 8 -bootclasspath android.jar -d build\classes app\src\**\*.java
d8 --release --min-api 26 --lib android.jar --output build\dex build\classes
aapt2 link -o build\unsigned.apk --manifest app\AndroidManifest.xml -I android.jar
   ↑ 到此 APK 里只有 AndroidManifest.xml（本项目没有 res/ 和 assets/）
把 build\dex\classes.dex 以 Store/Optimal 方式写进 unsigned.apk
zipalign -f -p 4 unsigned.apk aligned.apk
apksigner sign --ks build\debug.jks --out app.apk aligned.apk
```

`aapt2` 不会自动把 dex 打进包里，所以中间要用 `ZipArchive` 手动注入一次——这是整个流程里唯一"不标准"的地方，也是最容易踩坑的地方（见下）。

## 踩过的坑

| 现象 | 原因 | 处理 |
| --- | --- | --- |
| `aapt2 link` 报 `failed to create archive: 数据无效 (13)` | 个别 build-tools 36 的 aapt2 在 Windows 上有回归（同一版本在别的机器又能用） | `-BuildTools 34.0.0` 回退一版即可 |
| `d8` 报 `UnsupportedClassVersionError ... 52` | build-tools 34/35 的 d8 需要 JDK 11+，而 PATH 上是 JDK 8 | 用 JDK 11+，或改用 build-tools 28.0.2 的 d8 |
| 装完启动崩溃 `ClassNotFoundException` | dex 没进包，或注入时覆盖了 `resources.arsc` | 只新增 `classes.dex` 条目，不要重建整个 zip |
| `INSTALL_FAILED_UPDATE_INCOMPATIBLE` | 新 keystore 与已装应用的签名不一致 | 先 `adb uninstall <pkg>` 再装；或始终复用同一个 keystore |
| `INSTALL_FAILED_USER_RESTRICTED` | 部分国产 ROM 拦截侧载 | 打开"USB 安装 / 允许通过 USB 安装应用"，或把 APK 传到手机手动安装 |
| 签名后 `apksigner verify` 提示 v3 未启用 | 只签了 v1/v2 | 用 build-tools ≥ 30 的 apksigner，默认会签 v1+v2+v3 |

## 改包名

`app/AndroidManifest.xml` 里的 `package=` 与三个 Java 文件的 `package` 声明要一起改；另外两处硬编码的路径也要同步：

- `scripts/fpsd.sh` 顶部 `APP_PKG`
- `scripts/fpsd_guard.sh` 顶部 `APP_PKG`
- `OverlayService.java` 中 `getExternalFilesDir(null)` 为 null 时的兜底路径

用 `com.doubao.fpsoverlay` 是为了和已装机版本保持一致，属于可替换的示例值。

## 不构建，直接用现成 APK

如果只是想用，不需要自己编：Release 页面附带了签名好的 `app.apk`，`adb install -r` 即可。自己构建的意义在于可审计（源码只有几百行）和可改包名。
