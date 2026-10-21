<#
.SYNOPSIS
    Serves the remote update progress page on its own, outside a run.

.DESCRIPTION
    Invoke-RemoteUpdate.ps1 serves this page itself while it runs. This script
    is for watching without starting a run: runs from Show-RemoteUpdateGui.ps1,
    several runs started from different windows, or a run that was started with
    -NoWeb.

    Every run writes one status file per target to log\remote\live as it works
    - queued, connecting, copying, running, collecting, done - and while the
    target installs, the tail of its update log goes into that file on every
    poll. The page renders those files, so it is a reader only: it starts
    nothing, stops nothing and needs no credentials.

    It uses nothing beyond Windows PowerShell and the module beside it, binds
    to localhost only, and needs no administrative rights. Ctrl+C stops it.

.PARAMETER Port
    TCP port to listen on. Defaults to 8642, the port a run uses, so start this
    on another port while a run is serving the page or simply use that one.

.PARAMETER NoBrowser
    Do not open the page in the default browser.

.EXAMPLE
    .\Show-RemoteProgress.ps1

.EXAMPLE
    .\Show-RemoteProgress.ps1 -Port 9000 -NoBrowser
#>
#Requires -Version 5.1
[CmdletBinding()]
param(
    [ValidateRange(1024, 65535)]
    [int]    $Port = 8642,
    [switch] $NoBrowser
)

$ErrorActionPreference = 'Stop'

Import-Module (Join-Path $PSScriptRoot 'WsusOfflineRemote.psm1') -Force

$liveDir = Join-Path (Join-Path (Join-Path (Get-Root) 'log') 'remote') 'live'

$server = Start-WouProgressServer -LiveDir $liveDir -Port $Port -Open:(-not $NoBrowser)
if ($null -eq $server) {
    throw "Could not listen on http://localhost:$Port/. If a run is already serving the page there, open it in a browser; otherwise pass -Port."
}

Write-Host "Serving remote update progress on $($server.Url)"
Write-Host "Reading $liveDir"
Write-Host 'Press Ctrl+C to stop.'

try {
    while ($true) { Start-Sleep -Seconds 1 }
} finally {
    Stop-WouProgressServer $server
}
