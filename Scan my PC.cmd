@echo off
title PC Space Scan
powershell.exe -NoProfile -ExecutionPolicy RemoteSigned -File "%~dp0pc-scan.ps1"
if errorlevel 1 pause
