@echo off
chcp 65001 >nul
setlocal
rem One-command update: download the latest release APK (or use a local one)
rem and install it in place, keeping overlay permission and pos.txt.
set "PS="
where pwsh >nul 2>nul && set "PS=pwsh"
if not defined PS where powershell >nul 2>nul && set "PS=powershell"
if not defined PS (
    echo PowerShell 7 or Windows PowerShell is required.
    pause
    exit /b 1
)
"%PS%" -NoProfile -ExecutionPolicy Bypass -File "%~dp0update.ps1" %*
set "RC=%errorlevel%"
if not "%RC%"=="0" pause
exit /b %RC%
