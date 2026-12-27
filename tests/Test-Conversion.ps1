$ErrorActionPreference = 'Stop'
$repo = Split-Path $PSScriptRoot -Parent
. "$repo/scripts/backup/Backup-Catalog.ps1"
. "$repo/scripts/backup/VMware-Backup.ps1"
$work = New-BackupWorkspace
try {
    function Read-Host { $answers.Dequeue() }
    foreach ($mode in 'keep','install','remove','damaged') {
        $name = '20261227-1530-TEST-' + $mode
        $path = Join-Path $work $name
        $data = [IO.Directory]::CreateDirectory("$path\Codex-home\sessions").FullName
        'sample' | Set-Content "$data\demo.txt"
        (Get-Item "$data\demo.txt").IsReadOnly = $true
        'Codex-home -> C:\Sample' | Set-Content "$path\SOURCE-PATHS.txt"
        'v0.4.0' | Set-Content "$path\TOOL-VERSION.txt"
        Get-BackupInventory $path | Set-Content "$path\SHA256.txt" -Encoding UTF8
        'BACKUP VERIFIED','SHA256 required','Computer: TEST','Started: 2026-12-27T15:30:00.0000000' |
            Set-Content "$path\VERIFIED.txt" -Encoding UTF8
        $marker = (Get-FileHash "$path\VERIFIED.txt").Hash
        $answers = [Collections.Queue]::new()
        if ($mode -eq 'keep') { $answers.Enqueue('') }
        elseif ($mode -eq 'damaged') {
            'unexpected' | Set-Content "$data\bad.txt"
            try { & "$repo/scripts/Convert-FolderBackup.ps1" $path; throw 'Bad backup accepted' }
            catch { if ($_ -notmatch 'inventory mismatch') { throw } }
            if (Test-Path "$work\converted\$name") { throw 'Published damaged backup' }
            continue
        } else {
            $answers.Enqueue('INSTALL')
            if ($mode -eq 'remove') { $answers.Enqueue('DELETE ORIGINAL') } else { $answers.Enqueue('') }
        }
        & "$repo/scripts/Convert-FolderBackup.ps1" $path
        $zip = if ($mode -eq 'keep') { "$work\converted\$name" } else { $path }
        if (!(Test-Path "$zip\Backup.zip") -or $marker -ne (Get-FileHash "$zip\VERIFIED.txt").Hash) { throw 'Conversion failed' }
        Test-BackupInventory $zip
        if ($mode -eq 'keep' -and !(Test-Path "$path\Codex-home")) {throw 'Moved original'}
        if ((Test-Path "$work\originals\$name") -ne ($mode -eq 'install')) {throw 'Original handling failed'}
    }
    'Conversion tests passed'
} finally { Remove-BackupWorkspace $work }
