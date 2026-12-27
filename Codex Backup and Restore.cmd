@echo off
setlocal EnableExtensions DisableDelayedExpansion
set "CODEX_BACKUP_LAUNCHER=1"
title Codex Backup and Restore
set "ps=%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe"
if /i "%~1"=="/preview" (
    "%ps%" -NoProfile -ExecutionPolicy Bypass -File "%~dp0scripts\launcher\Launcher.ps1" /preview
) else (
    "%ps%" -NoProfile -ExecutionPolicy Bypass -File "%~dp0scripts\launcher\Start-Launcher.ps1"
)
exit /b %errorlevel%
