@echo off
chcp 65001 >nul
setlocal
rem Mirror a GitHub Release asset set to Lanzou Cloud and write the links back
rem to the release body. Cookie: -Cookie, or %LANZOU_COOKIE%, or
rem %USERPROFILE%\.config\lanzou-cookie.txt. See docs\mirror-lanzou.md.
rem Prefer pwsh 7 (same as install-apk.cmd), fall back to Windows PowerShell.
set "PS="
where pwsh >nul 2>nul && set "PS=pwsh"
if not defined PS where powershell >nul 2>nul && set "PS=powershell"
if not defined PS (
    echo PowerShell 7 or Windows PowerShell is required.
    pause
    exit /b 1
)
"%PS%" -NoProfile -ExecutionPolicy Bypass -File "%~dp0publish-lanzou.ps1" %*
set "RC=%errorlevel%"
if not "%RC%"=="0" pause
exit /b %RC%
