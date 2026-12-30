function Show-RecoveryMenu([switch]$Automatic) {
    $lease = Enter-RecoveryLock
    try {
        while ($true) {
            $items = @(Get-RecoveryRecords | Where-Object { !$Automatic -or $_.State -in 'Pending','Ready' } |
                Sort-Object Started -Descending)
            if ($Automatic -and !$items.Count) { return }
            Show-MenuHeader 'OPERATION RECOVERY'
            Write-Host (Get-RecoveryRoot)
            if (!$items.Count) { Write-Host 'No saved operations.' }
            for ($i=0; $i -lt $items.Count; $i++) {
                $item=$items[$i]
                Write-Host "$($i+1). $($item.Kind)  $($item.State)  $($item.Started)"
            }
            $answer=Read-Host 'Review operation number (Enter returns to menu)'
            if (!$answer) { return }
            $n=0
            if (![int]::TryParse($answer,[ref]$n) -or $n -lt 1 -or $n -gt $items.Count) { continue }
            $item=$items[$n-1]
            Show-MenuHeader "$($item.Kind) RECOVERY"
            if ($item.Kind -eq 'Group') {
                Write-Host "Profile: $($item.Data.Root)"
                Write-Host "Related conversations: $($item.Data.Ids.Count)   Checkpoint files: $($item.Data.Files.Count)"
                Write-Host "Recovery path: $(Join-Path (Get-RecoveryRoot) $item.Id)"
                if ($item.State -eq 'Pending') { Write-Warning 'No verified after-image. Review the checkpoint and merge log before acknowledging.' }
            } else { $item.Data | ConvertTo-Json -Depth 6 | Write-Host }
            if ($item.State -in 'Completed','Reverted','Reviewed') {
                Write-Host 'Removing this local record also removes its saved rollback file, if any.'
                Write-Host 'Backups and previous restore folders stay in place.'
                if ((Read-Host 'Remove this record? [y/N]') -eq 'Y') { Remove-FinishedRecord $item }
            } elseif ($item.Kind -in 'Restore','History','Group' -and $item.State -eq 'Ready') {
                Write-Host 'Close Codex first. Restore rollback keeps displaced folders under their staging names.'
                if ((Read-Host 'Roll back this unfinished operation? [y/N]') -eq 'Y') {
                    try {
                        if (Get-Process -Name Codex,ChatGPT -ErrorAction SilentlyContinue) { throw 'Close Codex and ChatGPT.' }
                        if ($item.Kind -eq 'Restore') { Undo-InterruptedRestore $item }
                        elseif ($item.Kind -eq 'Group') { Undo-ChatGroup $item }
                        else { Undo-HistoryChange $item }
                        Write-Host 'Rollback verified.'
                    } catch { Write-Warning $_.Exception.Message }
                    $null=Read-Host 'Press Enter to continue'
                } else { return }
            } else {
                Write-Host 'Check the listed paths and operation log before continuing. Pending chat imports can be retried from the same backup.'
                if ((Read-Host 'Mark reviewed without modifying files? [y/N]') -eq 'Y') {
                    Complete-RecoveryRecord $item Reviewed
                } else { return }
            }
        }
    } finally { $lease.Dispose() }
}

function Invoke-TrackedOperation($Kind,[scriptblock]$Action) {
    $lease=Enter-RecoveryLock
    try {
        if ($Kind -ne 'Verify') { Assert-NoPendingRecovery }
        $record=New-RecoveryRecord $Kind @{BackupRoot=$root} ([guid]::NewGuid().ToString('N'))
        try { & $Action }
        catch {
            if ($Kind -in 'Backup','Verify') { Complete-RecoveryRecord $record Reviewed }
            throw
        }
        Complete-RecoveryRecord $record
        Clear-PreviousRecovery $Kind $record.Run
    } finally { $lease.Dispose() }
}
