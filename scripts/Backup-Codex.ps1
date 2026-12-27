[CmdletBinding()]
param(
    [string]$BackupRoot,
    [string[]]$AdditionalProject = @(),
    [switch]$ConfirmBackup
)

$ErrorActionPreference = 'Stop'
if (!$PSBoundParameters.ContainsKey('BackupRoot')) {
    $BackupRoot = Join-Path (Split-Path $PSScriptRoot -Parent) 'backups'
}
. (Join-Path $PSScriptRoot 'Copy-WithProgress.ps1')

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

. "$PSScriptRoot/Integrity.ps1"
. "$PSScriptRoot/Backup-Catalog.ps1"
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
if ($ConfirmBackup) {
    . "$PSScriptRoot/Launcher-UI.ps1"
    $destination = Show-BackupPreview $sources $root.FullName $baseName
    if (!$destination) { return }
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
Write-Host "Backup log: $logPath"
$toolVersion = Get-BackupToolVersion
Write-BackupLog -LogPath $logPath -Message "Codex Backup and Restore $toolVersion"
Write-BackupLog -LogPath $logPath -Message "Backing up to $destination"
$workspace = $null
$contents = $destination
try {
    $share = $root.FullName
    if ($root.PSDrive.DisplayRoot) { $share = $root.PSDrive.DisplayRoot }
    if ($share.StartsWith('\\vmware-host\', [StringComparison]::OrdinalIgnoreCase)) {
        . "$PSScriptRoot/VMware-Backup.ps1"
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
    Write-Host "Backing up to $destination"

    foreach ($entry in $sources.GetEnumerator()) {
        $target = Join-Path $contents $entry.Key
        $copyCode = Invoke-RobocopyWithProgress -Source $entry.Value -Destination $target -CodexHome:($entry.Key -eq 'Codex-home') -LogPath $logPath -Status "Copying $($entry.Key)"
        if ($copyCode -ge 8) {
            throw "Robocopy failed with code $copyCode for $($entry.Value). Incomplete backup: $destination"
        }
    }

    foreach ($entry in $sources.GetEnumerator()) {
        $target = Join-Path $contents $entry.Key
        $verifyCode = Invoke-RobocopyWithProgress -Source $entry.Value -Destination $target -CodexHome:($entry.Key -eq 'Codex-home') -LogPath $logPath -Status "Verifying $($entry.Key)" -Verify
        if ($verifyCode -ne 0) {
            throw "Verification reported code $verifyCode for $($entry.Value). Backup requires review: $destination"
        }
    }
    if (Get-Process -Name 'ChatGPT', 'Codex' -ErrorAction SilentlyContinue) {
        throw "ChatGPT or Codex reopened during the backup. Close it and rerun. Backup requires review: $destination"
    }

    if (!(Get-BackupHomeFolder $contents)) { throw 'Missing session folders. Backup cannot be marked restorable.' }
    Write-BackupLog -LogPath $logPath -Message 'Saving SHA-256 checksums...'
    Write-Host 'Saving SHA-256 checksums...'
    $inventory = @(Get-BackupInventory $contents)
    $inventory | Set-Content -LiteralPath (Join-Path $contents 'SHA256.txt') -Encoding UTF8
    if ($workspace) {
        Write-VMwareBackup -Source $contents -Destination $destination -LogPath $logPath
    }
    "BACKUP VERIFIED - $destination", 'SHA256 required', "Computer: $env:COMPUTERNAME", "Started: $($started.ToString('o'))" | Set-Content -LiteralPath (Join-Path $destination 'VERIFIED.txt') -Encoding UTF8
    Write-BackupLog -LogPath $logPath -Message "BACKUP VERIFIED - $destination"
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
Write-Output "BACKUP VERIFIED - $destination"
