@echo off
chcp 65001 >nul
setlocal
rem Device-side 32-bit uptime overflow check (runs real fpsd.sh on mksh with fake 1000s / 3000000s clocks)
set "PS="
where pwsh >nul 2>nul && set "PS=pwsh"
if not defined PS where powershell >nul 2>nul && set "PS=powershell"
if not defined PS (
    echo Need PowerShell 7 or Windows PowerShell.
    pause
    exit /b 1
)
"%PS%" -NoProfile -ExecutionPolicy Bypass -File "%~dp0verify-uptime-sim.ps1" %*
set "RC=%errorlevel%"
if not "%RC%"=="0" pause
exit /b %RC%