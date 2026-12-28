# VMware Shared Folders can reject long paths even with the extended UNC prefix.
# Keep the directory tree on a local volume and publish a single checked ZIP.
. "$PSScriptRoot/Integrity.ps1"
. "$PSScriptRoot/../shared/Operation-Cleanup.ps1"
Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.IO.Compression.FileSystem

function New-BackupWorkspace {
    $path = Join-Path ([IO.Path]::GetTempPath()) ('codex-pack-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $path -ErrorAction Stop | Out-Null
    return $path
}

function Remove-BackupWorkspace {
    param([string]$Path, [scriptblock]$Log)
    if ($Path) { Remove-OperationDirectory $Path ([IO.Path]::GetTempPath()) Package -Log $Log }
}

function Expand-VMwareBackup {
    param([string]$Folder, [string]$Workspace, [scriptblock]$OnTick)

    if (!$OnTick) { Write-Host 'Unpacking and verifying the local copy...' }
    $clock = if ($OnTick) { [Diagnostics.Stopwatch]::StartNew() }
    $localZip = Join-Path $Workspace 'Backup.zip'
    [IO.File]::Copy((Join-Path $Folder 'Backup.zip'), $localZip)
    $expected = [IO.File]::ReadAllLines((Join-Path $Folder 'SHA256.txt'))
    $actual = (Get-FileHash -LiteralPath $localZip -Algorithm SHA256).Hash
    if ($expected -cnotcontains "$actual  Backup.zip") { throw 'Local ZIP checksum mismatch.' }
    $root = Join-Path $Workspace 'contents'
    $prefix = '\\?\' + $root + '\'
    [void][IO.Directory]::CreateDirectory($root)
    $zip = [IO.Compression.ZipFile]::OpenRead($localZip)
    try {
        foreach ($entry in $zip.Entries) {
            if ($OnTick -and $clock.ElapsedMilliseconds -ge 1000) { & $OnTick; $clock.Restart() }
            $name = $entry.FullName.Replace('/', '\')
            # Reject absolute paths, traversal, alternate data streams and ambiguous names.
            if ($name -match '(^|\\)(\\|[^\\]*[. ](\\|$))|[:*?"<>|\x00-\x1f]' -or !$name) {
                throw "Invalid archive path: $name"
            }
            $path = $prefix + $name
            if ($name.EndsWith('\')) {
                [void][IO.Directory]::CreateDirectory($path)
                continue
            }
            $outputFile = [IO.File]::Open($path, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write)
            try {
                $inputFile = $entry.Open()
                try { $inputFile.CopyTo($outputFile) } finally { $inputFile.Dispose() }
            } finally { $outputFile.Dispose() }
            [IO.File]::SetLastWriteTimeUtc($path, $entry.LastWriteTime.UtcDateTime)
            $attributes = $entry.ExternalAttributes -band 39
            if ($attributes) { [IO.File]::SetAttributes($path, $attributes) }
        }
    } finally { $zip.Dispose() }
    Remove-TemporaryFile $localZip
    if (!(Test-Path -LiteralPath (Join-Path $root 'SHA256.txt') -PathType Leaf)) { throw 'Missing archive inventory.' }
    Test-BackupInventory $root -OnTick $OnTick
    if ((Get-BackupHomeFolder $root) -ne 'Codex-home') { throw 'Missing archived Codex sessions.' }
    return $root
}
