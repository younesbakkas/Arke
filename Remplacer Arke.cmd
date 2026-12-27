@echo off
setlocal
chcp 65001 >nul
title Arke - Remplacer l'executable
cd /d "%~dp0"

powershell.exe -NoProfile -ExecutionPolicy Bypass -STA -File "tools\replace-arke.ps1" %*
set "RC=%ERRORLEVEL%"

echo.
if not defined ARKE_NO_PAUSE pause
exit /b %RC%
