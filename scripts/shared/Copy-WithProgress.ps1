. "$PSScriptRoot/Operation-Cleanup.ps1"
function Disable-LauncherQuickEdit {
    if ($env:CODEX_BACKUP_LAUNCHER -ne '1' -or [Console]::IsInputRedirected) {
        return
    }

    try {
        if (!('CodexBackup.ConsoleInput' -as [type])) {
            Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;

namespace CodexBackup {
    public static class ConsoleInput {
        [DllImport("kernel32.dll")]
        public static extern IntPtr GetStdHandle(int standardHandle);

        [DllImport("kernel32.dll")]
        public static extern bool GetConsoleMode(IntPtr handle, out uint mode);

        [DllImport("kernel32.dll")]
        public static extern bool SetConsoleMode(IntPtr handle, uint mode);
    }
}
'@
        }
        $handle = [CodexBackup.ConsoleInput]::GetStdHandle(-10)
        [uint32]$mode = 0
        $quickEdit = 0x0040
        $extendedFlags = 0x0080
        if ([CodexBackup.ConsoleInput]::GetConsoleMode($handle, [ref]$mode) -and ($mode -band $quickEdit)) {
            $updatedMode = ($mode -bxor $quickEdit) -bor $extendedFlags
            if ([CodexBackup.ConsoleInput]::SetConsoleMode($handle, $updatedMode)) {
                return [pscustomobject]@{ Handle = $handle; Mode = ($mode -bor $extendedFlags) }
            }
        }
    } catch {
        Write-Verbose "Couldn't suspend QuickEdit for this console: $($_.Exception.Message)"
    }
}

function Write-CopyStatusLine {
    param(
        [string]$Status,
        [string]$Suffix,
        [switch]$Complete
    )

    $width = [Console]::WindowWidth - 1
    $available = [Math]::Max(0, $width - $Suffix.Length)
    if ($Status.Length -gt $available) {
        $Status = $Status.Substring(0, $available)
    }
    $line = ($Status + $Suffix).PadRight([Math]::Max(0, $width))
    [Console]::Write("`r$line")
    if ($Complete) {
        [Console]::WriteLine()
    }
}

function Write-BackupLog {
    param([string]$LogPath, [string]$Message)

    $line = '[{0:yyyy-MM-dd HH:mm:ss}] {1}' -f (Get-Date), $Message
    # Match Robocopy's /UNILOG+ encoding so the same file can be followed live.
    [IO.File]::AppendAllText($LogPath, $line + [Environment]::NewLine, [Text.Encoding]::Unicode)
}

function Invoke-RobocopyWithProgress {
    param(
        [string]$Source,
        [string]$Destination,
        [string]$Status,
        [switch]$Verify,
        [switch]$CodexHome,
        [string]$LogPath,
        [scriptblock]$OnTick
    )

    $options = @('/E', '/XJ', '/SL', '/R:1', '/W:1', '/COPY:DAT', '/DCOPY:DAT', '/NP')
    if ($LogPath) {
        Write-BackupLog -LogPath $LogPath -Message $Status
        $options += @('/V', '/FP', '/TS', '/BYTES', ('/UNILOG+:"{0}"' -f $LogPath))
    } else {
        $options += @('/NFL', '/NDL')
    }
    if ($CodexHome) {
        $staging = @(Get-MergeStagingDirectory $Source)
        if ($staging.Count) {
            $options += '/XD'
            foreach ($folder in $staging) { $options += ('"{0}"' -f $folder.FullName) }
        }
    }
    if ($Verify) {
        $options += '/L'
    }
    # Windows requires doubled trailing backslashes before the closing argument quote.
    $paths = foreach ($path in $Source, $Destination) {
        '"' + ($path -replace '(\\+)$', '$1$1') + '"'
    }
    $startInfo = New-Object System.Diagnostics.ProcessStartInfo
    $startInfo.FileName = (Get-Command robocopy.exe -CommandType Application).Source
    $startInfo.Arguments = ($paths + $options) -join ' '
    $startInfo.UseShellExecute = $false
    $startInfo.CreateNoWindow = $true
    $startInfo.RedirectStandardOutput = $true
    $startInfo.RedirectStandardError = $true
    $liveLine = !$OnTick -and $Host.Name -eq 'ConsoleHost' -and ![Console]::IsOutputRedirected -and [Console]::WindowWidth -gt 32
    $consoleMode = if ($liveLine -or $OnTick) { Disable-LauncherQuickEdit }
    $timer = [Diagnostics.Stopwatch]::StartNew()
    $process = $null
    $lineFinished = $false
    try {
        if ($liveLine) {
            Write-CopyStatusLine -Status $Status -Suffix '  00:00 elapsed.'
        } elseif (!$OnTick) {
            Write-Host "$Status..."
        }
        $process = [Diagnostics.Process]::Start($startInfo)
        $stdout = $process.StandardOutput.ReadToEndAsync()
        $stderr = $process.StandardError.ReadToEndAsync()
        $dots = 1
        if ($liveLine) {
            while (!$process.WaitForExit(1000)) {
                $dots = ($dots % 3) + 1
                $animation = ('.' * $dots).PadRight(3)
                $elapsed = $timer.Elapsed
                $time = '{0:00}:{1:00}' -f [Math]::Floor($elapsed.TotalMinutes), $elapsed.Seconds
                Write-CopyStatusLine -Status $Status -Suffix "  $time elapsed$animation"
            }
        } elseif ($OnTick) {
            while (!$process.WaitForExit(1000)) { & $OnTick }
        } else {
            $process.WaitForExit()
        }
        $exitCode = $process.ExitCode
        $output = $stdout.GetAwaiter().GetResult()
        $errors = $stderr.GetAwaiter().GetResult()
        $failed = $exitCode -ge 8 -or ($Verify -and $exitCode -ne 0)
        if ($LogPath) {
            if ($errors) { Write-BackupLog -LogPath $LogPath -Message $errors }
            if ($failed -and $output) { Write-BackupLog -LogPath $LogPath -Message $output }
            Write-BackupLog -LogPath $LogPath -Message "$Status finished in $($timer.Elapsed) with Robocopy code $exitCode."
        }
        $outcome = if ($failed) { "Failed (code $exitCode)" } else { 'Done.' }
        if ($liveLine) {
            $elapsed = $timer.Elapsed
            $time = '{0:00}:{1:00}' -f [Math]::Floor($elapsed.TotalMinutes), $elapsed.Seconds
            Write-CopyStatusLine -Status $Status -Suffix "  $time elapsed - $outcome" -Complete
        } elseif (!$OnTick) {
            Write-Host "  $outcome"
        }
        $lineFinished = $true
        if ($failed) {
            if ($OnTick) { Write-Host }
            Write-Host $output
            if ($errors) {
                Write-Host $errors
            }
        }
        return $exitCode
    } catch {
        if ($liveLine -and !$lineFinished) {
            [Console]::WriteLine()
        }
        throw
    } finally {
        try {
            if ($process) {
                if (!$process.HasExited) {
                    $process.Kill()
                }
                $process.Dispose()
            }
        } finally {
            if ($consoleMode) {
                [void][CodexBackup.ConsoleInput]::SetConsoleMode($consoleMode.Handle, $consoleMode.Mode)
            }
        }
    }
}
