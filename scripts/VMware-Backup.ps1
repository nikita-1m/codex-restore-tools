# VMware Shared Folders can reject long paths even with the extended UNC prefix.
# Keep the directory tree on a local volume and publish a single checked ZIP.
. "$PSScriptRoot/Integrity.ps1"
Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.IO.Compression.FileSystem

function New-BackupWorkspace {
    $path = Join-Path ([IO.Path]::GetTempPath()) ('codex-pack-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $path -ErrorAction Stop | Out-Null
    return $path
}

function Remove-BackupWorkspace {
    param([string]$Path)

    if (!$Path) { return }
    $folder = Get-Item -LiteralPath $Path -Force
    if ($folder.Name -notmatch '^codex-pack-[a-f0-9]{32}$' -or
        $folder.Parent.FullName -ne [IO.Path]::GetTempPath().TrimEnd('\') -or
        ($folder.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw "Unexpected temporary directory: $Path"
    }
    $root = '\\?\' + $folder.FullName
    # Robocopy preserves read-only attributes. Never follow directory links.
    $pending = New-Object 'Collections.Generic.Stack[string]'
    $pending.Push($root)
    while ($pending.Count) {
        foreach ($item in [IO.Directory]::EnumerateFileSystemEntries($pending.Pop())) {
            $attributes = [IO.File]::GetAttributes($item)
            if ($attributes -band [IO.FileAttributes]::ReparsePoint) { continue }
            if ($attributes -band [IO.FileAttributes]::ReadOnly) {
                [IO.File]::SetAttributes($item, $attributes -bxor [IO.FileAttributes]::ReadOnly)
            }
            if ($attributes -band [IO.FileAttributes]::Directory) { $pending.Push($item) }
        }
    }
    [IO.Directory]::Delete($root, $true)
}

function Write-VMwareBackup {
    param([string]$Source, [string]$Destination, [string]$LogPath)

    $archivePath = Join-Path $Destination 'Backup.zip'
    $localZip = Join-Path ([IO.Path]::GetTempPath()) ([guid]::NewGuid().ToString('N') + '.zip')
    $prefix = '\\?\' + $Source.TrimEnd('\') + '\'
    $inventory = [IO.File]::ReadAllLines((Join-Path $Source 'SHA256.txt'))
    try {
        Write-Host 'Packing the local backup...'
        if ($LogPath) { Write-BackupLog $LogPath "Packing $($inventory.Count) entries for $archivePath" }
        $zip = [IO.Compression.ZipFile]::Open($localZip, 'Create')
        try {
            foreach ($row in $inventory) {
                $directory = $row.StartsWith('DIR  ')
                $relative = if ($directory) { $row.Substring(5) } else { $row.Substring(66) }
                $path = $prefix + $relative
                $name = $relative.Replace('\', '/')
                if ($directory) { $name += '/' }
                $entry = $zip.CreateEntry($name, [IO.Compression.CompressionLevel]::Fastest)
                $entry.ExternalAttributes = [int][IO.File]::GetAttributes($path)
                $date = [IO.File]::GetLastWriteTime($path)
                if ($date.Year -ge 1980 -and $date.Year -le 2107) { $entry.LastWriteTime = $date }
                if ($directory) { continue }
                $inputFile = [IO.File]::OpenRead($path)
                try {
                    $outputFile = $entry.Open()
                    try { $inputFile.CopyTo($outputFile) } finally { $outputFile.Dispose() }
                } finally { $inputFile.Dispose() }
            }
            $null = [IO.Compression.ZipFileExtensions]::CreateEntryFromFile($zip, (Join-Path $Source 'SHA256.txt'), 'SHA256.txt')
        } finally { $zip.Dispose() }

        Write-Host 'Checking archived files...'
        if ($LogPath) { Write-BackupLog $LogPath 'Checking archived files against local SHA-256 checksums.' }
        $zip = [IO.Compression.ZipFile]::OpenRead($localZip)
        $hash = [Security.Cryptography.SHA256]::Create()
        try {
            if ($zip.Entries.Count -ne $inventory.Count + 1) { throw 'Incomplete archive.' }
            for ($i = 0; $i -lt $inventory.Count; $i++) {
                $entry = $zip.Entries[$i]
                $relative = $entry.FullName.Replace('/', '\')
                if ($relative.EndsWith('\')) {
                    $actual = 'DIR  ' + $relative.TrimEnd('\')
                } else {
                    $stream = $entry.Open()
                    try { $digest = [BitConverter]::ToString($hash.ComputeHash($stream)).Replace('-', '') }
                    finally { $stream.Dispose() }
                    $actual = "$digest  $relative"
                }
                if ($actual -cne $inventory[$i]) { throw "Incorrect archive entry: $relative" }
            }
        } finally {
            $hash.Dispose()
            $zip.Dispose()
        }

        Write-Host "Copying and verifying $archivePath..."
        if ($LogPath) { Write-BackupLog $LogPath "Copying and verifying $archivePath" }
        [IO.File]::Copy($localZip, $archivePath)
        Copy-Item -LiteralPath (Join-Path $Source 'SOURCE-PATHS.txt') -Destination $Destination
        $outer = @(Get-BackupInventory $Destination)
        $expected = (Get-FileHash -LiteralPath $localZip -Algorithm SHA256).Hash
        if ($outer -cnotcontains "$expected  Backup.zip") { throw 'Shared ZIP checksum mismatch.' }
        $outer | Set-Content -LiteralPath (Join-Path $Destination 'SHA256.txt') -Encoding UTF8
    } finally {
        [IO.File]::Delete($localZip)
    }
}

function Expand-VMwareBackup {
    param([string]$Folder, [string]$Workspace)

    Write-Host 'Unpacking and verifying the local copy...'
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
    [IO.File]::Delete($localZip)
    if (!(Test-Path -LiteralPath (Join-Path $root 'SHA256.txt') -PathType Leaf)) { throw 'Missing archive inventory.' }
    Test-BackupInventory $root
    if ((Get-BackupHomeFolder $root) -ne 'Codex-home') { throw 'Missing archived Codex sessions.' }
    return $root
}
