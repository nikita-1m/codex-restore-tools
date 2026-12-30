$ErrorActionPreference='Stop'
. "$PSScriptRoot\..\..\scripts\backup\VMware-Backup.ps1"
. "$PSScriptRoot\..\..\scripts\projects\Project-Repair.ps1"
$work=New-BackupWorkspace
try {
    & (Get-ProjectNode) --no-warnings "$PSScriptRoot\Project-Fixture.cjs" $work "$PSScriptRoot\..\..\scripts\projects"
    if ($LASTEXITCODE) { throw 'Project fixture failed' }
} finally { Remove-BackupWorkspace $work }
