[CmdletBinding()]
param([string]$BackupRoot, [string]$BackupPath, [switch]$SkipPinRestore)

$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/backup/Backup-Catalog.ps1"
. "$PSScriptRoot/backup/VMware-Backup.ps1"
. "$PSScriptRoot/chats/Codex-ChatIndex.ps1"

. "$PSScriptRoot/projects/Project-Repair.ps1"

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
Assert-ProjectAppClosed
Test-BackupInventory $folder
$workspace = New-BackupWorkspace
$lock = $null
try {
    $contents = if ($selected.Packed) { Expand-VMwareBackup $folder $workspace } else { $folder }
    $source = Join-Path $contents $selected.HomeFolder
    $rows = @(Get-ProjectPlan $source $homeRoot $workspace)
    $changes = @($rows | Where-Object status -EQ Repair | Sort-Object { [bool]$_.parent },name,title)
    foreach ($row in $rows | Where-Object status -EQ Skip) { Write-Warning "Skipped $($row.title) ($($row.id)). $($row.reason)" }
    Write-Host "Shared chats: $($rows.Count). Proposed repairs: $($changes.Count)."
    foreach ($row in $rows | Where-Object sidebarWarning) { Write-Warning "Sidebar skipped for $($row.title). $($row.sidebarWarning)" }
    Show-ProjectChanges $changes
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
    if ($changes | Where-Object pin) {
        $answer=Read-Host 'Restore the listed pins for newly registered projects? [Y/n]'
        if ($answer -notin '','Y','N') { throw 'Choose Y or N.' }
        if ($answer -eq 'N') {
            $SkipPinRestore=$true
            foreach ($row in $changes | Where-Object pin) { $row.pin=$false }
            foreach ($row in $rows | Where-Object pin) { $row.pin=$false }
            Write-Host 'Project pins will be left unchanged.'
        }
    }
    if ((Read-Host "Apply $($changes.Count) repairs? [y/N]") -ne 'Y') { return }
    Assert-ProjectAppClosed
    $lock=[IO.File]::Open((Join-Path $homeRoot 'chat-merge.lock'),'OpenOrCreate','Write','None')
    $fresh=@(Get-ProjectPlan $source $homeRoot $workspace)
    if ((ConvertTo-Json -InputObject $fresh -Compress) -cne (ConvertTo-Json -InputObject $rows -Compress)) {
        throw 'Projects changed during preview. Review a fresh plan.'
    }
    if ($changes | Where-Object { $_.assign -or $_.move }) { $script:mergeCodexCli = Resolve-MergeCodexCli $workspace }
    Invoke-ProjectRepairs $homeRoot $changes $workspace
} catch {
    Write-Warning 'Stopped. Previously applied changes may remain. Check the preview before retrying.'
    throw
} finally {
    if ($lock) { $lock.Dispose() }
    Remove-BackupWorkspace $workspace
}
