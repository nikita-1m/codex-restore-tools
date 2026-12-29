$timestampedName = '^(?<stamp>\d{8}-(?:\d{9}(?=-Codex-)|\d{4}))-.+$'

function Get-BackupDestination {
    param($Root, $BaseName, [string]$Label)
    $name = $BaseName
    if ($Label) { $name += "-$Label" }
    $path = Join-Path $Root $name
    for ($n = 2; Test-Path -LiteralPath $path; $n++) {
        $path = Join-Path $Root "$name-$n"
    }
    return $path
}

function Get-BackupStart {
    param($Folder)
    $date = [datetime]::MinValue
    if ($Folder.Name -match $timestampedName) {
        $stamp = $Matches.stamp
        $format = if ($stamp.Length -eq 13) { 'yyyyMMdd-HHmm' } else { 'yyyyMMdd-HHmmssfff' }
        if ([datetime]::TryParseExact($stamp, $format, [Globalization.CultureInfo]::InvariantCulture,
            [Globalization.DateTimeStyles]::None, [ref]$date)) {
            if ($stamp.Length -eq 13) {
                $marker = Join-Path $Folder.FullName 'VERIFIED.txt'
                if (Test-Path -LiteralPath $marker -PathType Leaf) {
                    $line = Get-Content -LiteralPath $marker -TotalCount 4 | Select-Object -Index 3
                    if ($line -match '^Started: (.+)$' -and [datetime]::TryParseExact($Matches[1], 'o',
                        [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::None, [ref]$date)) {
                        return $date
                    }
                }
            }
            return $date
        }
    }
    return [datetime]::MinValue
}

function Get-BackupToolVersion {
    # A missing version label must never prevent recovery from an older checkout.
    $scriptsRoot = Split-Path $PSScriptRoot -Parent
    $file = Join-Path (Split-Path $scriptsRoot -Parent) 'VERSION'
    try {
        $number = [IO.File]::ReadAllText($file).Trim()
        if ($number -match '^[0-9]+\.[0-9]+\.[0-9]+$') { return "v$number" }
    } catch {
        # Standalone script copies may omit VERSION.
    }
    return 'unknown'
}

function Get-CodexBackupDate {
    param($Folder)

    $date = Get-BackupStart $Folder
    if ($date -ne [datetime]::MinValue) {
        return ('Backup started {0:yyyy-MM-dd HH:mm:ss} (local time on source PC)' -f $date)
    }
    $marker = Join-Path $Folder.FullName 'VERIFIED.txt'
    if (Test-Path -LiteralPath $marker -PathType Leaf) {
        return ('Start time unavailable. Verified {0:yyyy-MM-dd HH:mm:ss} (local time)' -f (Get-Item -LiteralPath $marker).LastWriteTime)
    }
    return ('Backup date unavailable. Folder last modified {0:yyyy-MM-dd HH:mm:ss} (local time)' -f $Folder.LastWriteTime)
}

function Get-BackupHomeFolder {
    param([string]$Folder)

    if (Test-Path -LiteralPath (Join-Path $Folder 'Backup.zip') -PathType Leaf) {
        return 'Codex-home'
    }
    $names = @('Codex-home')
    $profiles = @(Get-ChildItem -LiteralPath $Folder -Directory -Filter 'C-Users-*' |
        Where-Object { Test-Path -LiteralPath (Join-Path $_.FullName '.codex') -PathType Container })
    if ($profiles.Count -gt 1) { throw "Ambiguous legacy profiles in $Folder" }
    if ($profiles.Count) { $names += "$($profiles[0].Name)\.codex" }
    foreach ($name in $names) {
        if ((Test-Path -LiteralPath (Join-Path $Folder "$name\sessions") -PathType Container) -or
            (Test-Path -LiteralPath (Join-Path $Folder "$name\archived_sessions") -PathType Container)) {
            return $name
        }
    }
}

function Test-ManualBackup {
    param($Folder, [string]$HomeFolder)

    return $HomeFolder -like 'C-Users-*\.codex' -and $Folder.Name -notmatch $timestampedName -and
        !(Test-Path -LiteralPath (Join-Path $Folder.FullName 'SOURCE-PATHS.txt') -PathType Leaf)
}

function Get-AvailableBackups {
    param([string]$Root)

    $rootFolder = Get-Item -LiteralPath $Root
    $folders = @(Get-ChildItem -LiteralPath $rootFolder.FullName -Directory | Sort-Object Name -Descending) + $rootFolder
    $backups = @(foreach ($folder in $folders) {
        $homeFolder = Get-BackupHomeFolder -Folder $folder.FullName
        if (!$homeFolder) {
            continue
        }
        if (Test-Path -LiteralPath (Join-Path $folder.FullName 'VERIFIED.txt') -PathType Leaf) {
            [pscustomobject]@{ Path = $folder.FullName; Verified = $true; Date = (Get-CodexBackupDate $folder) }
        } elseif (Test-ManualBackup -Folder $folder -HomeFolder $homeFolder) {
            [pscustomobject]@{ Path = $folder.FullName; Verified = $false; Date = (Get-CodexBackupDate $folder) }
        }
    })
    return $backups
}

function Select-CodexBackup {
    param([string]$Root)
    $backups = @(Get-AvailableBackups $Root)
    if (!$backups.Count) {
        Write-Host "No eligible backups found in $Root."
        return
    }

    $backups = @($backups | Sort-Object -Property @{Expression={
        $folder = Get-Item -LiteralPath $_.Path
        $start = Get-BackupStart $folder
        if ($start -ne [datetime]::MinValue) { $start }
        elseif ($_.Verified) { (Get-Item -LiteralPath (Join-Path $_.Path 'VERIFIED.txt')).LastWriteTime }
        else { $folder.LastWriteTime }
    }}, Path -Descending)
    Write-Host 'Available backups'
    for ($index = 0; $index -lt $backups.Count; $index++) {
        $backup = $backups[$index]
        $latest = if ($index -eq 0) { ' (latest)' } else { '' }
        $status = if (!$backup.Verified) { ' [manual, unverified]' } else { '' }
        Write-Host ('  {0}. {1}{2}{3}' -f ($index + 1), (Split-Path $backup.Path -Leaf), $latest, $status)
    }
    while ($true) {
        $answer = Read-Host 'Enter a backup number, or press Enter to cancel'
        if ([string]::IsNullOrWhiteSpace($answer)) {
            return
        }
        $number = 0
        if ([int]::TryParse($answer, [ref]$number) -and $number -ge 1 -and $number -le $backups.Count) {
            return $backups[$number - 1].Path
        }
        Write-Host "Choose a number from 1 to $($backups.Count)."
    }
}

function Get-RestorableBackup {
    param([string]$Path)

    $backup = Get-Item -LiteralPath $Path
    if (!$backup.PSIsContainer) {
        throw "Backup path must be a folder: $Path"
    }

    $homeFolder = Get-BackupHomeFolder -Folder $backup.FullName
    if (!$homeFolder) {
        throw "Backup is missing the sessions directory: $($backup.FullName)"
    }
    if (!(Test-Path -LiteralPath (Join-Path $backup.FullName 'VERIFIED.txt') -PathType Leaf)) {
        if (!(Test-ManualBackup -Folder $backup -HomeFolder $homeFolder)) {
            throw 'This backup has no VERIFIED.txt marker. Choose a completed backup.'
        }
        Write-Warning 'This is a manual backup without a verification marker. It may predate more recent chats.'
    }
    $origin = $null
    if ($backup.Name -match '^\d{8}-\d{9}-Codex-(.+)$') {
        $origin = $Matches[1]
    } elseif ($backup.Name -match $timestampedName) {
        # Computer names and labels can both contain hyphens.
        $line = Get-Content -LiteralPath (Join-Path $backup.FullName 'VERIFIED.txt') -TotalCount 3 | Select-Object -Index 2
        if ($line -match '^Computer: ([\w.-]+)$') { $origin = $Matches[1] }
    }
    if ($origin) {
        Write-Host "Source computer: $origin"
        if ($origin -ne $env:COMPUTERNAME) {
            Write-Warning 'Different source computer. Check project locations and sign in again if prompted.'
        }
    }
    $packed = Test-Path -LiteralPath (Join-Path $backup.FullName 'Backup.zip') -PathType Leaf
    if ($packed -and !(Test-Path -LiteralPath (Join-Path $backup.FullName 'SHA256.txt') -PathType Leaf)) {
        throw 'Missing SHA256.txt for packed backup.'
    }
    return [pscustomobject]@{ Folder = $backup; HomeFolder = $homeFolder; Packed = $packed; Origin = $origin }
}
