<#
.SYNOPSIS
    Packs a release tree, downloads included, into zip archives that each fit
    on one disc.

.DESCRIPTION
    Every archive is a complete zip of its own, not a volume of one spanning
    archive: each disc can be read, checked and extracted without the others,
    and one bad disc costs only the files on it. Extracting all of them into
    the same folder puts the whole tree back together, because every archive
    holds its files under the same top folder (the release tree's own name).

    Files are stored, not compressed. Updates are .cab, .msu and .exe files
    that are compressed already, so deflating them again costs hours for
    nothing - and with stored files an archive's size is known before it is
    written, which is what lets the files be packed to the limit safely.

    The files are spread over the archives first-fit by size, largest first,
    which needs the fewest archives. No file is ever split, so a single file
    larger than the limit is an error.

    Previous archives of the same name in the output folder are deleted first,
    so a run that now needs fewer parts leaves no stale extra part behind.

.PARAMETER SourcePath
    The release tree to pack: the folder holding UpdateGenerator.exe.

.PARAMETER OutputPath
    Where the archives go. Created if missing. Must not be the source tree
    itself; a folder inside it is allowed and is left out of the archives.

.PARAMETER MaxSizeMB
    The largest an archive may be, in MB of 1,000,000 bytes - the unit disc
    capacities are sold in. 24000 leaves about 1 GB of a 25 GB Blu-ray free
    for the disc's own file system. A single-layer DVD takes 4400.

.PARAMETER Name
    The archives' base name: <Name>-part<N>of<M>.zip. Defaults to the source
    folder's name.

.EXAMPLE
    .\New-SplitArchive.ps1 -SourcePath D:\wsusofflineCEnew -OutputPath D:\discs -MaxSizeMB 24000
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$SourcePath,
    [Parameter(Mandatory = $true)][string]$OutputPath,
    [ValidateRange(100, 100000000)][long]$MaxSizeMB = 24000,
    [string]$Name
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0

Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.IO.Compression.FileSystem

# Room kept free in every archive for the zip's own records. Per entry: local
# header (30) and central directory header (46), both carrying the name and a
# Zip64 extra field, plus a data descriptor. 512 bytes over the names covers
# all of that with room to spare; the fixed part covers the end records.
$PerEntryOverhead = 512
$PerArchiveOverhead = 1MB

function Format-Size([long]$bytes) {
    if ($bytes -ge 1GB) { return '{0:N2} GB' -f ($bytes / 1e9) }
    return '{0:N1} MB' -f ($bytes / 1e6)
}

$source = (Resolve-Path -LiteralPath $SourcePath).ProviderPath.TrimEnd('\')
if (-not (Test-Path -LiteralPath $source -PathType Container)) {
    throw "Source folder '$SourcePath' not found."
}
if (-not $Name) { $Name = Split-Path -Leaf $source }
if ($Name -match '[\\/:*?"<>|]') { throw "Archive name '$Name' contains characters a file name cannot." }

if (-not (Test-Path -LiteralPath $OutputPath)) {
    New-Item -ItemType Directory -Path $OutputPath | Out-Null
}
$output = (Resolve-Path -LiteralPath $OutputPath).ProviderPath.TrimEnd('\')
if ($output -ieq $source) {
    throw "The output folder must not be the release tree itself."
}
$sourcePrefix = $source + '\'
$outputPrefix = $output + '\'
if ($sourcePrefix.StartsWith($outputPrefix, [StringComparison]::OrdinalIgnoreCase)) {
    throw "The output folder '$output' contains the release tree; choose one outside it."
}

$maxBytes = $MaxSizeMB * 1000000L
$usable = $maxBytes - $PerArchiveOverhead

# --- Collect the files ------------------------------------------------------
Write-Host "Collecting files in '$source'..."
$utf8 = New-Object System.Text.UTF8Encoding($false)
$files = New-Object System.Collections.Generic.List[object]
foreach ($f in Get-ChildItem -LiteralPath $source -Recurse -Force -File) {
    $full = $f.FullName
    # The output folder, when it sits inside the tree, and any ISO images:
    # those are separate products of the same tree, not part of it.
    if ($full.StartsWith($outputPrefix, [StringComparison]::OrdinalIgnoreCase)) { continue }
    $rel = $full.Substring($sourcePrefix.Length)
    if ($rel -like 'iso\*.iso') { continue }
    $entryName = ($Name + '/' + $rel.Replace('\', '/'))
    $cost = $f.Length + $PerEntryOverhead + 2 * $utf8.GetByteCount($entryName)
    $files.Add([pscustomobject]@{
        Path = $full; Entry = $entryName; Length = $f.Length; Cost = $cost; Time = $f.LastWriteTime
    })
}
if ($files.Count -eq 0) { throw "No files found in '$source'." }

$total = ($files | Measure-Object -Property Length -Sum).Sum
Write-Host ("{0:N0} files, {1}." -f $files.Count, (Format-Size $total))

$tooBig = @($files | Where-Object { $_.Cost -gt $usable })
if ($tooBig.Count -gt 0) {
    $list = ($tooBig | ForEach-Object { "  $($_.Entry) ($(Format-Size $_.Length))" }) -join "`n"
    throw "These files are larger than one archive may be ($MaxSizeMB MB) and cannot be split:`n$list"
}

# --- Spread them over the archives: first fit, largest first ----------------
$bins = New-Object System.Collections.Generic.List[object]
foreach ($f in ($files | Sort-Object -Property Length -Descending)) {
    $placed = $false
    foreach ($b in $bins) {
        if ($b.Used + $f.Cost -le $usable) {
            $b.Files.Add($f); $b.Used += $f.Cost; $b.Bytes += $f.Length
            $placed = $true; break
        }
    }
    if (-not $placed) {
        $b = [pscustomobject]@{ Files = (New-Object System.Collections.Generic.List[object]); Used = 0L; Bytes = 0L }
        $b.Files.Add($f); $b.Used = $f.Cost; $b.Bytes = $f.Length
        $bins.Add($b)
    }
}
$count = $bins.Count
Write-Host "Needs $count archive(s) of at most $MaxSizeMB MB."

# --- Room on the output drive -----------------------------------------------
$needed = ($bins | Measure-Object -Property Used -Sum).Sum
$old = @(Get-ChildItem -LiteralPath $output -Filter "$Name-part*.zip" -File -ErrorAction SilentlyContinue)
$freed = 0L
foreach ($o in $old) { $freed += $o.Length }
$drive = [System.IO.DriveInfo]::new([System.IO.Path]::GetPathRoot($output))
if ($drive.IsReady -and ($drive.AvailableFreeSpace + $freed) -lt $needed) {
    throw ("Not enough space in '{0}': {1} needed, {2} free." -f $output, (Format-Size $needed), (Format-Size ($drive.AvailableFreeSpace + $freed)))
}

foreach ($o in $old) {
    Write-Host "Removing previous archive '$($o.Name)'..."
    Remove-Item -LiteralPath $o.FullName -Force
}

# --- Write the archives ------------------------------------------------------
$buffer = New-Object byte[] (4MB)
$written = 0L
$minTime = [datetime]'1980-01-02'
$parts = @()
for ($i = 0; $i -lt $count; $i++) {
    $bin = $bins[$i]
    $partName = '{0}-part{1}of{2}.zip' -f $Name, ($i + 1), $count
    $partPath = Join-Path $output $partName
    Write-Host ("Writing {0} ({1:N0} files, {2})..." -f $partName, $bin.Files.Count, (Format-Size $bin.Bytes))

    $fs = [System.IO.File]::Open($partPath, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::ReadWrite)
    try {
        $zip = New-Object System.IO.Compression.ZipArchive($fs, [System.IO.Compression.ZipArchiveMode]::Create, $true, $utf8)
        try {
            foreach ($f in ($bin.Files | Sort-Object -Property Entry)) {
                $entry = $zip.CreateEntry($f.Entry, [System.IO.Compression.CompressionLevel]::NoCompression)
                # Zip time stamps cannot go before 1980.
                $t = $f.Time; if ($t -lt $minTime) { $t = $minTime }
                $entry.LastWriteTime = $t
                $in = [System.IO.File]::OpenRead($f.Path)
                try {
                    $out = $entry.Open()
                    try {
                        while (($n = $in.Read($buffer, 0, $buffer.Length)) -gt 0) {
                            $out.Write($buffer, 0, $n)
                            $written += $n
                            if ($total -gt 0) {
                                Write-Progress -Activity "Writing $partName" -Status $f.Entry `
                                    -PercentComplete ([int](100 * $written / $total))
                            }
                        }
                    } finally { $out.Dispose() }
                } finally { $in.Dispose() }
            }
        } finally { $zip.Dispose() }
    } finally { $fs.Dispose() }

    $size = (Get-Item -LiteralPath $partPath).Length
    if ($size -gt $maxBytes) {
        throw ("{0} came out at {1} bytes, over the {2} byte limit." -f $partName, $size, $maxBytes)
    }
    $parts += [pscustomobject]@{ Name = $partName; Size = $size; Files = $bin.Files.Count }
}
Write-Progress -Activity 'Writing archives' -Completed

# --- A note to burn alongside each archive -----------------------------------
$readme = Join-Path $output "$Name-README.txt"
$lines = @(
    "$Name - split into $count zip archive(s) of at most $MaxSizeMB MB",
    "Created $(Get-Date -Format 'yyyy-MM-dd HH:mm')",
    '',
    'Each archive is a complete zip file of its own. To restore the release tree,',
    'extract every part into the same folder; together they recreate the folder',
    "'$Name' with all of its files.",
    '',
    'Archives:'
)
foreach ($p in $parts) { $lines += ('  {0}  {1:N0} bytes, {2:N0} files' -f $p.Name, $p.Size, $p.Files) }
[System.IO.File]::WriteAllLines($readme, $lines, $utf8)

Write-Host ''
Write-Host "Done. $count archive(s) in '$output':"
foreach ($p in $parts) { Write-Host ('  {0}  {1}' -f $p.Name, (Format-Size $p.Size)) }
