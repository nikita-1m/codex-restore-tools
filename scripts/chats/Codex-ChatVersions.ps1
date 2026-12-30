function Get-TextDigest {
    param([string]$Text)

    $sha256 = [Security.Cryptography.SHA256]::Create()
    try {
        return [BitConverter]::ToString($sha256.ComputeHash([Text.Encoding]::UTF8.GetBytes($Text))).Replace('-', '').ToLowerInvariant()
    } finally {
        $sha256.Dispose()
    }
}

function Get-VersionGuid {
    param([string]$Key)

    $hash = Get-TextDigest $Key
    # RFC 9562 version 8 UUID, derived from the conversation and its version.
    $digits = $hash.Substring(0, 12) + '8' + $hash.Substring(13, 3) + 'a' + $hash.Substring(17, 15)
    return [guid]::ParseExact($digits, 'N').ToString()
}

function Test-SameRolloutFiles {
    param($First, $Second)

    if ($First.Count -ne $Second.Count) {
        return $false
    }
    $right = @{}
    foreach ($entry in $Second) {
        $right[$entry.File.Name] = $entry
    }
    foreach ($entry in $First) {
        $other = $right[$entry.File.Name]
        if (!$other -or $entry.File.Length -ne $other.File.Length -or
            (Get-ChatEntryDigest $entry) -ne (Get-ChatEntryDigest $other)) {
            return $false
        }
    }
    return $true
}

function Get-ChatEntryDigest {
    param($Entry)

    if (!$Entry.Digest) {
        $value = Get-RolloutHash (ConvertTo-WindowsFilePath $Entry.File.FullName)
        $Entry | Add-Member -NotePropertyName Digest -NotePropertyValue $value
    }
    return $Entry.Digest
}

function Read-RolloutHeader {
    param([IO.Stream]$Stream)

    $buffer = [IO.MemoryStream]::new()
    try {
        # Leave the stream exactly at the first body byte for validation and branching.
        $chunk = [byte[]]::new(16384)
        do {
            $count = $Stream.Read($chunk, 0, $chunk.Length)
            $end = [Array]::IndexOf($chunk, [byte]10, 0, $count)
            $take = if ($end -lt 0) { $count } else { $end + 1 }
            if (!$count -or $buffer.Length + $take -gt 4MB) {
                throw 'Could not read a complete rollout header.'
            }
            $buffer.Write($chunk, 0, $take)
            if ($take -lt $count) { $null = $Stream.Seek($take - $count, [IO.SeekOrigin]::Current) }
        } while ($end -lt 0)
        return [Text.UTF8Encoding]::new($false, $true).GetString($buffer.ToArray())
    } finally {
        $buffer.Dispose()
    }
}

function Assert-RolloutBody {
    param([IO.Stream]$Stream, [string]$FileName)

    # Codex may index a valid prefix and silently ignore a damaged record.
    $reader = [IO.StreamReader]::new($Stream, [Text.UTF8Encoding]::new($false, $true), $false)
    $lineNumber = 1
    try {
        while ($null -ne ($line = $reader.ReadLine())) {
            $lineNumber++
            try {
                $record = ConvertFrom-Json -InputObject $line -ErrorAction Stop
            } catch {
                throw "Invalid JSON in $FileName at line $lineNumber."
            }
            if ($line -notmatch '^\s*\{' -or !$record.type -or $null -eq $record.payload) {
                throw "Invalid rollout record in $FileName at line $lineNumber."
            }
        }
    } finally {
        $reader.Dispose()
    }
}

function Expand-ChatRollout {
    param($Entry, [string]$Root)

    $node = Join-Path $env:USERPROFILE '.cache\codex-runtimes\codex-primary-runtime\dependencies\node\bin\node.exe'
    if (!(Test-Path -LiteralPath $node -PathType Leaf)) {
        $node = (Get-Command node.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1).Source
    }
    if (!$node) { throw 'Reading compressed chats requires Node.js with Zstandard support (Node 24 or newer).' }

    $directory = Join-Path $Root ('expand-' + [guid]::NewGuid().ToString('N'))
    [void][IO.Directory]::CreateDirectory($directory)
    $output = Join-Path $directory $Entry.File.BaseName
    $result = & $node "$PSScriptRoot\Expand-Rollout.cjs" $Entry.File.FullName $output
    if ($LASTEXITCODE -ne 0) { throw "Could not decompress $($Entry.File.Name). $result" }

    # The merge plan, staged index and retry receipts all need the same JSONL bytes.
    $Entry.File = [IO.FileInfo]::new($output)
    $Entry.PSObject.Properties.Remove('Digest')
}


function Get-ChatVersionHeader {
    param($Entry)

    if (!$Entry.Header) {
        if ($Entry.File.Extension -ne '.jsonl') {
            throw 'Comparing or branching this overlap needs an uncompressed rollout.'
        }
        $stream = [IO.File]::OpenRead((ConvertTo-WindowsFilePath $Entry.File.FullName))
        try {
            $record = Read-RolloutHeader $stream | ConvertFrom-Json
            if ($record.type -ne 'session_meta' -or $record.payload.id -ne $Entry.ChatId) {
                throw 'A rollout header does not match its filename chat ID.'
            }
            Assert-RolloutBody $stream $Entry.File.Name
            $Entry | Add-Member -NotePropertyName Header -NotePropertyValue $record.payload
        } finally {
            $stream.Dispose()
        }
    }
    return $Entry.Header
}

function Get-ChatVersionLineage {
    param($Context, $Tip)

    $seen = @{}
    $current = $Tip
    while ($current) {
        if ($seen.ContainsKey($current.RolloutId)) {
            throw 'The rollout lineage contains a cycle.'
        }
        $seen[$current.RolloutId] = $true
        if ($current.File.Extension -eq '.zst') {
            Expand-ChatRollout $current $Context.Root
        }
        $current
        $meta = Get-ChatVersionHeader $current
        if (!$meta.history_base) {
            break
        }
        $parent = if ($meta.history_base.rollout_id) { $meta.history_base.rollout_id } else { $meta.history_base.thread_id }
        $current = $Context.Rollouts[$parent]
        if (!$current) {
            throw 'The backup is missing an ancestor needed to read this chat.'
        }
    }
}

function Get-ChatDependencyEntries {
    param($Context, $Entries)

    $required = @{}
    foreach ($entry in $Entries) {
        foreach ($ancestor in Get-ChatVersionLineage $Context $entry) {
            $required[$ancestor.File.Name] = $ancestor
        }
    }
    return $required.Values
}

function New-ChatVersionContext {
    param([string]$Root, $Chats)

    New-Item -ItemType Directory -Path $Root | Out-Null
    $rollouts = @{}
    foreach ($group in $Chats.Values) {
        foreach ($entry in $group) {
            if ($rollouts.ContainsKey($entry.RolloutId)) {
                $rollouts[$entry.RolloutId] = $null
            } else {
                $rollouts[$entry.RolloutId] = $entry
            }
        }
    }
    return [pscustomobject]@{
        Root = $Root
        Chats = $Chats
        Rollouts = $rollouts
        Staged = @{}
        Versions = @{}
        Hydrated = @{}
        Index = $null
    }
}

function Get-ChatVersion {
    param($Context, [string]$Id)

    if ($Context.Versions.ContainsKey($Id)) {
        return $Context.Versions[$Id]
    }
    $entries = $Context.Chats[$Id]
    $needed = @(Get-ChatDependencyEntries $Context $entries | Where-Object { !$Context.Staged.ContainsKey($_.File.Name) })
    if ($needed.Count) {
        Copy-CodexChatFiles $Context.Root $needed
        foreach ($entry in $needed) {
            $Context.Staged[$entry.File.Name] = $true
        }
    }
    if (!$Context.Index) {
        $Context.Index = Start-CodexChatIndex $Context.Root -Isolated
    }
    $read = Invoke-CodexIndexRequest $Context.Index 'thread/read' @{ threadId = $Id; includeTurns = $false }
    $tip = $entries | Where-Object { $_.File.Name -eq [IO.Path]::GetFileName($read.thread.path) } | Select-Object -First 1
    if (!$tip) {
        throw 'Codex did not identify the selected version in the staged rollouts.'
    }
    $lineage = @(Get-ChatVersionLineage $Context $tip)
    [array]::Reverse($lineage)
    foreach ($ancestor in $lineage) {
        $ancestorId = $ancestor.ChatId
        if ($ancestorId -ne $Id -and !$Context.Hydrated.ContainsKey($ancestorId)) {
            $null = Invoke-CodexIndexRequest $Context.Index 'thread/read' @{ threadId = $ancestorId; includeTurns = $false }
            $null = Invoke-CodexIndexRequest $Context.Index 'thread/resume' @{ threadId = $ancestorId; excludeTurns = $true }
            $null = Invoke-CodexIndexRequest $Context.Index 'thread/unsubscribe' @{ threadId = $ancestorId }
            $Context.Hydrated[$ancestorId] = $true
        }
    }
    $resumed = Invoke-CodexIndexRequest $Context.Index 'thread/resume' @{ threadId = $Id; excludeTurns = $true }
    try {
        $messages = New-Object 'System.Collections.Generic.List[object]'
        $turns = @(Get-CodexVersionTurns $Context.Index $Id $messages)
    } finally {
        $null = Invoke-CodexIndexRequest $Context.Index 'thread/unsubscribe' @{ threadId = $Id }
    }
    if (!$turns.Count -and !$resumed.thread.attachedToThreadId) {
        throw 'Codex returned no turns for this copy. The overlap cannot be verified.'
    }
    $Context.Hydrated[$Id] = $true
    $version = [pscustomobject]@{
        Turns = $turns
        Messages = $messages
        ParentId = $resumed.thread.attachedToThreadId
        Tip = $tip
        Name = $read.thread.name
        Preview = $read.thread.preview
        Digest = Get-TextDigest ($turns -join ',')
    }
    $Context.Versions[$Id] = $version
    return $version
}

function Get-RegisteredChatVersions {
    param([string]$Root, [string]$Id, $CurrentChats)

    $directory = Join-Path $Root "chat-merge-versions\$Id"
    if (Test-Path -LiteralPath $directory -PathType Container) {
        Get-ChildItem -LiteralPath $directory -Filter '*.version' -File |
            Where-Object { $CurrentChats.ContainsKey($_.BaseName) } |
            Select-Object -ExpandProperty BaseName
    }
}

function Register-ChatVersion {
    param([string]$Root, [string]$OriginalId, [string]$VersionId)

    $directory = Join-Path $Root "chat-merge-versions\$OriginalId"
    New-Item -ItemType Directory -Path $directory -Force | Out-Null
    $receipt = [IO.File]::Open((Join-Path $directory "$VersionId.version"), [IO.FileMode]::OpenOrCreate)
    $receipt.Dispose()
}

function Get-ChatWarningTitles {
    param([string[]]$Roots)

    # Read local names first so the last saved backup name takes precedence.
    $titles = @{}
    foreach ($root in $Roots) {
        $path = Join-Path $root 'session_index.jsonl'
        if (!(Test-Path -LiteralPath $path -PathType Leaf)) { continue }
        try {
            foreach ($line in [IO.File]::ReadLines((ConvertTo-WindowsFilePath $path))) {
                try {
                    $row = ConvertFrom-Json -InputObject $line -ErrorAction Stop
                } catch {
                    continue
                }
                if ($row.id -is [string] -and $row.thread_name -is [string]) {
                    $title = ($row.thread_name -replace '[\s\p{Cc}]+', ' ').Trim()
                    if ($title) { $titles[$row.id] = $title }
                }
            }
        } catch {
            Write-MergeWarning "Could not read chat titles from $path."
        }
    }
    return $titles
}

function Format-ChatWarningLabel {
    param($Titles, [string]$Id, [string]$OriginalId = $Id)

    $title = $Titles[$OriginalId]
    if (!$title) { return $Id }
    return '"{0}" ({1})' -f $title, $Id
}

function Get-MergeSelection {
    while ($true) {
        Write-Host 'Enter for main chats and populated side chats. Optional letters can be combined:'
        Write-Host '  M  Main chats only (omit side chats)     E  Include empty side chats'
        Write-Host '  S  Include other subagents               G  Include Guardian reviews'
        Write-Host '  X  Skip project and working directory repair (enabled by default)'
        Write-Host '  N  Leave new sidebar projects unpinned'
        $letters = (Read-Host 'Options [Enter for defaults, Q to cancel]') -replace '[,\s]', ''
        if ($letters -eq 'Q') { return }
        if ($letters -match '^[MESGXN]*$' -and $letters -notmatch 'M.*E|E.*M') {
            return @{
                MainOnly = $letters -match 'M'
                IncludeEmptySideChats = $letters -match 'E'
                IncludeSubagents = $letters -match 'S'
                IncludeGuardianReviews = $letters -match 'G'
                SkipProjectRepair = $letters -match 'X'
                SkipPinRestore = $letters -match 'N'
            }
        }
        Write-Host 'Choose M or E, or leave both out. Only M, E, S, G, X and N are valid options.'
    }
}

function Get-MergeCategory {
    param($Header)

    if ($Header.thread_source -eq 'guardian_review' -or $Header.source.subagent.other -eq 'guardian') {
        return 'Guardian'
    }
    if ($Header.thread_source -eq 'subagent' -or $Header.source.subagent) { return 'Subagent' }
    if ($Header.attached_thread -or $Header.attached_thread_parent_id) { return 'Side' }
    return 'Main'
}

function Get-InheritedDigest {
    param($Entry, [long]$Length)

    # The indexer may still be appending settings after the inherited boundary.
    $path = ConvertTo-WindowsFilePath $Entry.File.FullName
    $stream = [IO.File]::Open($path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
    $hash = [Security.Cryptography.SHA256]::Create()
    try {
        if ($Length -le 0 -or $stream.Length -lt $Length) { throw 'Invalid inherited history boundary.' }
        $buffer = New-Object byte[] 65536
        while ($Length -gt 0) {
            $read = $stream.Read($buffer, 0, [Math]::Min($Length, [long]$buffer.Length))
            if (!$read) { throw 'Parent history ended unexpectedly.' }
            $null = $hash.TransformBlock($buffer, 0, $read, $buffer, 0)
            $Length -= $read
        }
        if ($buffer[$read - 1] -ne 10) { throw 'Inherited history splits a record.' }
        $null = $hash.TransformFinalBlock($buffer, 0, 0)
        return [BitConverter]::ToString($hash.Hash)
    } finally {
        $hash.Dispose()
        $stream.Dispose()
    }
}

function Get-ChatRequirements {
    param($Context, $Entries)

    # A history base may point to a later segment of a parent, or to its own earlier segment.
    $seen = @{}
    foreach ($entry in $Entries) {
        $chain = @(Get-ChatVersionLineage $Context $entry)
        for ($i = 1; $i -lt $chain.Count; $i++) {
            $ancestor = $chain[$i]
            $base = $chain[$i - 1].Header.history_base
            $length = [long]$base.end_byte_offset
            $key = "$($ancestor.RolloutId)/$length"
            if ($seen[$key]) { continue }
            $seen[$key] = $true
            $digest = Get-InheritedDigest $ancestor $length
            if ($ancestor.ChatId -ne $entry.ChatId) {
                [pscustomobject]@{
                    ChatId = $ancestor.ChatId
                    RolloutId = $ancestor.RolloutId
                    Length = $length
                    Digest = $digest
                }
            }
        }
    }
}

function Assert-ChatRequirements {
    param($Requirements, $Chats, [string]$Scratch)

    foreach ($requirement in $Requirements) {
        $matchesForId = @($Chats[$requirement.ChatId] | Where-Object RolloutId -EQ $requirement.RolloutId)
        if ($matchesForId.Count -ne 1) { throw "Missing or ambiguous parent rollout $($requirement.RolloutId)." }
        $entry = $matchesForId[0]
        if ($entry.File.Extension -eq '.zst') { Expand-ChatRollout $entry $Scratch }
        if ((Get-InheritedDigest $entry $requirement.Length) -ne $requirement.Digest) {
            throw "Parent $($requirement.ChatId) differs within the inherited history."
        }
    }
}

# Ignore only confirmed background tails. Never discard text or a user action
# (including an image-only user turn) on either side of a divergence.
function Test-HeartbeatDifference($Left,$Right) {
    $common=0
    while ($common -lt [Math]::Min($Left.Turns.Count,$Right.Turns.Count) -and
        $Left.Turns[$common] -ceq $Right.Turns[$common]) { $common++ }
    if (!$common) { return $false }
    $different=$false
    foreach ($version in $Left,$Right) {
        if ($version.Messages.Count -ne $version.Turns.Count) { return $false }
        for ($n=$common; $n -lt $version.Turns.Count; $n++) {
            if (!$version.Messages[$n].Heartbeat) { return $false }
            $different=$true
        }
    }
    return $different
}

function Test-HeartbeatTurn($Turn) {
    if ($Turn.status -ne 'completed') { return $false }
    $found=$false
    foreach ($item in $Turn.items) {
        if ($item.type -eq 'userMessage') { return $false }
        if ($item.type -eq 'agentMessage') {
            if ($item.text -notmatch '^\s*<heartbeat>\s*<automation_id>[0-9a-f-]{36}</automation_id>[\s\S]*</heartbeat>\s*$') { return $false }
            $found=$true
        }
    }
    return $found
}

function Get-SourceBranches($Source,$BackupChats) {
    $map=@{}
    $path=Join-Path $Source 'chat-merge-versions'
    if ($Source -and (Test-Path -LiteralPath $path -PathType Container)) {
        foreach ($dir in Get-ChildItem -LiteralPath $path -Directory) {
            if (!$BackupChats.ContainsKey($dir.Name) -or ($dir.Attributes -band [IO.FileAttributes]::ReparsePoint)) { continue }
            foreach ($id in Get-RegisteredChatVersions $Source $dir.Name $BackupChats) {
                if ($map.ContainsKey($id)) { throw 'Ambiguous incoming version receipt.' }
                $map[$id]=$dir.Name
            }
        }
    }
    return $map
}

function New-CodexChatMergePlan {
    param([string]$Root, $CurrentChats, $BackupChats, [string]$Scratch, $WarningTitles, $BackupTitles, $Options, $Pending, $SourceRoot)

    Assert-MergeAppClosed
    $current = New-ChatVersionContext (Join-Path $Scratch 'current') $CurrentChats
    $backup = New-ChatVersionContext (Join-Path $Scratch 'backup') $BackupChats
    $check = New-ChatVersionContext (Join-Path $Scratch 'validate') @{}
    $prepared = Join-Path $Scratch 'versions'
    New-Item -ItemType Directory -Path $prepared | Out-Null
    $plan = New-Object 'System.Collections.Generic.List[object]'
    $excluded = @{ Guardian = 0; Subagent = 0; Side = 0; EmptySide = 0 }
    $skipped = 0
    $branches=Get-SourceBranches $SourceRoot $BackupChats
    $automation=0
    try {
        $reviewed = 0
        foreach ($id in $BackupChats.Keys | Sort-Object) {
            $reviewed++
            if ($interactive -and ![Console]::IsOutputRedirected) {
                Write-Progress -Activity 'Comparing chat histories' -Status "Reviewing $reviewed of $($BackupChats.Count) | $([int]$comparisonTimer.Elapsed.TotalSeconds)s elapsed | $skipped skipped" -PercentComplete (100*($reviewed-1)/$BackupChats.Count)
            }
            try {
                $backupEntries = $BackupChats[$id]
                $first = $backupEntries | Where-Object RolloutId -EQ $id | Select-Object -First 1
                if (!$first) { $first = $backupEntries[0] }
                if ($first.File.Extension -eq '.zst') { Expand-ChatRollout $first $backup.Root }
                $header = Get-ChatVersionHeader $first
                $category = Get-MergeCategory $header
                if (($category -eq 'Guardian' -and !$Options.IncludeGuardianReviews) -or
                    ($category -eq 'Subagent' -and !$Options.IncludeSubagents) -or
                    ($category -eq 'Side' -and $Options.MainOnly)) {
                    $excluded[$category]++
                    continue
                }
                $archive = @($backupEntries | Select-Object -ExpandProperty Archived -Unique)
                if ($archive.Count -ne 1) {
                    throw 'The backup has both active and archived rollouts for this chat.'
                }
                $requirements = @(Get-ChatRequirements $backup $backupEntries)
                $parentId = $null
                $incoming = $null
                if ($category -eq 'Side') {
                    $parentId = if ($header.attached_thread_parent_id) { $header.attached_thread_parent_id } else { $header.forked_from_id }
                    if (!$parentId -or $parentId -notin $requirements.ChatId) {
                        throw 'The attached parent is missing from the inherited history.'
                    }
                    $incoming = Get-ChatVersion $backup $id
                    if ($incoming.ParentId -ne $parentId) { throw 'Codex could not confirm the attached parent.' }
                    if (!$incoming.Turns.Count) {
                        $category = 'EmptySide'
                        if (!$Options.IncludeEmptySideChats) {
                            $excluded.EmptySide++
                            continue
                        }
                    }
                }
                if ($Pending.ContainsKey($id)) {
                    $retry = $Pending[$id]
                    if ($retry.ParentId -ne $parentId) { throw 'Pending import has a different parent.' }
                    if ($requirements.Count -and !(Test-SameRolloutFiles $retry.Entries $backupEntries)) {
                        throw 'Pending inherited history differs from this backup.'
                    }
                    $retry | Add-Member -NotePropertyName Category -NotePropertyValue $category -Force
                    $retry | Add-Member -NotePropertyName Requirements -NotePropertyValue $requirements -Force
                    if ($category -eq 'Subagent') {
                        $retry | Add-Member -NotePropertyName SpawnParentId -NotePropertyValue $header.source.subagent.thread_spawn.parent_thread_id -Force
                    }
                    $plan.Add($retry)
                    continue
                }
                if (!$CurrentChats.ContainsKey($id)) {
                    # A branch can already be present under its original ID on the
                    # machine it came from. Verify contents before suppressing it.
                    if ($branches.ContainsKey($id) -and $CurrentChats.ContainsKey($branches[$id]) -and $category -eq 'Main') {
                        $incoming=Get-ChatVersion $backup $id
                        $localOriginal=Get-ChatVersion $current $branches[$id]
                        if ((Get-ChatVersionRelationship $localOriginal.Turns $incoming.Turns) -eq 'CurrentContainsBackup') {
                            Write-MergeLog "Already present under original ID: $id"
                            continue
                        }
                    }
                    if ($requirements.Count -and !$incoming) { $incoming = Get-ChatVersion $backup $id }
                    $plan.Add([pscustomobject]@{
                        Id = $id; OriginalId = $id; Action = 'Add'; Entries = $backupEntries
                        Archived = $archive[0]; Superseded = @(); Name = $BackupTitles[$id]; Digest = $incoming.Digest
                        SpawnParentId = $header.source.subagent.thread_spawn.parent_thread_id
                        ParentId = $parentId; Requirements = $requirements; Category = $category
                    })
                    continue
                }
                $currentEntries = $CurrentChats[$id]
                if ($requirements.Count) { Assert-ChatRequirements $requirements $CurrentChats $Scratch }
                if (Test-SameRolloutFiles $currentEntries $backupEntries) { continue }
                if ($parentId) {
                    $existing = Get-ChatVersion $current $id
                    if ($existing.ParentId -ne $parentId) { throw 'Side chat parent differs.' }
                    if (Test-HeartbeatDifference $existing $incoming) { $automation++; continue }
                    $sideRelation=Get-ChatVersionRelationship $existing.Turns $incoming.Turns
                    if ($sideRelation -eq 'CurrentContainsBackup') { continue }
                    if ($sideRelation -ne 'BackupExtends') { throw 'Divergent side chat preserved for review.' }
                    $plan.Add([pscustomobject]@{
                        Id=$id;OriginalId=$id;Action='Extend';Category=$category;Archived=$false
                        Update=(Get-StrictHistoryUpdate $currentEntries $backupEntries)
                        Entries=$backupEntries;Digest=$incoming.Digest;ParentId=$parentId
                        Requirements=$requirements;Superseded=@();Name=$WarningTitles[$id]
                    })
                    continue
                }
                $incoming = Get-ChatVersion $backup $id
                $versionId = Get-VersionGuid "$id/history/$($incoming.Digest)"
                if ($CurrentChats.ContainsKey($versionId)) {
                    continue
                }
                $older = @{}
                $contained = $false
                foreach ($other in @($id) + @(Get-RegisteredChatVersions $Root $id $CurrentChats)) {
                    $existing = Get-ChatVersion $current $other
                    if ($other -eq $id -and (Test-HeartbeatDifference $existing $incoming)) {
                        $automation++; $contained=$true; break
                    }
                    $relation = Get-ChatVersionRelationship $existing.Turns $incoming.Turns
                    if ($relation -eq 'CurrentContainsBackup') {
                        $contained = $true
                        break
                    }
                    if ($relation -eq 'BackupExtends') {
                        $older[$other] = $existing
                    }
                }
                if ($contained) {
                    continue
                }
                if ($older.Count) {
                    if (!$older.ContainsKey($id) -or $older.Count -ne 1) {
                        throw 'Multiple or previously branched versions require review.'
                    }
                    $plan.Add([pscustomobject]@{
                        Id=$id;OriginalId=$id;Action='Extend';Category=$category;Archived=$false
                        Update=(Get-StrictHistoryUpdate $currentEntries $backupEntries)
                        Entries=$backupEntries;Digest=$incoming.Digest;ParentId=$parentId
                        Requirements=$requirements;Superseded=@();Name=$WarningTitles[$id]
                    })
                    continue
                }
                $entries = @(New-VerifiedChatVersion $backup $incoming $versionId $prepared $check)
                $label = if ($incoming.Name) { $incoming.Name } else { $incoming.Preview }
                if ($label) { $label = $label.Trim() } else { $label = 'Codex chat' }
                if ($label.Length -gt 120) { $label = $label.Substring(0, 120) }
                $name = "$label (backup version)"
                $plan.Add([pscustomobject]@{
                    Id = $versionId; OriginalId = $id; Action = 'Separate'; Entries = $entries
                    Conflict = (New-ConflictSummary $current.Versions[$id] $incoming)
                    Category = $category
                    Archived = $incoming.Tip.Archived; Superseded = @(); Name = $name; Digest = $incoming.Digest
                })
            } catch {
                Write-MergeWarning "Skipped chat $(Format-ChatWarningLabel $WarningTitles $id). $($_.Exception.Message)"
                $skipped++
            }
        }
    } finally {
        if ($interactive -and ![Console]::IsOutputRedirected) { Write-Progress -Activity 'Comparing chat histories' -Completed }
        foreach ($context in $check, $backup, $current) {
            if ($context.Index) {
                Stop-CodexChatIndex $context.Index
            }
        }
    }
    if ($automation) { Write-Host "Preserved $automation chats with only background heartbeat differences." }
    return [pscustomobject]@{ Changes = $plan.ToArray(); Skipped = $skipped; Excluded = $excluded; Automation=$automation }
}

function Confirm-ParentRequirements($Result,$CurrentChats,$Scratch) {
    $plan=$Result.Changes
    $skipped=$Result.Skipped
    # Compare only the bytes inherited by each child. Later parent turns may differ.
    $available = $CurrentChats.Clone()
    $ordered = @(foreach ($change in $plan | Sort-Object { $_.Requirements.Count }) {
        try {
            Assert-ChatRequirements $change.Requirements $available $Scratch
            $available[$change.Id] = $change.Entries
            $change
        } catch {
            Write-MergeWarning "Skipped chat $(Format-ChatWarningLabel $WarningTitles $change.Id). $($_.Exception.Message)"
            $skipped++
        }
    })
    $Result.Changes=@($ordered)
    $Result.Skipped=$skipped
}

function New-VerifiedChatVersion {
    param($SourceContext, $Version, [string]$Id, [string]$PreparedRoot, $CheckContext)

    $entries = @(New-SeparateChatVersion $SourceContext $Version $Id $PreparedRoot)
    $CheckContext.Chats[$Id] = $entries
    foreach ($entry in $entries) {
        $CheckContext.Rollouts[$entry.RolloutId] = $entry
    }
    $verified = Get-ChatVersion $CheckContext $Id
    if ($verified.Digest -ne $Version.Digest) {
        throw 'The independent copy did not reproduce all the original turns.'
    }
    return $entries
}

function Get-CodexVersionTurns {
    param($Index, [string]$Id, $Messages)

    $cursor = $null
    $seen = @{}
    do {
        try {
            $page = Invoke-CodexIndexRequest $Index 'thread/turns/list' @{
                threadId = $Id; sortDirection = 'asc'; limit = 5; itemsView = 'full'; cursor = $cursor
            }
        } catch {
            if ($cursor -or $_.Exception.Message -notlike '*list_turns is not supported*') {
                throw
            }
            $legacy = Invoke-CodexIndexRequest $Index 'thread/read' @{ threadId = $Id; includeTurns = $true }
            $page = [pscustomobject]@{ data = $legacy.thread.turns; nextCursor = $null }
        }
        foreach ($turn in $page.data) {
            if ($turn.status -eq 'inProgress') {
                throw 'This copy has an unfinished turn. Its version cannot be compared safely.'
            }
            if ($null -ne $Messages) {
                $texts = @(foreach ($message in $turn.items) {
                    if ($message.type -eq 'userMessage') {
                        foreach ($part in $message.content) {
                            if ($part.type -eq 'text' -and $part.text) { $part.text }
                        }
                    }
                })
                $reply = @($turn.items | Where-Object { $_.type -eq 'agentMessage' -and $_.text } | Select-Object -Last 1 -ExpandProperty text)
                $Messages.Add([pscustomobject]@{Reply=($reply -join ' ');Text=($texts -join ' ');Time=$turn.startedAt;Heartbeat=(Test-HeartbeatTurn $turn)})
            }
            $items = @(foreach ($item in $turn.items) {
                $content = [ordered]@{}
                foreach ($property in $item.psobject.Properties) {
                    if ($property.Name -ne 'id') {
                        $content[$property.Name] = $property.Value
                    }
                }
                $content
            })
            $data = [ordered]@{ id = $turn.id; status = $turn.status; error = $turn.error; items = $items }
            Get-TextDigest (ConvertTo-Json -InputObject $data -Compress -Depth 100)
        }
        $cursor = $page.nextCursor
        if ($cursor) {
            if ($seen.ContainsKey($cursor)) {
                throw 'Codex returned a repeated turn cursor.'
            }
            $seen[$cursor] = $true
        }
    } while ($cursor)
}

function Get-ChatVersionRelationship {
    param($Current, $Backup)

    $common = [Math]::Min($Current.Count, $Backup.Count)
    for ($i = 0; $i -lt $common; $i++) {
        if ($Current[$i] -ne $Backup[$i]) {
            return 'Diverged'
        }
    }
    if ($Current.Count -lt $Backup.Count) {
        return 'BackupExtends'
    }
    return 'CurrentContainsBackup'
}

function New-SeparateChatVersion {
    param($SourceContext, $Version, [string]$Id, [string]$OutputRoot)

    $lineage = @(Get-ChatVersionLineage $SourceContext $Version.Tip)
    [array]::Reverse($lineage)
    $tip = $Version.Tip
    $destination = Join-Path $OutputRoot "rollout-$($tip.Stamp)-$Id.jsonl"
    $utf8 = [Text.UTF8Encoding]::new($false, $true)
    $source = [IO.File]::OpenRead((ConvertTo-WindowsFilePath $tip.File.FullName))
    try {
        $header = Read-RolloutHeader $source | ConvertFrom-Json
    } finally {
        $source.Dispose()
    }
    $header.payload.id = $Id
    if ($header.payload.PSObject.Properties['session_id']) {
        $header.payload.session_id = $Id
    }
    foreach ($field in 'history_base', 'forked_from_id', 'attached_thread_parent_id') {
        $header.payload.PSObject.Properties.Remove($field)
    }
    $paged = $header.payload.history_mode -eq 'paginated'
    if ($paged) {
        $header.ordinal = 0
    } elseif ($lineage.Count -ne 1) {
        throw 'A legacy chat has unsupported inherited rollout data.'
    }

    # Flatten bounded ancestor prefixes so the copy is independent of the live branch.
    $out = [IO.File]::Open((ConvertTo-WindowsFilePath $destination), [IO.FileMode]::CreateNew)
    $writer = [IO.StreamWriter]::new($out, $utf8)
    $writer.NewLine = "`n"
    try {
        $writer.WriteLine((ConvertTo-Json -InputObject $header -Compress -Depth 100))
        $ordinal = 1
        for ($i = 0; $i -lt $lineage.Count; $i++) {
            $entry = $lineage[$i]
            $bounded = $i + 1 -lt $lineage.Count
            $file = [IO.File]::OpenRead((ConvertTo-WindowsFilePath $entry.File.FullName))
            try {
                $limit = if ($bounded) { [long]$lineage[$i + 1].Header.history_base.end_byte_offset } else { $file.Length }
                $originalHeader = Read-RolloutHeader $file
                $offset = $file.Position
                $eolBytes = if ($originalHeader.EndsWith("`r`n")) { 2 } else { 1 }
                if ($limit -lt $offset -or $limit -gt $file.Length) {
                    throw 'An inherited history boundary is outside its source rollout.'
                }
                $reader = [IO.StreamReader]::new($file, $utf8)
                while ($offset -lt $limit) {
                    $line = $reader.ReadLine()
                    if ($null -eq $line) {
                        throw 'An inherited history ended before its saved boundary.'
                    }
                    $offset += $utf8.GetByteCount($line) + $eolBytes
                    if ($offset -gt $limit -and ($bounded -or !$reader.EndOfStream)) {
                        throw 'An inherited history boundary splits a rollout record.'
                    }
                    if ($paged) {
                        $ordinalPattern = '^(?<prefix>\s*\{\s*"timestamp"\s*:\s*"[^"]*"\s*,\s*"ordinal"\s*:\s*)\d+'
                        if ($line -notmatch $ordinalPattern) {
                            throw 'A paginated rollout record is missing its ordinal.'
                        }
                        $line = $line -replace $ordinalPattern, ('${prefix}' + $ordinal)
                        $ordinal++
                    }
                    $writer.WriteLine($line)
                }
            } finally {
                $file.Dispose()
            }
        }
    } finally {
        $writer.Dispose()
    }
    [pscustomobject]@{
        File = [IO.FileInfo]::new((ConvertTo-WindowsFilePath $destination))
        DateFolder = $tip.DateFolder
        Stamp = $tip.Stamp
        ChatId = $Id
        RolloutId = $Id
        Archived = $false
    }
}
