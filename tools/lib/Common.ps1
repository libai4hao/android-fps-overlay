#Requires -Version 5.1
<#
.SYNOPSIS
    三个工具脚本共用的纯函数兼容入口（1.8.5 外审治理：实现拆到同目录 5 个主题文件）。
.DESCRIPTION
    这里只做兼容加载，保留旧的 dot-source 路径 tools/lib/Common.ps1 不变：
      BuildEnvironment.ps1   SDK / build-tools / android.jar / JDK 定位与版本解析
      AndroidDevice.ps1      adb 设备发现、选择、冒烟自检、守护状态解析、启动失败分类
      HistoryCsv.ps1         日志汇总、历史 CSV 导入/去重
      ReleaseSecurity.ps1    签名配置、发布校验、版本比较、权限测试片段
      ShizukuDependencies.ps1 Shizuku 依赖清单与自检
    这里只放"可被单测直接调用、不依赖真实设备"的函数；
    adb 调用与进程执行留在各脚本里，测试时用 mock 数据喂参数。
    跨平台：Windows 与 Linux/macOS 都可用（CI 在 ubuntu 上跑同一套）。
#>

$script:IsWindowsHost = [System.IO.Path]::DirectorySeparatorChar -eq '\'

. (Join-Path $PSScriptRoot 'BuildEnvironment.ps1')
. (Join-Path $PSScriptRoot 'AndroidDevice.ps1')
. (Join-Path $PSScriptRoot 'HistoryCsv.ps1')
. (Join-Path $PSScriptRoot 'ReleaseSecurity.ps1')
. (Join-Path $PSScriptRoot 'ShizukuDependencies.ps1')
