@echo off
setlocal EnableExtensions DisableDelayedExpansion
set "CODEX_BACKUP_LAUNCHER=1"
title Codex Backup and Restore
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -ExecutionPolicy Bypass -File "%~dp0scripts\Launcher.ps1" "%~1"
set "result=%errorlevel%"
if /i "%~1"=="/preview" exit /b %result%
if errorlevel 1 echo The operation did not finish. Review the message above.
pause
exit /b %result%
