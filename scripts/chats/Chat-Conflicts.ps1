function New-ConflictSummary($LocalVersion,$RemoteVersion) {
    $common=0
    while ($common -lt [Math]::Min($LocalVersion.Turns.Count,$RemoteVersion.Turns.Count) -and
        $LocalVersion.Turns[$common] -eq $RemoteVersion.Turns[$common]) { $common++ }
    $sides=@(foreach ($version in $LocalVersion,$RemoteVersion) {
        $tail=@($version.Messages | Select-Object -Skip $common)
        $messages=@($tail | Where-Object Text | ForEach-Object Text)
        $time=($tail | Where-Object Time | Select-Object -Last 1).Time
        [pscustomobject]@{Count=$tail.Count;Time=$time;Messages=$messages;Details=$tail}
    })
    return [pscustomobject]@{Common=$common;Sides=$sides}
}

function Get-ReplacementPlan($Id,$Local,$Remote,$Scratch) {
    $here=$Local[$Id]
    $there=$Remote[$Id]
    if ($here.Count -ne 1 -or $there.Count -ne 1 -or $here[0].Archived -or $there[0].Archived -or
        $here[0].File.Name -ne $there[0].File.Name -or $here[0].File.Extension -ne '.jsonl') {
        throw 'Replacement requires matching single active rollouts.'
    }
    Assert-LocalHistory $here[0].File.FullName
    $compatible=0
    $incompatible=0
    $incomingChildren=0
    foreach ($catalog in $Local,$Remote) {
        foreach ($group in $catalog.Values) {
            foreach ($entry in $group) {
                if ($entry.ChatId -eq $Id) { continue }
                if ($entry.File.Extension -eq '.zst') {
                    $entry = $entry.PSObject.Copy()
                    Expand-ChatRollout $entry $Scratch
                }
                $stream = [IO.File]::OpenRead((ConvertTo-WindowsFilePath $entry.File.FullName))
                try { $header=(Read-RolloutHeader $stream | ConvertFrom-Json).payload }
                finally { $stream.Dispose() }
                $base=$header.history_base
                if ($Id -notin @($base.thread_id,$base.rollout_id,$header.forked_from_id,$header.attached_thread_parent_id)) { continue }
                if (!$base -or $Id -notin @($base.thread_id,$base.rollout_id)) { throw 'Unconfirmed parent boundary.' }
                if ([object]::ReferenceEquals($catalog,$Remote)) {
                    if (!$Local.ContainsKey($entry.ChatId)) { $incomingChildren++ }
                    continue
                }
                $length=[long]$base.end_byte_offset
                $before=Get-InheritedDigest $here[0] $length
                $same=$false
                if ($there[0].File.Length -ge $length) {
                    try { $same=$before -eq (Get-InheritedDigest $there[0] $length) }
                    catch { if ($_ -notmatch 'splits a record') { throw } }
                }
                if ($same) {
                    $compatible++
                } else { $incompatible++ }
            }
        }
    }
    if ($incompatible -and ($compatible -or $incomingChildren)) {
        throw 'Mixed side histories cannot be safely transferred. Keep both or keep the local version.'
    }
    return @{
        Path=$here[0].File.FullName; Source=$there[0].File.FullName
        Before=(Get-HistoryHash $here[0].File.FullName); After=(Get-HistoryHash $there[0].File.FullName)
        Compatible=$compatible; Incompatible=$incompatible; Incoming=$incomingChildren
    }
}

function Show-ConflictReview($Item,$Number,$Total,$Label,$Computer,$Origin,$Plan,$Reason) {
    $details=$false
    while ($true) {
        if (![Console]::IsOutputRedirected) { Clear-Host }
        Write-Host "RESOLVE CHAT CONFLICT ($Number of $Total)" -ForegroundColor Cyan
        if ($details) { Write-Host 'DETAILED VIEW' -ForegroundColor Cyan }
        Write-Host "$Label   |   $($Item.Conflict.Common) shared turns"
        $names=@("LOCAL - $Computer","INCOMING - $Origin")
        for ($i=0;$i -lt 2;$i++) {
            $side=$Item.Conflict.Sides[$i]
            $other=$Item.Conflict.Sides[1-$i]
            $date='time unavailable'
            if ($side.Time) {
                $date=[DateTimeOffset]::FromUnixTimeSeconds([long]$side.Time).LocalDateTime.ToString('yyyy-MM-dd HH:mm:ss')
                if ($other.Time -and $side.Time -gt $other.Time) { $date+=' (more recent)' }
            }
            Write-Host
            $unit=if ($side.Count -eq 1) { 'turn' } else { 'turns' }
            Write-Host "$($names[$i])   $date   $($side.Count) additional $unit" -ForegroundColor Cyan
            if (!$side.Messages.Count) { Write-Host '  No user text in these turns.' }
            if ($details) {
                foreach ($turn in $side.Details | Select-Object -Last 12) {
                    if ($turn.Text) { Write-Host ("  You: " + ($turn.Text -replace '[\s\p{Cc}]+',' ').Trim()) }
                    if ($turn.Reply) {
                        $reply = ($turn.Reply -replace '[\s\p{Cc}]+',' ').Trim()
                        if ($reply.Length -gt 480) { $reply=$reply.Substring(0,477)+'...' }
                        Write-Host "  Assistant: $reply"
                    }
                }
                continue
            }
            foreach ($msg in $side.Messages | Select-Object -Last 3) {
                $text=($msg -replace '[\s\p{Cc}]+',' ').Trim()
                if ($text.Length -gt 140) { $text=$text.Substring(0,137)+'...' }
                Write-Host "  $text"
            }
        }
        if ($Plan) {
            Write-Host "Side links retained: $($Plan.Compatible). Incoming dependencies: $($Plan.Incoming)."
            if ($Plan.Incompatible) {
                Write-Warning "B archives the original parent with $($Plan.Incompatible) dependent histories and imports the verified backup separately."
            } else { Write-Host 'B replaces the local history after saving a recovery copy.' -ForegroundColor Yellow }
        } else { Write-Warning "B unavailable. $Reason" }
        $toggle=if ($details) { 'Hide details' } else { 'Show details' }
        Write-Host "K  Keep both     L  Keep local     B  Use backup     D  $toggle"
        Write-Host 'A  Keep both for this and all remaining conflicts     Q  Cancel merge'
        $answer=Read-Host 'Choose'
        if ($answer -eq 'D') { $details=!$details; continue }
        if ($answer -in 'K','L','A','Q' -or ($Plan -and $answer -eq 'B')) { return $answer.ToUpperInvariant() }
    }
}

function Resolve-MergeConflicts($Plan,$Local,$Remote,$LocalTitles,$BackupTitles,$Origin,$Scratch) {
    $conflicts=@($Plan.Changes | Where-Object Conflict)
    if (!$conflicts.Count) { return $true }
    if (!$Origin) { $Origin='Backup' }
    $all=$false
    $n=0
    foreach ($item in $conflicts) {
        $n++
        if ($all) { continue }
        $key=$item.OriginalId
        $label=$LocalTitles[$key]
        if (!$label) { $label=$BackupTitles[$key] }
        if (!$label) { $label=$key }
        $proposal=$null
        $reason=$null
        try { $proposal=Get-ReplacementPlan $key $Local $Remote $Scratch }
        catch { $reason=$_.Exception.Message }
        $choice=Show-ConflictReview $item $n $conflicts.Count $label $env:COMPUTERNAME $Origin $proposal $reason
        switch ($choice) {
            Q { return $false }
            A { $all=$true }
            L { $item.Action='KeepLocal' }
            B {
                $item.Name=$label
                $item | Add-Member -NotePropertyName Update -NotePropertyValue $proposal
                if ($proposal.Incompatible) {
                    $item.Action='ArchiveHost'
                } else {
                    $item.Action='Replace'
                    $item.Id=$key
                    $item.Entries=$Remote[$key]
                }
            }
        }
    }
    $Plan.Changes=@($Plan.Changes | Where-Object Action -ne KeepLocal)
    return $true
}
