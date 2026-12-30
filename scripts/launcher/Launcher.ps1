param([string]$Mode)
$ErrorActionPreference = 'Stop'
$scriptsRoot = Split-Path $PSScriptRoot -Parent
$repoRoot = Split-Path $scriptsRoot -Parent
. "$scriptsRoot/backup/Backup-Catalog.ps1"
$root = Join-Path $repoRoot 'backups'
if ($Mode -eq '/preview') {
    & "$scriptsRoot\Restore-Codex.ps1" -BackupRoot $root
    return
}
. "$PSScriptRoot/Launcher-UI.ps1"
. "$scriptsRoot/backup/DirectZip.ps1"
. "$scriptsRoot/shared/Operation-Recovery.ps1"
. "$scriptsRoot/chats/History-Recovery.ps1"
. "$scriptsRoot/chats/Chat-Groups.ps1"
. "$PSScriptRoot/Recovery-UI.ps1"
try { [IO.Directory]::CreateDirectory($root) | Out-Null }
catch { throw (Get-BackupFailureMessage $_.Exception) }
Show-RecoveryMenu -Automatic
Request-ZipCleanup $root
while ($true) {
    Show-MenuHeader 'MAIN MENU'
    $available = @(Get-AvailableBackups $root)
    Write-Host "Backups: $root ($($available.Count) available)"
    Write-Host
    Write-MenuItem B 'Create a backup'
    Write-MenuItem R 'Restore a backup'
    Write-MenuItem C 'Merge chats from a backup'
    Write-MenuItem P 'Repair projects after merge'
    Write-MenuItem V 'Verify a backup'
    Write-MenuItem O 'Open backups folder'
    Write-MenuItem U 'Recovery'
    Write-MenuItem Q 'Quit'
    Write-Host
    Write-Host 'Close ChatGPT and Codex before backup, restore or merge.' -ForegroundColor Yellow
    $key = Read-MenuKey BRCPVOUQ
    if ($key -eq 'U') { Show-RecoveryMenu; continue }
    if ($key -eq 'B') {
        do {
            $state = @{ Path = $null }
            $failure = $null
            try {
                Invoke-TrackedOperation Backup { & "$scriptsRoot\Backup-Codex.ps1" -BackupRoot $root -MenuState $state }
            } catch { $failure = Get-BackupFailureMessage $_.Exception }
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
    try {
        switch ($key) {
            R { & "$scriptsRoot\Restore-Codex.ps1" -BackupRoot $root -ChooseBackup -InteractiveProgress }
            C { & "$scriptsRoot\Merge-CodexChats.ps1" -BackupRoot $root }
            P { Invoke-TrackedOperation Repair { & "$scriptsRoot\Repair-CodexProjects.ps1" -BackupRoot $root } }
            V { Invoke-TrackedOperation Verify { & "$scriptsRoot\Verify-Codex.ps1" -BackupRoot $root -InteractiveProgress } }
        }
    } catch {
        # Keep the recovery menu accessible after an operation fails.
        Show-MenuHeader "$($titles[$key]) FAILED" Red
        Write-Host (Get-BackupFailureMessage $_.Exception) -ForegroundColor Red
    }
    Write-Host
    Write-MenuItem M 'Return to main menu'
    Write-MenuItem Q 'Quit'
    if ((Read-MenuKey MQ) -eq 'Q') { return }
}
