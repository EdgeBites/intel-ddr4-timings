@echo off
setlocal
net session >nul 2>&1
if %errorlevel% neq 0 (
  echo requesting administrator elevation...
  powershell -NoProfile -Command "Start-Process -FilePath '%~f0' -ArgumentList '%*' -Verb RunAs"
  exit /b
)
cd /d "%~dp0"
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0dump-imc.ps1" %*
echo.
pause
