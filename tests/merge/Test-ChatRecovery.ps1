$ErrorActionPreference='Stop'
. "$PSScriptRoot\..\..\scripts\backup\VMware-Backup.ps1"
. "$PSScriptRoot\..\..\scripts\shared\Operation-Recovery.ps1"
. "$PSScriptRoot\..\..\scripts\chats\History-Recovery.ps1"
$work=New-BackupWorkspace
function Get-RecoveryRoot { "$work\recovery" }
$old=$env:CODEX_HOME
try {
    $env:CODEX_HOME="$work\home"
    $dir=[IO.Directory]::CreateDirectory("$env:CODEX_HOME\sessions\2026\12\29")
    $file="$($dir.FullName)\rollout-2026-12-29T00-00-00-$([guid]::NewGuid()).jsonl"
    [IO.File]::WriteAllText($file,'old')
    [IO.File]::WriteAllText("$work\next",'new')
    $update=@{Path=$file;Source="$work\next";Before=(Get-HistoryHash $file);After=(Get-HistoryHash "$work\next")}
    try { Invoke-HistoryChange $update first {throw 'Injected failure'};throw 'Expected failure' }
    catch { if ($_ -notmatch 'Injected failure') { throw } }
    if ((Get-HistoryHash $file) -ne $update.Before) { throw 'Rollback mismatch' }
    Invoke-HistoryChange $update second {}
    $record=Get-RecoveryRecords | Where-Object Run -eq second
    Complete-RecoveryRecord $record Ready
    [IO.File]::AppendAllText($file,'more')
    try { Undo-HistoryChange $record;throw 'Lost subsequent edit' }
    catch { if ($_ -notmatch 'History changed since') { throw } }
    if ([IO.File]::ReadAllText($file) -ne 'newmore') { throw 'Unexpected mutation' }
    [IO.File]::WriteAllText($file,'new')
    Undo-HistoryChange (Get-RecoveryRecords | Where-Object Run -eq second)
    Assert-NoPendingRecovery
    . "$PSScriptRoot\..\..\scripts\chats\Chat-Extensions.ps1"
    function Assert-ChatRequirements {}
    function Get-ChatVersion { @{ParentId='wrong';Digest='same'} }
    $child=@{Id='child';ParentId='parent';Digest='same';Entries=@()}
    try {
        Invoke-HistoryChange $update third {
            Assert-DependentVersions @{Chats=@{};Rollouts=@{}} @($child) $work
        }
        throw 'Wrong link accepted'
    } catch { if ($_ -notmatch 'Dependent chat') { throw } }
    if ((Get-HistoryHash $file) -ne $update.Before) { throw 'Parent rollback failed' }
} finally { $env:CODEX_HOME=$old; Remove-BackupWorkspace $work }
