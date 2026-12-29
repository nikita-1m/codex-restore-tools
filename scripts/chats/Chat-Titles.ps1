function Get-SavedChatTitles {
    param([string]$Root, [string]$Scratch)
    $titles = Get-ChatWarningTitles @($Root)
    if (Test-Path -LiteralPath "$Root\state_5.sqlite" -PathType Leaf) {
        try {
            $node = Get-ProjectNode
            $result = & $node --no-warnings "$PSScriptRoot\Read-Titles.cjs" $Root $Scratch
            if ($LASTEXITCODE) { throw 'Could not read saved chat names.' }
            $json = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($result))
            foreach ($row in ($json | ConvertFrom-Json)) {
                $name = ($row.name -replace '[\s\p{Cc}]+',' ').Trim()
                if ($name) { $titles[$row.id] = $name }
            }
        } catch {
            Write-MergeWarning "Using session index titles only. $($_.Exception.Message)"
        }
    }
    return $titles
}

function Set-MergeTitles {
    param($Change, $LocalTitles, $SourceTitles, [string]$Computer, [string]$SourceComputer)
    $original = $Change.OriginalId
    $local = $LocalTitles[$original]
    $incoming = $SourceTitles[$original]
    $rename = $null
    if ($Change.Action -eq 'Separate') {
        if (!$SourceComputer) { $SourceComputer = 'Backup' }
        if ($Computer -eq $SourceComputer) { $SourceComputer += ' backup' }
        $fallback = ($Change.Name -replace ' \(backup version\)$','' -replace '[\s\p{Cc}]+',' ').Trim()
        if (!$local) { $local = $incoming }
        if (!$local) { $local = $fallback }
        if (!$incoming) { $incoming = $local }
        $rename = if ($local.StartsWith("[$Computer] ")) { $local } else { "[$Computer] $local" }
        $Change.Name = if ($incoming.StartsWith("[$SourceComputer] ")) { $incoming } else { "[$SourceComputer] $incoming" }
    } elseif ($Change.Action -eq 'Promote') {
        if ($Change.Superseded.Count) { $local = $LocalTitles[$Change.Superseded[0]] }
        if ($local) { $Change.Name = $local }
        elseif ($incoming) { $Change.Name = $incoming }
    } elseif ($incoming) { $Change.Name = $incoming }
    $Change | Add-Member -NotePropertyName HostName -NotePropertyValue $rename -Force
}

function Set-VerifiedChatName {
    param($Index, [string]$Id, [string]$Name)
    $null = Invoke-CodexIndexRequest $Index 'thread/name/set' @{threadId=$Id; name=$Name}
    $check = Invoke-CodexIndexRequest $Index 'thread/read' @{threadId=$Id; includeTurns=$false}
    if ($check.thread.name -cne $Name) { throw "Saved title did not match for $Id." }
}
