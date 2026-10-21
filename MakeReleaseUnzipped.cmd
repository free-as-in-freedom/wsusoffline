@echo off
rem *** Like MakeRelease.cmd, but does not create a zip archive. ***
rem *** It builds the compiled release tree directly into the     ***
rem *** parent (..) directory, ready to use.                      ***
rem
rem Usage: MakeReleaseUnzipped.cmd [<VersionNumber>] [/keepdownloads]
rem
rem /keepdownloads carries the previous tree's downloads over into the new
rem one instead of deleting them with it: the payload under client\, the
rem download state in static\sdd, and log\, which holds the download and
rem remote deployment logs. Everything the release itself ships is still
rem replaced, so the scripts are always the new ones.

verify other 2>nul
setlocal enableextensions
if errorlevel 1 goto NoExtensions

rem shift moves %0 along with the rest, so the script's own folder and name
rem are taken before the parameters are walked.
set SCRIPT_DIR=%~dps0
set SCRIPT_NAME=%~n0
set RELEASE_NAME=
set KEEP_DOWNLOADS=
:ParseArgs
if "%~1"=="" goto ArgsDone
if /i "%~1"=="/keepdownloads" (
  set KEEP_DOWNLOADS=1
) else (
  if defined RELEASE_NAME goto BadArgs
  set RELEASE_NAME=%~1
)
shift
goto ParseArgs
:ArgsDone

rem *** Determine target directory in the parent folder ***
rem *** Avoid clobbering this repo, which is itself named "wsusoffline". ***
if defined RELEASE_NAME (
  set RELEASE_LEAF=wsusofflineCE%RELEASE_NAME%
) else (
  set RELEASE_LEAF=wsusoffline-release
)
set TARGET_DIR=%SCRIPT_DIR%..\%RELEASE_LEAF%
set PREV_DIR=%SCRIPT_DIR%..\%RELEASE_LEAF%.previous

if not exist "%TARGET_DIR%" goto MakeTarget
if defined KEEP_DOWNLOADS goto SetPreviousAside

rem *** Replace any previous release tree of the same name ***
rem This is meant to be run over and over, so the old tree goes without asking.
rem rd can return before the directory has actually gone, and a single open
rem handle - an SMB session staging the tree to a target, a shell sitting in it,
rem a virus scanner - leaves it behind entirely. Retrying briefly avoids failing
rem on the md below with an error that names the wrong problem.
echo Removing previous release tree "%TARGET_DIR%"...
echo (Pass /keepdownloads to carry its downloads over instead.)
rd /S /Q "%TARGET_DIR%" 2>nul
for /L %%i in (1,1,5) do (
  if exist "%TARGET_DIR%" (
    >nul ping -n 2 127.0.0.1 2>nul
    rd /S /Q "%TARGET_DIR%" 2>nul
  )
)
if exist "%TARGET_DIR%" goto TargetInUse
goto MakeTarget

:SetPreviousAside
rem A .previous tree left behind means an earlier run stopped between setting
rem the old tree aside and moving its downloads back - so it may be the only
rem copy of them, and is never deleted here.
if exist "%PREV_DIR%" goto PreviousExists
rem A rename rather than a copy: on the same volume it is instant, however
rem many gigabytes the downloads are.
echo Setting previous release tree aside to keep its downloads...
ren "%TARGET_DIR%" "%RELEASE_LEAF%.previous" 2>nul
for /L %%i in (1,1,5) do (
  if exist "%TARGET_DIR%" (
    >nul ping -n 2 127.0.0.1 2>nul
    ren "%TARGET_DIR%" "%RELEASE_LEAF%.previous" 2>nul
  )
)
if exist "%TARGET_DIR%" goto TargetInUse

:MakeTarget
md "%TARGET_DIR%"
if errorlevel 1 goto NoTargetDir

echo Building unzipped release tree in "%TARGET_DIR%"...
call "%SCRIPT_DIR%PrepareReleaseTree.cmd" "%TARGET_DIR%"

if not exist "%PREV_DIR%" goto Done

rem *** Move the downloads back from the previous tree ***
rem Only what the new tree does not have: anything the release ships itself
rem always comes from the new release.
echo Moving downloads back from the previous release tree...
for /D %%d in ("%PREV_DIR%\client\*") do (
  if not exist "%TARGET_DIR%\client\%%~nxd" move "%%d" "%TARGET_DIR%\client\%%~nxd" >nul
)
for %%f in (builddate.txt autorun.inf) do (
  if exist "%PREV_DIR%\client\%%f" if not exist "%TARGET_DIR%\client\%%f" move "%PREV_DIR%\client\%%f" "%TARGET_DIR%\client\%%f" >nul
)
if exist "%PREV_DIR%\static\sdd" if not exist "%TARGET_DIR%\static\sdd" move "%PREV_DIR%\static\sdd" "%TARGET_DIR%\static\sdd" >nul
if exist "%PREV_DIR%\static\SelfUpdateVersion-recent.txt" if not exist "%TARGET_DIR%\static\SelfUpdateVersion-recent.txt" (
  move "%PREV_DIR%\static\SelfUpdateVersion-recent.txt" "%TARGET_DIR%\static\SelfUpdateVersion-recent.txt" >nul
)
rem log\ is merged file by file rather than moved whole: the release ships a
rem log\ of its own, with an empty remote\ in it, and a folder-level move would
rem skip remote\ and lose every log beneath it. Here the previous tree's files
rem win (/IS /IT): whatever a release brings into log\ is left over from the
rem build machine, not this site's history. Logs are small, so copying is cheap.
set LEFT_BEHIND=
if exist "%PREV_DIR%\log" (
  %SystemRoot%\System32\robocopy.exe "%PREV_DIR%\log" "%TARGET_DIR%\log" /E /MOVE /IS /IT /R:1 /W:1 /NFL /NDL /NJH /NJS /NP >nul
  if errorlevel 8 set LEFT_BEHIND=1
)

rem A move that failed - a file held open, most often - leaves its download in
rem the previous tree, so that tree is only deleted once nothing that was
rem meant to come across is still in it.
for /D %%d in ("%PREV_DIR%\client\*") do (
  if not exist "%TARGET_DIR%\client\%%~nxd" set LEFT_BEHIND=1
)
if exist "%PREV_DIR%\static\sdd" if not exist "%TARGET_DIR%\static\sdd" set LEFT_BEHIND=1
if defined LEFT_BEHIND (
  echo.
  echo Warning: Not everything could be moved back. The previous tree is kept at
  echo          "%PREV_DIR%"
  echo          Move what is missing into the new tree by hand, then delete it.
  echo          The next /keepdownloads run refuses to start until it is gone.
  goto Done
)

echo Removing what is left of the previous release tree...
rd /S /Q "%PREV_DIR%" 2>nul
for /L %%i in (1,1,5) do (
  if exist "%PREV_DIR%" (
    >nul ping -n 2 127.0.0.1 2>nul
    rd /S /Q "%PREV_DIR%" 2>nul
  )
)
if exist "%PREV_DIR%" (
  echo.
  echo Warning: Could not remove "%PREV_DIR%".
  echo          The downloads are in the new tree; delete it by hand once
  echo          whatever is holding it open has let go.
)

:Done
echo.
echo Done. Unzipped release tree is at:
echo   %TARGET_DIR%
if defined KEEP_DOWNLOADS echo Downloads from the previous tree were kept.
goto EoF

:NoExtensions
echo.
echo ERROR: No command extensions available.
echo.
goto EoF

:BadArgs
echo.
echo ERROR: Unexpected parameter "%~1".
echo Usage: %SCRIPT_NAME% [^<VersionNumber^>] [/keepdownloads]
echo.
goto EoF

:NoTargetDir
echo.
echo ERROR: Could not create target directory "%TARGET_DIR%".
echo.
goto EoF

:PreviousExists
echo.
echo ERROR: "%PREV_DIR%" already exists.
echo        An earlier /keepdownloads run stopped before it had moved the
echo        downloads back, so that directory may hold the only copy of them.
echo        Move what you need out of it - or rename it back to
echo        "%RELEASE_LEAF%" - delete it, and run this again.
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
