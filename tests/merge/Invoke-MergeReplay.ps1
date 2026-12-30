# Test the command itself on selected rollout copies, never a live profile.
param([Parameter(Mandatory)][string]$HostZip,[Parameter(Mandatory)][string]$BackupZip,
      [Parameter(Mandatory)][guid[]]$ChatIds,[switch]$Repeat,[switch]$UseBackup,[switch]$FailChild,[switch]$RoundTrip,[switch]$Heartbeat,[switch]$Workspace,[switch]$Combined)
$ErrorActionPreference='Stop'
$repo = Split-Path (Split-Path $PSScriptRoot)
. "$repo\scripts\backup\VMware-Backup.ps1"
$work=New-BackupWorkspace
$oldHome=$env:CODEX_HOME
$oldDb=$env:CODEX_SQLITE_HOME
$oldLocal=$env:LOCALAPPDATA
$oldPath=$env:Path
$oldMachine=$env:COMPUTERNAME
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
            if ($Combined) {
                $metadata=[IO.Directory]::CreateDirectory("$work\$part-titles").FullName
                foreach ($fileEntry in $zip.Entries) {
                    if ($fileEntry.FullName -match '^Codex-home/(state_5\.sqlite(-wal)?|session_index\.jsonl)$') {
                        [IO.Compression.ZipFileExtensions]::ExtractToFile($fileEntry,(Join-Path $metadata $fileEntry.Name))
                    }
                }
                . "$work\scripts\chats\Codex-ChatVersions.ps1"
                . "$work\scripts\chats\Chat-Titles.ps1"
                . "$work\scripts\projects\Project-Repair.ps1"
                function ConvertTo-WindowsFilePath($path) { return $path }
                function Write-MergeWarning($message) { throw $message }
                $titles=Get-SavedChatTitles $metadata $work
                $null=[IO.Directory]::CreateDirectory($out)
                foreach ($key in $ChatIds) {
                    $name=$titles[$key.ToString()]
                    if ($name) {
                        @{id=$key.ToString();thread_name=$name} | ConvertTo-Json -Compress |
                            Add-Content "$out\session_index.jsonl" -Encoding UTF8
                    }
                }
            }
            foreach ($entry in $zip.Entries) {
                if ($Workspace -and $part -eq 'vm' -and $entry.FullName -match '^Codex-home/state_5\.sqlite(-wal)?$') {
                    $null=[IO.Directory]::CreateDirectory($out)
                    [IO.Compression.ZipFileExtensions]::ExtractToFile($entry,(Join-Path $out $entry.Name))
                }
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
        if ($env:CODEX_HOME -notin "$work\host","$work\guest" -or $env:CODEX_SQLITE_HOME -ne $env:CODEX_HOME) { throw 'Unexpected profile' }
    }
    if ($Combined) {
        # T1 through T7 in order, followed by the host-only control.
        if ($ChatIds.Count -ne 8) { throw 'Expected seven scenarios and one control' }
        $controlPaths=@(foreach ($key in $ChatIds[6],$ChatIds[7]) {
            (Get-ChildItem "$work\host\sessions" -Recurse -Filter "*-$key.jsonl").FullName
        })
        if ($controlPaths.Count -ne 2) { throw 'Missing local controls' }
        $beforeHashes=@(Get-FileHash -LiteralPath $controlPaths | ForEach-Object Hash)
    }
    if ($Workspace) {
        $file="$work\scripts\projects\Project-Repair.ps1"
        $text=[IO.File]::ReadAllText($file)
        $docs=[IO.Directory]::CreateDirectory("$work\Documents").FullName
        $original="[Environment]::GetFolderPath('MyDocuments')"
        if (!$text.Contains($original)) {throw 'Cannot redirect Documents.'}
        [IO.File]::WriteAllText($file,$text.Replace($original,"'"+$docs.Replace("'","''")+"'"),[Text.UTF8Encoding]::new($true))
        $result=& "$work\scripts\Merge-CodexChats.ps1" -BackupPath $folder -Apply
        $result | Write-Output
        if (!($result -match 'Project repairs verified: 1 of 1') -or !(Test-Path "$docs\Codex\*\*")) {
            throw 'Expected a verified standalone workspace'
        }
        'PASS workspace after index restart'
        return
    }
    if ($Heartbeat) {
        $before=@(Get-ChildItem "$work\host\sessions" -Recurse -File | Get-FileHash | ForEach-Object Hash)
        $result=& "$work\scripts\Merge-CodexChats.ps1" -BackupPath $folder -SkipProjectRepair 6>&1
        $after=@(Get-ChildItem "$work\host\sessions" -Recurse -File | Get-FileHash | ForEach-Object Hash)
        if (!($result -match 'background heartbeat') -or (Compare-Object $before $after)) {
            $result | Write-Output
            throw 'Heartbeat detection failed'
        }
        'PASS heartbeat-only divergence preserved'
        return
    }
    if ($RoundTrip) {
        if ($ChatIds.Count -ne 1) { throw 'Use one diverging main chat for -RoundTrip.' }
        $original=$ChatIds[0].ToString()
        $line=@{id=$original;thread_name='Sample project chat'} | ConvertTo-Json -Compress
        foreach ($copy in "$work\host","$folder\Codex-home") {
            $line | Set-Content "$copy\session_index.jsonl" -Encoding UTF8
        }
        Copy-Item "$folder\Codex-home" "$work\guest" -Recurse
        Get-BackupInventory $folder | Set-Content "$folder\SHA256.txt" -Encoding UTF8
        function Assert-TwoVersions($Profile) {
            $ids=@(foreach ($file in Get-ChildItem "$Profile\sessions" -Recurse -Filter '*.jsonl') {
                $h=(Get-Content $file.FullName -First 1 -Encoding UTF8 | ConvertFrom-Json).payload
                if ($h.thread_source -eq 'user') { $h.id }
            })
            $saved=@{}
            foreach ($line in Get-Content "$Profile\session_index.jsonl" -Encoding UTF8) {
                $row=$line | ConvertFrom-Json
                if ($row.id -in $ids) { $saved[$row.id]=$row.thread_name }
            }
            if ($ids.Count -ne 2 -or $original -notin $ids -or
                '[HOSTPC] Sample project chat' -notin $saved.Values -or '[VM] Sample project chat' -notin $saved.Values) {
                throw "Expected two labelled histories, got $($ids.Count) chats and $($saved.Values -join ', ')"
            }
        }
        $env:COMPUTERNAME='HOSTPC'
        & "$work\scripts\Merge-CodexChats.ps1" -BackupPath $folder -Apply -SkipProjectRepair
        Assert-TwoVersions "$work\host"
        foreach ($machine in 'VM','HOSTPC') {
            $origin=$env:COMPUTERNAME
            $snap="$work\20260102-1200-$origin"
            $null=[IO.Directory]::CreateDirectory("$snap\Codex-home")
            foreach ($name in 'sessions','chat-merge-versions','session_index.jsonl') {
                Copy-Item "$env:CODEX_HOME\$name" "$snap\Codex-home" -Recurse
            }
            Get-BackupInventory $snap | Set-Content "$snap\SHA256.txt" -Encoding UTF8
            'BACKUP VERIFIED','SHA256 required',"Computer: $origin" | Set-Content "$snap\VERIFIED.txt" -Encoding UTF8
            $env:COMPUTERNAME=$machine
            $env:CODEX_HOME=if($machine -eq 'VM'){"$work\guest"}else{"$work\host"}
            $env:CODEX_SQLITE_HOME=$env:CODEX_HOME
            $out=& "$work\scripts\Merge-CodexChats.ps1" -BackupPath $snap -Apply -SkipProjectRepair
            $out | Write-Output
            Assert-TwoVersions $env:CODEX_HOME
            if ($machine -eq 'HOSTPC' -and $out -notcontains 'No chat versions to merge.') { throw 'Duplicate on return trip' }
        }
        'PASS host to VM to host with two labelled histories'
        return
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
        $result=& "$work\scripts\Merge-CodexChats.ps1" -BackupPath $folder -Apply -SkipProjectRepair
        $result | Write-Output
    }
    if ($Combined) {
        if (!($result -match 'CHAT MERGE COMPLETE.*Extended: 2\. Replaced: 0\. Imported: 5\.')) { throw 'Unexpected combined results' }
        $afterHashes=@(Get-FileHash -LiteralPath $controlPaths | ForEach-Object Hash)
        if (Compare-Object $beforeHashes $afterHashes) { throw 'Local control files changed' }
        'PASS original host branch and host-only conversation unchanged'
    }
    foreach ($id in $ChatIds) {
        if ($Combined -and $id -eq $ChatIds[6]) { continue }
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
    $env:COMPUTERNAME=$oldMachine
    Remove-BackupWorkspace $work
}
