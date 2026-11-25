@echo off
rem *** Packs the release tree, downloads included, into zip archives of ***
rem *** at most <MaxSizeMB> each, for burning onto several discs.        ***
rem
rem Usage: CreateSplitArchives.cmd <OutputPath> <MaxSizeMB> [/exitonerror]
rem
rem Each archive is a complete zip of its own; extracting all of them into the
rem same folder recreates the release tree. 24000 MB fits a 25 GB Blu-ray,
rem 4400 MB a single-layer DVD. See New-SplitArchive.ps1 for the details.

verify other 2>nul
setlocal enableextensions
if errorlevel 1 goto NoExtensions

if "%~1"=="" goto NoParam
if "%~2"=="" goto NoParam

rem The release tree is the parent of this script's cmd folder.
for %%i in ("%~dp0..") do set SOURCE_DIR=%%~fi

echo Splitting release tree "%SOURCE_DIR%" into archives of at most %~2 MB...
%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0New-SplitArchive.ps1" -SourcePath "%SOURCE_DIR%" -OutputPath "%~1" -MaxSizeMB %~2
if errorlevel 1 goto SplitError
goto EoF

:NoExtensions
echo.
echo ERROR: No command extensions available.
echo.
exit /b 1

:NoParam
echo.
echo ERROR: Missing parameter.
echo Usage: %~n0 ^<OutputPath^> ^<MaxSizeMB^> [/exitonerror]
echo.
exit /b 1

:SplitError
echo.
echo ERROR: Creating the split archives failed.
echo.
if /i "%~3"=="/exitonerror" (endlocal & exit /b 1)
pause
endlocal
exit /b 1

:EoF
endlocal
exit /b 0
