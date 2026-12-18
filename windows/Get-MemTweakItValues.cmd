@echo off
setlocal EnableExtensions

rem Read all 34 visible Timings #1 values from MemTweakIt and save them to
rem memtweakit-values.json and memtweakit-values.txt next to this script.
rem   Get-MemTweakItValues.cmd

net session >nul 2>&1
if %errorlevel% neq 0 (
  echo Requesting administrator elevation...
  powershell -NoProfile -Command "Start-Process -FilePath '%~f0' -Verb RunAs"
  exit /b
)

cd /d "%~dp0"

powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0Set-MemTweakItField.ps1" -List -OutFile "%~dp0memtweakit-values.json"
set "RC=%ERRORLEVEL%"
echo.
if "%RC%"=="0" (
  echo Saved:
  echo   %~dp0memtweakit-values.json
  echo   %~dp0memtweakit-values.txt
) else (
  echo Failed with code %RC%. Check %~dp0Set-MemTweakItField.log
)
pause
exit /b %RC%
