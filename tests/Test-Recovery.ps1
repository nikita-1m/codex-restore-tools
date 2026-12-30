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
        Assert-NoPendingRecovery
    } finally { $lock.Dispose() }
} finally { Remove-BackupWorkspace $work }
