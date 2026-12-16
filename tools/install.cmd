@echo off
chcp 65001 >nul
setlocal
rem One-command install for the phone side: fetch the latest release APK
rem (or use a local one), install keeping data, grant overlay permission,
rem deploy the capture scripts and launch the overlay.
set "PS="
where pwsh >nul 2>nul && set "PS=pwsh"
if not defined PS where powershell >nul 2>nul && set "PS=powershell"
if not defined PS (
    echo PowerShell 7 or Windows PowerShell is required.
    pause
    exit /b 1
)
"%PS%" -NoProfile -ExecutionPolicy Bypass -File "%~dp0install.ps1" %*
set "RC=%errorlevel%"
if not "%RC%"=="0" pause
exit /b %RC%