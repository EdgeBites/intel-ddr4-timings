@echo off
setlocal EnableExtensions

rem Batch-map all remaining MemTweakIt visible fields in one Windows session.
rem   Map-AllFields.cmd
rem   Map-AllFields.cmd -Only tRCD,tRP
rem   Map-AllFields.cmd -IncludeMapped
rem
rem For each field: dump baseline, change to a safer nearby value, dump
rem after, diff, restore the old value.  Results go to dumps\map-all\.
rem Optional arguments are passed through to Map-AllFields.ps1.

net session >nul 2>&1
if %errorlevel% neq 0 (
  echo Requesting administrator elevation...
  powershell -NoProfile -Command "Start-Process -FilePath '%~f0' -ArgumentList '%*' -Verb RunAs"
  exit /b
)

cd /d "%~dp0"

powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0Map-AllFields.ps1" %*
set "RC=%ERRORLEVEL%"
echo.
if "%RC%"=="0" (
  echo Map-AllFields finished. Results under %~dp0dumps\map-all
) else (
  echo Map-AllFields exited with code %RC%. Check %~dp0Map-AllFields.log
)
pause
exit /b %RC%
