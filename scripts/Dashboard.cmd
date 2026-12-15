@echo off
rem SPDX-License-Identifier: GPL-3.0-or-later
setlocal DisableDelayedExpansion
if "%~1"=="" (
    "%~dp0TrigITDashboard.exe"
) else (
    "%~dp0TrigITDashboard.exe" --set "%~f1"
)
if errorlevel 1 (
    pause
    exit /b 1
)
