# Only delete private working directories. Never follow links or remove recovery copies.
function Get-MergeStagingDirectory {
    param([string]$HomePath)
    Get-ChildItem -LiteralPath $HomePath -Force -Directory -Filter '.chat-merge-staging-*' |
        Where-Object { $_.Name -match '^\.chat-merge-staging-[0-9a-f]{32}$' }
}

function Remove-OperationDirectory {
    param(
        [string]$Path, [string]$Parent,
        [ValidateSet('Merge','Restore','Package')][string]$Kind,
        [switch]$CacheOnly, [scriptblock]$Log
    )
    try {
        $patterns = @{
            Merge = '^\.chat-merge-staging-[0-9a-f]{32}$'
            Restore = '^\.cr-\d{8}-\d{6}-[0-9a-f]{8}-[0-9a-f]{8}$'
            Package = '^codex-pack-[0-9a-f]{32}$'
        }
        $folder = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
        if (!$folder.PSIsContainer -or $folder.Name -notmatch $patterns[$Kind] -or
            $folder.Parent.FullName.TrimEnd('\') -ne [IO.Path]::GetFullPath($Parent).TrimEnd('\') -or
            ($folder.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            throw 'Unexpected temporary directory.'
        }
        $root = if ($folder.FullName.StartsWith('\\')) {
            '\\?\UNC\' + $folder.FullName.Substring(2)
        } else { '\\?\' + $folder.FullName }
        $pending = New-Object 'Collections.Generic.Stack[string]'
        $readOnly = New-Object 'Collections.Generic.List[string]'
        $pending.Push($root)
        while ($pending.Count) {
            foreach ($item in [IO.Directory]::EnumerateFileSystemEntries($pending.Pop())) {
                $attributes = [IO.File]::GetAttributes($item)
                if ($attributes -band [IO.FileAttributes]::ReparsePoint) { throw "Linked item: $item" }
                if ($attributes -band [IO.FileAttributes]::Directory) {
                    $pending.Push($item)
                } else {
                    if ($CacheOnly -and $item.Substring($root.Length + 1) -notmatch '^(backup|current|validate|preflight)\\\.tmp\\plugins\\\.git\\objects\\pack\\pack-[0-9a-f]{40,64}\.(idx|pack|rev)$') {
                        throw 'Unrecognized contents. Retained for manual review.'
                    }
                    if ($attributes -band [IO.FileAttributes]::ReadOnly) { $readOnly.Add($item) }
                }
            }
        }
        foreach ($file in $readOnly) {
            [IO.File]::SetAttributes($file, ([IO.File]::GetAttributes($file) -band (-bnot [IO.FileAttributes]::ReadOnly)))
        }
        [IO.Directory]::Delete($root, $true)
        $message = "Removed $Kind staging folder $Path"
    } catch {
        $message = "Cleanup warning for $Path. $($_.Exception.Message)"
        Write-Warning $message
    }
    if ($Log) {
        try { & $Log $message } catch { Write-Warning "Could not log cleanup for $Path." }
    }
}

function Remove-TemporaryFile {
    param([string]$Path)
    try {
        if ([IO.File]::Exists($Path)) {
            $attributes = [IO.File]::GetAttributes($Path)
            if ($attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'Unexpected link.' }
            if ($attributes -band [IO.FileAttributes]::ReadOnly) {
                [IO.File]::SetAttributes($Path, ($attributes -bxor [IO.FileAttributes]::ReadOnly))
            }
            [IO.File]::Delete($Path)
        }
    } catch { Write-Warning "Cleanup warning for $Path. $($_.Exception.Message)" }
}
