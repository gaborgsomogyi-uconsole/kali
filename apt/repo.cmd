@echo off
rem Runs repo.ps1 without changing the PowerShell execution policy.
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0repo.ps1" %*
exit /b %ERRORLEVEL%
