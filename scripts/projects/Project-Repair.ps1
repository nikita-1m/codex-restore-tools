function Assert-ProjectAppClosed {
    param([int]$Indexer)
    if (Get-Process -Name ChatGPT,Codex -ErrorAction SilentlyContinue | Where-Object Id -NE $Indexer) {
        throw 'Close ChatGPT and Codex before repairing projects.'
    }
}

function Get-ProjectNode {
    $node = (Get-Command node.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1).Source
    if (!$node) { $node = Join-Path $env:USERPROFILE '.cache\codex-runtimes\codex-primary-runtime\dependencies\node\bin\node.exe' }
    if (!(Test-Path -LiteralPath $node)) { throw 'Install Node.js with node:sqlite support to repair projects.' }
    return $node
}

function Get-ProjectPlan {
    param([string]$Source,[string]$HomeRoot,[string]$Workspace,[array]$Incoming,[string]$Phase)
    if ($env:CODEX_SQLITE_HOME -and !(Test-SameDirectory $env:CODEX_SQLITE_HOME $homeRoot)) { throw 'Separate SQLite home is unsupported.' }
    $documents = [Environment]::GetFolderPath('MyDocuments')
    $node = Get-ProjectNode
    $work = Join-Path $workspace ([guid]::NewGuid().ToString('N'))
    [void][IO.Directory]::CreateDirectory($work)
    if ($Phase) {
        $json = ConvertTo-Json -InputObject $Incoming -Compress
        [IO.File]::WriteAllText((Join-Path $work 'incoming.json'), $json)
    }
    $output = & $node --no-warnings "$PSScriptRoot\Plan-Projects.cjs" $source $homeRoot $work $documents $Phase
    if ($LASTEXITCODE -ne 0) { throw 'Could not read the project snapshots. Check the backup and Node.js version.' }
    foreach ($entry in ($output | ConvertFrom-Json)) {
        if ($SkipPinRestore -and $entry.pin) { $entry.pin=$false }
        $entry
    }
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

function Show-ProjectChanges {
    param([array]$Changes)
    for ($i=0; $i -lt $changes.Count; $i++) {
        $row=$changes[$i]
        $action = if ($row.parent) { 'keep side link' } elseif ($row.assign) { 'assign' } else { 'keep assignment' }
        if ($row.create -and $row.assign) { $action += ', create local project if missing' }
        if ($row.register) { $action += ', add to sidebar' }
        if ($row.pin) { $action += ', restore project pin' }
        if ($row.createWorkspace) { $action += ', create empty workspace' }
        if ($row.sideTab) { $action += ', reopen attached side tab' }
        if ($row.sidebarStamp) { $action += ', link in desktop' }
        if ($row.move -and (Split-Path $row.old -Leaf) -ne (Split-Path $row.root -Leaf)) { $action += ', folder name changes' }
        Write-Host "$($i+1). $($row.title) ($($row.id))"
        Write-Host "   $($row.name) [$action]  $($row.old) -> $($row.root)"
    }

}

function Invoke-ProjectRepairs {
    param([string]$HomeRoot, [array]$Changes, [string]$Workspace)
    $native = @($changes | Where-Object { $_.assign -or $_.move })
    $verified = @{}
    if ($native.Count) { Invoke-NativeRepairs $homeRoot $native $verified }
    $desktop = @(foreach ($row in $changes) {
        if ($row.sidebarStamp) {
            if ($row.create) { $row | Add-Member -NotePropertyName project -NotePropertyValue $verified[$row.id] -Force }
            $row
        }
    })
    if (!$desktop.Count) { return }
    $file=Join-Path $workspace 'approved-sidebar.json'
    [IO.File]::WriteAllText($file,(ConvertTo-Json -InputObject $desktop -Depth 6 -Compress))
    $node=Get-ProjectNode
    Assert-ProjectAppClosed
    & $node --no-warnings "$PSScriptRoot\Sidebar-Projects.cjs" $homeRoot $file | ForEach-Object { Write-Host $_ }
    if ($LASTEXITCODE -ne 0) { throw 'Could not verify sidebar registration. Review with P.' }
    Write-Host "Verified desktop assignments for $($desktop.Count) chats."
}

function Invoke-NativeRepairs {
    param([string]$HomeRoot,[array]$Changes,[hashtable]$Verified)
    $index = $null
    try {
        $index = Start-CodexChatIndex $homeRoot
        $created = @{}
        foreach ($row in $changes) {
            Assert-ProjectAppClosed $index.Process.Id
            $id=$row.id
            Write-Host "Repairing $($row.title) ($id)..."
            $before=(Invoke-CodexIndexRequest $index 'thread/read' @{threadId=$id; includeTurns=$false}).thread
            if ($before.id -ne $id -or !(Test-SameDirectory $before.cwd $row.old) -or
                $before.projectId -ne $row.currentProject -or $before.attachedToThreadId -ne $row.parent) {
                throw "Chat $id changed. Stop and preview again."
            }
            if ($row.createWorkspace) {
                $docs=[Environment]::GetFolderPath('MyDocuments')
                $prefix=Join-Path $docs 'Codex\'
                if (!$row.root.StartsWith($prefix,[StringComparison]::OrdinalIgnoreCase) -or
                    $row.root.Substring($prefix.Length) -notmatch '^\d{4}-\d\d-\d\d\\[a-z0-9_-]{1,100}$') {
                    throw 'Unexpected workspace path.'
                }
                $p=$docs
                foreach ($part in $row.root.Substring($docs.Length).TrimStart('\').Split('\')) {
                    $p=Join-Path $p $part
                    if (![IO.Directory]::Exists($p)) { $null=[IO.Directory]::CreateDirectory($p) }
                    if ([IO.File]::GetAttributes($p) -band [IO.FileAttributes]::ReparsePoint) { throw "Linked workspace: $p" }
                }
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
    } finally {
        if ($index) { Stop-CodexChatIndex $index }
    }
}
