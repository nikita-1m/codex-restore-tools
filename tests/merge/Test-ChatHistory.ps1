$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\..\..\scripts\chats\Codex-ChatVersions.ps1"
foreach ($length in 1,16383,16384,16385,4194303) {
    $header = ('x' * $length) + [char]10
    $stream = [IO.MemoryStream]::new([Text.Encoding]::UTF8.GetBytes($header+'body'))
    try {
        if ((Read-RolloutHeader $stream) -cne $header -or $stream.ReadByte() -ne 98) { throw 'Lost first body byte' }
    } finally { $stream.Dispose() }
}
foreach ($bad in 'unfinished', (('x'*4MB)+[char]10)) {
    $stream = [IO.MemoryStream]::new([Text.Encoding]::UTF8.GetBytes($bad))
    try { $null=Read-RolloutHeader $stream; throw 'Accepted bad header' }
    catch { if ($_ -notmatch 'complete rollout header') { throw } }
    finally { $stream.Dispose() }
}
function Assert-Relation($Current, $Backup, $Expected) {
    $actual = Get-ChatVersionRelationship $Current $Backup
    if ($actual -ne $Expected) { throw "Expected $Expected, got $actual" }
}
Assert-Relation @('a') @('a') CurrentContainsBackup
Assert-Relation @('a','b') @('a') CurrentContainsBackup
Assert-Relation @('a') @('a','b') BackupExtends
Assert-Relation @('a','b') @('a','c') Diverged
Assert-Relation @('a','b') @('a','c','d') Diverged
if ((Get-VersionGuid 'thread/history/digest') -ne (Get-VersionGuid 'thread/history/digest')) {
    throw 'Repeat import would use a different ID'
}
