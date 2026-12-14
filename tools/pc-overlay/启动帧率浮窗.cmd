@echo off
cd /d "%~dp0"
set "PS7=C:\Program Files\PowerShell\7\pwsh.exe"
if exist "%PS7%" (
    start "" "%PS7%" -NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File "%~dp0dfm-fps-overlay.ps1"
) else (
    start "" powershell.exe -NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File "%~dp0dfm-fps-overlay.ps1"
)
exit
