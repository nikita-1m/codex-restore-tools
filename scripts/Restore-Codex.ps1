[CmdletBinding()]
param(
    [string]$BackupRoot,
    [string]$BackupPath,
    [string[]]$AdditionalProject = @(),
    [switch]$ChooseBackup,
    [switch]$ConfirmLatest,
    [switch]$Apply,
    [switch]$InteractiveProgress
)

$ErrorActionPreference = 'Stop'
if (!$PSBoundParameters.ContainsKey('BackupRoot')) {
    $BackupRoot = Join-Path (Split-Path $PSScriptRoot -Parent) 'backups'
}
. (Join-Path $PSScriptRoot 'shared/Copy-WithProgress.ps1')
. (Join-Path $PSScriptRoot 'backup/Backup-Catalog.ps1')

function Assert-AppClosed {
    if (Get-Process -Name 'ChatGPT', 'Codex' -ErrorAction SilentlyContinue) {
        throw 'Exit ChatGPT and the Codex CLI before applying the restore.'
    }
}

if ($ChooseBackup) {
    if ($BackupPath -or $Apply) {
        throw 'Use -ChooseBackup on its own to select, preview, and confirm a restore.'
    }
    $BackupPath = Select-CodexBackup -Root $BackupRoot
    if (!$BackupPath) {
        Write-Output 'Restore canceled.'
        return
    }
} elseif (!$BackupPath) {
    $latest = Get-ChildItem -LiteralPath $BackupRoot -Directory |
        Where-Object {
            $_.Name -match $timestampedName -and
            (Test-Path -LiteralPath (Join-Path $_.FullName 'VERIFIED.txt') -PathType Leaf)
        } |
        Sort-Object { Get-BackupStart $_ }, CreationTime -Descending |
        Select-Object -First 1
    if (!$latest) {
        throw 'No verified timestamped backup found. Use -BackupPath to select an existing backup explicitly.'
    }
    $BackupPath = $latest.FullName
}
$selectedBackup = Get-RestorableBackup -Path $BackupPath
$backup = $selectedBackup.Folder
$homeFolder = $selectedBackup.HomeFolder

. "$PSScriptRoot/backup/VMware-Backup.ps1"
. "$PSScriptRoot/projects/RestorePaths.ps1"
. "$PSScriptRoot/shared/Operation-Recovery.ps1"
$restoreLease = $null
$staged = @()
$workspace = $null
$contents = $backup.FullName
$onTick = $null
if ($InteractiveProgress) {
    . "$PSScriptRoot/launcher/Launcher-UI.ps1"
    $state = @{Path=$backup.FullName; Timer=[Diagnostics.Stopwatch]::StartNew(); Steps=@('Checking backup integrity')}
    if ($selectedBackup.Packed) { $state.Steps += 'Unpacking and checking archived files' }
    $state.Steps += @('Staging restored folders','Checking staged copies','Updating chat and project paths','Activating restored folders')
    $onTick = { if (![Console]::IsOutputRedirected) { Write-OperationElapsed $state.Timer.Elapsed } }
}
function Show-RestoreStep($step) {
    if ($InteractiveProgress) { Show-BackupStep $state $step 'RESTORE IN PROGRESS' }
}
try {
    if ($selectedBackup.Packed) {
        Show-RestoreStep 'Checking backup integrity'
        Test-BackupInventory $backup.FullName -OnTick $onTick
        $workspace = New-BackupWorkspace
        Show-RestoreStep 'Unpacking and checking archived files'
        $contents = Expand-VMwareBackup $backup.FullName $workspace -OnTick $onTick
        if ($InteractiveProgress) { Show-MenuHeader 'RESTORE BACKUP' }
    }
    $codexRoot = if ($env:CODEX_HOME) { $env:CODEX_HOME } else { Join-Path $env:USERPROFILE '.codex' }
    $documents = [Environment]::GetFolderPath('MyDocuments')
    $targets = [ordered]@{}
    $targets.Add($homeFolder, $codexRoot)
    $optional = [ordered]@{
        'AppData-Roaming\Codex' = (Join-Path $env:APPDATA 'Codex')
        'Documents\ChatGPT' = (Join-Path $documents 'ChatGPT')
        'Documents\Codex' = (Join-Path $documents 'Codex')
    }
    foreach ($entry in $optional.GetEnumerator()) {
        if (Test-Path -LiteralPath (Join-Path $contents $entry.Key) -PathType Container) {
            $targets.Add($entry.Key, $entry.Value)
        }
    }

    $additionalRoot = Join-Path $contents 'Additional-projects'
    if (Test-Path -LiteralPath $additionalRoot -PathType Container) {
        $additionalFolders = @(Get-ChildItem -LiteralPath $additionalRoot -Directory)
        if ($additionalFolders.Count -ne $AdditionalProject.Count) {
            throw "Supply the destination paths for the additional projects in backup order with -AdditionalProject. See $($backup.FullName)\SOURCE-PATHS.txt."
        }
    } elseif ($AdditionalProject.Count) {
        throw 'This backup contains no additional projects.'
    }
    for ($index = 0; $index -lt $AdditionalProject.Count; $index++) {
        $key = "Additional-projects\$($index + 1)"
        if (!(Test-Path -LiteralPath (Join-Path $contents $key) -PathType Container)) {
            throw "The backup is missing $key."
        }
        $targets.Add($key, $AdditionalProject[$index])
    }

    $id = '{0}-{1}' -f (Get-Date -Format 'yyyyMMdd-HHmmss'), ([guid]::NewGuid().ToString('N').Substring(0, 8))
    $plan = foreach ($entry in $targets.GetEnumerator()) {
        if ($entry.Value -notmatch '^[a-zA-Z]:\\') {
            throw "Expected an absolute local Windows path: $($entry.Value)"
        }
        $target = [IO.Path]::GetFullPath($entry.Value).TrimEnd('\')
        $parent = Split-Path -Path $target -Parent
        $leaf = Split-Path -Path $target -Leaf
        if (!$parent -or !$leaf -or $target -eq $env:USERPROFILE) {
            throw "Unsafe restore destination: $target"
        }
        $existing = Get-Item -LiteralPath $target -Force -ErrorAction SilentlyContinue
        if ($existing -and (!$existing.PSIsContainer -or ($existing.Attributes -band [IO.FileAttributes]::ReparsePoint))) {
            throw "Expected a regular destination folder: $target"
        }
        [pscustomobject]@{
            Key = $entry.Key
            CodexHome = $entry.Key -eq $homeFolder
            Source = Join-Path $contents $entry.Key
            Target = $target
            Parent = $parent
            Leaf = $leaf
            Stage = Join-Path $parent ".cr-$id-$([guid]::NewGuid().ToString('N').Substring(0, 8))"
            Previous = Join-Path $parent "$leaf.before-codex-restore-$id"
            SavedPrevious = $false
            Activated = $false
        }
    }
    foreach ($item in $plan) {
        foreach ($path in $item.Target, $item.Stage, $item.Previous) {
            if ($path.Length -ge 248) { throw "Restore folder too long for Windows PowerShell. Use a shorter destination: $path" }
        }
        $targetPrefix = $item.Target + '\'
        $backupPrefix = $backup.FullName.TrimEnd('\') + '\'
        if ($backupPrefix.StartsWith($targetPrefix, [StringComparison]::OrdinalIgnoreCase) -or
            $targetPrefix.StartsWith($backupPrefix, [StringComparison]::OrdinalIgnoreCase)) {
            throw "Restore destination overlaps the backup: $($item.Target)"
        }
        foreach ($other in $plan) {
            if ($item -ne $other -and ($other.Target + '\').StartsWith($targetPrefix, [StringComparison]::OrdinalIgnoreCase)) {
                throw "Restore destinations overlap: $($item.Target), $($other.Target)"
            }
        }
    }

    $config = Join-Path $contents "$homeFolder\config.toml"
    if ((Test-Path -LiteralPath $config) -and (Select-String -LiteralPath $config -Pattern '[a-z]:[\\/]' -Quiet)) {
        Write-Warning 'Saved config.toml contains absolute paths. Review project trust entries and executable paths after restore.'
    }
    Write-Output "Selected backup: $($backup.FullName)"
    Write-Output "  $(Get-CodexBackupDate $backup)"
    foreach ($item in $plan) {
        Write-Output "  $($item.Source.Replace($contents, $backup.FullName)) -> $($item.Target)"
    }
    $preview = Invoke-RestorePathMigration -Plan $plan -Contents $contents
    if ($ChooseBackup -or $ConfirmLatest) {
        Write-Host 'Use a ChatGPT build at least as recent as the backup.'
        if ((Read-Host 'Apply the restore shown above? [y/N]') -ne 'Y') {
            Write-Output 'Restore canceled.'
            return
        }
    } elseif (!$Apply) {
        Write-Output 'Preview only. Update ChatGPT to the backup version or newer, close ChatGPT and Codex, then rerun with -Apply.'
        return
    }

    Assert-AppClosed
    . "$PSScriptRoot/backup/Integrity.ps1"
    if (!$selectedBackup.Packed) {
        Show-RestoreStep 'Checking backup integrity'
        Test-BackupInventory $backup.FullName -OnTick $onTick
    }
    if (!$InteractiveProgress) { Write-Host 'Starting restore. Staging and verification progress will appear below.' }
    Show-RestoreStep 'Staging restored folders'
    foreach ($item in $plan) {
        New-Item -ItemType Directory -Path $item.Stage | Out-Null
        $staged += $item
        $copyCode = Invoke-RobocopyWithProgress -Source $item.Source -Destination $item.Stage -CodexHome:$item.CodexHome -Status "Staging $($item.Target)" -OnTick $onTick
        if ($copyCode -ge 8) {
            throw "Staging failed with code $copyCode. Live folders were untouched. Staging: $($item.Stage)"
        }
    }
    Show-RestoreStep 'Checking staged copies'
    foreach ($item in $plan) {
        $verifyCode = Invoke-RobocopyWithProgress -Source $item.Source -Destination $item.Stage -CodexHome:$item.CodexHome -Status "Verifying staged copy for $($item.Target)" -Verify -OnTick $onTick
        if ($verifyCode -ne 0) {
            throw "Staging verification reported code $verifyCode. Live folders were untouched. Staging: $($item.Stage)"
        }
    }

    Show-RestoreStep 'Updating chat and project paths'
    Assert-AppClosed
    $applied = Invoke-RestorePathMigration -Plan $plan -Contents $contents -Apply
    if ($preview -and (!$applied -or $preview.Chats -ne $applied.Chats -or
        $preview.Directories -ne $applied.Directories -or $preview.Projects -ne $applied.Projects -or
        $preview.Sidebar -ne $applied.Sidebar -or !$preview.Missing.SetEquals($applied.Missing))) {
        throw 'Path migration changed since preview. Live folders were untouched. Preview again.'
    }
    $report = $null
    if ($applied -and $applied.Missing.Count) {
        try {
            $logRoot = Join-Path (Split-Path $PSScriptRoot -Parent) 'logs'
            [void][IO.Directory]::CreateDirectory($logRoot)
            $report = Join-Path $logRoot "restore-$id.log"
            $applied.Missing | Sort-Object | Set-Content -LiteralPath $report -Encoding UTF8
            if (!$InteractiveProgress) { Write-Host "Unavailable folder paths saved to $report" }
        } catch { $report = $null; Write-Warning 'Could not save the list of unavailable folders.' }
    }
    Show-RestoreStep 'Activating restored folders'
    $restoreLease = Enter-RecoveryLock
    Assert-NoPendingRecovery
    Assert-AppClosed
    $rows = @(foreach ($item in $plan) {
        @{Target=$item.Target; Previous=$item.Previous; Stage=$item.Stage; Existed=[IO.Directory]::Exists($item.Target)}
    })
    $journal = New-RecoveryRecord Restore @{Folders=$rows} $id
    Complete-RecoveryRecord $journal Ready
    try {
        foreach ($item in $plan) {
            if (!$InteractiveProgress) { Write-Host "Activating $($item.Target)..." }
            if (Test-Path -LiteralPath $item.Target) {
                Rename-Item -LiteralPath $item.Target -NewName (Split-Path -Path $item.Previous -Leaf)
                $item.SavedPrevious = $true
            }
            Rename-Item -LiteralPath $item.Stage -NewName $item.Leaf
            $item.Activated = $true
        }
    } catch {
        $restoreError = $_
        $recoveryErrors = for ($index = $plan.Count - 1; $index -ge 0; $index--) {
            $item = $plan[$index]
            try {
                if ($item.Activated) {
                    Rename-Item -LiteralPath $item.Target -NewName (Split-Path -Path $item.Stage -Leaf)
                }
                if ($item.SavedPrevious) {
                    Rename-Item -LiteralPath $item.Previous -NewName $item.Leaf
                }
            } catch {
                "$($item.Target) (prior folder: $($item.Previous)): $($_.Exception.Message)"
            }
        }
        if ($recoveryErrors) {
            # Retain all recovery material if rollback was incomplete.
            $staged = @()
            throw "Restore failed: $($restoreError.Exception.Message). Recovery needs attention: $($recoveryErrors -join '; ')"
        }
        Complete-RecoveryRecord $journal Reverted
        throw "Restore failed. Original folders are back in place. $($restoreError.Exception.Message)"
    }
    Complete-RecoveryRecord $journal
    Clear-PreviousRecovery Restore $id

    if ($InteractiveProgress) {
        $state.Timer.Stop()
        Show-BackupStep $state '' 'RESTORE COMPLETE'
        if ($applied) {
            Write-Host "Updated $($applied.Chats) chat paths and $($applied.Projects) project roots."
            if ($applied.Missing.Count -and $report) { Write-Host "Unavailable folder paths saved to $report" }
        }
        Write-Host
    }
    foreach ($item in $plan) {
        if ($item.SavedPrevious) {
            Write-Output "Snapshot copy kept: $($item.Previous)"
        }
    }
    Write-Output 'RESTORE COMPLETE. Open ChatGPT and check a recent local chat and its project files.'
} finally {
    if ($restoreLease) { $restoreLease.Dispose() }
    foreach ($item in $staged) {
        if (Test-Path -LiteralPath $item.Stage -PathType Container) {
            Remove-OperationDirectory $item.Stage $item.Parent Restore
        }
    }
    if ($workspace) { Remove-BackupWorkspace $workspace }
}
