$ErrorActionPreference='Stop'
$root = Split-Path (Split-Path $PSScriptRoot)
. "$root/scripts/backup/VMware-Backup.ps1"
. "$root/scripts/projects/Project-Repair.ps1"
. "$root/scripts/chats/Codex-ChatVersions.ps1"
. "$root/scripts/chats/Chat-Titles.ps1"
function ConvertTo-WindowsFilePath($Path) { $Path }
function Write-MergeWarning($message) { throw $message }
$work = New-BackupWorkspace
try {
    $fixture = Join-Path $work 'home'
    $null = [IO.Directory]::CreateDirectory($fixture)
    $node = Get-ProjectNode
    & $node --no-warnings -e "const db=new (require('node:sqlite').DatabaseSync)(process.argv[1]); db.exec('CREATE TABLE threads(id TEXT, name TEXT, thread_source TEXT)'); db.prepare('INSERT INTO threads VALUES (?,?,NULL)').run('legacy','Renamed \u2603');db.close()" "$fixture\state_5.sqlite"
    if ($LASTEXITCODE) { throw 'Fixture creation failed' }
    '{"id":"main","thread_name":"Readable"}','{"id":"side","thread_name":"[QA] Notes"}' |
        Set-Content "$fixture\session_index.jsonl" -Encoding UTF8
    $names = Get-SavedChatTitles $fixture $work
    if ($names.legacy -cne "Renamed $([char]0x2603)" -or $names.main -ne 'Readable') { throw 'Missing saved name' }
    $other = @{main='Readable';legacy='VM title'}
    $change = [pscustomobject]@{Id='copy';OriginalId='main';Action='Separate';Name='raw prompt'}
    Set-MergeTitles $change $names $other 'HOST' 'VM'
    if ($change.Name -cne '[VM] Readable' -or $change.HostName -cne '[HOST] Readable') { throw 'Divergent names' }
    $names.main=$change.HostName
    Set-MergeTitles $change $names $other 'HOST' 'VM'
    if ($change.HostName -cne '[HOST] Readable') { throw 'Doubled prefix' }
    $change.OriginalId='side'
    Set-MergeTitles $change $names @{side='Different'} 'HOST' 'VM'
    if ($change.HostName -cne '[HOST] [QA] Notes' -or $change.Name -cne '[VM] Different') { throw 'Edited title lost' }
    $change.Action='Promote'
    $change.OriginalId='legacy'
    $change | Add-Member Superseded @('legacy')
    Set-MergeTitles $change $names $other 'HOST' 'VM'
    if ($change.Name -cne $names.legacy -or $change.HostName) { throw 'Promotion lost host title' }
    $change.Action='Add'
    Set-MergeTitles $change $names $other 'HOST' 'VM'
    if ($change.Name -cne 'VM title') { throw 'Add lost VM title' }
} finally { Remove-BackupWorkspace $work }
