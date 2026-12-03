@echo off
REM ============================================================
REM  Data Log Folder Batch Compressor - launcher
REM  Switches to this file's directory and bypasses the local
REM  PowerShell execution policy. Optional arguments are passed
REM  through, e.g.:
REM    Run-DataLogCompressor.bat -ArchiveFormat zip -VerifyMode B
REM    Run-DataLogCompressor.bat -DryRun
REM ============================================================
cd /d "%~dp0"
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0Compress-DataLogFolders.ps1" %*
if errorlevel 1 (
    echo.
    echo The script exited with an error. Check the log in the logs folder.
    pause
)
