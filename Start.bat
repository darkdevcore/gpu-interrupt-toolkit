@echo off
cd /d "%~dp0"
powershell.exe -NoProfile -File "%~dp0src\Toolkit.ps1"
pause
