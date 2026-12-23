@echo off
REM ==========================================================================
REM  Start-ADComputerHealth.cmd: starts ADComputerHealth.ps1 by double-click.
REM  What each line does is written in the REM notes above it.
REM  It changes no Windows setting: the Execution Policy stays as it is.
REM  Usage: double-click, or from cmd:  Start-ADComputerHealth.cmd -ComputerName PC01
REM ==========================================================================

REM Keep the variables of this file inside it: nothing is left in the calling window.
setlocal

REM %~dp0 is the folder of this .cmd file (with a backslash at the end), whatever
REM folder it was started from. Spaces and Cyrillic in the path are fine.
set "ADCH_DIR=%~dp0"

REM Work in that folder. pushd also works for a \\server\share path.
pushd "%ADCH_DIR%"

REM Step 1: remove the "downloaded from the Internet" mark from every file in this
REM folder and its subfolders (Unblock-File). Nothing else in the files is changed.
REM The folder is read from the variable ADCH_DIR, so no character of the path can
REM break the command. Only files under this folder are touched.
echo Unblocking the files in this folder ...
powershell.exe -NoProfile -Command "Get-ChildItem -LiteralPath $env:ADCH_DIR -Recurse -File | Unblock-File"
REM A file that cannot be unblocked is only reported; the script is started anyway.
if errorlevel 1 echo WARNING: some files could not be unblocked.

REM Step 2: start the report. -ExecutionPolicy Bypass is valid only for this one
REM powershell.exe process and ends with it; it is not saved anywhere.
REM -NoProfile: no PowerShell profile of the user is loaded.
REM %* passes on the parameters given to this file, for example -ComputerName PC01.
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%ADCH_DIR%ADComputerHealth.ps1" %*

REM Keep the exit code of powershell.exe: 0 = finished, anything else = error.
set "ADCH_RC=%ERRORLEVEL%"

REM Go back to the folder this file was started from.
popd

REM Exit code 0: no error message, go straight to the pause.
if "%ADCH_RC%"=="0" goto done

REM Not 0: say it clearly in English, then in Bulgarian.
echo.
echo ERROR: ADComputerHealth stopped with exit code %ADCH_RC%. See the messages above and the log in the Logs folder.
echo If it says "is not digitally signed", see the README, section "How to run".
REM The same text in Bulgarian. This file is ASCII only, so the Bulgarian letters are
REM written as \uXXXX codes and PowerShell prints them (Write-Host shows Cyrillic in
REM any console code page). This line only prints text.
powershell.exe -NoProfile -Command "Write-Host ([regex]::Unescape('\u0413\u0420\u0415\u0428\u041a\u0410: ADComputerHealth \u0441\u043f\u0440\u044f \u0441 \u043a\u043e\u0434 ') + $env:ADCH_RC + [regex]::Unescape('. \u0412\u0438\u0436 \u0441\u044a\u043e\u0431\u0449\u0435\u043d\u0438\u044f\u0442\u0430 \u043f\u043e-\u0433\u043e\u0440\u0435 \u0438 \u043b\u043e\u0433\u0430 \u0432 \u043f\u0430\u043f\u043a\u0430 Logs.')); Write-Host ([regex]::Unescape('\u0410\u043a\u043e \u043f\u0438\u0448\u0435 \u0022is not digitally signed\u0022, \u0432\u0438\u0436 README, \u0440\u0430\u0437\u0434\u0435\u043b \u0022How to run\u0022.'))"

:done
REM Keep the window open so the result can be read.
echo.
pause

REM Return the exit code of the script to whoever started this file.
endlocal & exit /b %ADCH_RC%
