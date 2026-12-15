@echo off
rem SPDX-License-Identifier: GPL-3.0-or-later
setlocal DisableDelayedExpansion
set "show=%~f1"
if not defined show set "show=windows-spike-example.trigit"
pushd "%~dp0" || exit /b 1
echo Rehearsal with Art-Net timecode. OSC output is disabled.
".\TrigITWindows.exe" --dry-run "%show%"
set "result=%errorlevel%"
popd
pause
exit /b %result%
