@echo off
chcp 65001 >nul
setlocal
rem 电脑侧看门狗：手机上的采集进程被清掉时自动拉起。Ctrl+C 停止。
rem 与 start-mobile.cmd / export-logs.cmd 一致：优先 pwsh 7，没有就退回系统自带的
rem Windows PowerShell 5.1（脚本本身声明 #Requires -Version 5.1，两者都能跑）。
set "PS="
where pwsh >nul 2>nul && set "PS=pwsh"
if not defined PS where powershell >nul 2>nul && set "PS=powershell"
if not defined PS (
    echo 未找到 PowerShell 7 或 Windows PowerShell。
    pause
    exit /b 1
)
"%PS%" -NoProfile -ExecutionPolicy Bypass -File "%~dp0keepalive.ps1" %*
set "RC=%errorlevel%"
if not "%RC%"=="0" pause
exit /b %RC%
