@echo off
rem *** Like MakeRelease.cmd, but does not create a zip archive. ***
rem *** It builds the compiled release tree directly into the     ***
rem *** parent (..) directory, ready to use.                      ***

verify other 2>nul
setlocal enableextensions
if errorlevel 1 goto NoExtensions

rem *** Determine target directory in the parent folder ***
rem *** Avoid clobbering this repo, which is itself named "wsusoffline". ***
if "%1~"=="~" (
  set TARGET_DIR=%~dps0..\wsusoffline-release
) else (
  set TARGET_DIR=%~dps0..\wsusofflineCE%1
)

rem *** Replace any previous release tree of the same name ***
rem This is meant to be run over and over, so the old tree goes without asking.
rem rd can return before the directory has actually gone, and a single open
rem handle - an SMB session staging the tree to a target, a shell sitting in it,
rem a virus scanner - leaves it behind entirely. Retrying briefly avoids failing
rem on the md below with an error that names the wrong problem.
if exist "%TARGET_DIR%" (
  echo Removing previous release tree "%TARGET_DIR%"...
  rd /S /Q "%TARGET_DIR%" 2>nul
  for /L %%i in (1,1,5) do (
    if exist "%TARGET_DIR%" (
      >nul ping -n 2 127.0.0.1 2>nul
      rd /S /Q "%TARGET_DIR%" 2>nul
    )
  )
  if exist "%TARGET_DIR%" goto TargetInUse
)
md "%TARGET_DIR%"
if errorlevel 1 goto NoTargetDir

echo Building unzipped release tree in "%TARGET_DIR%"...
call "%~dps0PrepareReleaseTree.cmd" "%TARGET_DIR%"

echo.
echo Done. Unzipped release tree is at:
echo   %TARGET_DIR%
goto EoF

:NoExtensions
echo.
echo ERROR: No command extensions available.
echo.
goto EoF

:NoTargetDir
echo.
echo ERROR: Could not create target directory "%TARGET_DIR%".
echo.
goto EoF

:TargetInUse
echo.
echo ERROR: Could not remove the previous release tree "%TARGET_DIR%".
echo        Something is holding a file in it open - a command prompt sitting
echo        in the directory, an editor, or a machine still connected to it
echo        over the network. Close it and run this again.
echo.
goto EoF

:EoF
endlocal
