@echo off
chcp 65001 >nul
set "PS1=%~dp0手机帧率显示_启动.ps1"
where pwsh >nul 2>nul
if %errorlevel%==0 (
    pwsh -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%PS1%"
) else (
    powershell -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%PS1%"
)
echo.
pause
