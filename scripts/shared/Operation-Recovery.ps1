# One writer per Windows account. A process crash releases the OS handle.
function Get-RecoveryRoot {
    Join-Path $env:LOCALAPPDATA 'Codex Backup and Restore\Recovery'
}

function Enter-RecoveryLock {
    $path = Get-RecoveryRoot
    $null = [IO.Directory]::CreateDirectory($path)
    try { [IO.File]::Open("$path\operations.lock",'OpenOrCreate','ReadWrite','None') }
    catch { throw 'Cannot lock local recovery storage. Close other backup tool instances and check permissions.' }
}

function Write-RecoveryRecord($Record) {
    $path = Join-Path (Get-RecoveryRoot) $Record.Id
    $draft = Join-Path $path ([guid]::NewGuid().ToString('N') + '.tmp')
    $file = "$path\recovery.json"
    $bytes = [Text.Encoding]::UTF8.GetBytes(($Record | ConvertTo-Json -Depth 10 -Compress))
    $stream = [IO.File]::Open($draft,'CreateNew','Write','None')
    try { $stream.Write($bytes,0,$bytes.Length); $stream.Flush($true) }
    finally { $stream.Dispose() }
    if ([IO.File]::Exists($file)) { [IO.File]::Replace($draft,$file,"$draft.old"); [IO.File]::Delete("$draft.old") }
    else { [IO.File]::Move($draft,$file) }
}

function New-RecoveryRecord([string]$Kind, $Data, [string]$Run = '') {
    $id = [guid]::NewGuid().ToString('N')
    $dir = Join-Path (Get-RecoveryRoot) $id
    $null = New-Item -ItemType Directory -Path $dir
    $record = [pscustomobject]@{ Id=$id; Kind=$Kind; Run=$Run; State='Pending'
        Started=[DateTime]::UtcNow.ToString('o'); Data=$Data }
    Write-RecoveryRecord $record
    return $record
}

function Get-RecoveryRecords {
    $root = Get-RecoveryRoot
    if (!(Test-Path -LiteralPath $root)) { return }
    foreach ($dir in Get-ChildItem -LiteralPath $root -Directory -Force) {
        if ($dir.Name -notmatch '^[0-9a-f]{32}$') { continue }
        if ($dir.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'Unexpected linked recovery directory.' }
        $file = Join-Path $dir.FullName 'recovery.json'
        if (![IO.File]::Exists($file)) { continue } # No mutation before first journal publication.
        $record = [IO.File]::ReadAllText($file) | ConvertFrom-Json
        if ($record.Id -ne $dir.Name -or $record.State -notin 'Pending','Ready','Completed','Reverted','Reviewed') {
            throw "Invalid recovery record at $file"
        }
        $record
    }
}

function Complete-RecoveryRecord($Record,[string]$State='Completed') {
    $Record.State = $State
    Write-RecoveryRecord $Record
}

function Remove-FinishedRecord($Record) {
    if ($Record.State -notin 'Completed','Reverted','Reviewed' -or $Record.Id -notmatch '^[0-9a-f]{32}$') {
        throw 'Unfinished recovery records must be preserved.'
    }
    $dir = Join-Path (Get-RecoveryRoot) $Record.Id
    $files = @(Get-ChildItem -LiteralPath $dir -Force)
    foreach ($file in $files) {
        if ($file.PSIsContainer -or ($file.Attributes -band [IO.FileAttributes]::ReparsePoint) -or
            $file.Name -notmatch '^(recovery\.json|original\.bin|\d+\.bin|[0-9a-f]{32}\.tmp(\.old)?)$') {
            throw "Unexpected recovery file: $file"
        }
    }
    foreach ($file in $files | Sort-Object { $_.Name -eq 'recovery.json' }) {
        [IO.File]::Delete($file.FullName)
    }
    [IO.Directory]::Delete($dir,$false)
}

function Clear-PreviousRecovery([string]$Kind,[string]$Run) {
    foreach ($old in Get-RecoveryRecords) {
        if ($old.Kind -eq $Kind -and $old.Run -ne $Run -and $old.State -in 'Completed','Reviewed','Reverted') {
            try { Remove-FinishedRecord $old } catch { Write-Warning $_.Exception.Message }
        }
    }
}


function Undo-InterruptedRestore($Record) {
    if ($Record.Kind -ne 'Restore' -or $Record.State -ne 'Ready') { throw 'Unexpected restore recovery state.' }
    $rows = @($Record.Data.Folders)
    [array]::Reverse($rows)
    foreach ($row in $rows) {
        $target = $row.Target
        $parent = Split-Path $target
        if (!$parent -or (Split-Path $row.Previous) -ne $parent -or (Split-Path $row.Stage) -ne $parent -or
            $row.Previous -notmatch ('^'+[regex]::Escape($target)+'\.before-codex-restore-\d{8}-\d{6}-[a-f0-9]{8}$') -or
            (Split-Path $row.Stage -Leaf) -notmatch '^\.cr-\d{8}-\d{6}-[a-f0-9]{8}-[a-f0-9]{8}$') {
            throw 'Invalid restore paths. Keep all recovery files.'
        }
        foreach ($path in $target,$row.Stage,$row.Previous) {
            if ((Test-Path -LiteralPath $path) -and
                ([IO.File]::GetAttributes($path) -band [IO.FileAttributes]::ReparsePoint)) { throw "Linked path: $path" }
        }
        $saved = [IO.Directory]::Exists($row.Previous)
        if ($saved -or !$row.Existed) {
            if ([IO.Directory]::Exists($target)) {
                [IO.Directory]::Move($target,$row.Stage)
            }
            if ($saved) { [IO.Directory]::Move($row.Previous,$target) }
        }
        if ($row.Existed -ne [IO.Directory]::Exists($target) -or ![IO.Directory]::Exists($row.Stage)) {
            throw "Unexpected folder state. Review $target and $($row.Stage)."
        }
    }
    Complete-RecoveryRecord $Record Reverted
}

function Assert-NoPendingRecovery {
    $pending = @(Get-RecoveryRecords | Where-Object { $_.State -in 'Pending','Ready' -and $_.Kind -notin 'Backup','Verify' })
    if ($pending.Count) { throw 'An interrupted operation needs review. Open Recovery in the launcher.' }
}
