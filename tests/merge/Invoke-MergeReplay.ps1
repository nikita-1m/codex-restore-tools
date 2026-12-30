# Test the command itself on selected rollout copies, never a live profile.
param([Parameter(Mandatory)][string]$HostZip,[Parameter(Mandatory)][string]$BackupZip,
      [Parameter(Mandatory)][guid[]]$ChatIds,[switch]$Repeat,[switch]$UseBackup,[switch]$FailChild)
$ErrorActionPreference='Stop'
$repo = Split-Path (Split-Path $PSScriptRoot)
. "$repo\scripts\backup\VMware-Backup.ps1"
$work=New-BackupWorkspace
$oldHome=$env:CODEX_HOME
$oldDb=$env:CODEX_SQLITE_HOME
$oldLocal=$env:LOCALAPPDATA
$oldPath=$env:Path
try {
    $env:CODEX_HOME=$env:CODEX_SQLITE_HOME="$work\host"
    $env:LOCALAPPDATA="$work\local"
    $env:Path="$(Split-Path (Get-Command codex.exe -CommandType Application).Source);$env:Path"
    $null=[IO.Directory]::CreateDirectory("$work\host")
    $folder="$work\20260101-1200-VM"
    Copy-Item -LiteralPath "$repo\scripts" -Destination "$work\scripts" -Recurse
    Copy-Item -LiteralPath "$repo\VERSION" -Destination "$work\VERSION"
    foreach ($part in 'host','vm') {
        $file=if($part -eq 'host'){$HostZip}else{$BackupZip}
        $out=if($part -eq 'host'){$env:CODEX_HOME}else{"$folder\Codex-home"}
        $zip=[IO.Compression.ZipFile]::OpenRead($file)
        try {
            foreach ($entry in $zip.Entries) {
                if ($entry.FullName -notmatch '^Codex-home/(sessions/\d{4}/\d\d/\d\d/rollout-[\dT-]+-([a-f0-9-]{36})(?:_[a-f0-9-]{36})?\.jsonl)$') { continue }
                if ($Matches[2] -notin $ChatIds) { continue }
                $dest=Join-Path $out $Matches[1]
                $null=[IO.Directory]::CreateDirectory((Split-Path $dest))
                [IO.Compression.ZipFileExtensions]::ExtractToFile($entry,$dest)
            }
        } finally { $zip.Dispose() }
    }
    Get-BackupInventory $folder | Set-Content "$folder\SHA256.txt" -Encoding UTF8
    'BACKUP VERIFIED','SHA256 required','Computer: VM' | Set-Content "$folder\VERIFIED.txt"
    # Other running desktop processes use unrelated homes. Scope this mock to the test process.
    function Get-Process {
        if ($env:CODEX_HOME -ne "$work\host" -or $env:CODEX_SQLITE_HOME -ne "$work\host") { throw 'Unexpected profile' }
    }
    if ($FailChild) {
        # Inject only into the disposable copy after a child has reached the index.
        $scriptPath="$work\scripts\Merge-CodexChats.ps1"
        $scriptText=[IO.File]::ReadAllText($scriptPath)
        $anchor='$added[$id] = $change'
        if (!$scriptText.Contains($anchor)) { throw 'No fault injection point.' }
        $fault='if ($change.ParentId -and $i -eq 1) { throw "Injected child failure" }; '
        [IO.File]::WriteAllText($scriptPath,$scriptText.Replace($anchor,$fault+$anchor),[Text.UTF8Encoding]::new($true))
        function Read-FixtureFiles {
            Get-ChildItem "$work\host\sessions" -Recurse -File | Sort-Object Name |
                ForEach-Object { $_.Name + (Get-FileHash $_.FullName).Hash }
        }
        $original=@(Read-FixtureFiles)
        $out=& $scriptPath -BackupPath $folder -Apply -SkipProjectRepair 3>&1
        if (!($out -match 'Injected child failure') -or !($out -match 'Rolled back group') -or
            (Compare-Object $original @(Read-FixtureFiles)) -or (Test-Path "$work\host\state_5.sqlite")) {
            "Warnings: $(@($out | Where-Object { "$_" -match 'Injected child failure|Rolled back group' }).Count) DB: $(Test-Path "$work\host\state_5.sqlite")"
            Compare-Object $original @(Read-FixtureFiles) | Format-Table | Out-String
            foreach ($f in Get-ChildItem "$work\host\sessions" -Recurse -Filter '*.jsonl') {
                $head=(Get-Content $f.FullName -First 1 | ConvertFrom-Json).payload
                if ($head.id -notin $ChatIds) {
                    "$($f.Name) $($f.Length) id=$($head.id) session=$($head.session_id) parent=$($head.parent_thread_id) fork=$($head.forked_from_id) base=$($head.history_base.thread_id) src=$($head.thread_source) attached=$($head.attached_thread)"
                }
            }
            $out | Write-Output
            throw 'Rollback mismatch'
        }
        'PASS rollback following live child import'
        return
    }
    if ($UseBackup) {
        $answers=[Collections.Generic.Queue[string]]::new()
        foreach ($answer in '1','X','D','B','Y') { $answers.Enqueue($answer) }
        function Read-Host { $answers.Dequeue() }
        $result=& "$work\scripts\Merge-CodexChats.ps1" -BackupRoot $work
        $result | Write-Output
        if (!($result -match 'CHAT MERGE COMPLETE.*Extended: 0\. Replaced: 1\.')) { throw 'Incorrect replacement summary' }
        if ($answers.Count) { throw 'Conflict replacement was not confirmed.' }
    } else {
        & "$work\scripts\Merge-CodexChats.ps1" -BackupPath $folder -Apply -SkipProjectRepair
    }
    foreach ($id in $ChatIds) {
        foreach ($entry in Get-ChildItem "$folder\Codex-home\sessions" -Recurse -Filter "*-$id*.jsonl") {
            $path=$entry.FullName.Replace("$folder\Codex-home","$work\host")
            # The live index can append thread settings while importing a new side chat.
            $sha=[Security.Cryptography.SHA256]::Create()
            try { $prefix=[BitConverter]::ToString($sha.ComputeHash([IO.File]::ReadAllBytes($path),0,$entry.Length)).Replace('-','') }
            finally { $sha.Dispose() }
            if ($prefix -ne (Get-FileHash $entry.FullName).Hash) {
                throw "Unexpected history after extension: $id"
            }
        }
    }
    if ($Repeat) {
        $output=& "$work\scripts\Merge-CodexChats.ps1" -BackupPath $folder -Apply -SkipProjectRepair
        if ($output -notcontains 'No chat versions to merge.' -or ($output -match 'requires review')) { throw 'Repeat was not a no-op' }
        Write-Output 'PASS repeat merge'
    }
} catch {
    Write-Output $_.ScriptStackTrace
    throw
} finally {
    $env:CODEX_HOME=$oldHome
    $env:CODEX_SQLITE_HOME=$oldDb
    $env:LOCALAPPDATA=$oldLocal
    $env:Path=$oldPath
    Remove-BackupWorkspace $work
}
