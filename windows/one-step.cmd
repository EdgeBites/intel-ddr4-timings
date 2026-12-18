@echo off
setlocal EnableExtensions

rem One-command Windows mapping step:
rem   one-step.cmd [field] [new-value] [--keep] [old-value]
rem Default: CL 14 (restores the old value afterwards)
rem Examples:
rem   one-step.cmd CL 14
rem   one-step.cmd tRCD 14
rem   one-step.cmd tREFI 30000
rem   one-step.cmd CL 15 --keep
rem
rem It starts MemTweakIt if needed, dumps the baseline, changes one visible
rem MemTweakIt field, clicks Apply, dumps again, prints the register diff,
rem and restores the old value (unless --keep).

net session >nul 2>&1
if %errorlevel% neq 0 (
  echo Requesting administrator elevation...
  powershell -NoProfile -Command "Start-Process -FilePath '%~f0' -ArgumentList '%*' -Verb RunAs"
  exit /b
)

cd /d "%~dp0"

set "FIELD=%~1"
if "%FIELD%"=="" set "FIELD=CL"
set "NEW=%~2"
if "%NEW%"=="" set "NEW=14"
set "KEEP=0"
if /i "%~3"=="--keep" set "KEEP=1"
set "OLDARG=%~4"

set "ROOT=%~dp0"
set "DUMPS=%ROOT%dumps"
if not exist "%DUMPS%" mkdir "%DUMPS%" >nul 2>&1

echo == reading current %FIELD% ==
powershell -NoProfile -ExecutionPolicy Bypass -File "%ROOT%Set-MemTweakItField.ps1" -Field "%FIELD%" -ReadOnly -StateFile "%DUMPS%\win-before.txt"
if errorlevel 1 goto :fail_nochange
set /p OLD=<"%DUMPS%\win-before.txt"
if "%OLD%"=="" (
  echo Could not read the current value.
  goto :fail_nochange
)
if not "%OLDARG%"=="" set "OLD=%OLDARG%"
echo current %FIELD% = %OLD%
if /i "%OLD%"=="%NEW%" (
  echo %FIELD% is already %NEW% - choose a different value.
  goto :fail_nochange
)

echo == baseline dump ==
powershell -NoProfile -ExecutionPolicy Bypass -File "%ROOT%dump-imc.ps1" -Out "%DUMPS%\win-baseline.json"
if errorlevel 1 (
  echo Baseline dump failed.
  goto :fail_nochange
)

echo == changing %FIELD% %OLD% -^> %NEW% ==
powershell -NoProfile -ExecutionPolicy Bypass -File "%ROOT%Set-MemTweakItField.ps1" -Field "%FIELD%" -Value "%NEW%"
if errorlevel 1 (
  echo Setting the field failed.
  goto :restore
)

timeout /t 2 /nobreak >nul

echo == after dump ==
powershell -NoProfile -ExecutionPolicy Bypass -File "%ROOT%dump-imc.ps1" -Out "%DUMPS%\win-after.json"
if errorlevel 1 (
  echo After dump failed.
  goto :restore
)

echo == diff ==
powershell -NoProfile -ExecutionPolicy Bypass -File "%ROOT%diff-dumps.ps1" -IgnoreDynamic -A "%DUMPS%\win-baseline.json" -B "%DUMPS%\win-after.json" > "%DUMPS%\win-diff.txt" 2>&1
type "%DUMPS%\win-diff.txt"

:restore
if "%KEEP%"=="1" (
  echo --keep given: leaving %FIELD% at %NEW%.
  goto :done
)
echo == restoring %FIELD% to %OLD% ==
powershell -NoProfile -ExecutionPolicy Bypass -File "%ROOT%Set-MemTweakItField.ps1" -Field "%FIELD%" -Value "%OLD%"
if errorlevel 1 (
  echo WARNING: restore failed. Set %FIELD% back to %OLD% manually in MemTweakIt.
  goto :done
)
echo restored %FIELD% = %OLD%
goto :done

:fail_nochange
echo Aborted before changing hardware.

:done
echo.
echo Saved under: %DUMPS%
echo Helper log: %ROOT%Set-MemTweakItField.log
pause
exit /b 0
