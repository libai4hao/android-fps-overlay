# libs/：第三方纯字节码依赖

这里放的是 **从 Maven 的 AAR 里取出的 `classes.jar`**，原样提交，供 `tools/build-apk.ps1`
在没有 Gradle 的情况下直接 `javac -cp` / `d8` 使用（本项目不使用 androidx，这几个 jar 也
不引用 androidx 的任何类，已用 `javap -c` 核过）。

来源：`dev.rikka.shizuku` 13.1.5（Shizuku-API，MIT License）。

| 文件 | 来源 artifact | AAR 大小 | AAR sha256 | jar sha256 |
| --- | --- | --- | --- | --- |
| `shizuku-api-13.1.5.jar` | `dev.rikka.shizuku:api:13.1.5` | 24,652 | `4def9bde498ef8626614c2fc5db9af4749c86f16f6c33e3f5658d35e70bab59b` | `4315fcd853f487321548be5a997749fe43105fa29aaaa6f6e7a8cdc958a38357` |
| `shizuku-provider-13.1.5.jar` | `dev.rikka.shizuku:provider:13.1.5` | 7,056 | `b0f18cd9812464ec171c53cac93a819fe411718a3965c311f01eb4de265381b3` | `35aee86b938cb8d06b315c9d73c30f41ec7cfdc10009a5de83733bc5c4db5051` |
| `shizuku-aidl-13.1.5.jar` | `dev.rikka.shizuku:aidl:13.1.5` | 23,673 | `33fe7191cdd69fcb66d649264f3b0c47acb2f3d6343afc05b98dbbff6f221963` | `584945c98f21b0c4e3ccdb74b51528f89852174c30bb2a4786c43a8ca456e496` |
| `shizuku-shared-13.1.5.jar` | `dev.rikka.shizuku:shared:13.1.5` | 2,614 | `4659642c9339be0a26e9c65bb8648f7ad6d8f4a465f557993ccbc78802381635` | `8557b8c715d374f8da18e148ca5b971d1c7435e91447e6d4f7664403c7328760` |

## 怎么重新生成

AAR 的下载地址（Maven Central）：

```
https://repo1.maven.org/maven2/dev/rikka/shizuku/{api,provider,aidl,shared}/13.1.5/<name>-13.1.5.aar
```

取出里面的 `classes.jar` 并改名即可（PowerShell 一行，AAR 就是 zip）：

```powershell
Add-Type -AssemblyName System.IO.Compression.FileSystem
$z = [IO.Compression.ZipFile]::OpenRead("$env:TEMP\api-13.1.5.aar")
[IO.Compression.ZipFileExtensions]::ExtractToFile($z.GetEntry('classes.jar'), "libs\shizuku-api-13.1.5.jar", $true)
$z.Dispose()
```

## 为什么不用 Gradle / androidx

`api` 的 POM 声明了 `androidx.annotation:1.3.0`（runtime scope），但那只是编译期注解
（CLASS retention），运行时不加载；`javap -c` 在这四个 jar 里搜不到任何 `androidx` /
`android/support` 引用，所以不打进 APK 也不会崩。

`provider` 的 AAR 自带一段清单，正常走 Gradle 时会被合并进 APK。本项目没有清单合并，
那几条**手写在 `app/AndroidManifest.xml` 里**（`API_V23` 权限、`V3_SUPPORT` meta-data、
`ShizukuProvider`），改动清单时别把它们删掉。

## 升级版本时

换 13.x 的更高版本要同时确认三件事：

1. `moe.shizuku.server.IShizukuService#newProcess(String[], String[], String)` 还在（`Shizuku.newProcess`
   在 13.1.5 已经没有了，`ShizukuBridge` 走的是这个接口）；
2. `ShizukuProvider` 的 authority 与 `${applicationId}.shizuku` 一致；
3. `V3_SUPPORT` meta-data 仍然必需。
