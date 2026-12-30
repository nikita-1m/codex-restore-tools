[CmdletBinding()]
param(
    [string]$BackupRoot,
    [string]$BackupPath,
    [switch]$Apply,
    [switch]$MainOnly,
    [switch]$IncludeEmptySideChats,
    [switch]$IncludeSubagents,
    [switch]$IncludeGuardianReviews,
    [switch]$SkipProjectRepair,
    [switch]$SkipPinRestore
)

$ErrorActionPreference = 'Stop'
if (!$PSBoundParameters.ContainsKey('BackupRoot')) {
    $BackupRoot = Join-Path (Split-Path $PSScriptRoot -Parent) 'backups'
}
. (Join-Path $PSScriptRoot 'backup/Backup-Catalog.ps1')
. (Join-Path $PSScriptRoot 'chats/Codex-ChatIndex.ps1')
. (Join-Path $PSScriptRoot 'chats/Codex-ChatVersions.ps1')
. (Join-Path $PSScriptRoot 'chats/Chat-Titles.ps1')

. "$PSScriptRoot/shared/Operation-Cleanup.ps1"
. "$PSScriptRoot/shared/Operation-Recovery.ps1"
. "$PSScriptRoot/chats/History-Recovery.ps1"
. "$PSScriptRoot/chats/Chat-Extensions.ps1"
. "$PSScriptRoot/chats/Chat-Groups.ps1"
. "$PSScriptRoot/chats/Chat-Conflicts.ps1"

. "$PSScriptRoot/projects/Project-Repair.ps1"

function Get-CodexChatFiles {
    param([string]$Root)

    $uuid = '[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}'
    # A paginated chat may have several rollouts with the same leading chat ID.
    $pattern = "^rollout-(?<stamp>(?<year>\d{4})-(?<month>\d{2})-(?<day>\d{2})T\d{2}-\d{2}-\d{2})-(?<id>$uuid)(?:_(?<segment>$uuid))?\.jsonl(?:\.zst)?$"
    $chats = @{}
    foreach ($folder in 'sessions', 'archived_sessions') {
        $path = Join-Path $Root $folder
        if (!(Test-Path -LiteralPath $path -PathType Container)) {
            continue
        }
        foreach ($file in Get-ChildItem -LiteralPath $path -Recurse -Force -File -Filter 'rollout-*.jsonl*') {
            if ($file.Name -notmatch $pattern) {
                continue
            }
            $id = $Matches.id
            if (!$chats.ContainsKey($id)) {
                $chats[$id] = New-Object 'System.Collections.Generic.List[object]'
            }
            $chats[$id].Add([pscustomobject]@{
                File = $file
                DateFolder = "$($Matches.year)\$($Matches.month)\$($Matches.day)"
                Stamp = $Matches.stamp
                ChatId = $id
                RolloutId = if ($Matches.segment) { $Matches.segment } else { $id }
                Archived = $folder -eq 'archived_sessions'
            })
        }
    }
    return $chats
}

function Assert-MergeAppClosed {
    param([int]$IndexerId)

    if (Get-Process -Name 'ChatGPT', 'Codex' -ErrorAction SilentlyContinue | Where-Object Id -NE $IndexerId) {
        throw 'Exit ChatGPT and the Codex CLI before applying the chat merge.'
    }
}

function ConvertTo-WindowsFilePath {
    param([string]$Path)

    if ($Path.StartsWith('\\?\')) {
        return $Path
    }
    if ($Path.StartsWith('\\')) {
        return '\\?\UNC\' + $Path.Substring(2)
    }
    return '\\?\' + $Path
}

function Get-RolloutHash {
    param([string]$Path)

    $stream = [IO.File]::OpenRead($Path)
    $sha256 = [Security.Cryptography.SHA256]::Create()
    try {
        return [BitConverter]::ToString($sha256.ComputeHash($stream))
    } finally {
        $sha256.Dispose()
        $stream.Dispose()
    }
}

function Test-RetryRollout {
    param($Existing, $Expected)

    $expectedHash = Get-ChatEntryDigest $Expected
    if ((Get-ChatEntryDigest $Existing) -eq $expectedHash) {
        return $true
    }
    if ($Expected.File.Extension -ne '.jsonl' -or !$Expected.File.Length -or $Existing.File.Length -le $Expected.File.Length) {
        return $false
    }

    # Resuming a chat can append a settings event even when no turn was added.
    $stream = [IO.File]::OpenRead((ConvertTo-WindowsFilePath $Existing.File.FullName))
    $sha256 = [Security.Cryptography.SHA256]::Create()
    $reader = $null
    try {
        $buffer = New-Object byte[] 65536
        $remaining = $Expected.File.Length
        while ($remaining -gt 0) {
            $read = $stream.Read($buffer, 0, [int][Math]::Min($remaining, $buffer.Length))
            if (!$read) {
                return $false
            }
            $null = $sha256.TransformBlock($buffer, 0, $read, $buffer, 0)
            $remaining -= $read
        }
        $null = $sha256.TransformFinalBlock($buffer, 0, 0)
        if ([BitConverter]::ToString($sha256.Hash) -ne $expectedHash -or $buffer[$read - 1] -ne 10) {
            return $false
        }

        $reader = [IO.StreamReader]::new($stream, [Text.UTF8Encoding]::new($false, $true))
        while (!$reader.EndOfStream) {
            try {
                $record = $reader.ReadLine() | ConvertFrom-Json -ErrorAction Stop
            } catch {
                return $false
            }
            if ($record.type -ne 'event_msg' -or $record.payload.type -ne 'thread_settings_applied' -or
                $record.payload.thread_id -ne $Expected.ChatId) {
                return $false
            }
        }
        return $true
    } finally {
        if ($reader) { $reader.Dispose() }
        $sha256.Dispose()
        $stream.Dispose()
    }
}

function Copy-CodexChatFiles {
    param([string]$CodexRoot, $Entries, $ExistingEntries)

    $expected = @{}
    foreach ($entry in $Entries) {
        $expected[$entry.File.Name] = $entry
    }
    $existing = @{}
    foreach ($entry in $ExistingEntries) {
        $name = $entry.File.Name
        if ($existing.ContainsKey($name) -or !$expected.ContainsKey($name) -or
            !(Test-RetryRollout $entry $expected[$name])) {
            throw "The existing rollout does not match the pending import. Kept the local file: $($entry.File.FullName)"
        }
        $existing[$name] = $true
    }

    # Prepare the entire chat before making any of its rollouts visible.
    $files = foreach ($entry in $Entries) {
        if ($existing.ContainsKey($entry.File.Name)) {
            continue
        }
        $directory = Join-Path $CodexRoot "sessions\$($entry.DateFolder)"
        $destination = Join-Path $directory $entry.File.Name
        $temporary = Join-Path $directory ('.merge-{0}.tmp' -f [guid]::NewGuid().ToString('N'))
        [pscustomobject]@{
            Directory = $directory
            Source = ConvertTo-WindowsFilePath $entry.File.FullName
            Destination = ConvertTo-WindowsFilePath $destination
            Temporary = ConvertTo-WindowsFilePath $temporary
            Added = $false
        }
    }
    try {
        foreach ($file in $files) {
            New-Item -ItemType Directory -Path $file.Directory -Force | Out-Null
            [IO.File]::Copy($file.Source, $file.Temporary, $false)
            if ((Get-RolloutHash $file.Source) -ne (Get-RolloutHash $file.Temporary)) {
                throw "Copied rollout did not match the backup. $($file.Source)"
            }
        }
        foreach ($file in $files) {
            [IO.File]::Move($file.Temporary, $file.Destination)
            $file.Added = $true
        }
    } catch {
        foreach ($file in $files | Where-Object Added) {
            Remove-TemporaryFile $file.Destination
        }
        throw
    } finally {
        foreach ($file in $files) {
            Remove-TemporaryFile $file.Temporary
        }
    }
}

function Read-PendingChatImport {
    param([string]$Directory, [string]$BackupFolder)

    $receipt = Get-Content -LiteralPath (Join-Path $Directory 'IMPORT.json') -Raw | ConvertFrom-Json
    if ($receipt.BackupFolder -ne $BackupFolder) {
        return
    }
    $id = [guid]::Empty
    if (![guid]::TryParseExact($receipt.Id, 'D', [ref]$id) -or $receipt.Id -ne (Split-Path -Path $Directory -Leaf)) {
        throw "Invalid pending chat import at $Directory"
    }
    $chats = Get-CodexChatFiles $Directory
    $entries = $chats[$receipt.Id]
    if ($chats.Count -ne 1 -or !$entries -or $entries.Count -ne @($receipt.Rollouts.PSObject.Properties).Count) {
        throw "Pending import rollout list is incomplete: $Directory"
    }
    foreach ($entry in $entries) {
        $recorded = $receipt.Rollouts.PSObject.Properties[$entry.File.Name]
        if (!$recorded -or (Get-ChatEntryDigest $entry) -ne $recorded.Value) {
            throw "Pending rollout does not match the saved receipt: $($entry.File.FullName)"
        }
        $null = Get-ChatVersionHeader $entry
    }
    $receipt | Add-Member -NotePropertyName Entries -NotePropertyValue $entries
    $receipt | Add-Member -NotePropertyName PendingDirectory -NotePropertyValue $Directory
    return $receipt
}

function Save-PendingChatImport {
    param($Change, [string]$BackupFolder, [string]$PendingRoot, [string]$Scratch)

    $pending = Join-Path $PendingRoot $Change.Id
    if (Test-Path -LiteralPath $pending) {
        throw "An unfinished import for this chat is already recorded: $pending"
    }
    $draft = Join-Path $Scratch "import-$($Change.Id)"
    Copy-CodexChatFiles $draft $Change.Entries
    $rollouts = @{}
    foreach ($entry in $Change.Entries) {
        $rollouts[$entry.File.Name] = Get-ChatEntryDigest $entry
    }
    @{
        BackupFolder = $BackupFolder
        Id = $Change.Id
        OriginalId = $Change.OriginalId
        Action = $Change.Action
        Archived = $Change.Archived
        Superseded = @($Change.Superseded)
        Name = $Change.Name
        HostName = $Change.HostName
        Update = $Change.Update
        Digest = $Change.Digest
        SpawnParentId = $Change.SpawnParentId
        Category = $Change.Category
        ParentId = $Change.ParentId
        Requirements = $Change.Requirements
        Rollouts = $rollouts
    } | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath (Join-Path $draft 'IMPORT.json') -Encoding UTF8
    New-Item -ItemType Directory -Path $PendingRoot -Force | Out-Null
    # Publish the receipt and its verified source copies together before touching live rollouts.
    [IO.Directory]::Move((ConvertTo-WindowsFilePath $draft), (ConvertTo-WindowsFilePath $pending))
    return Read-PendingChatImport $pending $BackupFolder
}

$script:mergeWarnings = [Collections.Generic.List[string]]::new()
$script:mergeLog = $null
function Write-MergeLog {
    param([string]$Message)
    if (!$script:mergeLog) { return }
    try {
        $line = '[{0:yyyy-MM-dd HH:mm:ss.fff}] {1}' -f (Get-Date), ($Message -replace '[\r\n]+',' ')
        [IO.File]::AppendAllText($script:mergeLog, $line + [Environment]::NewLine, [Text.Encoding]::UTF8)
    } catch {
        Write-Warning "Merge log unavailable at $script:mergeLog. $($_.Exception.Message)"
        $script:mergeLog = $null
    }
}

function Write-MergeStatus {
    param([string]$Message)
    Write-MergeLog $Message
    Write-Output $Message
}

function Write-MergeWarning {
    param([string]$Message)
    $script:mergeWarnings.Add($Message)
    Write-MergeLog "WARNING: $Message"
    Write-Warning $Message
}

$logRoot = Join-Path (Split-Path $PSScriptRoot -Parent) 'logs'
try {
    [void][IO.Directory]::CreateDirectory($logRoot)
    $script:mergeLog = Join-Path $logRoot ("{0:yyyyMMdd-HHmmssfff}-Merge-{1}.log" -f (Get-Date), $PID)
    Write-MergeLog "Starting chat merge with Codex Backup and Restore $(Get-BackupToolVersion)"
    if ($script:mergeLog) { Write-Host "Merge log: $script:mergeLog" }
} catch {
    Write-Warning "Could not initialize merge logging. $($_.Exception.Message)"
}
$cleanupLog = {
    param($message)
    if ($message -like 'Cleanup warning*') { $script:mergeWarnings.Add($message) }
    Write-MergeLog $message
}
trap {
    Write-MergeLog "MERGE FAILED at $($_.InvocationInfo.ScriptName) line $($_.InvocationInfo.ScriptLineNumber): $($_.Exception.Message)"
    break
}

$interactive = !$BackupPath
if ($interactive) {
    $BackupPath = Select-CodexBackup -Root $BackupRoot
    if (!$BackupPath) {
        Write-MergeStatus 'Chat merge canceled.'
        return
    }
}
$options = @{
    MainOnly = $MainOnly; IncludeEmptySideChats = $IncludeEmptySideChats
    IncludeSubagents = $IncludeSubagents; IncludeGuardianReviews = $IncludeGuardianReviews
}
if ($interactive -and !($MainOnly -or $IncludeEmptySideChats -or $IncludeSubagents -or $IncludeGuardianReviews)) {
    $options = Get-MergeSelection
    if (!$options) { Write-MergeStatus 'Chat merge canceled.'; return }
}
if ($options.MainOnly -and $options.IncludeEmptySideChats) {
    throw 'Choose either -MainOnly or -IncludeEmptySideChats.'
}
Write-MergeLog "Checking $BackupPath. MainOnly=$($options.MainOnly) EmptySide=$($options.IncludeEmptySideChats) Subagents=$($options.IncludeSubagents) Guardian=$($options.IncludeGuardianReviews)"
$selected = Get-RestorableBackup -Path $BackupPath
. "$PSScriptRoot/backup/Integrity.ps1"
Test-BackupInventory $selected.Folder.FullName
$source = Join-Path $selected.Folder.FullName $selected.HomeFolder
$configuredRoot = if ($env:CODEX_HOME) { $env:CODEX_HOME } else { Join-Path $env:USERPROFILE '.codex' }
$currentHome = Get-Item -LiteralPath $configuredRoot -Force
if (!$currentHome.PSIsContainer) {
    throw "The active Codex home must be a folder. $configuredRoot"
}
$codexRoot = $currentHome.FullName
if ($source -eq $codexRoot -or $source.StartsWith($codexRoot.TrimEnd('\') + '\', [StringComparison]::OrdinalIgnoreCase)) {
    throw 'Select an off-VM backup outside the active Codex home.'
}

Write-MergeStatus "Selected backup: $($selected.Folder.FullName)"
Write-MergeStatus "  $(Get-CodexBackupDate $selected.Folder)"
Assert-MergeAppClosed
$lock = [IO.File]::Open((Join-Path $codexRoot 'chat-merge.lock'), [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::Write, [IO.FileShare]::None)
$scratch = Join-Path $codexRoot ('.chat-merge-staging-' + [guid]::NewGuid().ToString('N'))
$pendingRoot = Join-Path $codexRoot '.chat-merge-pending'
$index = $null
$workspace = $null
$lease = $null
$noChanges = $false
try {
    $lease = Enter-RecoveryLock
    Assert-NoPendingRecovery
    if ($selected.Packed) {
        . "$PSScriptRoot/backup/VMware-Backup.ps1"
        $workspace = New-BackupWorkspace
        $contents = Expand-VMwareBackup $selected.Folder.FullName $workspace
        $source = Join-Path $contents $selected.HomeFolder
    }
    New-Item -ItemType Directory -Path $scratch | Out-Null
    $script:mergeCodexCli = Resolve-MergeCodexCli $scratch
    Write-MergeLog "CLI: $script:mergeCodexCli. Target: $codexRoot"
    $backupChats = Get-CodexChatFiles $source
    $currentChats = Get-CodexChatFiles $codexRoot
    $pending = @{}
    if (Test-Path -LiteralPath $pendingRoot -PathType Container) {
        foreach ($folder in Get-ChildItem -LiteralPath $pendingRoot -Directory -Force) {
            $change = Read-PendingChatImport $folder.FullName $selected.Folder.FullName
            if ($change) {
                if (!$backupChats.ContainsKey($change.OriginalId)) { throw 'Pending chat missing from this backup.' }
                $pending.Add($change.OriginalId, $change)
            }
        }
    }
    $warningTitles = Get-ChatWarningTitles @($codexRoot, $source)
    $backupTitles = Get-SavedChatTitles $source $scratch
    $localTitles = Get-SavedChatTitles $codexRoot $scratch
    $comparisonTimer = [Diagnostics.Stopwatch]::StartNew()
    Write-MergeLog "Comparing $($backupChats.Count) chat histories."
    $plan = New-CodexChatMergePlan $codexRoot $currentChats $backupChats $scratch $warningTitles $backupTitles $options $pending $source
    Write-MergeLog "Comparison finished in $($comparisonTimer.ElapsedMilliseconds) ms."
    if ($interactive -and !(Resolve-MergeConflicts $plan $currentChats $backupChats $localTitles $backupTitles $selected.Origin $scratch)) {
        Write-MergeStatus 'Chat merge canceled.'
        return
    }
    if ($interactive) {
        . "$PSScriptRoot/launcher/Launcher-UI.ps1"
        Show-MenuHeader 'CHAT MERGE PREVIEW'
        Write-Host "Backup       $($selected.Folder.Name)"
        Write-Host "Destination  $env:COMPUTERNAME"
        Write-Host "Log          $script:mergeLog"
        if ($plan.Automation) { Write-Host "Background-only differences left in place: $($plan.Automation)" }
    }
    Confirm-ParentRequirements $plan $currentChats $scratch
    $changes = @($plan.Changes)
    $extensions = @($changes | Where-Object { $_.Action -in 'Extend','Replace' })
    $replaceCount = @($extensions | Where-Object Action -eq Replace).Count
    foreach ($change in $extensions) {
        $label = $localTitles[$change.Id]
        if (!$label) { $label=$backupTitles[$change.Id] }
        if (!$label) { $label=$change.Name }
        if (!$label) { $label='Untitled' }
        Write-MergeStatus "$($change.Action) original chat: $label ($($change.Id))"
    }
    foreach ($item in $changes | Where-Object Action -eq 'ArchiveHost') {
        Write-MergeStatus "Archive original with dependent histories and activate backup copy: $($item.Name) ($($item.OriginalId))"
    }
    foreach ($change in $changes) {
        if (!$change.PendingDirectory -and $change.Action -notin 'Replace','ArchiveHost','Extend') {
            Set-MergeTitles $change $localTitles $backupTitles $env:COMPUTERNAME $selected.Origin
        }
        if ($change.HostName) {
            Write-MergeStatus "  Rename local chat $($change.OriginalId) to $($change.HostName)"
            Write-MergeStatus "  Import separate chat as $($change.Name)"
        }
    }
    foreach ($candidate in $changes) { Write-MergeLog "Planned $($candidate.Action) $($candidate.Category) $($candidate.OriginalId) -> $($candidate.Id)" }
    $excluded = $plan.Excluded
    Write-MergeStatus "Excluded by selection: $($excluded.Guardian) Guardian reviews, $($excluded.Subagent) other subagents, $($excluded.Side) side chats and $($excluded.EmptySide) empty side chats."
    foreach ($group in $changes | Group-Object Category) {
        Write-MergeStatus "  $($group.Name): $($group.Count)"
    }
    $add = @($changes | Where-Object Action -EQ 'Add').Count
    $promote = @($changes | Where-Object Action -EQ 'Promote').Count
    $separate = @($changes | Where-Object Action -EQ 'Separate').Count
    $archiveCount=@($changes | Where-Object Action -eq ArchiveHost).Count
    Write-MergeStatus "New: $add. Extend: $($extensions.Count - $replaceCount). Replace: $replaceCount. Keep both: $separate. Archive original: $archiveCount."
    if ($extensions.Count) { Write-MergeStatus 'Original IDs retained. A local recovery copy will be saved before each replacement.' }
    $retries = @($changes | Where-Object PendingDirectory).Count
    if ($retries) {
        Write-MergeStatus "Unfinished imports to retry from this backup: $retries."
    }
    if ($plan.Skipped) {
        Write-MergeWarning "$($plan.Skipped) chats could not be prepared safely. Their existing and backed-up copies are preserved."
    }
    if (!$changes.Count) {
        if ($plan.Skipped) {
            Write-MergeWarning "No safe changes to apply. Keep the source backup."
            return
        }
        $noChanges = $true
        return
    }
    if ($options.SkipPinRestore) { $SkipPinRestore=$true }
    $repairs = @()
    $incoming = @(foreach ($item in $changes) {
        if ($item.Action -notin 'Replace','Extend' -and !$item.Archived -and $item.Category -in 'Main','Side','EmptySide') {
            @{ id = $item.Id; original = $item.OriginalId }
        }
    })
    if ($SkipProjectRepair -or $options.SkipProjectRepair) {
        Write-MergeStatus 'Project repair disabled. Use P later to repair existing chats.'
    } elseif ($incoming.Count) {
        try {
            if (!(Test-Path -LiteralPath (Join-Path $selected.Folder.FullName 'VERIFIED.txt')) -or !(Test-Path -LiteralPath (Join-Path $selected.Folder.FullName 'SHA256.txt'))) {
                throw 'Project repair requires a verified backup with checksums.'
            }
            $projects = @(Get-ProjectPlan $source $codexRoot $scratch $incoming preview)
            foreach ($row in $projects | Where-Object status -EQ Skip) {
                Write-MergeWarning "Project repair skipped for $($row.title) ($($row.id)). $($row.reason)"
            }
            if ($projects.Count -lt $incoming.Count) {
                Write-MergeWarning "Project metadata unavailable for $($incoming.Count - $projects.Count) incoming chats."
            }
            $repairs = @($projects | Where-Object status -EQ Repair | Sort-Object { [bool]$_.parent },name,title)
            Write-MergeStatus "Proposed project repairs for new chats: $($repairs.Count)."
            foreach ($row in $projects | Where-Object sidebarWarning) { Write-MergeWarning "Sidebar skipped for $($row.title). $($row.sidebarWarning)" }
            Show-ProjectChanges $repairs
            foreach ($row in $repairs) { Write-MergeLog "Proposed $($row.id): $($row.old) -> $($row.root), project $($row.name)" }
            if ($repairs.Count) { Write-MergeStatus 'Confirmation includes these repairs. Only proceed for trusted projects. Choose X in the options to skip repairs.' }
        } catch {
            $repairs = @()
            Write-MergeWarning "Project repair unavailable. Continuing with chats only. $($_.Exception.Message)"
        }
    }
    # Confirm the CLI can actually initialize before asking to modify any chats.
    $probeRoot = Join-Path $scratch 'preflight'
    New-Item -ItemType Directory -Path $probeRoot | Out-Null
    $probe = Start-CodexChatIndex $probeRoot -Isolated
    Stop-CodexChatIndex $probe
    if ($promote) {
        Write-MergeStatus 'Longer verified versions get new chat IDs. Shorter active versions move to Archived.'
    }
    if ($interactive) {
        if ((Read-Host 'Apply chat merge? [y/N]') -ne 'Y') {
            Write-MergeStatus 'Chat merge canceled.'
            return
        }
    } elseif (!$Apply) {
        Write-MergeStatus 'Preview only. Rerun with -Apply to merge this backup.'
        return
    }

    Assert-MergeAppClosed
    # Only clean old plugin caches after confirmation and under the exclusive merge lock.
    foreach ($old in Get-MergeStagingDirectory $codexRoot) {
        if ($old.FullName -ne $scratch) {
            Remove-OperationDirectory $old.FullName $codexRoot Merge -CacheOnly -Log $cleanupLog
        }
    }
    if ($interactive) { Show-MenuHeader 'MERGING CHATS' }
    $run = [guid]::NewGuid().ToString('N')
    $mergeRecord = New-RecoveryRecord Merge @{Backup=$selected.Folder.FullName;Log=$script:mergeLog} $run
    $extended=0
    $replaced=0
    $failedIds=@{}
    $failed=$plan.Skipped
    $allAdded=@{}
    $groups=@(Get-ChatGroups $changes)
    $groupNumber=0
    foreach ($group in $groups) {
        $groupNumber++
        $changes=$group.Items
        $extensions=@($changes | Where-Object { $_.Action -in 'Extend','Replace' })
        $checkpoint=$null
        $added=@{}
        $priorFailed=$failed
        $priorExtended=$extended
        $priorReplaced=$replaced
        Assert-MergeAppClosed
        Write-MergeStatus "Merging group $groupNumber of $($groups.Count) ($($changes.Count) planned)"
        if ($changes.Count -gt 1) { $checkpoint=New-GroupCheckpoint $codexRoot $changes $run }
        try {
            try {
                foreach ($extension in $extensions) {
                    try {
                        $dependents = @($changes | Where-Object {
                            $_.ParentId -and $_.Digest -and $extension.Id -in $_.Requirements.ChatId
                        } | Sort-Object { $_.Requirements.Count })
                        Invoke-ChatExtension $extension $codexRoot $scratch $run $dependents
                        if ($extension.Action -eq 'Replace') { $replaced++ } else { $extended++ }
                        Write-MergeStatus "Verified $($extension.Action) for $($extension.Id)"
                    } catch {
                        $failed++
                        $failedIds[$extension.Id]=$true
                        Write-MergeWarning "Extension stopped for $($extension.Id). $($_.Exception.Message)"
                        if (@(Get-RecoveryRecords | Where-Object { $_.State -eq 'Ready' }).Count) { throw }
                    }
                }
                $changes=@($changes | Where-Object { $_.Action -notin 'Extend','Replace' })
                if ($changes.Count) {
                    $index = Start-CodexChatIndex $codexRoot
                    $indexed = Get-IndexedCodexChats $index @($changes | ForEach-Object { $_.Id; $_.Superseded } | Select-Object -Unique) $changes
                    $currentChats = Get-CodexChatFiles $codexRoot
                    $added = @{}
                    for ($i = 0; $i -lt $changes.Count; $i++) {
                        $change = $changes[$i]
                        $id = $change.Id
                        if (!$change.PendingDirectory -and ($indexed.ContainsKey($id) -or $currentChats.ContainsKey($id))) {
                            Write-MergeLog "Already present: $id"
                            continue
                        }
                        Assert-MergeAppClosed -IndexerId $index.Process.Id
                        Write-MergeLog "Importing $id"
                        Write-Host ("Importing chat version {0} of {1}..." -f ($i + 1), $changes.Count)
                        try {
                            if ($change.Requirements.Count) {
                                $live = Get-CodexChatFiles $codexRoot
                                Assert-ChatRequirements $change.Requirements $live $scratch
                                foreach ($parent in $change.Requirements.ChatId | Select-Object -Unique) {
                                    if ($failedIds[$parent]) { throw "Parent $parent failed to import." }
                                    $owner = Invoke-CodexIndexRequest $index 'thread/read' @{ threadId = $parent; includeTurns = $false }
                                    if ($owner.thread.id -ne $parent) { throw "Parent $parent could not be read." }
                                }
                            }
                            if (!$change.PendingDirectory) {
                                $change = Save-PendingChatImport $change $selected.Folder.FullName $pendingRoot $scratch
                            }
                            Copy-CodexChatFiles $codexRoot $change.Entries $currentChats[$id]
                            $read = Invoke-CodexIndexRequest $index 'thread/read' @{ threadId = $id; includeTurns = $false }
                            if ($read.thread.id -ne $id) {
                                throw 'Codex returned a different chat ID.'
                            }
                            if ($change.ParentId -and $read.thread.attachedToThreadId -ne $change.ParentId) {
                                throw 'The imported chat is attached to the wrong parent.'
                            }
                            if ($indexed[$id] -eq $true) {
                                if (!$change.Archived) {
                                    throw 'The pending import is now archived. Its archive state was preserved.'
                                }
                            } elseif ($change.Category -in 'Subagent','Guardian' -and $change.Action -eq 'Add' -and !$change.Digest) {
                                # thread/read indexes these rollouts. Some subagents cannot be resumed directly.
                                if ($change.Archived) {
                                    $null = Invoke-CodexIndexRequest $index 'thread/archive' @{ threadId = $id }
                                }
                            } else {
                                $null = Invoke-CodexIndexRequest $index 'thread/resume' @{ threadId = $id; excludeTurns = $true }
                                if ($change.Digest) {
                                    $incomingTurns = @(Get-CodexVersionTurns $index $id)
                                    if ((Get-TextDigest ($incomingTurns -join ',')) -ne $change.Digest) {
                                        throw 'The imported version did not contain the expected turns.'
                                    }
                                }
                                if ($change.Name) {
                                    Set-VerifiedChatName $index $id $change.Name
                                }
                                if ($change.Archived) {
                                    $null = Invoke-CodexIndexRequest $index 'thread/archive' @{ threadId = $id }
                                } else {
                                    $null = Invoke-CodexIndexRequest $index 'thread/unsubscribe' @{ threadId = $id }
                                }
                            }
                            foreach ($oldId in $change.Superseded) {
                                if ($indexed[$oldId] -eq $true) {
                                    continue
                                }
                                $null = Invoke-CodexIndexRequest $index 'thread/resume' @{ threadId = $oldId; excludeTurns = $true }
                                $oldTurns = @(Get-CodexVersionTurns $index $oldId)
                                if ((Get-ChatVersionRelationship $oldTurns $incomingTurns) -eq 'BackupExtends') {
                                    $null = Invoke-CodexIndexRequest $index 'thread/archive' @{ threadId = $oldId }
                                } else {
                                    $null = Invoke-CodexIndexRequest $index 'thread/unsubscribe' @{ threadId = $oldId }
                                    Write-MergeWarning "Kept chat $(Format-ChatWarningLabel $warningTitles $oldId) active because its history no longer matches the preview."
                                }
                            }
                            $added[$id] = $change
                        } catch {
                            Write-MergeWarning "Chat version $(Format-ChatWarningLabel $warningTitles $id $change.OriginalId) could not finish importing. $($_.Exception.Message)"
                            $failedIds[$id] = $true
                            $failed++
                        }
                    }
                    if ($added.Count) {
                        $verified = Get-IndexedCodexChats $index @($added.Keys) @($added.Values)
                        foreach ($id in @($added.Keys)) {
                            $change = $added[$id]
                            try {
                                if (!$verified.ContainsKey($id) -or $verified[$id] -ne $change.Archived) {
                                    throw 'The indexed chat or its expected archive state could not be verified.'
                                }
                                if ($change.Action -eq 'ArchiveHost') {
                                    $existing=$currentChats[$change.OriginalId]
                                    if ($existing.Count -ne 1 -or (Get-HistoryHash $existing[0].File.FullName) -ne $change.Update.Before) {
                                        throw 'Original changed since preview. Both copies retained.'
                                    }
                                    if (!$existing[0].Archived) {
                                        $null=Invoke-CodexIndexRequest $index 'thread/archive' @{threadId=$change.OriginalId}
                                    }
                                    $confirmed=Get-IndexedCodexChats $index @($change.OriginalId)
                                    if ($confirmed[$change.OriginalId] -ne $true) { throw 'Could not verify archived parent.' }
                                }
                                if ($change.Action -eq 'Separate' -and $change.HostName) {
                                    Set-VerifiedChatName $index $change.OriginalId $change.HostName
                                }
                                if ($change.Action -ne 'Add') {
                                    Register-ChatVersion $codexRoot $change.OriginalId $id
                                }
                                $finished = Join-Path $scratch "complete-$id"
                                [IO.Directory]::Move((ConvertTo-WindowsFilePath $change.PendingDirectory), (ConvertTo-WindowsFilePath $finished))
                                Write-MergeLog "Verified $id. Archived=$($change.Archived) Parent=$($change.ParentId)"
                            } catch {
                                Write-MergeWarning "Chat version $(Format-ChatWarningLabel $warningTitles $id $change.OriginalId) could not finish importing. $($_.Exception.Message)"
                                $added.Remove($id)
                                $failed++
                            }
                        }
                    }
                }
            } finally {
                if ($index) { Stop-CodexChatIndex $index; $index=$null }
            }
            if ($checkpoint) {
                if ($failed -ne $priorFailed) { throw 'One or more related chats failed verification.' }
                Complete-RecoveryRecord $checkpoint
            }
            foreach ($id in $added.Keys) { $allAdded[$id]=$added[$id] }
        } catch {
            if (!$checkpoint -or $index) { throw }
            $groupError=$_.Exception.Message
            Assert-MergeAppClosed
            if (@(Get-RecoveryRecords | Where-Object { $_.Kind -eq 'History' -and $_.State -eq 'Ready' }).Count) { throw }
            Set-GroupRollbackReady $checkpoint
            Undo-ChatGroup $checkpoint
            foreach ($item in $group.Items) {
                $receipt=Join-Path $pendingRoot $item.Id
                $done=Join-Path $scratch "complete-$($item.Id)"
                if ($item.PendingDirectory -and [IO.Directory]::Exists($done)) {
                    [IO.Directory]::Move($done,$receipt)
                } elseif (!$item.PendingDirectory -and [IO.Directory]::Exists($receipt)) {
                    [IO.Directory]::Move($receipt,(Join-Path $scratch "rollback-$($item.Id)"))
                }
            }
            $failed=$priorFailed+$group.Items.Count
            $extended=$priorExtended
            $replaced=$priorReplaced
            Write-MergeWarning "Rolled back group $groupNumber. $groupError"
        }
    }
    $added=$allAdded
    if ($repairs.Count) {
        # Close the writer before copying the catalog. Keep the original merge lock
        # until verification finishes. Never expand the scope beyond the confirmed rows.
        try {
            if ($index) { Stop-CodexChatIndex $index; $index=$null }
            $verifiedImports = @($incoming | Where-Object { $added.ContainsKey($_.id) })
            $fresh = @{}
            if ($verifiedImports.Count) {
                foreach ($row in Get-ProjectPlan $source $codexRoot $scratch $verifiedImports verify) { $fresh[$row.id] = $row }
            }
            $approved = @{}
            $ready = @(foreach ($row in $repairs) {
                $now = $fresh[$row.id]
                if (!$now -or $now.status -ne 'Repair' -or $now.project -ne $row.project -or
                    $now.sideTab -ne $row.sideTab -or $now.createWorkspace -ne $row.createWorkspace -or
                    $now.name -cne $row.name -or $now.parent -ne $row.parent -or
                    $now.currentProject -ne $row.currentProject -or $now.create -ne $row.create -or
                    $now.sidebarStamp -ne $row.sidebarStamp -or $now.pin -ne $row.pin -or
                    $now.register -ne $row.register -or $now.desktopId -ne $row.desktopId -or
                    $now.assign -ne $row.assign -or $now.move -ne $row.move -or
                    !(Test-SameDirectory $now.old $row.old) -or !(Test-SameDirectory $now.root $row.root) -or
                    ($now.parent -and $fresh[$now.parent].status -eq 'Repair' -and !$approved[$now.parent])) {
                    Write-MergeWarning "Repair skipped for $($row.id). Import unverified or mapping changed. Review with P."
                    continue
                }
                $approved[$row.id] = $true
                $now
            })
            if ($ready.Count) {
                Assert-MergeAppClosed
                Invoke-ProjectRepairs $codexRoot $ready $scratch
                foreach ($row in $ready) { Write-MergeLog "Verified project repair for $($row.id)." }
            }
            Write-MergeStatus "Project repairs verified: $($ready.Count) of $($repairs.Count) proposed."
        } catch {
            Write-MergeWarning "Project repair stopped. Verified chat imports are preserved. Some project changes may remain. Review with P. $($_.Exception.Message)"
        }
    }
    Complete-RecoveryRecord $mergeRecord
    if (!$failed) {
        Clear-PreviousRecovery Merge $run
        Clear-PreviousRecovery Group $run
        if ($extended -or $replaced) { Clear-PreviousRecovery History $run }
    }

} finally {
    $cleanupTimer = [Diagnostics.Stopwatch]::StartNew()
    if ($interactive) { Write-Host 'Cleaning up temporary chat files...' -ForegroundColor Cyan }
    try {
        if ($index) {
            try { Stop-CodexChatIndex $index } catch { Write-MergeWarning "Indexer cleanup failed. $($_.Exception.Message)" }
        }
    } finally {
        try {
            if (Test-Path -LiteralPath $scratch -PathType Container) {
                Remove-OperationDirectory $scratch $codexRoot Merge -Log $cleanupLog
            }
        } finally {
            $lock.Dispose()
            if ($lease) { $lease.Dispose() }
            if ($workspace) {
                if ($interactive) { Write-Host 'Removing temporary backup files...' -ForegroundColor Cyan }
                Remove-BackupWorkspace $workspace -Log $cleanupLog
            }
        }
    }
    Write-MergeLog "Cleanup finished in $($cleanupTimer.ElapsedMilliseconds) ms."
    if ($noChanges) { Write-MergeStatus 'No chat versions to merge.' }
}

if ($interactive) {
    if ($failed -or $script:mergeWarnings.Count) { Show-MenuHeader 'MERGE COMPLETED WITH WARNINGS' Yellow }
    else { Show-MenuHeader 'CHAT MERGE COMPLETE' Green }
    Write-Host "Log: $script:mergeLog"
    foreach ($note in $script:mergeWarnings | Select-Object -Last 6) { Write-Host $note -ForegroundColor Yellow }
}
if ($failed -or $script:mergeWarnings.Count) {
    Write-MergeWarning "MERGE COMPLETED WITH WARNINGS. Extended: $extended. Replaced: $replaced. Imported: $($added.Count). $failed skipped or incomplete. Keep the source backup."
} else {
    Write-MergeStatus "CHAT MERGE COMPLETE. Extended: $extended. Replaced: $replaced. Imported: $($added.Count)."
}
