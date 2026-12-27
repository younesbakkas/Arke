@echo off
setlocal
chcp 65001 >nul
title Arke - Mise a jour depuis Koimsurai/Arke
cd /d "%~dp0"

set "GIT_BASH="
if exist "%ProgramFiles%\Git\bin\bash.exe" set "GIT_BASH=%ProgramFiles%\Git\bin\bash.exe"
if not defined GIT_BASH if exist "%ProgramFiles(x86)%\Git\bin\bash.exe" set "GIT_BASH=%ProgramFiles(x86)%\Git\bin\bash.exe"
if not defined GIT_BASH if exist "%LocalAppData%\Programs\Git\bin\bash.exe" set "GIT_BASH=%LocalAppData%\Programs\Git\bin\bash.exe"
if not defined GIT_BASH (
    for /f "delims=" %%G in ('where git 2^>nul') do (
        if not defined GIT_BASH (
            for %%D in ("%%~dpG..") do if exist "%%~fD\bin\bash.exe" set "GIT_BASH=%%~fD\bin\bash.exe"
        )
    )
)

if not defined GIT_BASH (
    echo Git Bash was not found.
    echo Install Git for Windows, then run this file again.
    echo.
    if not defined ARKE_NO_PAUSE pause
    exit /b 1
)

"%GIT_BASH%" "tools/sync-upstream.sh" %*
set "RC=%ERRORLEVEL%"

echo.
if not "%RC%"=="0" (
    echo [Arke] Sync stopped with errors ^(code %RC%^).
) else (
    echo [Arke] Sync finished.
)
echo.
if not defined ARKE_NO_PAUSE pause
exit /b %RC%
