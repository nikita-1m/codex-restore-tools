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
        do {
            $byte = $Stream.ReadByte()
            if ($byte -lt 0 -or $buffer.Length -ge 4MB) {
                throw 'Could not read a complete rollout header.'
            }
            $buffer.WriteByte([byte]$byte)
        } while ($byte -ne 10)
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
        $node = (Get-Command node.exe -CommandType Application -ErrorAction SilentlyContinue).Source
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
    $null = Invoke-CodexIndexRequest $Context.Index 'thread/resume' @{ threadId = $Id; excludeTurns = $true }
    try {
        $turns = @(Get-CodexVersionTurns $Context.Index $Id)
    } finally {
        $null = Invoke-CodexIndexRequest $Context.Index 'thread/unsubscribe' @{ threadId = $Id }
    }
    if (!$turns.Count) {
        throw 'Codex returned no turns for this copy. The overlap cannot be verified.'
    }
    $Context.Hydrated[$Id] = $true
    $version = [pscustomobject]@{
        Turns = $turns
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
            Write-Warning "Could not read chat titles from $path."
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

function New-CodexChatMergePlan {
    param([string]$Root, $CurrentChats, $BackupChats, [string]$Scratch, $WarningTitles)

    Assert-MergeAppClosed
    $current = New-ChatVersionContext (Join-Path $Scratch 'current') $CurrentChats
    $backup = New-ChatVersionContext (Join-Path $Scratch 'backup') $BackupChats
    $check = New-ChatVersionContext (Join-Path $Scratch 'validate') @{}
    $prepared = Join-Path $Scratch 'versions'
    New-Item -ItemType Directory -Path $prepared | Out-Null
    $plan = New-Object 'System.Collections.Generic.List[object]'
    $skipped = 0
    try {
        foreach ($id in $BackupChats.Keys | Sort-Object) {
            try {
                $backupEntries = $BackupChats[$id]
                $archive = @($backupEntries | Select-Object -ExpandProperty Archived -Unique)
                if ($archive.Count -ne 1) {
                    throw 'The backup has both active and archived rollouts for this chat.'
                }
                if ($CurrentChats.ContainsKey($id) -and (Test-SameRolloutFiles $CurrentChats[$id] $backupEntries)) {
                    if (!($backupEntries | Where-Object { $_.File.Extension -eq '.jsonl' })) {
                        continue
                    }
                    $currentDependencies = @(Get-ChatDependencyEntries $current $CurrentChats[$id])
                    $backupDependencies = @(Get-ChatDependencyEntries $backup $backupEntries)
                    if (Test-SameRolloutFiles $currentDependencies $backupDependencies) {
                        continue
                    }
                }
                if (!$CurrentChats.ContainsKey($id)) {
                    $entries = $backupEntries
                    $digest = $null
                    if (Get-ChatDependencyEntries $backup $backupEntries | Where-Object ChatId -NE $id) {
                        # Bring the backup's inherited turns along with a missing side chat.
                        Write-Host 'Preparing a missing chat with inherited turns...'
                        $incoming = Get-ChatVersion $backup $id
                        $digest = $incoming.Digest
                        $entries = @(New-VerifiedChatVersion $backup $incoming $id $prepared $check)
                    }
                    $plan.Add([pscustomobject]@{
                        Id = $id; OriginalId = $id; Action = 'Add'; Entries = $entries
                        Archived = $archive[0]; Superseded = @(); Name = $null; Digest = $digest
                    })
                    continue
                }

                Write-Host 'Comparing an overlapping chat...'
                $incoming = Get-ChatVersion $backup $id
                $versionId = Get-VersionGuid "$id/history/$($incoming.Digest)"
                if ($CurrentChats.ContainsKey($versionId)) {
                    continue
                }
                $older = @{}
                $contained = $false
                foreach ($other in @($id) + @(Get-RegisteredChatVersions $Root $id $CurrentChats)) {
                    $existing = Get-ChatVersion $current $other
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
                $entries = @(New-VerifiedChatVersion $backup $incoming $versionId $prepared $check)
                $action = if ($older.Count) { 'Promote' } else { 'Separate' }
                $superseded = @($older.Keys | Where-Object { !$older[$_].Tip.Archived })
                $archived = if ($older.Count) { $superseded.Count -eq 0 } else { $incoming.Tip.Archived }
                $name = if ($older.Count) {
                    if ($superseded.Count) { $older[$superseded[0]].Name } else { $older[$id].Name }
                } else {
                    $label = if ($incoming.Name) { $incoming.Name } else { $incoming.Preview }
                    if ($label) { $label = $label.Trim() } else { $label = 'Codex chat' }
                    if ($label.Length -gt 120) { $label = $label.Substring(0, 120) }
                    "$label (backup version)"
                }
                $plan.Add([pscustomobject]@{
                    Id = $versionId; OriginalId = $id; Action = $action; Entries = $entries
                    Archived = $archived; Superseded = $superseded; Name = $name; Digest = $incoming.Digest
                })
            } catch {
                Write-Warning "Skipped chat $(Format-ChatWarningLabel $WarningTitles $id). $($_.Exception.Message)"
                $skipped++
            }
        }
    } finally {
        foreach ($context in $check, $backup, $current) {
            if ($context.Index) {
                Stop-CodexChatIndex $context.Index
            }
        }
    }
    return [pscustomobject]@{ Changes = $plan; Skipped = $skipped }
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
    param($Index, [string]$Id)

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
