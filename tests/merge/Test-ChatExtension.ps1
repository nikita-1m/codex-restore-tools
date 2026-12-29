$ErrorActionPreference='Stop'
. "$PSScriptRoot\Extension-Prototype.ps1"
. "$PSScriptRoot\..\..\scripts\backup\VMware-Backup.ps1"
$work = New-BackupWorkspace
try {
    $current = "$work\current.jsonl"
    $source = "$work\source.jsonl"
    $lf = [char]10
    $base = '{"type":"session_meta","ordinal":0}' + $lf
    $extended = $base + '{"type":"event_msg","ordinal":1}' + $lf
    [IO.File]::WriteAllText($current,$base)
    foreach ($invalid in $base, $extended.TrimEnd(), $extended.Replace('meta','other'), $extended.Replace(':1',':4'), ($base+'{'+$lf)) {
        [IO.File]::WriteAllText($source,$invalid)
        $rejected = $false
        try { Invoke-TestExtension $current $source {} } catch { $rejected = $true }
        if (!$rejected -or [IO.File]::ReadAllText($current) -cne $base) { throw 'Accepted unsafe history' }
    }
    [IO.File]::WriteAllText($source,$extended)
    try { Invoke-TestExtension $current $source { throw 'Injected failure' }; throw 'Missed failure' }
    catch { if ($_.Exception.Message -ne 'Injected failure') { throw } }
    if ([IO.File]::ReadAllText($current) -cne $base) { throw 'Rollback failed' }
    Invoke-TestExtension $current $source {
        if ([IO.File]::ReadAllText($current) -cne $extended) { throw 'Extension missing' }
    }
} finally { Remove-BackupWorkspace $work }
