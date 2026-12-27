function Get-BackupInventory {
    param([string]$Folder, [hashtable]$Stats)

    # Extended paths keep nested project files accessible beyond MAX_PATH.
    $prefix = if ($Folder.StartsWith('\\')) { '\\?\UNC\' + $Folder.Substring(2) } else { '\\?\' + $Folder }
    $prefix = $prefix.TrimEnd('\') + '\'
    $pending = New-Object 'Collections.Generic.Stack[string]'
    $pending.Push($prefix)
    $hash = [Security.Cryptography.SHA256]::Create()
    try {
        while ($pending.Count) {
            $directory = $pending.Pop()
            foreach ($path in [IO.Directory]::EnumerateFileSystemEntries($directory)) {
                $relative = $path.Substring($prefix.Length)
                if ($relative -in 'VERIFIED.txt','SHA256.txt') { continue }
                $attributes = [IO.File]::GetAttributes($path)
                if ($attributes -band [IO.FileAttributes]::ReparsePoint) {
                    throw "Cannot verify a linked file or directory: $relative"
                }
                if ($attributes -band [IO.FileAttributes]::Directory) {
                    $pending.Push($path)
                    "DIR  $relative"
                    continue
                }
                $stream = [IO.File]::OpenRead($path)
                try {
                    if ($Stats -and $relative.Contains('\')) {
                        $Stats.Files++
                        $Stats.Bytes += $stream.Length
                        if ($Stats.Timer.ElapsedMilliseconds -ge $Stats.NextTick) {
                            $Stats.NextTick = $Stats.Timer.ElapsedMilliseconds + 1000
                            & $Stats.OnTick $Stats.Timer.Elapsed
                        }
                    }
                    $digest = [BitConverter]::ToString($hash.ComputeHash($stream)).Replace('-', '')
                    "$digest  $relative"
                } finally {
                    $stream.Dispose()
                }
            }
        }
    } finally {
        $hash.Dispose()
    }
}

function Test-BackupInventory {
    param([string]$Folder)
    $manifest = Join-Path $Folder 'SHA256.txt'
    if (!(Test-Path -LiteralPath $manifest -PathType Leaf)) {
        if (Select-String -LiteralPath (Join-Path $Folder 'VERIFIED.txt') -Pattern '^SHA256 required' -Quiet -ErrorAction SilentlyContinue) {
            throw 'Missing SHA256.txt for this backup.'
        }
        Write-Warning 'Legacy backup. Only layout and marker status can be checked without original checksums.'
        return
    }
    Write-Host 'Checking saved file hashes and folder layout...'
    $expected = [IO.File]::ReadAllLines($manifest)
    $actual = @(Get-BackupInventory $Folder)
    [Array]::Sort($expected, [StringComparer]::Ordinal)
    [Array]::Sort($actual, [StringComparer]::Ordinal)
    $difference = Compare-Object $expected $actual -CaseSensitive -SyncWindow 0 | Select-Object -First 1
    if ($difference) { throw "Backup inventory mismatch: $($difference.InputObject)" }
    Write-Host 'Backup checksums match.'
}
