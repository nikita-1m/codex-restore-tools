param([string]$OriginalSid)
$ErrorActionPreference = 'Stop'

function Test-Administrator {
    $principal = [Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent())
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

$result = 0
try {
    $sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    if ($OriginalSid -and $OriginalSid -ne $sid) {
        throw 'Elevation switched Windows accounts. Stopped to avoid using the wrong Codex profile.'
    }
    if (!(Test-Administrator)) {
        if ($OriginalSid) { throw 'Windows did not grant administrator access.' }
        # Pass only the script path and originating SID. Never forward arbitrary command text.
        $arguments = '-NoProfile -ExecutionPolicy Bypass -File "{0}" -OriginalSid {1}' -f $PSCommandPath, $sid
        Start-Process -FilePath (Join-Path $PSHOME 'powershell.exe') -Verb RunAs -ArgumentList $arguments -WorkingDirectory $PSHOME -ErrorAction Stop
        # The elevated menu owns its console. Release the original CMD after UAC succeeds.
        exit 0
    }
    $env:CODEX_BACKUP_LAUNCHER = '1'
    & "$PSScriptRoot\Launcher.ps1"
} catch {
    $result = 1
    Write-Host ($_ | Out-String) -ForegroundColor Red
}
if ($result) { $null = Read-Host 'Press Enter to close' }
exit $result
