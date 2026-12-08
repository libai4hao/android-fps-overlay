@echo off
rem 电脑侧看门狗：手机上的采集进程被清掉时自动拉起。Ctrl+C 停止。
pwsh -NoProfile -File "%~dp0keepalive.ps1" %*
if errorlevel 1 pause
