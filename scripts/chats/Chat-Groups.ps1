# Compute connected components before starting any live index. Siblings can
# share a parent even when the parent itself is unchanged.
function Get-ChatGroups($Changes) {
    $owners=@{}
    $groups=New-Object Collections.ArrayList
    foreach ($item in $Changes) {
        $keys=@($item.Id; $item.OriginalId; $item.ParentId; $item.Requirements.ChatId) |
            Where-Object { $_ } | Select-Object -Unique
        $members=@($keys | Where-Object { $owners.ContainsKey($_) } | ForEach-Object { $owners[$_] } | Select-Object -Unique)
        if (!$members.Count) { $n=$groups.Add([Collections.ArrayList]::new()) }
        else { $n=$members[0] }
        foreach ($other in $members | Select-Object -Skip 1) {
            $groups[$n].AddRange($groups[$other])
            $groups[$other].Clear()
            foreach ($key in @($owners.Keys)) { if ($owners[$key] -eq $other) { $owners[$key]=$n } }
        }
        foreach ($key in $keys) { $owners[$key]=$n }
        $null=$groups[$n].Add($item)
    }
    foreach ($group in $groups) {
        if ($group.Count) { [pscustomobject]@{Items=@($group | Sort-Object { $_.Requirements.Count })} }
    }
}

function Get-GroupPath($Root,$Name) {
    if ($Name -notmatch '^(session_index\.jsonl|state_5\.sqlite(-wal|-shm)?|chat-merge-versions\\[0-9a-f-]{36}\\[0-9a-f-]{36}\.version|(sessions\\\d{4}\\\d\d\\\d\d|archived_sessions)\\rollout-[0-9a-f_T-]+\.jsonl(\.zst)?)$') {
        throw "Unexpected recovery path: $Name"
    }
    $path=Join-Path $Root $Name
    for ($p=$path; $p; $p=Split-Path $p -Parent) {
        if ((Test-Path -LiteralPath $p) -and ([IO.File]::GetAttributes($p) -band [IO.FileAttributes]::ReparsePoint)) {
            throw "Linked recovery path: $p"
        }
    }
    return $path
}

function New-GroupCheckpoint($Root,$Items,$Run) {
    if ($env:CODEX_SQLITE_HOME -and !(Test-SameDirectory $env:CODEX_SQLITE_HOME $Root)) { throw 'Cannot snapshot an external SQLite home.' }
    if ($Root -notmatch '^[A-Z]:\\' -or [IO.DriveInfo]::new([IO.Path]::GetPathRoot($Root)).DriveType -ne 'Fixed') {
        throw 'Group recovery requires local storage.'
    }
    $catalog=Get-CodexChatFiles $Root
    $names=@('state_5.sqlite','state_5.sqlite-wal','state_5.sqlite-shm','session_index.jsonl')
    foreach ($item in $Items) {
        foreach ($entry in @($item.Entries | ForEach-Object { $_ })+@($catalog[$item.OriginalId] | ForEach-Object { $_ })) {
            if (!$entry) { continue }
            $names+="sessions\$($entry.DateFolder)\$($entry.File.Name)"
            $names+="archived_sessions\$($entry.File.Name)"
        }
        if ($item.Id -ne $item.OriginalId) { $names+="chat-merge-versions\$($item.OriginalId)\$($item.Id).version" }
    }
    $journal=New-RecoveryRecord Group @{Root=$Root;Files=@();Ids=@($Items.Id);Existing=@($catalog.Keys)} $Run
    $dir=Join-Path (Get-RecoveryRoot) $journal.Id
    $i=0
    foreach ($name in ($names | Select-Object -Unique)) {
        $path=Get-GroupPath $Root $name
        $before=$null
        if ([IO.File]::Exists($path)) {
            $before=Get-HistoryHash $path
            [IO.File]::Copy($path,"$dir\$i.bin")
            if ((Get-HistoryHash "$dir\$i.bin") -ne $before) { throw 'Group changed during checkpoint.' }
        }
        $journal.Data.Files+=@{Name=$name;Before=$before;After=$null}
        $i++
    }
    Write-RecoveryRecord $journal
    return $journal
}

function Set-GroupRollbackReady($Journal) {
    # Resuming a thread can spawn a new Guardian review. Include only new
    # rollouts whose session AND parent belong to the group being reverted.
    $catalog=Get-CodexChatFiles $Journal.Data.Root
    foreach ($id in $catalog.Keys) {
        if ($id -in $Journal.Data.Existing -or $id -in $Journal.Data.Ids) { continue }
        foreach ($entry in $catalog[$id]) {
            if ($entry.Archived -or $entry.File.Extension -ne '.jsonl') { continue }
            $stream=[IO.File]::OpenRead($entry.File.FullName)
            try { $meta=(Read-RolloutHeader $stream | ConvertFrom-Json).payload }
            finally { $stream.Dispose() }
            if ($meta.thread_source -ne 'guardian_review' -or $meta.id -ne $id -or
                $meta.parent_thread_id -notin $Journal.Data.Ids -or $meta.session_id -ne $meta.parent_thread_id) { continue }
            $relative=$entry.File.FullName.Substring($Journal.Data.Root.Length+1)
            $Journal.Data.Files+=@{Name=$relative;Before=$null;After=$null}
        }
    }
    foreach ($row in $Journal.Data.Files) {
        $path=Get-GroupPath $Journal.Data.Root $row.Name
        if ([IO.File]::Exists($path)) { $row.After=Get-HistoryHash $path }
    }
    Complete-RecoveryRecord $Journal Ready
}

function Undo-ChatGroup($Record) {
    if ($Record.Kind -ne 'Group' -or $Record.State -ne 'Ready') { throw 'Incomplete checkpoint. Review the saved copies.' }
    $configured=if ($env:CODEX_HOME) { $env:CODEX_HOME } else { "$env:USERPROFILE\.codex" }
    $root=$Record.Data.Root
    if ([IO.Path]::GetFullPath($configured).TrimEnd('\') -ne $root) { throw 'Recovery belongs to another profile.' }
    $dir=Join-Path (Get-RecoveryRoot) $Record.Id
    $i=0
    # Validate the entire set before touching any member. Repeating an interrupted
    # rollback is safe if every file still matches the before or after image.
    $todo=@(foreach ($row in $Record.Data.Files) {
        $path=Get-GroupPath $root $row.Name
        $prior="$dir\$i.bin"
        $i++
        $now=if ([IO.File]::Exists($path)) { Get-HistoryHash $path }
        if ($now -eq $row.Before) { continue }
        if ($now -ne $row.After) { throw "Later changes detected. Preserved $path" }
        if ($row.Before -and (Get-HistoryHash $prior) -ne $row.Before) { throw "Snapshot mismatch for $path" }
        @{Path=$path;Prior=$prior;Row=$row}
    })
    foreach ($task in $todo) {
        $path=$task.Path
        $draft="$path.$([guid]::NewGuid().ToString('N')).tmp"
        $now=if ([IO.File]::Exists($path)) { Get-HistoryHash $path }
        if ($now -ne $task.Row.After) { throw "File changed during recovery: $path" }
        if (!$task.Row.Before) {
            [IO.File]::Move($path,$draft)
        } else {
            [IO.File]::Copy($task.Prior,$draft)
            if ($now) { [IO.File]::Replace($draft,$path,"$draft.old"); $draft="$draft.old" }
            else { [IO.File]::Move($draft,$path) }
        }
        if ($now) {
            if ((Get-HistoryHash $draft) -ne $now) { throw "Concurrent change preserved at $draft" }
            [IO.File]::Delete($draft)
        }
        if ($task.Row.Before -and (Get-HistoryHash $path) -ne $task.Row.Before) { throw "Rollback failed for $path" }
    }
    Complete-RecoveryRecord $Record Reverted
}
