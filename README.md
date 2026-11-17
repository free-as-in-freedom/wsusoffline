# WSUS Offline Update – Community Edition

Downloads Microsoft updates once, then installs them on machines without
Windows Update access, locally or across a fleet over the network.

This fork adds Windows 11 26H2 (build 26300) support and a set of remote
deployment tools, including a browser-based fleet console.

All commands below are for `cmd.exe` on Windows. The PowerShell tools need
Windows PowerShell 5.1.

## 1. Build a release

The repository is the source tree. You run things from a *release tree*: a
copy with the AutoIt front ends (`UpdateGenerator.exe`,
`client\UpdateInstaller.exe`) compiled. The AutoIt compiler ships in `bin\`,
so nothing extra is needed.

### Unzipped release (normal use)

From the repository root:

```bat
MakeReleaseUnzipped.cmd new
```

This builds a ready-to-use tree beside the repository, at
`..\wsusofflineCE<VersionNumber>` (here `..\wsusofflineCEnew`). With no
version it goes to `..\wsusoffline-release`. Running it again replaces the old
tree **and its downloads**. To keep what you already downloaded, add
`/keepdownloads`:

```bat
MakeReleaseUnzipped.cmd new /keepdownloads
```

`/keepdownloads` moves the payload under `client\`, the download state in
`static\sdd` and `log\` over into the new tree. Everything the release ships
itself is still replaced, so the scripts are always the new ones.

### Zipped release (for distribution)

Needs 7-Zip at `%ProgramFiles%\7-Zip\7z.exe`.

```bat
MakeRelease.cmd 1.0
```

This writes `%TEMP%\wsusofflineCE1.0.zip` plus `%TEMP%\wsusofflineCE1.0_hashes.txt`
(MD5/SHA-1/SHA-256).

### Other build scripts

| Script | What it does |
|---|---|
| `PrepareReleaseTree.cmd <dir>` | Copies the tree into an existing `<dir>` (skipping `exclude\ExcludeList-ReleaseTree.txt`) and compiles the AutoIt scripts there. Both release scripts use it. |
| `CompileAutoItScripts.cmd` | Compiles `UpdateGenerator.au3` and `client\UpdateInstaller.au3` in the current directory. |
| `deploy-local.cmd <VersionNumber>` | Personal helper: runs `MakeRelease.cmd` and extracts the zip to a hard-coded path. Edit `DEST`/`EXTRACTTO` before using it. |

## 2. Download updates

Run this in the release tree, **from its `cmd` folder**. The scripts use
`..\` paths.

```bat
cd /d ..\wsusofflineCEnew\cmd
DownloadUpdates.cmd w100-x64 glb /includedotnet /includewddefs /verify
```

- `w100-x64` covers Windows 10 and 11 x64, including 26H2. `o2k16` covers
  Office 2016.
- All options: `/excludestatics /excludewinglb /includedotnet /seconly
  /includewddefs /nocleanup /verify /skiptz /skipdownload /skipdynamic
  /proxy http://[user:pass@]server:port /wsus http://server /wsusonly
  /wsusbyproxy`.
- If you prefer a GUI, `UpdateGenerator.exe` in the release root does the same.

Downloads go to `client\`. The log is `log\download.log`.

### Copy or burn the payload (optional)

```bat
CopyToTarget.cmd w100-x64 glb E:\wsusoffline /includedotnet /includewddefs
CreateISOImage.cmd w100-x64 enu /includedotnet /includewddefs
```

## 3. Install updates

### On the machine itself

Copy or share the release's `client` folder to the machine, then run
`client\UpdateInstaller.exe` (GUI) or, elevated, `client\cmd\DoUpdate.cmd`.

### On remote machines – web console

```bat
cmd\RemoteWebConsole.cmd
```

The console asks for elevation if needed, then serves `RemoteWebConsole.html`
on `http://localhost:8643/` and opens it in your browser. From the page you
can add clients, then Check, Scan, Install, Clean up, Restart, or Refresh all.
Ctrl+C in its window stops it.

- Targets need the admin share (`C$`) and remote RPC/schtasks reachable, which
  is the default in a domain. WinRM is not needed. If WMI is blocked by the
  target's firewall, the console enables the WMI rules itself and retries.
- The client list, history and collected logs are stored in
  `%APPDATA%\WsusOfflineRemote\`, outside the release, so they carry over to
  new builds. Saved passwords are DPAPI-encrypted for your Windows account. On
  first start, `cmd\remote-targets.txt` is imported if it exists.
- No target is restarted unless you click Restart. Machines needing a reboot
  show as RebootRequired.
- Parameters, passed through the `.cmd`: `-Port 8643 -Throttle 8
  -StagingRoot C:\temp -TimeoutMinutes 180 -RestartDelaySeconds 60 -NoBrowser`.

### On remote machines – command line

From the release's `cmd` folder, elevated:

```powershell
.\Invoke-RemoteUpdate.ps1 -ComputerName SRV01,10.0.0.42 -IncludeLocalHost
.\Invoke-RemoteUpdate.ps1 -TargetFile .\remote-targets.txt -ScanOnly
.\Invoke-RemoteUpdate.ps1 -TargetFile .\remote-targets.txt -Throttle 4 -WhatIf
```

The script stages `client\` to `C:\temp\wsusoffline` on each target, runs
`DoUpdate.cmd` (or `ScanOnly.cmd` with `-ScanOnly`) as SYSTEM, collects the
log to `log\remote\`, and cleans up. While it runs it serves a progress page on
`http://localhost:8642/`. Install options come from
`client\UpdateInstaller.ini`. Run it with no targets and it opens the web
console instead; `-NoWeb` turns that off.

Other switches: `-Credential`, `-TimeoutMinutes`, `-KeepPayload`,
`-PayloadFilter`, `-StagingRoot`, `-WebPort`.

See `cmd\remote-targets.sample.txt` for the target file format.

### Other front ends

| Script | What it does |
|---|---|
| `cmd\Show-RemoteUpdateGui.ps1` | WPF desktop version of the fleet console. |
| `cmd\Show-RemoteProgress.ps1 [-Port 8642] [-NoBrowser]` | Serves the live progress page without starting a run, for watching runs started elsewhere. |

## 4. Tests

The remote deployment tools have a test suite. From the repository root:

```bat
powershell -NoProfile -File cmd\tests\Invoke-WouTests.ps1
```

Add `-SkipSlow` to skip the slowest suite. See
[cmd/tests/README.md](cmd/tests/README.md) for details.

## Notes for contributors

- The `.cmd` files must keep **CRLF** line endings. Editing them with a tool
  that writes LF (`sed -i`, for example) breaks `DownloadUpdates.cmd` without
  any error message.
- See `doc\` for the FAQ, history and license.
