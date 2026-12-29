$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\..\..\scripts\chats\Codex-ChatVersions.ps1"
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
