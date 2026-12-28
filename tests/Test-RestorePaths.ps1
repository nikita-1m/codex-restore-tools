# Windows PowerShell 5.1. Node's SQLite reader is an independent test oracle only.
$ErrorActionPreference = 'Stop'
$repo = Split-Path $PSScriptRoot -Parent
. "$repo/scripts/backup/VMware-Backup.ps1"
. "$repo/scripts/projects/RestorePaths.ps1"
$work = New-BackupWorkspace
$oldHome = $env:CODEX_SQLITE_HOME
try {
    $env:CODEX_SQLITE_HOME = $null
    $db = "$work\Codex-home"
    $null = New-Item -ItemType Directory "$db\sessions","$db\archived_sessions","$work\Documents\ChatGPT\Here"
    'test' | Set-Content "$db\sessions\main.jsonl"
    'compressed placeholder' | Set-Content "$db\archived_sessions\old.jsonl.zst"
    @'
const { DatabaseSync } = require('node:sqlite')
const path = require('node:path')
const assert = require('node:assert/strict')
const [dir, mode] = process.argv.slice(2)
const state = new DatabaseSync(path.join(dir,'state_5.sqlite'))
const prefs = new DatabaseSync(path.join(dir,'.codex-global-state.sqlite'))
const from = 'C:\\Users\\source-user'
const root = (mode === 'guest' ? 'D:\\Users\\guest' : from)
const home = root + '\\.codex'
const project = root + '\\Documents\\ChatGPT\\Here'
const absent = from + '\\Documents\\ChatGPT\\Absent'
const network = '\\\\server\\share\\docs'
const chats = [['main','\\\\?\\'+home+'\\sessions\\main.jsonl',project,'p1'],
               ['archived',home+'\\archived_sessions\\old.jsonl',absent,'p2']]
const settings = {
  'local-projects': {p1:{rootPaths:[project]},p2:{rootPaths:[absent,network]}},
  'app-server-project-id-by-legacy-project-id-by-host': {['local:'+home]:{p1:'server-id'}},
  'thread-project-assignments':{main:'p1',archived:'p2'},
  'thread-writable-roots':[from], 'prompt-history':[from]
}
if (mode === 'create') {
  state.exec('CREATE TABLE threads(id TEXT PRIMARY KEY, rollout_path TEXT,cwd TEXT,project_id TEXT); CREATE TABLE project_roots(project_id TEXT,position INTEGER,path TEXT)')
  for (const row of chats) state.prepare('INSERT INTO threads VALUES(?,?,?,?)').run(...row)
  for (const [i,p] of [project,absent,network].entries()) state.prepare('INSERT INTO project_roots VALUES(?,?,?)').run('p'+i,i,p)
  prefs.exec('CREATE TABLE settings(scope TEXT,key TEXT,value TEXT)')
  for (const [k,v] of Object.entries(settings)) prefs.prepare('INSERT INTO settings VALUES(?,?,?)').run('global',k,JSON.stringify(v))
} else {
  assert.deepEqual(state.prepare('SELECT * FROM threads ORDER BY rowid').all().map(Object.values), chats)
  assert.deepEqual(state.prepare('SELECT path FROM project_roots ORDER BY position').all().map(r=>r.path), [project,absent,network])
  for (const r of prefs.prepare('SELECT * FROM settings').all()) assert.deepEqual(JSON.parse(r.value),settings[r.key])
}
prefs.close()
state.close()
'@ | Set-Content "$work\check.cjs" -Encoding UTF8
    function Check-Database($Mode) {
        node --no-warnings "$work\check.cjs" $db $Mode
        if ($LASTEXITCODE) { throw "Database check failed: $Mode" }
    }
    function Set-ProfilePlan($From,$To) {
        "Codex-home -> $From\.codex","Documents\ChatGPT -> $From\Documents\ChatGPT" |
            Set-Content "$work\SOURCE-PATHS.txt" -Encoding UTF8
        foreach ($key in 'Codex-home','Documents\ChatGPT') {
            $leaf = if ($key -eq 'Codex-home') { '.codex' } else { $key }
            [pscustomobject]@{Key=$key; Source="$work\$key"; Stage="$work\$key"; Target="$To\$leaf"; CodexHome=$key -eq 'Codex-home'}
        }
    }
    Check-Database create
    $same = Set-ProfilePlan 'C:\Users\source-user' 'C:\Users\source-user'
    if (Invoke-RestorePathMigration $same $work -Apply) { throw 'Same-account restore unexpectedly migrated' }
    $plan = Set-ProfilePlan 'C:\Users\source-user' 'D:\Users\guest'
    $before = (Get-FileHash "$db\state_5.sqlite").Hash
    $preview = Invoke-RestorePathMigration $plan $work
    if ($preview.Chats -ne 2 -or $preview.Missing.Count -ne 1 -or $before -ne (Get-FileHash "$db\state_5.sqlite").Hash) {
        throw 'Unexpected preview or source modification'
    }
    Check-Database original
    Rename-Item "$db\archived_sessions\old.jsonl.zst" 'hidden.zst'
    try {
        $null = Invoke-RestorePathMigration $plan $work -Apply
        throw 'Missing file accepted'
    } catch { if ($_ -notmatch 'Missing chat file') { throw } }
    Check-Database original
    Rename-Item "$db\archived_sessions\hidden.zst" 'old.jsonl.zst'
    $null = Invoke-RestorePathMigration $plan $work -Apply
    Check-Database guest
    $plan = Set-ProfilePlan 'D:\Users\guest' 'C:\Users\source-user'
    $null = Invoke-RestorePathMigration $plan $work -Apply
    Check-Database original
    'Restore path tests passed'
} finally {
    $env:CODEX_SQLITE_HOME = $oldHome
    Remove-BackupWorkspace $work
}
