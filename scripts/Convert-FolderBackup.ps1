# Explicit, one-at-a-time conversion of a completed, checksummed folder backup.
[CmdletBinding()]
param([Parameter(Mandatory)][string]$BackupPath)

$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/backup/Backup-Catalog.ps1"
. "$PSScriptRoot/backup/DirectZip.ps1"
$source = Get-Item -LiteralPath $BackupPath -Force
if (!$source.PSIsContainer -or !$source.Parent -or ($source.Attributes -band [IO.FileAttributes]::ReparsePoint) -or
    !(Test-Path -LiteralPath "$($source.FullName)\VERIFIED.txt" -PathType Leaf) -or
    !(Test-Path -LiteralPath "$($source.FullName)\SHA256.txt" -PathType Leaf) -or
    !(Test-Path -LiteralPath "$($source.FullName)\SOURCE-PATHS.txt" -PathType Leaf)) {
    throw 'Choose a completed folder backup with source paths and SHA-256 checksums.'
}
$path = $source.FullName
$selected = Get-RestorableBackup $path
if ($selected.Packed -or $selected.HomeFolder -ne 'Codex-home') { throw 'Select an unpacked Codex-home backup.' }
$parent = $source.Parent.FullName
$converted = Join-Path $parent 'converted'
$retained = Join-Path $parent 'originals'
foreach ($folder in $converted,$retained) {
    if ($folder -eq $path -or ((Test-Path -LiteralPath $folder) -and
        ([IO.File]::GetAttributes($folder) -band [IO.FileAttributes]::ReparsePoint))) {
        throw "Unsafe conversion location: $folder"
    }
}
$target = Join-Path $converted $source.Name
$original = Join-Path $retained $source.Name
if ((Test-Path -LiteralPath $target) -or (Test-Path -LiteralPath $original)) { throw 'A previous conversion exists. No changes made.' }
Test-BackupInventory $path
$manifestHash = (Get-FileHash -LiteralPath "$path\SHA256.txt").Hash
$null = [IO.Directory]::CreateDirectory($converted)
Write-DirectBackup -Sources ([ordered]@{''=$path}) -Destination $target -ConversionSource $path
$zipHash = (Get-FileHash -LiteralPath "$target\SHA256.txt").Hash
Write-Host "Verified ZIP backup: $target"
Write-Host "Installing it at $path will move the original to $original."
if ((Read-Host 'Type INSTALL to switch to the ZIP, or Enter to keep the original in place') -cne 'INSTALL') { return }

# Refuse a stale conversion if the source changed during the prompt.
Test-BackupInventory $target
if ((Get-FileHash -LiteralPath "$target\SHA256.txt").Hash -ne $zipHash) { throw 'Converted backup changed.' }
Test-BackupInventory $path
if ((Get-FileHash -LiteralPath "$path\SHA256.txt").Hash -ne $manifestHash) { throw 'Original inventory changed.' }
$null = [IO.Directory]::CreateDirectory($retained)
[IO.Directory]::Move($path,$original)
try { [IO.Directory]::Move($target,$path) }
catch {
    Write-Warning "Installation failed. Original backup is at $original. Attempting rollback."
    [IO.Directory]::Move($original,$path)
    throw
}
Write-Host "Installed $path. Original retained at $original."
if ((Read-Host 'Type DELETE ORIGINAL to permanently remove the old folder, or Enter to keep it') -cne 'DELETE ORIGINAL') { return }

# Only remove files explicitly verified above. A concurrent addition prevents directory removal.
if ((Get-Item -LiteralPath $original -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'Linked original.' }
Test-BackupInventory $path
if ((Get-FileHash -LiteralPath "$path\SHA256.txt").Hash -ne $zipHash) { throw 'Converted backup changed.' }
Test-BackupInventory $original
if ((Get-FileHash -LiteralPath "$original\SHA256.txt").Hash -ne $manifestHash) { throw 'Original inventory changed.' }
$prefix = if ($original.StartsWith('\\')) { '\\?\UNC\' + $original.Substring(2) } else { '\\?\' + $original }
$dirs = [Collections.Generic.List[string]]::new()
$files = [Collections.Generic.List[string]]::new()
foreach ($line in [IO.File]::ReadAllLines("$original\SHA256.txt")) {
    $isDir = $line.StartsWith('DIR  ')
    $relative = if ($isDir) { $line.Substring(5) } else { $line.Substring(66) }
    if ($relative -match '[:/]|(^|\\)(\.{0,2}|[^\\]*[. ])(\\|$)') { throw 'Unexpected inventory path.' }
    if ($isDir) { $dirs.Add("$prefix\$relative") } else { $files.Add("$prefix\$relative") }
}
[IO.File]::Delete("$prefix\VERIFIED.txt")
foreach ($file in $files) {
    $flags = [IO.File]::GetAttributes($file)
    if ($flags -band [IO.FileAttributes]::ReadOnly) {
        [IO.File]::SetAttributes($file, ($flags -band (-bnot [IO.FileAttributes]::ReadOnly)))
    }
    [IO.File]::Delete($file)
}
foreach ($dir in $dirs | Sort-Object Length -Descending) { [IO.Directory]::Delete($dir) }
[IO.File]::Delete("$prefix\SHA256.txt")
[IO.Directory]::Delete($prefix)
Write-Host 'Original removed.'
