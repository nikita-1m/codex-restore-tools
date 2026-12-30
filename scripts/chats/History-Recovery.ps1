function Assert-LocalHistory([string]$Path) {
    $homePath = if ($env:CODEX_HOME) { $env:CODEX_HOME } else { "$env:USERPROFILE\.codex" }
    $base = [IO.Path]::GetFullPath($homePath).TrimEnd('\') + '\sessions\'
    if ($base -notmatch '^[a-z]:\\' -or !$Path.StartsWith($base,[StringComparison]::OrdinalIgnoreCase) -or
        $Path.Substring($base.Length) -notmatch '^\d{4}\\\d\d\\\d\d\\rollout-[\dT-]+-[0-9a-f-]{36}(_[0-9a-f-]{36})?\.jsonl$' -or
        [IO.DriveInfo]::new([IO.Path]::GetPathRoot($Path)).DriveType -ne 'Fixed') {
        throw 'History replacement requires an active local rollout on a fixed drive.'
    }
    for ($p=$Path; $p; $p=Split-Path $p -Parent) {
        if ([IO.File]::GetAttributes($p) -band [IO.FileAttributes]::ReparsePoint) { throw "Linked history path: $p" }
    }
}

function Get-HistoryHash($Path) {
    (Get-FileHash -LiteralPath $Path -Algorithm SHA256 -ErrorAction Stop).Hash
}

function Undo-HistoryChange($Record) {
    if ($Record.State -ne 'Ready' -or $Record.Kind -ne 'History') { throw 'Not an unfinished history change.' }
    $data = $Record.Data
    Assert-LocalHistory $data.Path
    $snapshot = Join-Path (Get-RecoveryRoot) "$($Record.Id)\original.bin"
    $actual = Get-HistoryHash $data.Path
    if ($actual -ne $data.Before) {
        if ($actual -ne $data.After) { throw 'History changed since the interruption. Preserved both copies for manual review.' }
        $draft = "$($data.Path).$([guid]::NewGuid().ToString('N')).tmp"
        [IO.File]::Copy($snapshot,$draft)
        try {
            if ((Get-HistoryHash $draft) -ne $data.Before -or (Get-HistoryHash $data.Path) -ne $data.After) {
                throw 'Rollback verification failed. Original and current files retained.'
            }
            [IO.File]::Replace($draft,$data.Path,"$draft.displaced")
            if ((Get-HistoryHash "$draft.displaced") -ne $data.After) { throw "Concurrent change retained at $draft.displaced" }
            [IO.File]::Delete("$draft.displaced")
        } finally { [IO.File]::Delete($draft) }
    }
    if ((Get-HistoryHash $data.Path) -ne $data.Before) { throw 'Restored file did not verify.' }
    Complete-RecoveryRecord $Record Reverted
}

function Invoke-HistoryChange($Update,$Run,[scriptblock]$Verify) {
    $path=$Update.Path
    Assert-LocalHistory $path
    $record = New-RecoveryRecord History @{Path=$path;Before=$Update.Before;After=$Update.After} $Run
    $snapshot = Join-Path (Get-RecoveryRoot) "$($record.Id)\original.bin"
    $draft = "$path.$($record.Id).tmp"
    try {
        [IO.File]::Copy($path,$snapshot)
        [IO.File]::Copy($Update.Source,$draft)
        if ((Get-HistoryHash $snapshot) -ne $Update.Before -or (Get-HistoryHash $draft) -ne $Update.After) {
            throw 'History changed since preview.'
        }
        Complete-RecoveryRecord $record Ready
        if ((Get-HistoryHash $path) -ne $Update.Before) { throw 'Live history changed during staging.' }
        [IO.File]::Replace($draft,$path,"$draft.displaced")
        if ((Get-HistoryHash "$draft.displaced") -ne $Update.Before) {
            throw "Concurrent content retained at $draft.displaced. Review before continuing."
        }
        [IO.File]::Delete("$draft.displaced")
        if ((Get-HistoryHash $path) -ne $Update.After) { throw 'Published history differs from preview.' }
        & $Verify
        Complete-RecoveryRecord $record
    } catch {
        $failure=$_
        if ([IO.File]::Exists("$draft.displaced")) { throw }
        if ($record.State -eq 'Ready') { Undo-HistoryChange $record }
        elseif ($record.State -eq 'Pending') { Complete-RecoveryRecord $record Reverted }
        throw $failure
    } finally { [IO.File]::Delete($draft) }
}
