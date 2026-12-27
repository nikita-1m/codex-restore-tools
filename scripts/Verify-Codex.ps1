[CmdletBinding()]
param(
    [string]$BackupRoot,
    [string]$BackupPath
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
Test-BackupInventory $selected.Folder.FullName
