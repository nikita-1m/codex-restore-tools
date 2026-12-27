[CmdletBinding()]
param(
    [string]$BackupRoot,
    [string[]]$AdditionalProject = @(),
    [hashtable]$MenuState
)

$ErrorActionPreference = 'Stop'
if (!$PSBoundParameters.ContainsKey('BackupRoot')) {
    $BackupRoot = Join-Path (Split-Path $PSScriptRoot -Parent) 'backups'
}
. (Join-Path $PSScriptRoot 'shared/Copy-WithProgress.ps1')

$codexRoot = if ($env:CODEX_HOME) {
    $env:CODEX_HOME
} else {
    Join-Path $env:USERPROFILE '.codex'
}
$documents = [Environment]::GetFolderPath('MyDocuments')
$sources = [ordered]@{ 'Codex-home' = $codexRoot }
$optional = [ordered]@{
    'AppData-Roaming\Codex' = (Join-Path $env:APPDATA 'Codex')
    'Documents\ChatGPT' = (Join-Path $documents 'ChatGPT')
    'Documents\Codex' = (Join-Path $documents 'Codex')
}
foreach ($entry in $optional.GetEnumerator()) {
    if (Test-Path -LiteralPath $entry.Value -PathType Container) {
        $sources.Add($entry.Key, $entry.Value)
    }
}
for ($index = 0; $index -lt $AdditionalProject.Count; $index++) {
    $sources.Add("Additional-projects\$($index + 1)", $AdditionalProject[$index])
}

. "$PSScriptRoot/backup/Integrity.ps1"
. "$PSScriptRoot/backup/Backup-Catalog.ps1"
if (!$PSBoundParameters.ContainsKey('BackupRoot')) {
    [IO.Directory]::CreateDirectory($BackupRoot) | Out-Null
}
$root = Get-Item -LiteralPath $BackupRoot
if (!$root.PSIsContainer) {
    throw "Backup destination must be an existing folder: $BackupRoot"
}
foreach ($source in $sources.Values) {
    $folder = Get-Item -LiteralPath $source -Force
    if (!$folder.PSIsContainer) {
        throw "Backup source must be a folder: $source"
    }
    $sourcePath = $folder.FullName.TrimEnd('\') + '\'
    $destinationPath = $root.FullName.TrimEnd('\') + '\'
    if ($destinationPath.StartsWith($sourcePath, [StringComparison]::OrdinalIgnoreCase)) {
        throw "Backup destination is inside a source folder: $source"
    }
}

$started = Get-Date
$baseName = $started.ToString('yyyyMMdd-HHmm', [Globalization.CultureInfo]::InvariantCulture) + "-$env:COMPUTERNAME"
if ($MenuState) {
    . "$PSScriptRoot/launcher/Launcher-UI.ps1"
    $destination = Show-BackupPreview $sources $root.FullName $baseName
    if (!$destination) { return }
    $MenuState.Path = $destination
    $MenuState.Timer = [Diagnostics.Stopwatch]::StartNew()
    $MenuState.Files = 0
    $MenuState.Bytes = 0L
    $MenuState.OnTick = {
        param($Elapsed)
        if (![Console]::IsOutputRedirected) {
            Write-Host ("`rElapsed time  " + $Elapsed.ToString('hh\:mm\:ss')) -NoNewline
        }
    }
    $MenuState.Steps = @('Preparing backup','Compressing files and saving SHA-256 checksums',
        'Checking each archived file against its checksum','Copying and verifying the completed ZIP')
    $started = Get-Date
} else {
    $destination = Get-BackupDestination $root.FullName $baseName
}
. "$PSScriptRoot/backup/DirectZip.ps1"
Assert-BackupAppsClosed
$logRoot = if ($root.Name -eq 'backups' -and $root.Parent) {
    Join-Path $root.Parent.FullName 'logs'
} else {
    Join-Path $root.FullName 'logs'
}
[IO.Directory]::CreateDirectory($logRoot) | Out-Null
$logPath = Join-Path $logRoot ((Split-Path $destination -Leaf) + '.log')
if ($MenuState) { $MenuState.Log = $logPath } else { Write-Host "Backup log: $logPath" }
$toolVersion = Get-BackupToolVersion
Write-BackupLog -LogPath $logPath -Message "Codex Backup and Restore $toolVersion"
Write-BackupLog -LogPath $logPath -Message "Backing up to $destination"
try {
    if ($MenuState) { Show-BackupStep $MenuState 'Preparing backup' }
    Write-DirectBackup -Sources $sources -Destination $destination -LogPath $logPath -MenuState $MenuState -Started $started
    try { Write-BackupLog -LogPath $logPath -Message "BACKUP VERIFIED - $destination" }
    catch { Write-Warning "Backup verified but the final log entry could not be written to $logPath." }
} catch {
    $reason = Get-BackupFailureMessage $_.Exception
    try {
        Write-BackupLog -LogPath $logPath -Message "BACKUP FAILED - $reason"
    } catch {
        Write-Warning "Could not record the error in $logPath."
    }
    throw $reason
}
if ($MenuState) { $MenuState.Timer.Stop() } else { Write-Output "BACKUP VERIFIED - $destination" }
