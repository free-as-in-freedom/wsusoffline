<#
.SYNOPSIS
    Browser-based fleet console for WSUS Offline Update: keeps a list of client
    machines, checks, scans, installs and cleans them up, and shows what is
    happening on each one - including what went wrong and why.

.DESCRIPTION
    Serves cmd\RemoteWebConsole.html on http://localhost:<Port>/ and runs the
    work it is asked for through WsusOfflineRemote.psm1, the same transport
    Invoke-RemoteUpdate.ps1 and Show-RemoteUpdateGui.ps1 use, so a machine
    behaves identically whichever of the three started the run.

    What the console remembers lives in the user profile, not in this tree,
    so it carries over to every newer build of WSUS Offline Update:

        %APPDATA%\WsusOfflineRemote\clients.json   the client list
        %APPDATA%\WsusOfflineRemote\history.json   the last 500 results
        %APPDATA%\WsusOfflineRemote\logs\          a copy of every collected log

    Saved passwords are encrypted with DPAPI for the current Windows user
    (ConvertFrom-SecureString), so only this account on this machine can read
    them back, and they are never sent to the page. Note that an elevated
    prompt opened with a different administrator account has a different
    profile, and therefore a different list.

    The first start imports cmd\remote-targets.txt, when it exists, so a list
    kept for the command line is not typed in twice.

    No run restarts a target, as in the other two front ends. A machine that
    needs a restart is reported as RebootRequired or RecallRequired, and picked
    up by the next Install after it has been rebooted. The Restart button does
    that reboot on request: signed-in users get -RestartDelaySeconds of warning,
    and a machine with a WSUS Offline task running is left alone.

    The listener binds to localhost only. Because the page can start installs,
    every API call must carry a key generated at startup and embedded in the
    page, so another web site open in the same browser cannot drive it.

    Ctrl+C stops the console. Runs still in progress are abandoned on this side;
    their scheduled task keeps going on the target, and the next run there
    reports AlreadyRunning until it has finished.

.PARAMETER Port
    TCP port to listen on. Defaults to 8643, next to the 8642 that
    Invoke-RemoteUpdate.ps1 serves its progress page on.

.PARAMETER Throttle
    How many machines to work on at once. Defaults to 8.

.PARAMETER StagingRoot
    Directory on each target to stage into. Defaults to C:\temp.

.PARAMETER TimeoutMinutes
    Per-machine timeout for an install. A scan uses a third of it, with a
    ten-minute floor, as in Show-RemoteUpdateGui.ps1.

.PARAMETER RestartDelaySeconds
    How long Restart warns anyone signed in to a client before it restarts.
    Defaults to 60.

.PARAMETER ProfileDir
    Where the client list and history are kept. Defaults to
    %APPDATA%\WsusOfflineRemote.

.PARAMETER NoBrowser
    Do not open the page in the default browser.

.EXAMPLE
    .\Show-RemoteWebConsole.ps1

.EXAMPLE
    .\Show-RemoteWebConsole.ps1 -Throttle 4 -NoBrowser
#>
#Requires -Version 5.1
#Requires -RunAsAdministrator
[CmdletBinding()]
param(
    [ValidateRange(1024, 65535)]
    [int]    $Port = 8643,
    [ValidateRange(1, 64)]
    [int]    $Throttle = 8,
    [string] $StagingRoot = 'C:\temp',
    [ValidateRange(1, 1440)]
    [int]    $TimeoutMinutes = 180,
    [ValidateRange(0, 600)]
    [int]    $RestartDelaySeconds = 60,
    [string] $ProfileDir = (Join-Path $env:APPDATA 'WsusOfflineRemote'),
    [switch] $NoBrowser
)

$ErrorActionPreference = 'Stop'

$modulePath = Join-Path $PSScriptRoot 'WsusOfflineRemote.psm1'
Import-Module $modulePath -Force

$cfg       = Get-WouRemoteConfig
$root      = Get-Root
$clientDir = Get-ClientDir -Root $root
$iniPath   = Join-Path $clientDir 'UpdateInstaller.ini'
$logDir    = Join-Path (Join-Path $root 'log') 'remote'
$liveDir   = Join-Path $logDir 'live'
$pagePath  = Join-Path $PSScriptRoot 'RemoteWebConsole.html'

if (-not (Test-Path -LiteralPath (Join-Path $clientDir 'cmd\DoUpdate.cmd'))) {
    throw "Client tree not found at '$clientDir'. Run UpdateGenerator first."
}
if (-not (Test-Path -LiteralPath $pagePath)) {
    throw "'$pagePath' not found - copy it beside this script."
}
if ($StagingRoot -match '\s' -or -not ($StagingRoot -match '^[A-Za-z]:\\')) {
    throw "-StagingRoot must be a local absolute path without spaces, e.g. C:\temp (got '$StagingRoot')."
}

$scanTimeout = [Math]::Max(10, [int][Math]::Floor($TimeoutMinutes / 3))

$flagWarnings = @()
$installFlags = Get-UpdateFlags -IniPath $iniPath -ClientDir $clientDir `
                    -WarningVariable flagWarnings -WarningAction SilentlyContinue
$scanFlags    = Get-UpdateFlags -IniPath $iniPath -ClientDir $clientDir -ScanOnly `
                    -WarningVariable +flagWarnings -WarningAction SilentlyContinue

Write-Host 'Measuring the payload ...'
$payloadBytes = 0
$measured = Get-ChildItem -LiteralPath $clientDir -Recurse -File -Force -ErrorAction SilentlyContinue |
                Measure-Object -Property Length -Sum
if ($measured) { $payloadBytes = [double] $measured.Sum }

$script:Tree = [ordered]@{
    Root      = $root
    ClientDir = $clientDir
    PayloadGB = [Math]::Round($payloadBytes / 1GB, 1)
    Flags     = $installFlags
    ScanFlags = $scanFlags
    Warnings  = @($flagWarnings | ForEach-Object { "$($_.Message)" } | Select-Object -Unique)
    Profile   = $ProfileDir
    Staging   = $StagingRoot
    Throttle  = $Throttle
    RestartDelay = $RestartDelaySeconds
    Computer  = $env:COMPUTERNAME
}

# ------------------------------------------------------------- persistence --

$profileLogs = Join-Path $ProfileDir 'logs'
$clientsFile = Join-Path $ProfileDir 'clients.json'
$historyFile = Join-Path $ProfileDir 'history.json'
$null = New-Item -ItemType Directory -Path $profileLogs -Force

function Save-JsonFile {
    # Written aside and moved into place, so a console killed mid-write leaves
    # the previous file rather than half of a new one.
    param([string] $Path, $Value)
    $tmp = "$Path.tmp"
    [System.IO.File]::WriteAllText($tmp, (ConvertTo-Json -InputObject $Value -Depth 8),
                                   (New-Object System.Text.UTF8Encoding $false))
    Move-Item -LiteralPath $tmp -Destination $Path -Force
}

function Read-JsonArray {
    # ConvertFrom-Json in 5.1 emits a JSON array as one object, so it is piped
    # through the pipeline once to enumerate it.
    param([string] $Path)
    if (-not (Test-Path -LiteralPath $Path)) { return @() }
    $text = [System.IO.File]::ReadAllText($Path)
    if (-not $text.Trim()) { return @() }
    return @((ConvertFrom-Json $text) | ForEach-Object { $_ })
}

function New-ClientRecord {
    # Baseline is the newest state of the machine known since its last run, and
    # Changed records a Check that found it had gone back from there - see
    # Update-ClientBaseline.
    param([string] $Name, [string] $Note, [string] $UserName, [string] $Password,
          $Added = (Get-Date).ToString('o'), $LastCheck = $null, $Baseline = $null, $Changed = $null)
    return [pscustomobject]@{
        Name      = $Name
        Note      = $Note
        UserName  = $UserName
        Password  = $Password
        Added     = $Added
        LastCheck = $LastCheck
        Baseline  = $Baseline
        Changed   = $Changed
    }
}

$script:Clients = New-Object System.Collections.Generic.List[object]
foreach ($c in (Read-JsonArray $clientsFile)) {
    if (-not $c.Name) { continue }
    $script:Clients.Add((New-ClientRecord -Name $c.Name -Note $c.Note -UserName $c.UserName `
                            -Password $c.Password -Added $c.Added -LastCheck $c.LastCheck `
                            -Baseline $c.Baseline -Changed $c.Changed))
}

function ConvertTo-BuildVersion {
    # '26100.4061' or '26100' as something that compares numerically.
    param([string] $Build)
    $parts = @($Build -split '\.' | Where-Object { $_ -match '^\d+$' })
    if (-not $parts) { return $null }
    if ($parts.Count -eq 1) { $parts += '0' }
    return [version] ($parts[0..1] -join '.')
}

function Update-ClientBaseline {
    <#
        Compares what a Check or a run just read with the client's Baseline and
        moves the Baseline on. Returns the reasons the machine looks rolled back
        - a snapshot reverted, a backup restored, updates taken off - or none.

        -Run marks a finished Scan or Install: the Baseline starts again from
        what that run saw, and any earlier rollback is answered by it. A Check
        compares first:

          - a last boot more than two minutes before the Baseline's: a real
            restart only ever moves it forward, a reverted snapshot boots at
            the time it was taken;
          - a lower build or revision: a cumulative update or a feature
            upgrade came off;
          - a shorter wsusofflineupdate.log than an install left: DoUpdate.cmd
            only appends to it.

        A reading that is missing (WMI blocked) is not compared, and does not
        wipe the Baseline's value either.
    #>
    param($Client, [string] $OsBuild, $LastBoot, $UpdateLogBytes, [switch] $Run)

    $old = $Client.Baseline
    $reasons = @()
    if ($old -and -not $Run) {
        if ($LastBoot -and $old.LastBoot -and
            ([datetime] $LastBoot) -lt ([datetime] $old.LastBoot).AddMinutes(-2)) {
            $reasons += ('booted {0:g}, before the {1:g} boot seen earlier' -f ([datetime] $LastBoot), ([datetime] $old.LastBoot))
        }
        $new = ConvertTo-BuildVersion $OsBuild
        $was = ConvertTo-BuildVersion $old.OsBuild
        if ($new -and $was) {
            # Compare revisions only when both readings have one.
            $lower = if ("$OsBuild" -match '\.' -and "$($old.OsBuild)" -match '\.') { $new -lt $was } else { $new.Major -lt $was.Major }
            if ($lower) { $reasons += "build went back from $($old.OsBuild) to $OsBuild" }
        }
        if ($null -ne $UpdateLogBytes -and $null -ne $old.UpdateLogBytes -and
            [int64] $UpdateLogBytes -lt [int64] $old.UpdateLogBytes) {
            $reasons += 'its update log is shorter than the last install left it'
        }
    }

    $Client.Baseline = [pscustomobject]@{
        OsBuild        = if ($OsBuild) { $OsBuild } elseif ($old -and -not $reasons) { $old.OsBuild } else { $null }
        LastBoot       = if ($LastBoot) { ([datetime] $LastBoot).ToString('o') } elseif ($old -and -not $reasons) { $old.LastBoot } else { $null }
        UpdateLogBytes = if ($null -ne $UpdateLogBytes) { [int64] $UpdateLogBytes } elseif ($old -and -not $reasons) { $old.UpdateLogBytes } else { $null }
    }
    if ($Run) {
        $Client.Changed = $null
    } elseif ($reasons) {
        $Client.Changed = [pscustomobject]@{ At = (Get-Date).ToString('o'); Reasons = @($reasons) }
    }
    return $reasons
}

$script:History = New-Object System.Collections.Generic.List[object]
foreach ($h in (Read-JsonArray $historyFile)) { $script:History.Add($h) }

# ToArray(), never @($list): on a generic List, PowerShell 5.1's array
# subexpression throws "Argument types do not match".
function Save-Clients { Save-JsonFile $clientsFile $script:Clients.ToArray() }
function Save-History {
    while ($script:History.Count -gt 500) { $script:History.RemoveAt(0) }
    Save-JsonFile $historyFile $script:History.ToArray()
}

function Get-Client {
    param([string] $Name)
    foreach ($c in $script:Clients) { if ($c.Name -eq $Name) { return $c } }
    return $null
}

# First start: take over the command line's list rather than make the operator
# type it again.
if (-not (Test-Path -LiteralPath $clientsFile)) {
    $legacy = Join-Path $PSScriptRoot 'remote-targets.txt'
    if (Test-Path -LiteralPath $legacy) {
        foreach ($n in (Resolve-TargetList -File $legacy)) {
            if (-not (Get-Client $n)) {
                $script:Clients.Add((New-ClientRecord -Name $n -Note 'Imported from remote-targets.txt'))
            }
        }
        Write-Host "Imported $($script:Clients.Count) client(s) from $legacy"
    }
    Save-Clients
}

function Get-ClientCredential {
    # A bare user name is taken as a local account of the client itself, which
    # is what a workgroup machine needs; DOMAIN\user and user@domain pass as is.
    param($Client)
    if (-not $Client.UserName -or -not $Client.Password) { return $null }
    $user = $Client.UserName
    if ($user -notmatch '[\\@]') { $user = "$($Client.Name)\$user" }
    $secure = ConvertTo-SecureString -String $Client.Password
    return New-Object System.Management.Automation.PSCredential($user, $secure)
}

# ------------------------------------------------------------------- work --

# One worker for every kind of job: each job imports the module for itself,
# because Start-Job cannot see this session's functions.
$script:Worker = {
    param([string] $ModulePath, [string] $Command, [hashtable] $Params)
    Import-Module $ModulePath -Force -ErrorAction Stop
    & $Command @Params
}

$script:Queue = New-Object System.Collections.Queue
$script:Ops   = @{}          # client name -> @{ Kind; State; Since; Job }

function Add-HistoryEntry {
    param([hashtable] $Entry)
    $Entry['Id']       = [guid]::NewGuid().ToString('N').Substring(0, 12)
    $Entry['Finished'] = (Get-Date).ToString('o')
    $Entry['Tree']     = $root
    $script:History.Add([pscustomobject] $Entry)
    Save-History
}

function Add-Work {
    param([string] $Name, [string] $Kind)
    $script:Ops[$Name] = @{ Kind = $Kind; State = 'Queued'; Since = Get-Date; Job = $null }
    $script:Queue.Enqueue(@{ Name = $Name; Kind = $Kind })
    if ($Kind -in 'Scan', 'Install') {
        Write-WouLiveStatus -LogDir $logDir -ComputerName $Name -Mode $Kind -Phase 'Queued'
    }
}

function Start-QueuedWork {
    while ($script:Queue.Count -gt 0) {
        $running = @($script:Ops.Values | Where-Object { $_.State -eq 'Running' }).Count
        if ($running -ge $Throttle) { return }

        $item = $script:Queue.Dequeue()
        $op   = $script:Ops[$item.Name]
        # Cancelled or removed while it waited.
        if ($null -eq $op -or $op.State -ne 'Queued' -or $op.Kind -ne $item.Kind) { continue }
        $client = Get-Client $item.Name
        if ($null -eq $client -and $item.Kind -ne 'Cancel') { $script:Ops.Remove($item.Name); continue }

        $cred = if ($client) { Get-ClientCredential $client } else { $null }
        switch ($item.Kind) {
            'Check' {
                $command = 'Test-WouTarget'
                $params  = @{ ComputerName = $item.Name; StagingRoot = $StagingRoot; Credential = $cred }
            }
            'Cleanup' {
                $command = 'Remove-WouStaging'
                $params  = @{ ComputerName = $item.Name; StagingRoot = $StagingRoot; Credential = $cred }
            }
            'Cancel' {
                $command = 'Stop-WouRun'
                $params  = @{ ComputerName = $item.Name; Mode = 'Both'; Credential = $cred }
            }
            'Restart' {
                $command = 'Restart-WouTarget'
                $params  = @{ ComputerName = $item.Name; DelaySeconds = $RestartDelaySeconds; Credential = $cred }
            }
            default {
                $isScan  = $item.Kind -eq 'Scan'
                $command = 'Invoke-HostRun'
                $params  = @{
                    TargetHost     = $item.Name
                    Mode           = $item.Kind
                    PayloadSource  = $clientDir
                    StagingRoot    = $StagingRoot
                    Flags          = $(if ($isScan) { $scanFlags } else { $installFlags })
                    TimeoutMinutes = $(if ($isScan) { $scanTimeout } else { $TimeoutMinutes })
                    PollSeconds    = $cfg.PollSeconds
                    KeepPayload    = [bool] $op.KeepPayload
                    PayloadBytes   = $payloadBytes
                    LogDir         = $logDir
                    Stamp          = (Get-Date -Format 'yyyyMMdd-HHmmss')
                    Credential     = $cred
                }
            }
        }
        $op.Job   = Start-Job -Name "$($item.Kind):$($item.Name)" -ScriptBlock $script:Worker `
                              -ArgumentList $modulePath, $command, $params
        $op.State = 'Running'
        $op.Since = Get-Date
    }
}

function Copy-ToProfileLog {
    param([string] $Path, [string] $Name, [string] $Kind)
    if (-not $Path -or -not (Test-Path -LiteralPath $Path)) { return $null }
    $file = '{0}-{1}-{2}.log' -f ($Name -replace '[^\w\.\-]', '_'), (Get-Date -Format 'yyyyMMdd-HHmmss'), $Kind.ToLower()
    try {
        Copy-Item -LiteralPath $Path -Destination (Join-Path $profileLogs $file) -Force
        return $file
    } catch {
        return $null
    }
}

function Complete-Work {
    param([string] $Name, [hashtable] $Op)

    $job = $Op.Job
    $out = @(Receive-Job -Job $job -ErrorAction SilentlyContinue)
    $res = $out | Where-Object { $_ -is [psobject] -and $_.PSObject.Properties['ComputerName'] } |
               Select-Object -Last 1
    $why = $null
    if (-not $res) {
        $why = if ($job.ChildJobs.Count -and $job.ChildJobs[0].JobStateInfo.Reason) {
            $job.ChildJobs[0].JobStateInfo.Reason.Message
        } elseif ($job.ChildJobs.Count -and $job.ChildJobs[0].Error.Count) {
            "$($job.ChildJobs[0].Error[0])"
        } else {
            "The job ended without a result ($($job.State))."
        }
    }
    Remove-Job -Job $job -Force -ErrorAction SilentlyContinue

    $entry = @{ Name = $Name; Kind = $Op.Kind; Started = $Op.Since.ToString('o')
                Seconds = [int] ((Get-Date) - $Op.Since).TotalSeconds }

    switch ($Op.Kind) {
        'Check' {
            if ($res) {
                $status = if ($res.AdminShare) { if ($res.Busy) { 'Busy' } else { 'Ready' } }
                          elseif ($res.Reachable) { 'NoAdminShare' } else { 'Unreachable' }
                $boot = $null
                if ($res.LastBootUpTime) { try { $boot = ([datetime] $res.LastBootUpTime).ToString('o') } catch { } }
                $check = [pscustomobject]@{
                    At         = (Get-Date).ToString('o')
                    Status     = $status
                    Reachable  = [bool] $res.Reachable
                    AdminShare = [bool] $res.AdminShare
                    FreeGB     = $res.FreeGB
                    OsCaption  = $res.OsCaption
                    OsVersion  = $res.OsVersion
                    OsBuild    = $res.OsBuild
                    LastBoot   = $boot
                    Busy       = [bool] $res.Busy
                    Note       = $res.Note
                    Fix        = $res.Fix
                }
                $client = Get-Client $Name
                $changed = @()
                if ($client) {
                    $client.LastCheck = $check
                    if ($res.AdminShare) {
                        $changed = @(Update-ClientBaseline -Client $client -OsBuild $res.OsBuild `
                                         -LastBoot $res.LastBootUpTime -UpdateLogBytes $res.UpdateLogBytes)
                    }
                    Save-Clients
                }
                $entry.Status = $status
                $entry.Detail = if ($res.Note) { $res.Note } elseif ($res.Busy) { "Task $($res.BusyTask) is running." }
                                elseif ($res.WmiOpened) { 'Enabled the WMI firewall rules on the client.' } else { $null }
                if ($changed) {
                    $entry.Detail = (@("Changed since its last run: $($changed -join '; '). Scan it again.", $entry.Detail) |
                                     Where-Object { $_ }) -join ' '
                }
                if ($res.Note -and $res.Fix) { $entry.Fix = $res.Fix }
            } else {
                $entry.Status = 'Failed'; $entry.Detail = $why
            }
        }
        'Cleanup' {
            $entry.Status = if ($res) { $res.Status } else { 'Failed' }
            $entry.Detail = if ($res) { $res.Detail } else { $why }
        }
        'Restart' {
            $entry.Status = if ($res) { $res.Status } else { 'Failed' }
            $entry.Detail = if ($res) { $res.Detail } else { $why }
        }
        'Cancel' {
            $entry.Status = 'Cancelled'
            $entry.Detail = if ($res) { "Ended $($res.TasksEnded) scheduled task(s) on the target." } else { $why }
        }
        default {
            if ($res) {
                $entry.Status   = $res.Status
                $entry.ExitCode = $res.ExitCode
                $entry.Errors   = $res.Errors
                $entry.Detail   = $res.Detail
                if ($res.WmiOpened) {
                    $entry.Detail = (@('Enabled the WMI firewall rules on the client.', $res.Detail) | Where-Object { $_ }) -join ' '
                }
                # Only a run that got as far as the task on the client says
                # anything about its state; one that never connected must not
                # clear a rollback a Check found.
                $client = Get-Client $Name
                if ($client -and $res.Log) {
                    $null = Update-ClientBaseline -Client $client -OsBuild $res.OsBuild `
                                -LastBoot $res.LastBootUpTime -UpdateLogBytes $res.UpdateLogBytes -Run
                    Save-Clients
                }
                $entry.LogFile  = Copy-ToProfileLog -Path $res.Log -Name $Name -Kind $Op.Kind
                if ($entry.LogFile) {
                    $found = Select-String -LiteralPath (Join-Path $profileLogs $entry.LogFile) `
                                 -Pattern 'Found Microsoft Windows version (\S+)' -ErrorAction SilentlyContinue |
                             Select-Object -First 1
                    if ($found) { $entry.OsVersion = $found.Matches[0].Groups[1].Value }
                }
                if ($res.Scan) {
                    $entry.Scan = [pscustomobject]@{
                        Applicable   = $res.Scan.Applicable
                        NotInPayload = $res.Scan.NotInPayload
                        Excluded     = $res.Scan.Excluded
                        Updates      = @($res.Scan.Updates | ForEach-Object {
                            [pscustomobject]@{ KB = $_.KB; Have = [bool] $_.InPayload; Reason = $_.Reason }
                        })
                    }
                }
            } else {
                $entry.Status = 'Failed'; $entry.Detail = $why
                Write-WouLiveStatus -LogDir $logDir -ComputerName $Name -Mode $Op.Kind -Phase 'Done' `
                                    -Started $Op.Since -Status 'Failed' -Detail $why
            }
        }
    }
    Add-HistoryEntry $entry
    Write-Host ("[{0}] {1} {2}{3}" -f $Name, $Op.Kind, $entry.Status,
                $(if ($entry.Detail) { " - $($entry.Detail)" } else { '' }))
}

function Update-Work {
    foreach ($name in @($script:Ops.Keys)) {
        $op = $script:Ops[$name]
        if ($op.State -ne 'Running') { continue }
        if ($op.Job.State -notin 'Completed', 'Failed', 'Stopped') { continue }
        $script:Ops.Remove($name)
        Complete-Work -Name $name -Op $op
    }
    Start-QueuedWork
}

function Stop-ClientWork {
    param([string] $Name)
    $op = $script:Ops[$Name]
    if ($null -eq $op -or $op.Kind -eq 'Cancel') { return $false }

    $wasRun = $op.Kind -in 'Scan', 'Install'
    if ($op.Job) {
        Stop-Job -Job $op.Job -ErrorAction SilentlyContinue
        Remove-Job -Job $op.Job -Force -ErrorAction SilentlyContinue
    }
    $script:Ops.Remove($Name)
    if ($wasRun) {
        Write-WouLiveStatus -LogDir $logDir -ComputerName $Name -Mode $op.Kind -Phase 'Done' `
                            -Started $op.Since -Status 'Cancelled' -Detail 'Cancelled from the web console.'
    }
    if ($op.State -eq 'Running' -and $wasRun) {
        # The job is gone, but the scheduled task it started is still running on
        # the target - end it there too.
        Add-Work -Name $Name -Kind 'Cancel'
    } else {
        Add-HistoryEntry @{ Name = $Name; Kind = $op.Kind; Status = 'Cancelled'
                            Started = $op.Since.ToString('o'); Detail = 'Cancelled before it started.' }
    }
    return $true
}

# -------------------------------------------------------------------- api --

function Read-LiveStatus {
    param([string] $Name)
    $file = Join-Path $liveDir (($Name -replace '[^\w\.\-]', '_') + '.json')
    if (-not (Test-Path -LiteralPath $file)) { return $null }
    try { return ConvertFrom-Json ([System.IO.File]::ReadAllText($file)) } catch { return $null }
}

function Get-HistorySummary {
    # The scan's update list is left out of the overview; the client's own
    # history call returns it.
    param($Entry)
    if ($null -eq $Entry) { return $null }
    return $Entry | Select-Object -Property * -ExcludeProperty Scan |
           Add-Member -NotePropertyName ScanSummary -NotePropertyValue $(
               if ($Entry.Scan) { [pscustomobject]@{ Applicable = $Entry.Scan.Applicable; NotInPayload = $Entry.Scan.NotInPayload } }
           ) -PassThru
}

function Get-State {
    $clients = foreach ($c in $script:Clients) {
        $mine = @($script:History | Where-Object { $_.Name -eq $c.Name })
        $lastRun = $mine | Where-Object { $_.Kind -in 'Scan', 'Install' } | Select-Object -Last 1
        # A restart since the last run answers its RebootRequired/RecallRequired.
        $restart = $mine | Where-Object { $_.Kind -eq 'Restart' -and $_.Status -eq 'Restarting' } | Select-Object -Last 1
        if ($restart -and $lastRun -and [datetime] $restart.Finished -lt [datetime] $lastRun.Finished) { $restart = $null }
        $op = $script:Ops[$c.Name]
        [pscustomobject]@{
            Name        = $c.Name
            Note        = $c.Note
            UserName    = $c.UserName
            HasPassword = [bool] $c.Password
            Added       = $c.Added
            LastCheck   = $c.LastCheck
            Op          = if ($op) { [pscustomobject]@{ Kind = $op.Kind; State = $op.State; Since = $op.Since.ToString('o') } } else { $null }
            Live        = Read-LiveStatus $c.Name
            LastRun     = Get-HistorySummary $lastRun
            RestartedAt = if ($restart) { $restart.Finished } else { $null }
            Changed     = $c.Changed
            Last        = Get-HistorySummary ($mine | Select-Object -Last 1)
            OsVersion   = ($mine | Where-Object { $_.OsVersion } | Select-Object -Last 1).OsVersion
        }
    }
    $recent = @($script:History | Select-Object -Last 60 | ForEach-Object { Get-HistorySummary $_ })
    [array]::Reverse($recent)
    return [pscustomobject]@{
        Now     = (Get-Date).ToString('o')
        Tree    = $script:Tree
        Queued  = $script:Queue.Count
        Clients = @($clients)
        Recent  = $recent
    }
}

function Read-Body {
    param($Request)
    $reader = New-Object System.IO.StreamReader($Request.InputStream, [System.Text.Encoding]::UTF8)
    try { $text = $reader.ReadToEnd() } finally { $reader.Dispose() }
    if (-not $text.Trim()) { return [pscustomobject]@{} }
    return ConvertFrom-Json $text
}

function Send-Body {
    param($Context, [int] $Code, [string] $Type, [string] $Body)
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($Body)
    $resp  = $Context.Response
    $resp.StatusCode      = $Code
    $resp.ContentType     = $Type
    $resp.ContentLength64 = $bytes.Length
    $resp.Headers['Cache-Control'] = 'no-store'
    $resp.OutputStream.Write($bytes, 0, $bytes.Length)
    $resp.OutputStream.Close()
}

function Send-Json {
    param($Context, $Value, [int] $Code = 200)
    Send-Body $Context $Code 'application/json; charset=utf-8' (ConvertTo-Json -InputObject $Value -Depth 8 -Compress)
}

function Test-HostName {
    param([string] $Name)
    return ($Name -and $Name.Length -le 253 -and $Name -match '^[A-Za-z0-9][A-Za-z0-9\.\-_]*$')
}

function Invoke-Api {
    param($Context, [string] $Path)
    $req = $Context.Request

    switch ($Path) {
        '/api/state' {
            Send-Json $Context (Get-State)
        }

        '/api/history' {
            $name = $req.QueryString['name']
            $list = @($script:History | Where-Object { $_.Name -eq $name })
            [array]::Reverse($list)
            Send-Json $Context ([pscustomobject]@{ Name = $name; Entries = $list })
        }

        '/api/log' {
            $file = $req.QueryString['file']
            $path = if ($file -and $file -match '^[\w\.\-]+\.log$') { Join-Path $profileLogs $file } else { $null }
            if ($path -and (Test-Path -LiteralPath $path)) {
                Send-Body $Context 200 'text/plain; charset=utf-8' ([System.IO.File]::ReadAllText($path))
            } else {
                Send-Body $Context 404 'text/plain' 'That log is no longer available.'
            }
        }

        '/api/clients/save' {
            $b = Read-Body $req
            $name = "$($b.Name)".Trim()
            $orig = "$($b.OriginalName)".Trim()
            if (-not (Test-HostName $name)) {
                Send-Json $Context @{ ok = $false; message = "'$name' is not a valid host name or IP address." } 400; return
            }
            $existing = if ($orig) { Get-Client $orig } else { $null }
            $clash    = Get-Client $name
            if ($clash -and $clash -ne $existing) {
                Send-Json $Context @{ ok = $false; message = "$name is already in the list." } 409; return
            }
            if ($existing -and $orig -ne $name -and $script:Ops[$orig]) {
                Send-Json $Context @{ ok = $false; message = "$orig is busy; rename it when it has finished." } 409; return
            }
            if (-not $existing) {
                $existing = New-ClientRecord -Name $name
                $script:Clients.Add($existing)
            }
            $existing.Name     = $name
            $existing.Note     = "$($b.Note)".Trim()
            $existing.UserName = "$($b.UserName)".Trim()
            if ($b.ClearPassword -or -not $existing.UserName) {
                $existing.Password = $null
            } elseif ("$($b.Password)") {
                $existing.Password = ConvertTo-SecureString -String "$($b.Password)" -AsPlainText -Force |
                                     ConvertFrom-SecureString
            }
            Save-Clients
            Send-Json $Context @{ ok = $true; message = "Saved $name." }
        }

        '/api/clients/remove' {
            $b = Read-Body $req
            $removed = @(); $busy = @()
            foreach ($n in @($b.Names)) {
                $c = Get-Client "$n"
                if (-not $c) { continue }
                if ($script:Ops["$n"]) { $busy += "$n"; continue }
                $null = $script:Clients.Remove($c)
                $removed += "$n"
            }
            Save-Clients
            $msg = "Removed $($removed.Count) client(s)."
            if ($busy) { $msg += " Busy, not removed: $($busy -join ', ')." }
            Send-Json $Context @{ ok = $true; message = $msg }
        }

        '/api/action' {
            $b = Read-Body $req
            $action = "$($b.Action)"
            $names  = @($b.Names | ForEach-Object { "$_" } | Where-Object { Get-Client $_ })
            if (-not $names) { Send-Json $Context @{ ok = $false; message = 'Select at least one client.' } 400; return }

            if ($action -eq 'Cancel') {
                $done = @($names | Where-Object { Stop-ClientWork $_ })
                Send-Json $Context @{ ok = $true; message = "Cancelling $($done.Count) client(s)." }
                return
            }
            if ($action -notin 'Check', 'Scan', 'Install', 'Cleanup', 'Restart') {
                Send-Json $Context @{ ok = $false; message = "Unknown action '$action'." } 400; return
            }
            $started = @(); $skipped = @()
            foreach ($n in $names) {
                if ($script:Ops[$n]) { $skipped += $n; continue }
                Add-Work -Name $n -Kind $action
                $script:Ops[$n].KeepPayload = [bool] $b.KeepPayload
                $started += $n
            }
            Start-QueuedWork
            $msg = "$action queued for $($started.Count) client(s)."
            if ($skipped) { $msg += " Already busy: $($skipped -join ', ')." }
            Send-Json $Context @{ ok = $true; message = $msg }
        }

        default {
            Send-Body $Context 404 'text/plain' 'Not found'
        }
    }
}

# ----------------------------------------------------------------- server --

# Guards every API call. A page from another site can send requests to
# localhost, but it cannot read this page, so it cannot learn the key.
$keyBytes = New-Object byte[] 16
[System.Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($keyBytes)
$token  = -join ($keyBytes | ForEach-Object { $_.ToString('x2') })
$page   = [System.IO.File]::ReadAllText($pagePath).Replace('__WOU_TOKEN__', $token)
$prefix = "http://localhost:$Port/"

$listener = New-Object System.Net.HttpListener
$listener.Prefixes.Add($prefix)
try {
    $listener.Start()
} catch {
    throw "Could not listen on $prefix ($($_.Exception.Message)). Is the console already open? Try -Port."
}

Write-Host ''
Write-Host 'WSUS Offline Update - web console'
Write-Host ('-' * 74)
Write-Host ("Console      : {0}" -f $prefix)
Write-Host ("Payload      : {0} ({1:N1} GB)" -f $clientDir, ($payloadBytes / 1GB))
Write-Host ("Options      : {0}" -f $(if ($installFlags) { $installFlags } else { '(none)' }))
Write-Host ("Clients      : {0} saved in {1}" -f $script:Clients.Count, $ProfileDir)
Write-Host ('-' * 74)
Write-Host 'Press Ctrl+C to stop.'
foreach ($w in $script:Tree.Warnings) { Write-Warning $w }

if (-not $NoBrowser) {
    # Through explorer.exe, so an elevated console does not start an elevated browser.
    try { Start-Process -FilePath 'explorer.exe' -ArgumentList $prefix } catch { }
}

$pending  = $null
$nextTick = Get-Date
try {
    while ($listener.IsListening) {
        if ($null -eq $pending) { $pending = $listener.BeginGetContext($null, $null) }

        if ($pending.AsyncWaitHandle.WaitOne(250)) {
            $ctx = $null
            try { $ctx = $listener.EndGetContext($pending) } catch { }
            $pending = $null
            if ($ctx) {
                try {
                    $path = $ctx.Request.Url.AbsolutePath
                    $hostOk = $ctx.Request.UserHostName -in "localhost:$Port", "127.0.0.1:$Port"
                    if (-not $hostOk) {
                        Send-Body $ctx 403 'text/plain' 'Forbidden'
                    } elseif ($path -eq '/') {
                        Send-Body $ctx 200 'text/html; charset=utf-8' $page
                    } elseif ($path.StartsWith('/api/')) {
                        if ($ctx.Request.Headers['X-WOU-Token'] -ne $token) {
                            Send-Body $ctx 403 'text/plain' 'Missing or wrong key - reload the page.'
                        } elseif ($ctx.Request.HttpMethod -eq 'POST' -or $path -in '/api/state', '/api/history', '/api/log') {
                            Invoke-Api -Context $ctx -Path $path
                        } else {
                            Send-Body $ctx 405 'text/plain' 'Method not allowed'
                        }
                    } else {
                        Send-Body $ctx 404 'text/plain' 'Not found'
                    }
                } catch {
                    Write-Warning "Request $($ctx.Request.Url.AbsolutePath) failed: $($_.Exception.Message)"
                    try { Send-Json $ctx @{ ok = $false; message = $_.Exception.Message } 500 } catch { }
                }
            }
        }

        if ((Get-Date) -ge $nextTick) {
            try { Update-Work } catch { Write-Warning "Work update failed: $($_.Exception.Message)" }
            $nextTick = (Get-Date).AddSeconds(1)
        }
    }
} finally {
    $listener.Stop()
    $listener.Close()
    foreach ($op in @($script:Ops.Values)) {
        if ($op.Job) {
            Stop-Job -Job $op.Job -ErrorAction SilentlyContinue
            Remove-Job -Job $op.Job -Force -ErrorAction SilentlyContinue
        }
    }
}
