[CmdletBinding()]
param(
    [string]$BackupRoot,
    [string]$BackupPath,
    [switch]$Apply,
    [switch]$MainOnly,
    [switch]$IncludeEmptySideChats,
    [switch]$IncludeSubagents,
    [switch]$IncludeGuardianReviews
)

$ErrorActionPreference = 'Stop'
if (!$PSBoundParameters.ContainsKey('BackupRoot')) {
    $BackupRoot = Join-Path (Split-Path $PSScriptRoot -Parent) 'backups'
}
. (Join-Path $PSScriptRoot 'Backup-Catalog.ps1')
. (Join-Path $PSScriptRoot 'Codex-ChatIndex.ps1')
. (Join-Path $PSScriptRoot 'Codex-ChatVersions.ps1')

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
            [IO.File]::Delete($file.Destination)
        }
        throw
    } finally {
        foreach ($file in $files) {
            [IO.File]::Delete($file.Temporary)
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

$interactive = !$BackupPath
if ($interactive) {
    $BackupPath = Select-CodexBackup -Root $BackupRoot
    if (!$BackupPath) {
        Write-Output 'Chat merge canceled.'
        return
    }
}
$options = @{
    MainOnly = $MainOnly; IncludeEmptySideChats = $IncludeEmptySideChats
    IncludeSubagents = $IncludeSubagents; IncludeGuardianReviews = $IncludeGuardianReviews
}
if ($interactive -and !($MainOnly -or $IncludeEmptySideChats -or $IncludeSubagents -or $IncludeGuardianReviews)) {
    $options = Get-MergeSelection
    if (!$options) { Write-Output 'Chat merge canceled.'; return }
}
if ($options.MainOnly -and $options.IncludeEmptySideChats) {
    throw 'Choose either -MainOnly or -IncludeEmptySideChats.'
}
$selected = Get-RestorableBackup -Path $BackupPath
. "$PSScriptRoot/Integrity.ps1"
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

Write-Output "Selected backup: $($selected.Folder.FullName)"
Write-Output "  $(Get-CodexBackupDate $selected.Folder)"
Assert-MergeAppClosed
$lock = [IO.File]::Open((Join-Path $codexRoot 'chat-merge.lock'), [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::Write, [IO.FileShare]::None)
$scratch = Join-Path $codexRoot ('.chat-merge-staging-' + [guid]::NewGuid().ToString('N'))
$pendingRoot = Join-Path $codexRoot '.chat-merge-pending'
$index = $null
$workspace = $null
try {
    if ($selected.Packed) {
        . "$PSScriptRoot/VMware-Backup.ps1"
        $workspace = New-BackupWorkspace
        $contents = Expand-VMwareBackup $selected.Folder.FullName $workspace
        $source = Join-Path $contents $selected.HomeFolder
    }
    New-Item -ItemType Directory -Path $scratch | Out-Null
    $script:mergeCodexCli = Resolve-MergeCodexCli $scratch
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
    $backupTitles = Get-ChatWarningTitles @($source)
    $plan = New-CodexChatMergePlan $codexRoot $currentChats $backupChats $scratch $warningTitles $backupTitles $options $pending
    $changes = $plan.Changes
    $excluded = $plan.Excluded
    Write-Output "Excluded by selection: $($excluded.Guardian) Guardian reviews, $($excluded.Subagent) other subagents, $($excluded.Side) side chats and $($excluded.EmptySide) empty side chats."
    foreach ($group in $changes | Group-Object Category) {
        Write-Output "  $($group.Name): $($group.Count)"
    }
    $add = @($changes | Where-Object Action -EQ 'Add').Count
    $promote = @($changes | Where-Object Action -EQ 'Promote').Count
    $separate = @($changes | Where-Object Action -EQ 'Separate').Count
    Write-Output "Missing chats to add: $add. Longer versions to keep: $promote. Diverged versions to keep separately: $separate."
    $retries = @($changes | Where-Object PendingDirectory).Count
    if ($retries) {
        Write-Output "Unfinished imports to retry from this backup: $retries."
    }
    if ($plan.Skipped) {
        Write-Warning "$($plan.Skipped) chats could not be prepared safely. Their existing and backed-up copies are preserved."
    }
    if (!$changes.Count) {
        if ($plan.Skipped) {
            throw "Chat merge needs review. $($plan.Skipped) chats could not be prepared. Keep the source backup."
        }
        Write-Output 'No chat versions to merge.'
        return
    }
    # Confirm the CLI can actually initialize before asking to modify any chats.
    $probeRoot = Join-Path $scratch 'preflight'
    New-Item -ItemType Directory -Path $probeRoot | Out-Null
    $probe = Start-CodexChatIndex $probeRoot -Isolated
    Stop-CodexChatIndex $probe
    if ($promote) {
        Write-Output 'Longer verified versions get new chat IDs. Shorter active versions move to Archived.'
    }
    if ($interactive) {
        if ((Read-Host 'Apply chat merge? [y/N]') -ne 'Y') {
            Write-Output 'Chat merge canceled.'
            return
        }
    } elseif (!$Apply) {
        Write-Output 'Preview only. Rerun with -Apply to merge this backup.'
        return
    }

    Assert-MergeAppClosed
    $index = Start-CodexChatIndex $codexRoot
    $indexed = Get-IndexedCodexChats $index @($changes | ForEach-Object { $_.Id; $_.Superseded } | Select-Object -Unique) $changes
    $currentChats = Get-CodexChatFiles $codexRoot
    $added = @{}
    $failedIds = @{}
    $failed = $plan.Skipped
    for ($i = 0; $i -lt $changes.Count; $i++) {
        $change = $changes[$i]
        $id = $change.Id
        if (!$change.PendingDirectory -and ($indexed.ContainsKey($id) -or $currentChats.ContainsKey($id))) {
            continue
        }
        Assert-MergeAppClosed -IndexerId $index.Process.Id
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
                    $null = Invoke-CodexIndexRequest $index 'thread/name/set' @{ threadId = $id; name = $change.Name }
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
                    Write-Warning "Kept chat $(Format-ChatWarningLabel $warningTitles $oldId) active because its history no longer matches the preview."
                }
            }
            $added[$id] = $change
        } catch {
            Write-Warning "Chat version $(Format-ChatWarningLabel $warningTitles $id $change.OriginalId) could not finish importing. $($_.Exception.Message)"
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
                if ($change.Action -ne 'Add') {
                    Register-ChatVersion $codexRoot $change.OriginalId $id
                }
                $finished = Join-Path $scratch "complete-$id"
                [IO.Directory]::Move((ConvertTo-WindowsFilePath $change.PendingDirectory), (ConvertTo-WindowsFilePath $finished))
            } catch {
                Write-Warning "Chat version $(Format-ChatWarningLabel $warningTitles $id $change.OriginalId) could not finish importing. $($_.Exception.Message)"
                $added.Remove($id)
                $failed++
            }
        }
    }
    if ($failed) {
        throw "Chat merge needs review. Verified $($added.Count) imported versions. $failed operations did not complete. Keep the source backup."
    }
    Write-Output "CHAT MERGE COMPLETE. Imported and verified $($added.Count) chat versions."
} finally {
    try {
        if ($index) {
            Stop-CodexChatIndex $index
        }
    } finally {
        try {
            if (Test-Path -LiteralPath $scratch -PathType Container) {
                $temporary = Get-Item -LiteralPath $scratch -Force
                if ($temporary.Parent.FullName -eq $codexRoot -and
                    $temporary.Name -match '^\.chat-merge-staging-[0-9a-f]{32}$' -and
                    !($temporary.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
                    [IO.Directory]::Delete((ConvertTo-WindowsFilePath $temporary.FullName), $true)
                }
            }
        } finally {
            $lock.Dispose()
            if ($workspace) { Remove-BackupWorkspace $workspace }
        }
    }
}
