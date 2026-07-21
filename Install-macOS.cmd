@echo off
title Install macOS
cd /d "%~dp0"

set "SCRIPT=%~dp0engine\MacOS-VM.ps1"
if not exist "%SCRIPT%" (
  echo ERROR: Missing launcher script:
  echo   %SCRIPT%
  pause
  exit /b 1
)

REM Double-click this .cmd - it is the only user-facing entry point. The GUI is launched
REM detached (start, not a direct call) so this console window closes immediately instead
REM of sitting open for the app's entire session - MacOS-VM.ps1 has its own top-level
REM error handler (MessageBox on any fatal startup error) so nothing goes silently missing
REM by not waiting here.
start "" powershell.exe -NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File "%SCRIPT%" %*
exit /b 0