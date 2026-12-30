function Get-StrictHistoryUpdate($LocalEntries,$IncomingEntries) {
    if ($LocalEntries.Count -ne $IncomingEntries.Count) { throw 'History segment count changed.' }
    $update=$null
    foreach ($entry in $LocalEntries) {
        $matchesForFile=@($IncomingEntries | Where-Object { $_.File.Name -eq $entry.File.Name })
        if ($matchesForFile.Count -ne 1 -or $entry.Archived -or $entry.File.Extension -ne '.jsonl') {
            throw 'Only matching active local history segments can be extended.'
        }
        $other=$matchesForFile[0]
        $before=Get-HistoryHash $entry.File.FullName
        $after=Get-HistoryHash $other.File.FullName
        if ($before -eq $after) { continue }
        Assert-LocalHistory $entry.File.FullName
        if ($update -or $entry.File.Length -ge $other.File.Length -or
            (Get-InheritedDigest $other $entry.File.Length).Replace('-','') -ne $before) {
            throw 'Cannot prove a strict extension of one segment. Both originals preserved.'
        }
        $null=Get-InheritedDigest $other $other.File.Length
        $update=@{Path=$entry.File.FullName; Source=$other.File.FullName; Before=$before; After=$after}
    }
    if (!$update) { throw 'No matching extension found.' }
    return $update
}

function Assert-DependentVersions($Context,$Dependents,$Scratch) {
    foreach ($child in $Dependents) {
        Assert-ChatRequirements $child.Requirements $Context.Chats $Scratch
        $Context.Chats[$child.Id]=$child.Entries
        foreach ($entry in $child.Entries) { $Context.Rollouts[$entry.RolloutId]=$entry }
        $version=Get-ChatVersion $Context $child.Id
        if ($version.ParentId -ne $child.ParentId -or $version.Digest -ne $child.Digest) {
            throw "Dependent chat $($child.Id) could not be verified against its new parent."
        }
    }
}

function Invoke-ChatExtension($Change,$Root,$Scratch,$Run,$Dependents=@()) {
    Assert-MergeAppClosed
    $live=Get-CodexChatFiles $Root
    Assert-ChatRequirements $Change.Requirements $live $Scratch
    if ($Change.Action -eq 'Replace') {
        $update=Get-ReplacementPlan $Change.Id $live @{$Change.Id=$Change.Entries} $Scratch
        if ($update.Incompatible) { throw 'New dependent history prevents replacement.' }
    } else {
        $update=Get-StrictHistoryUpdate $live[$Change.Id] $Change.Entries
    }
    foreach ($field in 'Path','Before','After') {
        if ($update[$field] -ne $Change.Update[$field]) { throw 'Chat changed after preview.' }
    }
    Invoke-HistoryChange $update $Run {
        # Read through a new isolated index so resume cannot append settings to live files.
        $fresh=Get-CodexChatFiles $Root
        $context=New-ChatVersionContext (Join-Path $Scratch "check-$($Change.Id)") $fresh
        try {
            $copy=Get-ChatVersion $context $Change.Id
            if ($copy.Digest -ne $Change.Digest -or $copy.ParentId -ne $Change.ParentId) {
                throw 'Extended history or parent link did not verify.'
            }
            Assert-DependentVersions $context $Dependents $Scratch
        } finally { if ($context.Index) { Stop-CodexChatIndex $context.Index } }
        Assert-MergeAppClosed
    }
}
