# A disposable child exits without unwinding PowerShell finally blocks.
param([ValidateSet('History','Restore')][string]$Operation,[string]$Fixture)
$ErrorActionPreference='Stop'
. "$PSScriptRoot\..\scripts\backup\VMware-Backup.ps1"
. "$PSScriptRoot\..\scripts\shared\Operation-Recovery.ps1"
. "$PSScriptRoot\..\scripts\chats\History-Recovery.ps1"
function Get-RecoveryRoot { "$work\journal" }
if ($Operation) {
    $work=[IO.Path]::GetFullPath($Fixture)
    if ((Split-Path $work -Parent) -ne [IO.Path]::GetTempPath().TrimEnd('\') -or
        (Split-Path $work -Leaf) -notmatch '^codex-pack-[a-f0-9]{32}$' -or
        [IO.File]::GetAttributes($work) -band [IO.FileAttributes]::ReparsePoint) { throw 'Invalid fixture' }
    $env:CODEX_HOME="$work\home"
    $lock=Enter-RecoveryLock
    if ($Operation -eq 'History') {
        $dir=[IO.Directory]::CreateDirectory("$env:CODEX_HOME\sessions\2026\12\29")
        $file="$($dir.FullName)\rollout-2026-12-29T00-00-00-$([guid]::NewGuid()).jsonl"
        [IO.File]::WriteAllText($file,'old')
        [IO.File]::WriteAllText("$work\next",'new')
        $change=@{Path=$file;Source="$work\next";Before=(Get-HistoryHash $file);After=(Get-HistoryHash "$work\next")}
        Invoke-HistoryChange $change interrupted { [Environment]::Exit(73) }
    } else {
        $row=@{Target="$work\live";Previous="$work\live.before-codex-restore-20261230-123456-12345678"
               Stage="$work\.cr-20261230-123456-12345678-87654321";Existed=$true}
        $null=[IO.Directory]::CreateDirectory($row.Target)
        $null=[IO.Directory]::CreateDirectory($row.Stage)
        [IO.File]::WriteAllText("$work\live\original",'old')
        $record=New-RecoveryRecord Restore @{Folders=@($row)}
        Complete-RecoveryRecord $record Ready
        [IO.Directory]::Move($row.Target,$row.Previous)
        [Environment]::Exit(73)
    }
    throw 'Missed exit point'
}
$prior=$env:CODEX_HOME
foreach ($kind in 'History','Restore') {
    $work=New-BackupWorkspace
    try {
        $env:CODEX_HOME="$work\home"
        & powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $PSCommandPath -Operation $kind -Fixture $work
        if ($LASTEXITCODE -ne 73) { throw "Unexpected child exit for $kind" }
        $lock=Enter-RecoveryLock
        try {
            try { Assert-NoPendingRecovery; throw 'Missed interruption' }
            catch { if ($_ -notmatch 'interrupted operation') { throw } }
            $item=Get-RecoveryRecords
            if ($item.Kind -ne $kind -or $item.State -ne 'Ready') { throw 'Incorrect journal' }
            if ($kind -eq 'History') {
                if ([IO.File]::ReadAllText($item.Data.Path) -ne 'new') { throw 'History was not activated' }
                Undo-HistoryChange $item
                if ([IO.File]::ReadAllText($item.Data.Path) -ne 'old') { throw 'History lost' }
            } else {
                Undo-InterruptedRestore $item
                if ([IO.File]::ReadAllText("$work\live\original") -ne 'old') { throw 'Restore lost original' }
            }
            Assert-NoPendingRecovery
        } finally { $lock.Dispose() }
    } finally { $env:CODEX_HOME=$prior; Remove-BackupWorkspace $work }
}
