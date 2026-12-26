[CmdletBinding()]
param([string]$BackupRoot, [string]$BackupPath)

$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/Backup-Catalog.ps1"
. "$PSScriptRoot/VMware-Backup.ps1"
. "$PSScriptRoot/Codex-ChatIndex.ps1"

function Assert-ProjectAppClosed {
    param([int]$Indexer)
    if (Get-Process -Name ChatGPT,Codex -ErrorAction SilentlyContinue | Where-Object Id -NE $Indexer) {
        throw 'Close ChatGPT and Codex before repairing projects.'
    }
}

function Get-ProjectPlan {
    $work = Join-Path $workspace ([guid]::NewGuid().ToString('N'))
    [void][IO.Directory]::CreateDirectory($work)
    $output = & $node --no-warnings "$PSScriptRoot\Plan-Projects.cjs" $source $homeRoot $work $documents
    if ($LASTEXITCODE -ne 0) { throw 'Could not read the project snapshots. Check the backup and Node.js version.' }
    foreach ($entry in ($output | ConvertFrom-Json)) { $entry }
}

function Test-SameDirectory {
    param([string]$Left,[string]$Right)
    return $Left.Replace('\\?\','').TrimEnd('\') -eq $Right.Replace('\\?\','').TrimEnd('\')
}

function Assert-ProjectResult {
    param($Index,$Row,$ProjectId)
    $thread = (Invoke-CodexIndexRequest $Index 'thread/read' @{threadId=$Row.id; includeTurns=$false}).thread
    if ($thread.id -ne $Row.id -or !(Test-SameDirectory $thread.cwd $Row.root) -or
        $thread.attachedToThreadId -ne $Row.parent -or ($Row.assign -and $thread.projectId -ne $ProjectId)) {
        throw "Codex did not confirm the working directory, project or parent for $($Row.id)."
    }
}

$interactive = !$BackupPath
if ($interactive) {
    if (!$BackupRoot) { $BackupRoot = Join-Path (Split-Path $PSScriptRoot -Parent) 'backups' }
    $BackupPath = Select-CodexBackup -Root $BackupRoot
    if (!$BackupPath) { return }
}
$selected = Get-RestorableBackup $BackupPath
$folder = $selected.Folder.FullName
foreach ($name in 'VERIFIED.txt','SHA256.txt') {
    if (!(Test-Path -LiteralPath (Join-Path $folder $name) -PathType Leaf)) { throw 'Project repair needs a verified backup with checksums.' }
}
$homeRoot = if ($env:CODEX_HOME) { $env:CODEX_HOME } else { Join-Path $env:USERPROFILE '.codex' }
$homeRoot = (Get-Item -LiteralPath $homeRoot -Force).FullName
if ($env:CODEX_SQLITE_HOME -and !(Test-SameDirectory $env:CODEX_SQLITE_HOME $homeRoot)) { throw 'Separate SQLite home is unsupported.' }
$documents = [Environment]::GetFolderPath('MyDocuments')
$node = (Get-Command node.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1).Source
if (!$node) { $node = Join-Path $env:USERPROFILE '.cache\codex-runtimes\codex-primary-runtime\dependencies\node\bin\node.exe' }
if (!(Test-Path -LiteralPath $node)) { throw 'Install Node.js with node:sqlite support to repair projects.' }
Assert-ProjectAppClosed
Test-BackupInventory $folder
$workspace = New-BackupWorkspace
$index = $null
$lock = $null
try {
    $contents = if ($selected.Packed) { Expand-VMwareBackup $folder $workspace } else { $folder }
    $source = Join-Path $contents $selected.HomeFolder
    $rows = @(Get-ProjectPlan)
    $changes = @($rows | Where-Object status -EQ Repair | Sort-Object { [bool]$_.parent },name,title)
    foreach ($row in $rows | Where-Object status -EQ Skip) { Write-Warning "Skipped $($row.title) ($($row.id)). $($row.reason)" }
    Write-Host "Shared chats: $($rows.Count). Proposed repairs: $($changes.Count)."
    for ($i=0; $i -lt $changes.Count; $i++) {
        $row=$changes[$i]
        $action = if ($row.parent) { 'keep side link' } elseif ($row.assign) { 'assign' } else { 'keep assignment' }
        if ($row.create -and $row.assign) { $action += ', create local project if missing' }
        if ($row.move -and (Split-Path $row.old -Leaf) -ne (Split-Path $row.root -Leaf)) { $action += ', folder name changes' }
        Write-Host "$($i+1). $($row.title) ($($row.id))"
        Write-Host "   $($row.name) [$action]  $($row.old) -> $($row.root)"
    }
    if (!$interactive -or !$changes.Count) { Write-Host 'Preview only. No changes made.'; return }
    Write-Host 'Only select trusted projects. Codex may start configured integrations when resuming chats.'
    $choice = Read-Host 'Enter one number, ALL for all proposed repairs, or Enter to cancel'
    if (!$choice) { return }
    if ($choice -ne 'ALL') {
        if ($choice -notmatch '^[1-9][0-9]*$' -or [int]$choice -gt $changes.Count) { throw 'Invalid selection.' }
        $changes=@($changes[[int]$choice-1])
        if ($changes[0].parent -and ($rows | Where-Object { $_.id -eq $changes[0].parent -and $_.status -eq 'Repair' })) {
            throw 'Repair the parent first, or select ALL.'
        }
    }
    if ((Read-Host "Apply $($changes.Count) repairs? [y/N]") -ne 'Y') { return }
    Assert-ProjectAppClosed
    $lock=[IO.File]::Open((Join-Path $homeRoot 'chat-merge.lock'),'OpenOrCreate','Write','None')
    $fresh=@(Get-ProjectPlan)
    if ((ConvertTo-Json -InputObject $fresh -Compress) -cne (ConvertTo-Json -InputObject $rows -Compress)) {
        throw 'Projects changed during preview. Review a fresh plan.'
    }
    $script:mergeCodexCli = Resolve-MergeCodexCli $workspace
    $index = Start-CodexChatIndex $homeRoot
    $created = @{}
    $verified = @{}
    foreach ($row in $changes) {
        Assert-ProjectAppClosed $index.Process.Id
        $id=$row.id
        Write-Host "Repairing $($row.title) ($id)..."
        $before=(Invoke-CodexIndexRequest $index 'thread/read' @{threadId=$id; includeTurns=$false}).thread
        if ($before.id -ne $id -or !(Test-SameDirectory $before.cwd $row.old) -or
            $before.projectId -ne $row.currentProject -or $before.attachedToThreadId -ne $row.parent) {
            throw "Chat $id changed. Stop and preview again."
        }
        $projectId=$row.project
        if ($row.assign -and $row.create) {
            if (!$created[$row.root]) {
                $new=(Invoke-CodexIndexRequest $index 'project/create' @{
                    name=$row.name; roots=@(@{path=$row.root}); idempotencyKey=[guid]::NewGuid().ToString()
                }).project
                if (!$new.id -or $new.name -ne $row.name -or !(Test-SameDirectory $new.roots[0].path $row.root)) { throw 'Project creation could not be verified.' }
                $created[$row.root]=$new.id
            }
            $projectId=$created[$row.root]
        }
        if ($row.assign) {
            $project=(Invoke-CodexIndexRequest $index 'project/read' @{projectId=$projectId}).project
            if (!$projectId -or $project.id -ne $projectId -or !(Test-SameDirectory $project.roots[0].path $row.root)) {
                throw 'Unexpected project root. Preview again.'
            }
            $null=Invoke-CodexIndexRequest $index 'thread/metadata/update' @{threadId=$id; projectId=$projectId}
        }
        if ($row.move) {
            $null=Invoke-CodexIndexRequest $index 'thread/resume' @{threadId=$id; cwd=$row.root; excludeTurns=$true}
            try {
                $null=Invoke-CodexIndexRequest $index 'thread/settings/update' @{threadId=$id; cwd=$row.root}
            } finally {
                $null=Invoke-CodexIndexRequest $index 'thread/unsubscribe' @{threadId=$id}
            }
        }
        Assert-ProjectResult $index $row $projectId
        $verified[$id]=$projectId
    }
    Stop-CodexChatIndex $index
    $index=$null
    $index=Start-CodexChatIndex $homeRoot
    foreach ($row in $changes) { Assert-ProjectResult $index $row $verified[$row.id] }
    Write-Host "Verified $($changes.Count) repairs after restarting the Codex indexer."
} catch {
    Write-Warning 'Stopped. Previously applied changes may remain. Check the preview before retrying.'
    throw
} finally {
    try {
        if ($index) { Stop-CodexChatIndex $index }
    } finally {
        if ($lock) { $lock.Dispose() }
        Remove-BackupWorkspace $workspace
    }
}
