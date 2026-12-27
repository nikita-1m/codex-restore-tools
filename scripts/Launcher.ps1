param([string]$Mode)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'Backup-Catalog.ps1')
$root = Join-Path (Split-Path $PSScriptRoot -Parent) 'backups'
if ($Mode -eq '/preview') {
    & "$PSScriptRoot\Restore-Codex.ps1" -BackupRoot $root
    return
}
[IO.Directory]::CreateDirectory($root) | Out-Null
. "$PSScriptRoot/Launcher-UI.ps1"
while ($true) {
    Show-MenuHeader 'MAIN MENU'
    $available = @(Get-AvailableBackups $root)
    Write-Host "Backups: $root ($($available.Count) available)"
    Write-Host
    Write-MenuItem B 'Preview and create a backup'
    Write-MenuItem R 'Choose a backup to preview and restore'
    Write-MenuItem C 'Merge chat versions and optionally repair projects'
    Write-MenuItem P 'Preview and repair projects after merge'
    Write-MenuItem V 'Verify a backup'
    Write-MenuItem O 'Open backups folder'
    Write-MenuItem Q 'Quit'
    Write-Host
    Write-Host 'Close ChatGPT and Codex before backup, restore or merge.' -ForegroundColor Yellow
    $key = Read-MenuKey BRCPVOQ
    if ($key -eq 'B') {
        do {
            $state = @{ Path = $null }
            $failure = $null
            try {
                & "$PSScriptRoot\Backup-Codex.ps1" -BackupRoot $root -MenuState $state
            } catch { $failure = $_.Exception.Message }
            if (!$state.Path -and !$failure) { break }
            $next = Show-BackupResult $state $failure
            if ($next -eq 'Q') { return }
        } while ($next -eq 'R')
        continue
    }
    if ($key -eq 'Q') { return }
    if ($key -eq 'O') {
        Invoke-Item -LiteralPath $root
        continue
    }
    $titles = @{ R='RESTORE BACKUP'; C='MERGE CHATS'; P='REPAIR PROJECTS'; V='VERIFY BACKUP' }
    Show-MenuHeader $titles[$key]
    switch ($key) {
        R { & "$PSScriptRoot\Restore-Codex.ps1" -BackupRoot $root -ChooseBackup }
        C { & "$PSScriptRoot\Merge-CodexChats.ps1" -BackupRoot $root }
        P { & "$PSScriptRoot\Repair-CodexProjects.ps1" -BackupRoot $root }
        V { & "$PSScriptRoot\Verify-Codex.ps1" -BackupRoot $root }
    }
    Write-Host
    Write-MenuItem M 'Return to main menu'
    Write-MenuItem Q 'Quit'
    if ((Read-MenuKey MQ) -eq 'Q') { return }
}
