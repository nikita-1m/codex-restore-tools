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
    $MenuState.NextTick = 1000
    $MenuState.OnTick = { param($Elapsed) if (![Console]::IsOutputRedirected) { Write-OperationElapsed $Elapsed } }
    $onTick = { & $MenuState.OnTick $MenuState.Timer.Elapsed }
    $MenuState.Steps = @('Preparing backup') + @($sources.Keys | ForEach-Object { "Copying $_" }) +
        @('Comparing copies with original files', 'Saving SHA-256 checksums to detect later changes')
    $started = Get-Date
} else {
    $destination = Get-BackupDestination $root.FullName $baseName
}
if (Get-Process -Name 'ChatGPT', 'Codex' -ErrorAction SilentlyContinue) {
    throw 'Fully exit ChatGPT and the Codex CLI, then run this script again from a separate PowerShell window.'
}
New-Item -ItemType Directory -Path $destination | Out-Null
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
$workspace = $null
$contents = $destination
try {
    $share = $root.FullName
    if ($root.PSDrive.DisplayRoot) { $share = $root.PSDrive.DisplayRoot }
    $packed = $share.StartsWith('\\vmware-host\', [StringComparison]::OrdinalIgnoreCase)
    if ($MenuState) {
        if ($packed) { $MenuState.Steps += 'Packing and verifying ZIP archive' }
        $MenuState.Steps += 'Finalizing backup'
        Show-BackupStep $MenuState 'Preparing backup'
    }
    if ($packed) {
        . "$PSScriptRoot/backup/VMware-Backup.ps1"
        $workspace = New-BackupWorkspace
        foreach ($source in $sources.Values) {
            $prefix = (Get-Item -LiteralPath $source -Force).FullName.TrimEnd('\') + '\'
            if ($workspace.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)) {
                throw "Temporary staging is inside a source folder: $source"
            }
        }
        $contents = $workspace
        Write-BackupLog $logPath "VMware shared folder detected. Staging locally in $workspace"
    }
    $toolVersion | Set-Content -LiteralPath (Join-Path $contents 'TOOL-VERSION.txt') -Encoding ASCII
    $manifest = foreach ($entry in $sources.GetEnumerator()) {
        "$($entry.Key) -> $($entry.Value)"
    }
    $manifest | Set-Content -LiteralPath (Join-Path $contents 'SOURCE-PATHS.txt') -Encoding UTF8
    if (!$MenuState) { Write-Host "Backing up to $destination" }

    foreach ($entry in $sources.GetEnumerator()) {
        $target = Join-Path $contents $entry.Key
        if ($MenuState) { Show-BackupStep $MenuState "Copying $($entry.Key)" }
        $copyCode = Invoke-RobocopyWithProgress -Source $entry.Value -Destination $target -CodexHome:($entry.Key -eq 'Codex-home') -LogPath $logPath -Status "Copying $($entry.Key)" -OnTick $onTick
        if ($copyCode -ge 8) {
            throw "Robocopy failed with code $copyCode for $($entry.Value). Incomplete backup: $destination"
        }
    }

    if ($MenuState) { Show-BackupStep $MenuState 'Comparing copies with original files' }
    foreach ($entry in $sources.GetEnumerator()) {
        $target = Join-Path $contents $entry.Key
        $verifyCode = Invoke-RobocopyWithProgress -Source $entry.Value -Destination $target -CodexHome:($entry.Key -eq 'Codex-home') -LogPath $logPath -Status "Verifying $($entry.Key)" -Verify -OnTick $onTick
        if ($verifyCode -ne 0) {
            throw "Verification reported code $verifyCode for $($entry.Value). Backup requires review: $destination"
        }
    }
    if (Get-Process -Name 'ChatGPT', 'Codex' -ErrorAction SilentlyContinue) {
        throw "ChatGPT or Codex reopened during the backup. Close it and rerun. Backup requires review: $destination"
    }

    if (!(Get-BackupHomeFolder $contents)) { throw 'Missing session folders. Backup cannot be marked restorable.' }
    Write-BackupLog -LogPath $logPath -Message 'Saving SHA-256 checksums...'
    if ($MenuState) { Show-BackupStep $MenuState 'Saving SHA-256 checksums to detect later changes' }
    else { Write-Host 'Saving SHA-256 checksums to detect later changes...' }
    $inventory = @(Get-BackupInventory $contents -Stats $MenuState)
    $inventory | Set-Content -LiteralPath (Join-Path $contents 'SHA256.txt') -Encoding UTF8
    if ($workspace) {
        if ($MenuState) { Show-BackupStep $MenuState 'Packing and verifying ZIP archive' }
        Write-VMwareBackup -Source $contents -Destination $destination -LogPath $logPath -OnTick $onTick
    }
    if ($MenuState) { Show-BackupStep $MenuState 'Finalizing backup' }
    "BACKUP VERIFIED - $destination", 'SHA256 required', "Computer: $env:COMPUTERNAME", "Started: $($started.ToString('o'))" | Set-Content -LiteralPath (Join-Path $destination 'VERIFIED.txt') -Encoding UTF8
    try { Write-BackupLog -LogPath $logPath -Message "BACKUP VERIFIED - $destination" }
    catch { Write-Warning "Backup verified but the final log entry could not be written to $logPath." }
} catch {
    try {
        Write-BackupLog -LogPath $logPath -Message "BACKUP FAILED - $($_.Exception.Message)"
    } catch {
        Write-Warning "Could not record the error in $logPath."
    }
    throw
} finally {
    if ($workspace) { Remove-BackupWorkspace $workspace -Log { param($message) Write-BackupLog $logPath $message } }
}
if ($MenuState) { $MenuState.Timer.Stop() } else { Write-Output "BACKUP VERIFIED - $destination" }
