# Opt-in integration test. Only selected rollout files enter disposable Codex homes.
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$HostZip,
    [Parameter(Mandatory)][string]$BackupZip,
    [Parameter(Mandatory)][guid]$ChatId,
    [guid[]]$SideIds = @()
)
$ErrorActionPreference='Stop'
. "$PSScriptRoot\..\..\scripts\backup\VMware-Backup.ps1"
. "$PSScriptRoot\..\..\scripts\chats\Codex-ChatIndex.ps1"
. "$PSScriptRoot\..\..\scripts\chats\Codex-ChatVersions.ps1"
. "$PSScriptRoot\..\..\scripts\chats\Chat-Titles.ps1"
. "$PSScriptRoot\Extension-Prototype.ps1"
$work = New-BackupWorkspace
$main = $ChatId.ToString()
$ids = @($main) + @($SideIds | ForEach-Object { $_.ToString() })

function Copy-Fixture([string]$Archive,[string]$HomePath) {
    $zip = [IO.Compression.ZipFile]::OpenRead($Archive)
    try {
        foreach ($file in $zip.Entries) {
            if ($file.FullName -notmatch '^Codex-home/(sessions/\d{4}/\d{2}/\d{2}/rollout-[\dT-]+-([a-f0-9-]{36})(?:_[a-f0-9-]{36})?\.jsonl)$') { continue }
            if ($Matches[2] -notin $ids) { continue }
            $path = Join-Path $HomePath $Matches[1]
            $null = [IO.Directory]::CreateDirectory((Split-Path $path))
            [IO.Compression.ZipFileExtensions]::ExtractToFile($file,$path)
        }
    } finally { $zip.Dispose() }
}

function Read-TestHistory([string]$HomePath,[switch]$CheckName) {
    $index = Start-CodexChatIndex $HomePath -Isolated
    try {
        $results = @{}
        foreach ($id in $ids) {
            $thread = (Invoke-CodexIndexRequest $index 'thread/read' @{threadId=$id;includeTurns=$false}).thread
            if ($thread.id -ne $id) { throw 'Thread ID changed' }
            if ($id -ne $main -and $thread.attachedToThreadId -ne $main) { throw 'Side link changed' }
            if ($id -eq $main -and $CheckName -and $thread.name -cne 'Preserved custom name') { throw 'Name changed' }
            $null = Invoke-CodexIndexRequest $index 'thread/resume' @{threadId=$id;excludeTurns=$true}
            $turns = @(Get-CodexVersionTurns $index $id)
            # Empty attached chats are valid. Compare their digest too.
            if (!$turns.Count -and $id -eq $main) { throw "Empty history for $id" }
            $results[$id] = Get-TextDigest ($turns -join ',')
            $null = Invoke-CodexIndexRequest $index 'thread/unsubscribe' @{threadId=$id}
        }
        return $results
    } finally { Stop-CodexChatIndex $index }
}

try {
    $script:mergeCodexCli = Resolve-MergeCodexCli $work
    $target = "$work\target"
    $incomingRoot = "$work\incoming"
    Copy-Fixture $HostZip $target
    Copy-Fixture $BackupZip $incomingRoot
    Copy-Fixture $BackupZip "$work\reference"
    $expected = Read-TestHistory "$work\reference"
    $index = Start-CodexChatIndex $target -Isolated
    try {
        $null = Invoke-CodexIndexRequest $index 'thread/read' @{threadId=$main;includeTurns=$false}
        Set-VerifiedChatName $index $main 'Preserved custom name'
    } finally { Stop-CodexChatIndex $index }

    $changed = @()
    foreach ($file in Get-ChildItem -LiteralPath $incomingRoot -Recurse -File -Filter '*.jsonl') {
        $dest = $target + $file.FullName.Substring($incomingRoot.Length)
        if (![IO.File]::Exists($dest)) {
            if ($file.Name.Contains($main)) { throw 'New parent segment needs separate review' }
            $null = [IO.Directory]::CreateDirectory((Split-Path $dest))
            [IO.File]::Copy($file.FullName,$dest)
        } elseif ((Get-FileHash $file.FullName).Hash -ne (Get-FileHash $dest).Hash) {
            if (!$file.Name.Contains($main)) { throw 'Side history also changed' }
            $changed += [pscustomobject]@{Path=$dest;Incoming=$file.FullName}
        }
    }
    if ($changed.Count -ne 1) { throw 'Expected one extended parent segment' }
    Invoke-TestExtension $changed[0].Path $changed[0].Incoming {
        $actual = Read-TestHistory $target -CheckName
        foreach ($id in $ids) {
            if ($actual[$id] -ne $expected[$id]) { throw "Turn mismatch for $id" }
        }
    }
    Write-Host "PASS original ID, title, turn digests and $($SideIds.Count) side links after restart."
} finally { Remove-BackupWorkspace $work }
