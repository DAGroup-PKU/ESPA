@echo off
setlocal
set "engine=windows-x64-cuda"
if /i "%PROCESSOR_ARCHITECTURE%"=="ARM64" set "engine=windows-arm64-cuda"
if /i "%PROCESSOR_ARCHITEW6432%"=="ARM64" set "engine=windows-arm64-cuda"
if /i "%engine%"=="windows-arm64-cuda" goto spark
if exist "%~dp0runtime\python\python.exe" (
    "%~dp0runtime\python\python.exe" -I "%~dp0launch.py" %*
) else if exist "%~dp0engine\%engine%\python\python.exe" (
    "%~dp0engine\%engine%\python\python.exe" -I "%~dp0launch.py" %*
) else (
    python -I "%~dp0launch.py" %*
)
exit /b %errorlevel%

:spark
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0scripts\spark-start.ps1" %*
exit /b %errorlevel%
