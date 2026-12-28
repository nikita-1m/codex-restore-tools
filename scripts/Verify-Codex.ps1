[CmdletBinding()]
param(
    [string]$BackupRoot,
    [string]$BackupPath,
    [switch]$InteractiveProgress
)
$ErrorActionPreference = 'Stop'
if (!$PSBoundParameters.ContainsKey('BackupRoot')) {
    $BackupRoot = Join-Path (Split-Path $PSScriptRoot -Parent) 'backups'
}
. "$PSScriptRoot\backup\Backup-Catalog.ps1"
. "$PSScriptRoot\backup\Integrity.ps1"
if (!$BackupPath) { $BackupPath = Select-CodexBackup -Root $BackupRoot }
if (!$BackupPath) { return }
$selected = Get-RestorableBackup -Path $BackupPath
Write-Host "Recognized layout: $($selected.HomeFolder)"
Write-Host "Completion marker present: $(Test-Path -LiteralPath (Join-Path $BackupPath 'VERIFIED.txt'))"
if (!$InteractiveProgress) {
    Test-BackupInventory $selected.Folder.FullName
    return
}
. "$PSScriptRoot/launcher/Launcher-UI.ps1"
$hasInventory = Test-Path -LiteralPath (Join-Path $BackupPath 'SHA256.txt') -PathType Leaf
$step = if ($hasInventory) { 'Checking saved hashes and folder layout' } else { 'Checking backup layout and marker' }
$state = @{Path=$selected.Folder.FullName; Timer=[Diagnostics.Stopwatch]::StartNew(); Steps=@($step)}
Show-BackupStep $state $step 'VERIFY IN PROGRESS'
Test-BackupInventory $selected.Folder.FullName -OnTick { if (![Console]::IsOutputRedirected) { Write-OperationElapsed $state.Timer.Elapsed } }
$state.Timer.Stop()
Show-BackupStep $state '' 'VERIFY COMPLETE'
Write-Host
if ($hasInventory) { Write-Host 'Backup checksums match.' }
else { Write-Warning 'Only layout and marker status were checked. This backup has no saved checksums.' }
