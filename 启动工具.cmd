@echo off
setlocal
cd /d "%~dp0"
powershell -ExecutionPolicy Bypass -File "%~dp0NSIS_TransLauncher.ps1"
exit /b %ERRORLEVEL%
