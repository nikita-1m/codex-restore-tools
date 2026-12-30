$ErrorActionPreference='Stop'
. "$PSScriptRoot\..\..\scripts\backup\VMware-Backup.ps1"
. "$PSScriptRoot\..\..\scripts\shared\Operation-Recovery.ps1"
. "$PSScriptRoot\..\..\scripts\chats\Chat-Groups.ps1"
. "$PSScriptRoot\..\..\scripts\chats\History-Recovery.ps1"
$work=New-BackupWorkspace
function Get-RecoveryRoot { "$work\recovery" }
function Get-CodexChatFiles { @{} }
$oldHome=$env:CODEX_HOME
$oldDb=$env:CODEX_SQLITE_HOME
try {
    $env:CODEX_SQLITE_HOME=$null
    $env:CODEX_HOME=$work
    $items=foreach ($id in 'main','other','side','nested') {
        $parent=switch ($id) { side {'main'} nested {'side'} }
        [pscustomobject]@{Id=$id;OriginalId=$id;ParentId=$parent;Entries=@()}
    }
    $groups=@(Get-ChatGroups $items)
    if ($groups.Count -ne 2 -or $groups[0].Items.Count -ne 3) { throw 'Related chats split' }
    $path="$work\state_5.sqlite"
    [IO.File]::WriteAllText($path,'prior group')
    $journal=New-GroupCheckpoint $work $groups[0].Items run
    [IO.File]::WriteAllText($path,'failed group')
    [IO.File]::WriteAllText("$work\session_index.jsonl",'changed')
    Set-GroupRollbackReady $journal
    [IO.File]::WriteAllText($path,'newer')
    try { Undo-ChatGroup $journal; throw 'Missed later edit' }
    catch { if ($_ -notmatch 'Later changes') { throw } }
    [IO.File]::WriteAllText($path,'failed group')
    Undo-ChatGroup (Get-RecoveryRecords)
    if ([IO.File]::ReadAllText($path) -ne 'prior group' -or (Test-Path "$work\session_index.jsonl")) { throw 'Rollback failed' }
} finally {
    $env:CODEX_HOME=$oldHome
    $env:CODEX_SQLITE_HOME=$oldDb
    Remove-BackupWorkspace $work
}
