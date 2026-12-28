function Show-MenuHeader {
    param([string]$Title, $Color = 'Cyan')
    if (![Console]::IsOutputRedirected) { Clear-Host }
    Write-Host "Codex Backup and Restore $(Get-BackupToolVersion)" -ForegroundColor White
    Write-Host ('─' * 60)
    Write-Host $Title.PadLeft(30 + [int]($Title.Length / 2)) -ForegroundColor $Color
    Write-Host ('─' * 60)
    Write-Host
}

function Write-MenuItem {
    param($Key, $Text)
    Write-Host "  $Key   " -ForegroundColor Cyan -NoNewline
    Write-Host $Text
}

function Read-MenuKey {
    param([string]$Keys)
    # Keep the native prompt and echo out of the function's return value.
    Write-Host "Choose [$($Keys.ToCharArray() -join '/')]: " -NoNewline
    $null = choice.exe /c $Keys /n
    if ($LASTEXITCODE -lt 1 -or $LASTEXITCODE -gt $Keys.Length) { throw 'No valid choice received.' }
    $selected = [string]$Keys[$LASTEXITCODE - 1]
    Write-Host $selected
    return $selected
}

function Get-BackupEstimate {
    param($Sources)
    $dummy = Join-Path $env:TEMP ([guid]::NewGuid().ToString())
    $files = 0L
    $bytes = 0L
    foreach ($entry in $Sources.GetEnumerator()) {
        $options = @('/L','/E','/XJ','/SL','/R:0','/W:0','/BYTES','/NFL','/NDL','/NJH','/NP')
        if ($entry.Key -eq 'Codex-home') {
            $skip = @(Get-MergeStagingDirectory $entry.Value)
            if ($skip.Count) { $options += '/XD'; $options += $skip.FullName }
        }
        $summary = robocopy.exe $entry.Value $dummy @options
        if ($LASTEXITCODE -ge 8) { return }
        # /BYTES gives three numeric rows (folders, files, bytes) even with translated headings.
        $rows = @($summary -match '^\s*[^:]+:\s+(\d+\s+){5}\d+\s*$')
        if ($rows.Count -ne 3) { return }
        $files += [long](($rows[1] -split ':\s+')[1] -split '\s+')[0]
        $bytes += [long](($rows[2] -split ':\s+')[1] -split '\s+')[0]
    }
    [pscustomobject]@{Files=$files; Bytes=$bytes}
}

function Get-BackupFreeSpace {
    param($Path)
    try {
        # Query the destination itself, including UNC shares and mounted folders.
        if (!('CodexBackup.Storage' -as [type])) {
            Add-Type -Namespace CodexBackup -Name Storage -MemberDefinition @'
[System.Runtime.InteropServices.DllImport("kernel32.dll", CharSet=System.Runtime.InteropServices.CharSet.Unicode)]
public static extern bool GetDiskFreeSpaceEx(string path, out ulong free, System.IntPtr total, System.IntPtr unused);
'@
        }
        $free = [uint64]0
        if ([CodexBackup.Storage]::GetDiskFreeSpaceEx($Path.TrimEnd('\')+'\',[ref]$free,[IntPtr]::Zero,[IntPtr]::Zero)) { return $free }
    } catch { return }
}

function Show-BackupPreview {
    param($Sources, $Root, $BaseName)
    Show-MenuHeader 'BACKUP PREVIEW'
    Write-Host 'Estimating backup size...'
    $estimate = Get-BackupEstimate $Sources
    $label = ''
    $warning = ''
    while ($true) {
        $path = Get-BackupDestination $Root $BaseName $label
        $free = Get-BackupFreeSpace $Root
        Show-MenuHeader 'BACKUP PREVIEW'
        Write-Host 'Source folders' -ForegroundColor Cyan
        foreach ($source in $Sources.Values) { Write-Host "  $source" -ForegroundColor White }
        Write-Host
        Write-Host 'Destination' -ForegroundColor Cyan
        Write-Host "  $path" -ForegroundColor White
        Write-Host
        Write-Host 'Backup details' -ForegroundColor Cyan
        if ($estimate) {
            Write-Host ('  Total files             {0:N0}' -f $estimate.Files)
            Write-Host ('  Estimated backup size   {0:N2} GiB' -f ($estimate.Bytes / 1GB))
        } else { Write-Host '  File count and size unavailable' -ForegroundColor Yellow }
        if ($null -eq $free) {
            Write-Host '  Available disk space    Unknown' -ForegroundColor Yellow
        } elseif ($estimate -and $free -lt $estimate.Bytes) {
            Write-Host ('  Available disk space    {0:N2} GiB' -f ($free / 1GB)) -ForegroundColor Red
            Write-Host '  Estimated size exceeds available space.' -ForegroundColor Red
        } else {
            Write-Host ('  Available disk space    {0:N2} GiB' -f ($free / 1GB)) -ForegroundColor Green
        }
        Write-Host ('─' * 60)
        Write-MenuItem B 'Start backup'
        Write-MenuItem N 'Rename backup'
        Write-MenuItem M 'Return to main menu'
        if ($warning) { Write-Host $warning -ForegroundColor Yellow }
        $warning = ''
        switch (Read-MenuKey BNM) {
            B { return $path }
            M { return }
            N {
                Write-Host "Current name: $(Split-Path $path -Leaf)"
                $value = (Read-Host 'Custom name (Enter to cancel, - to reset)').Trim()
                if ($value -eq '-') { $label = '' }
                elseif ($value.Length -gt 48 -or $value -match '[<>:"/\\|?*\p{Cc}]|\.$') {
                    $warning = 'Use up to 48 characters. Avoid Windows-invalid characters and a trailing period.'
                } elseif ($value) { $label = $value }
            }
        }
    }
}

function Write-OperationElapsed {
    param([TimeSpan]$Elapsed)
    $time = '{0:00}:{1:00}:{2:00}' -f [Math]::Floor($Elapsed.TotalHours), $Elapsed.Minutes, $Elapsed.Seconds
    if ([Console]::IsOutputRedirected -or $Host.Name -ne 'ConsoleHost') {
        Write-Host "Elapsed time  $time"
    } else {
        Write-Host ([string][char]13 + "Elapsed time  $time") -NoNewline
    }
}

function Show-BackupStep {
    param($State, $Step, [string]$Title = 'BACKUP IN PROGRESS')
    Show-MenuHeader $Title
    Write-Host (Split-Path $State.Path -Leaf) -ForegroundColor White
    Write-Host
    Write-Host 'Progress' -ForegroundColor Cyan
    $index = if ($Step) { $State.Steps.IndexOf($Step) } else { $State.Steps.Count }
    for ($i = 0; $i -lt $State.Steps.Count; $i++) {
        $text = $State.Steps[$i]
        if ($i -lt $index) { Write-Host "  [✓] $text" -ForegroundColor Green }
        elseif ($i -eq $index) { Write-Host "  [>] $text" -ForegroundColor Yellow }
        else { Write-Host "  [ ] $text" -ForegroundColor DarkGray }
    }
    Write-Host
    if ($Step) { Write-Host 'Please do not close this window.' }
    Write-OperationElapsed $State.Timer.Elapsed
}

function Show-BackupResult {
    param($State, $Failure)
    if ($Failure) {
        Show-MenuHeader 'BACKUP FAILED' Red
        Write-Host $Failure -ForegroundColor Red
        Write-Host
        if ($Failure -match 'Robocopy|Verification reported') {
            Write-Host 'Check the log for affected paths. Check file locks and available space before retrying.' -ForegroundColor Yellow
        }
        if ($State.Log) {
            Write-Host "Log: $($State.Log)"
            Write-Host 'Retry creates a new backup. Check the log before removing incomplete files.' -ForegroundColor Yellow
        }
        Write-MenuItem R 'Retry from preview'
        $keys = 'R'
    } else {
        Show-MenuHeader 'BACKUP SUCCESSFUL' Green
        Write-Host 'BACKUP VERIFIED' -ForegroundColor Green
        Write-Host 'Destination' -ForegroundColor Cyan
        Write-Host "  $($State.Path)"
        Write-Host
        Write-Host 'Backup details' -ForegroundColor Cyan
        Write-Host ('  Source files        {0:N0}' -f $State.Files)
        Write-Host ('  Uncompressed data   {0:N2} GiB' -f ($State.Bytes / 1GB))
        Write-Host "  Elapsed time        $($State.Timer.Elapsed.ToString('hh\:mm\:ss'))"
        Write-Host ('─' * 60)
        Write-MenuItem O 'Open backup folder'
        $keys = 'O'
    }
    if ($State.Log -and (Test-Path -LiteralPath $State.Log)) {
        Write-MenuItem L 'Open backup log'
        $keys += 'L'
    }
    Write-MenuItem M 'Return to main menu'
    Write-MenuItem Q 'Quit'
    while ($true) {
        $key = Read-MenuKey ($keys + 'MQ')
        try {
            switch ($key) {
                O { Invoke-Item -LiteralPath $State.Path }
                L { Invoke-Item -LiteralPath $State.Log }
                default { return $key }
            }
        } catch { Write-Warning $_.Exception.Message }
    }
}
