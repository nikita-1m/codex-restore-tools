. "$PSScriptRoot/ZipSpace.ps1"
. "$PSScriptRoot/VMware-Backup.ps1"

function Initialize-DirectZip {
    if (!('CodexBackup.DirectZip' -as [type])) {
        $code = [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'DirectZip.cs'))
        Add-Type -TypeDefinition $code -ReferencedAssemblies System.IO.Compression,System.IO.Compression.FileSystem,System.Core
    }
}

function Format-BackupPath {
    param([string]$Text)
    $Text.Replace('\\?\UNC\', '\\').Replace('\\?\', '')
}

function Get-BackupFailureMessage {
    param([Exception]$Exception)
    # PowerShell wraps .NET constructor and method errors. Show the underlying cause.
    $cause = $Exception.GetBaseException()
    $message = Format-BackupPath $cause.Message
    # Only classify Win32 storage errors. Preserve the original path and OS detail.
    if (($cause.HResult -band -65536) -eq -2147024896) {
        $code = $cause.HResult -band 65535
        if ($code -in 39,112) {
            return "Disk full. Free space on the temporary or backup drive and retry. $message"
        }
        if ($code -in 53,54,55,59,64,67,121,1201,1222,1231,1232,1236,2250) {
            return "Network share unavailable. Reconnect the share and verify any partial backup before retrying. $message"
        }
    }
    if ($message -eq 'Source count changed') {
        return 'Files or folders were added or removed during backup. Stop changes to the source folders and retry.'
    }
    if ($message.StartsWith('Source changed: ')) {
        return "A source changed during backup: $($message.Substring(16))"
    }
    return $message
}

function Assert-BackupAppsClosed {
    if (Get-Process -Name 'ChatGPT','Codex' -ErrorAction SilentlyContinue) {
        throw 'Fully exit ChatGPT and Codex before backing up. Close both apps and retry.'
    }
}

function New-ZipStage {
    param([string]$Parent)
    $path = Join-Path $Parent ('.codex-zip-' + [guid]::NewGuid().ToString('N'))
    $null = New-Item -ItemType Directory -Path $path
    $lock = [IO.File]::Open("$path\active.lock",'CreateNew','Write','None')
    return @{Path=$path; Lock=$lock}
}

function Close-ZipStage {
    param($Stage)
    if (!$Stage) { return }
    try {
        $Stage.Lock.Dispose()
        Remove-ZipStage $Stage.Path
    } catch { Write-Warning "Could not clean up $($Stage.Path): $($_.Exception.Message)" }
}

function Remove-ZipStage {
    param([string]$Path)
    $dir = Get-Item -LiteralPath $Path -Force
    if ($dir.Name -notmatch '^\.codex-zip-[0-9a-f]{32}$' -or ($dir.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw 'Unexpected ZIP staging directory.'
    }
    # Only remove known temporary files. Never descend into links or unknown directories.
    $lock = [IO.File]::Open("$Path\active.lock",'Open','Write','None')
    try {
        foreach ($sub in 'payload','metadata') {
            $folder = Join-Path $Path $sub
            if (!(Test-Path -LiteralPath $folder)) { continue }
            if ([IO.File]::GetAttributes($folder) -band [IO.FileAttributes]::ReparsePoint) { throw 'Linked staging folder.' }
            foreach ($file in Get-ChildItem -LiteralPath $folder -Force) {
                if ($file.PSIsContainer -or ($file.Attributes -band [IO.FileAttributes]::ReparsePoint) -or
                    $file.Name -notin 'Backup.zip','SHA256.txt','VERIFIED.txt','SOURCE-PATHS.txt','TOOL-VERSION.txt') {
                    throw "Unrecognized staging file: $($file.Name)"
                }
            }
        }
        foreach ($sub in 'payload','metadata') {
            $folder = Join-Path $Path $sub
            if ([IO.Directory]::Exists($folder)) {
                foreach ($file in [IO.Directory]::GetFiles($folder)) { [IO.File]::Delete($file) }
                [IO.Directory]::Delete($folder)
            }
        }
    } finally { $lock.Dispose() }
    [IO.File]::Delete("$Path\active.lock")
    [IO.Directory]::Delete($Path)
}

function Write-DirectBackup {
    param($Sources, $Destination, $LogPath, $MenuState, [string]$ConversionSource, [datetime]$Started)
    Initialize-DirectZip
    $local = $remote = $null
    $reserved = $false
    $created = @()
    $parent = Split-Path $Destination -Parent
    $tempRoot = [IO.Path]::GetTempPath()
    $roots = [Collections.Generic.Dictionary[string,string]]::new()
    foreach ($entry in $Sources.GetEnumerator()) {
        $source = (Get-Item -LiteralPath $entry.Value -Force).FullName
        $prefix = $source.TrimEnd('\') + '\'
        foreach ($location in $tempRoot,$parent) {
            if (($location.TrimEnd('\') + '\').StartsWith($prefix,[StringComparison]::OrdinalIgnoreCase)) {
                throw "ZIP staging would be inside a source folder: $source"
            }
        }
        $roots.Add($entry.Key, $source)
    }
    try {
        $local = New-ZipStage $tempRoot
        $scratch = $local.Path
        $null = [IO.Directory]::CreateDirectory("$scratch\payload")
        $zip = "$scratch\payload\Backup.zip"
        if ($ConversionSource) {
            $meta = $ConversionSource
        } else {
            $meta = [IO.Directory]::CreateDirectory("$scratch\metadata").FullName
            $roots.Add('', $meta)
            Get-BackupToolVersion | Set-Content -LiteralPath "$meta\TOOL-VERSION.txt" -Encoding ASCII
            $Sources.GetEnumerator() | ForEach-Object { "$($_.Key) -> $($_.Value)" } |
                Set-Content -LiteralPath "$meta\SOURCE-PATHS.txt" -Encoding UTF8
            $homePath = $roots['Codex-home']
            if (!(Test-Path -LiteralPath "$homePath\sessions" -PathType Container) -and
                !(Test-Path -LiteralPath "$homePath\archived_sessions" -PathType Container)) {
                throw 'No Codex sessions folder found.'
            }
        }
        $onSkip = {
            param($link)
            $message = "Skipped directory junction: $(Format-BackupPath $link)"
            if ($LogPath) { Write-BackupLog $LogPath $message } else { Write-Host $message }
        }
        $plan = [CodexBackup.DirectZip]::new($roots, $onSkip)
        if ($MenuState) { $MenuState.Files = $plan.Files; $MenuState.Bytes = $plan.Bytes }
        foreach ($message in Get-ZipSpaceWarnings $parent $plan.Bytes) {
            if ($LogPath) { Write-BackupLog $LogPath $message }
            if (!$MenuState) { Write-Warning $message }
        }
        $progress = {
            param($phase)
            if ($phase) {
                $message = switch ($phase) {
                    Pack { 'Compressing files and saving SHA-256 checksums' }
                    Verify { 'Checking each archived file against its checksum' }
                    Publish { 'Copying and verifying the completed ZIP' }
                }
                if ($LogPath) { Write-BackupLog $LogPath $message }
                if ($MenuState) { Show-BackupStep $MenuState $message } else { Write-Host $message }
            } elseif ($MenuState) { & $MenuState.OnTick $MenuState.Timer.Elapsed }
        }
        & $progress Pack
        $plan.Build($zip, $progress)
        & $progress Publish
        $free = Get-BackupFreeSpace $parent
        if ($null -ne $free -and $free -lt (Get-Item -LiteralPath $zip).Length) {
            throw 'Not enough free space to publish the completed ZIP. Free space and retry.'
        }
        $remote = New-ZipStage $parent
        $stage = [IO.Directory]::CreateDirectory("$($remote.Path)\payload").FullName
        $payload = $stage
        # Shared folders can deny a populated directory move even after all handles close.
        # Reserve the name exclusively and keep the completion marker outside until verified.
        if ($parent.StartsWith('\\') -or [IO.DriveInfo]::new([IO.Path]::GetPathRoot($parent)).DriveType -eq 'Network') {
            if ($LogPath) { Write-BackupLog $LogPath 'Reserving network folder and copying ZIP' }
            [CodexBackup.DirectZip]::ReserveDestination($Destination)
            $reserved = $true
            $payload = $Destination
        }
        [IO.File]::Copy($zip, "$payload\Backup.zip")
        $created += "$payload\Backup.zip"
        [IO.File]::Copy("$meta\SOURCE-PATHS.txt", "$payload\SOURCE-PATHS.txt")
        $created += "$payload\SOURCE-PATHS.txt"
        if ($LogPath) { Write-BackupLog $LogPath 'Checking destination ZIP and source-path hashes' }
        $outer = @(Get-BackupInventory $payload)
        foreach ($file in $zip,"$meta\SOURCE-PATHS.txt") {
            $hash = (Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash
            if ($outer -cnotcontains "$hash  $(Split-Path $file -Leaf)") { throw "Published file failed verification: $file" }
        }
        $outer | Set-Content -LiteralPath "$payload\SHA256.txt" -Encoding UTF8
        $created += "$payload\SHA256.txt"
        if ($ConversionSource) {
            [IO.File]::Copy("$meta\VERIFIED.txt", "$stage\VERIFIED.txt")
            $check = New-BackupWorkspace
            try {
                Test-BackupInventory $payload
                $unpacked = Expand-VMwareBackup $payload $check
                $before = [IO.File]::ReadAllLines("$meta\SHA256.txt")
                $after = [IO.File]::ReadAllLines("$unpacked\SHA256.txt")
                [Array]::Sort($before,[StringComparer]::Ordinal)
                [Array]::Sort($after,[StringComparer]::Ordinal)
                if (Compare-Object $before $after -CaseSensitive -SyncWindow 0) {
                    throw 'Extracted archive differs from original inventory.'
                }
            } finally { Remove-BackupWorkspace $check }
        } else {
            "BACKUP VERIFIED - $Destination", 'SHA256 required', "Computer: $env:COMPUTERNAME", "Started: $($Started.ToString('o'))" |
                Set-Content -LiteralPath "$stage\VERIFIED.txt" -Encoding UTF8
        }
        $plan.CheckSources()
        if (!$ConversionSource) { Assert-BackupAppsClosed }
        if ($reserved) {
            if ($LogPath) { Write-BackupLog $LogPath 'Publishing network backup completion marker' }
            [IO.File]::Move("$stage\VERIFIED.txt", "$Destination\VERIFIED.txt")
            $reserved = $false
        } else {
            [IO.Directory]::Move($payload, $Destination)
        }
    } catch {
        $cause = $_.Exception.GetBaseException()
        if (($cause.HResult -band 0xffff) -in 39,112) {
            throw 'Disk full. Free space on the temporary or backup drive and retry.'
        }
        throw
    } finally {
        if ($reserved) {
            try {
                $attributes = [IO.File]::GetAttributes($Destination)
                if (($attributes -band [IO.FileAttributes]::ReparsePoint) -or
                    [IO.File]::Exists("$Destination\VERIFIED.txt")) { throw 'Destination changed.' }
                foreach ($file in $created) { [IO.File]::Delete($file) }
                [IO.Directory]::Delete($Destination, $false)
            } catch { Write-Warning "Check incomplete backup folder $Destination. $($_.Exception.Message)" }
        }
        Close-ZipStage $remote
        Close-ZipStage $local
    }
}

function Request-ZipCleanup {
    param([string]$Root, [string]$TempRoot = [IO.Path]::GetTempPath())
    foreach ($parent in @($Root,$TempRoot) | Select-Object -Unique) {
        foreach ($dir in Get-ChildItem -LiteralPath $parent -Directory -Force -Filter '.codex-zip-*' -ErrorAction SilentlyContinue) {
            if ($dir.Name -notmatch '^\.codex-zip-[0-9a-f]{32}$' -or ($dir.Attributes -band [IO.FileAttributes]::ReparsePoint)) { continue }
            # An active writer holds this file exclusively. Check again inside Remove-ZipStage.
            $file = Join-Path $dir.FullName 'active.lock'
            try {
                if ([IO.File]::GetAttributes($file) -band [IO.FileAttributes]::ReparsePoint) { continue }
                [IO.File]::Open($file,'Open','Write','None').Dispose()
            } catch { continue }
            Write-Host "Interrupted ZIP staging folder: $($dir.FullName)" -ForegroundColor Yellow
            if ((Read-Host 'Remove these temporary files? [y/N]') -eq 'Y') {
                try { Remove-ZipStage $dir.FullName }
                catch { Write-Warning $_.Exception.Message }
            }
        }
    }
}
