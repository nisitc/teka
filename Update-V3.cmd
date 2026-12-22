@echo off
setlocal
set "PSModulePath="
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -ExecutionPolicy Bypass -File "%~dp0Update-V3.ps1"
set "RESULT=%ERRORLEVEL%"
pause
exit /b %RESULT%
