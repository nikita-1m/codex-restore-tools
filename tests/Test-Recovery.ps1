$ErrorActionPreference='Stop'
. "$PSScriptRoot\..\scripts\backup\VMware-Backup.ps1"
. "$PSScriptRoot\..\scripts\shared\Operation-Recovery.ps1"
$work = New-BackupWorkspace
function Get-RecoveryRoot { $work }
try {
    $lock = Enter-RecoveryLock
    try {
        try { $other = Enter-RecoveryLock; $other.Dispose(); throw 'Lock failed' }
        catch { if ($_ -notmatch 'Cannot lock') { throw } }
        $old = New-RecoveryRecord Merge @{} first
        Complete-RecoveryRecord $old
        $item = New-RecoveryRecord Merge @{Key='data'} second
        $next = New-RecoveryRecord Merge @{} second
        Complete-RecoveryRecord $next
        Clear-PreviousRecovery Merge second
        if (@(Get-RecoveryRecords).Count -ne 2) { throw 'Incorrect retention' }
        try { Assert-NoPendingRecovery; throw 'Missed interruption' }
        catch { if ($_ -notmatch 'interrupted operation') { throw } }
        try { Remove-FinishedRecord $item; throw 'Deleted pending record' }
        catch { if ($_ -notmatch 'must be preserved') { throw } }
        Complete-RecoveryRecord $item Reverted
        $target="$work\sample"
        $prior="$target.before-codex-restore-20261230-123456-12345678"
        $stage="$work\.cr-20261230-123456-12345678-87654321"
        $null = [IO.Directory]::CreateDirectory($prior)
        $null = [IO.Directory]::CreateDirectory($target)
        [IO.File]::WriteAllText("$prior\original",'old')
        [IO.File]::WriteAllText("$target\recent",'new')
        $row = @{Target=$target;Previous=$prior;Stage=$stage;Existed=$true}
        $item=New-RecoveryRecord Restore @{Folders=@($row)}
        Complete-RecoveryRecord $item Ready
        Undo-InterruptedRestore (Get-RecoveryRecords | Where-Object Kind -eq Restore)
        if (!(Test-Path "$target\original") -or !(Test-Path "$stage\recent")) { throw 'Restore rollback lost data' }
        # Simulate a second interruption immediately after the old folder was put back.
        Undo-InterruptedRestore $item
        Assert-NoPendingRecovery
    } finally { $lock.Dispose() }
} finally { Remove-BackupWorkspace $work }
