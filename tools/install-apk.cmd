@echo off
chcp 65001 >nul
setlocal
rem Install an APK keeping app data: in-place update when possible,
rem backup+restore of files/ when the signing key changed.
rem Prefer pwsh 7 (same as keepalive.cmd), fall back to Windows PowerShell.
set "PS="
where pwsh >nul 2>nul && set "PS=pwsh"
if not defined PS where powershell >nul 2>nul && set "PS=powershell"
if not defined PS (
    echo PowerShell 7 or Windows PowerShell is required.
    pause
    exit /b 1
)
"%PS%" -NoProfile -ExecutionPolicy Bypass -File "%~dp0install-apk.ps1" %*
set "RC=%errorlevel%"
if not "%RC%"=="0" pause
exit /b %RC%
