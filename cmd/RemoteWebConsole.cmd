@echo off
rem Opens the WSUS Offline Update web console, Show-RemoteWebConsole.ps1.
rem The console installs updates on other machines, so it needs to run
rem elevated; started without that, this asks for it and starts itself again.
setlocal
net session >nul 2>&1
if errorlevel 1 (
  powershell.exe -NoProfile -Command "Start-Process -FilePath '%~f0' -Verb RunAs"
  goto EoF
)
title WSUS Offline Update - web console
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0Show-RemoteWebConsole.ps1" %*
if errorlevel 1 pause
:EoF
endlocal
