param([string]$Mode)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'Backup-Catalog.ps1')
$root = Join-Path (Split-Path $PSScriptRoot -Parent) 'backups'
if ($Mode -eq '/preview') {
    & "$PSScriptRoot\Restore-Codex.ps1" -BackupRoot $root
    return
}
[IO.Directory]::CreateDirectory($root) | Out-Null
$available = @(Get-AvailableBackups $root)
Write-Host "Backups: $root ($($available.Count) available)"
Write-Host @"
B   Create and verify backup
R   Preview and restore latest verified backup
M   Choose a backup to preview and restore
C   Merge chat versions
V   Verify a backup
O   Open backups folder
Q   Quit

Close ChatGPT and Codex before backup, restore or merge.
"@
choice.exe /c BRMCVOQ /n /m 'Choose [B/R/M/C/V/O/Q]: '
switch ($LASTEXITCODE) {
    1 { & "$PSScriptRoot\Backup-Codex.ps1" -BackupRoot $root }
    2 { & "$PSScriptRoot\Restore-Codex.ps1" -BackupRoot $root -ConfirmLatest }
    3 { & "$PSScriptRoot\Restore-Codex.ps1" -BackupRoot $root -ChooseBackup }
    4 { & "$PSScriptRoot\Merge-CodexChats.ps1" -BackupRoot $root }
    5 { & "$PSScriptRoot\Verify-Codex.ps1" -BackupRoot $root }
    6 { Invoke-Item -LiteralPath $root }
    7 { return }
    default { throw 'No valid choice received.' }
}
