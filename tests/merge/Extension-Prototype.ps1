# Prototype for disposable test workspaces only. No launcher entry point.
function Invoke-TestExtension {
    param([string]$Current, [string]$Incoming, [scriptblock]$Verify)
    $before = [IO.File]::ReadAllBytes($Current)
    $after = [IO.File]::ReadAllBytes($Incoming)
    if (!$before.Length -or $before[-1] -ne 10 -or $after.Length -le $before.Length -or $after[-1] -ne 10) {
        throw 'Expected a strict extension ending on a record boundary.'
    }
    $hash = [Security.Cryptography.SHA256]::Create()
    try {
        $old = [BitConverter]::ToString($hash.ComputeHash($before))
        if ($old -ne [BitConverter]::ToString($hash.ComputeHash($after,0,$before.Length))) {
            throw 'History diverged.'
        }
    } finally { $hash.Dispose() }

    # A partial or malformed tail must never reach the indexer.
    $utf8 = [Text.UTF8Encoding]::new($false,$true)
    $last = $utf8.GetString($before).TrimEnd().Split([char]10)[-1] | ConvertFrom-Json
    $tail = $utf8.GetString($after,$before.Length,$after.Length-$before.Length)
    foreach ($line in $tail.TrimEnd().Split([char]10)) {
        $record = $line | ConvertFrom-Json -ErrorAction Stop
        if (!$record.type -or $record.type -eq 'session_meta' -or
            ($null -ne $last.ordinal -and $record.ordinal -ne ($last.ordinal + 1))) {
            throw 'Unexpected extension record.'
        }
        $last = $record
    }

    $token = [guid]::NewGuid().ToString('N')
    $draft = "$Current.$token.tmp"
    $snapshot = "$Current.$token.original"
    [IO.File]::WriteAllBytes($draft,$after)
    try {
        [IO.File]::Replace($draft,$Current,$snapshot)
        try {
            $actual = (Get-FileHash -LiteralPath $snapshot).Hash
            if ($actual -ne $old.Replace('-','')) { throw 'Destination changed before replacement.' }
            & $Verify
        } catch {
            [IO.File]::Replace($snapshot,$Current,"$Current.$token.rejected")
            throw
        }
    } finally {
        if ([IO.File]::Exists($draft)) { [IO.File]::Delete($draft) }
    }
}
