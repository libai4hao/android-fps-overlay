@echo off
chcp 65001 >nul
setlocal
set "PS="
where pwsh >nul 2>nul && set "PS=pwsh"
if not defined PS where powershell >nul 2>nul && set "PS=powershell"
if not defined PS (
    echo 未找到 PowerShell 7 或 Windows PowerShell。
    pause
    exit /b 1
)
"%PS%" -NoProfile -ExecutionPolicy Bypass -File "%~dp0start-mobile.ps1" %*
set "RC=%errorlevel%"
echo.
pause
exit /b %RC%
