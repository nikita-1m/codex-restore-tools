# Run with Windows PowerShell 5.1. Only touch disposable, redirected paths.
$ErrorActionPreference = 'Stop'
$repo = Split-Path $PSScriptRoot -Parent
. "$repo/scripts/backup/Backup-Catalog.ps1"
. "$repo/scripts/backup/DirectZip.ps1"
. "$repo/scripts/shared/Copy-WithProgress.ps1"
$work = New-BackupWorkspace
$oldTemp = $env:TEMP
$oldTmp = $env:TMP
try {
    $env:TEMP = $env:TMP = $work
    $root = [IO.Directory]::CreateDirectory("$work\backups").FullName
    $data = [IO.Directory]::CreateDirectory("$work\home\sessions").FullName
    $null = [IO.Directory]::CreateDirectory("$work\project\empty")
    $file = "$data\test.txt"
    'original' | Set-Content -LiteralPath $file
    $sources = [ordered]@{'Codex-home'="$work\home";'Additional-projects\1'="$work\project"}
    $dest = "$root\20261227-1530-PC-name"
    function Test-Write {
        param($Target)
        Write-DirectBackup -Sources $sources -Destination $Target -Started (Get-Date)
    }
    function Assert-BackupAppsClosed {}
    Test-Write $dest
    Test-BackupInventory $dest
    $restore = New-BackupWorkspace
    $out = Expand-VMwareBackup $dest $restore
    if ((Get-Content "$out\Codex-home\sessions\test.txt") -ne 'original' -or
        !(Test-Path "$out\Additional-projects\1\empty" -PathType Container)) {throw 'Round trip failed'}
    # Match the plugin cache layout. The real version is archived once, never via latest.
    $plugin = [IO.Directory]::CreateDirectory("$work\home\plugins\chrome\26.12").FullName
    'plugin data' | Set-Content "$plugin\file.txt"
    $link = "$work\home\plugins\chrome\latest"
    $outside = "$work\home\outside"
    $external = [IO.Directory]::CreateDirectory("$work\external").FullName
    'outside' | Set-Content "$external\excluded.txt"
    try {
        $null = New-Item -ItemType Junction -Path $link -Target $plugin
        $null = New-Item -ItemType Junction -Path $outside -Target $external
        $log = "$work\links.log"
        Write-DirectBackup -Sources $sources -Destination "$root\links" -Started (Get-Date) -LogPath $log
        $skips = @(Get-Content -LiteralPath $log -Encoding Unicode | Where-Object { $_ -like '*Skipped directory junction:*' })
        if ($skips.Count -ne 2 -or !($skips -like "*$link") -or !($skips -like "*$outside")) {throw 'Unexpected junction log'}
        $unpacked = Expand-VMwareBackup "$root\links" (New-BackupWorkspace)
        if ((Get-Content "$unpacked\Codex-home\plugins\chrome\26.12\file.txt") -ne 'plugin data' -or
            (Test-Path "$unpacked\Codex-home\plugins\chrome\latest") -or
            (Test-Path "$unpacked\Codex-home\outside")) {throw 'Junction handling failed'}
        $linkedRoot = [Collections.Generic.Dictionary[string,string]]::new()
        $linkedRoot.Add('Codex-home',$link)
        try { $null = [CodexBackup.DirectZip]::new($linkedRoot); throw 'Skipped entire source root' }
        catch {
            $message = Get-BackupFailureMessage $_.Exception
            if ($message -ne "Cannot back up a linked file or directory: $link") { throw "Unexpected error: $message" }
        }
        if ((Format-BackupPath '\\?\UNC\host\share\file') -ne '\\host\share\file') {throw 'Bad UNC error path'}
    } finally {
        foreach ($aliasPath in $link,$outside) {
            if ([IO.Directory]::Exists($aliasPath)) { [IO.Directory]::Delete($aliasPath) }
        }
    }
    $before = (Get-FileHash "$dest\Backup.zip").Hash
    try { Test-Write $dest; throw 'Overwrite allowed' }
    catch { if ($_.Exception.GetBaseException() -isnot [IO.IOException]) {throw} }
    if ($before -ne (Get-FileHash "$dest\Backup.zip").Hash) {throw 'Replaced archive'}

    $map = [Collections.Generic.Dictionary[string,string]]::new()
    $map.Add('Codex-home',"$work\home")
    $plan = [CodexBackup.DirectZip]::new($map)
    'changed length' | Set-Content -LiteralPath $file
    try { $plan.CheckSources(); throw 'Missed edit' } catch { if ($_ -notmatch 'Source changed') {throw} }
    $plan = [CodexBackup.DirectZip]::new($map)
    'late' | Set-Content "$data\late.txt"
    try { $plan.CheckSources(); throw 'Missed addition' } catch { if ($_ -notmatch 'count changed') {throw} }
    $plan = [CodexBackup.DirectZip]::new($map)
    Remove-Item -LiteralPath "$data\late.txt"
    try { $plan.CheckSources(); throw 'Missed deletion' } catch { if ($_ -notmatch 'count changed') {throw} }

    function Get-BackupFreeSpace { return 1 }
    try { Test-Write "$root\low"; throw 'Missed space check' }
    catch { if ($_ -notmatch 'Not enough free space') {throw} }
    if (Test-Path "$root\low") {throw 'Incomplete publication'}
    function Get-BackupFreeSpace { return 1GB }
    function Assert-BackupAppsClosed {throw 'Reopened'}
    try { Test-Write "$root\busy"; throw 'Missed open app' }
    catch { if ($_ -notmatch 'Reopened') {throw} }
    if ((Test-Path "$root\busy") -or (Get-ChildItem $root,$work -Filter '.codex-zip-*' -Force)) {
        throw 'Left incomplete backup or staging directory'
    }
    $stage = New-ZipStage $root
    function Read-Host { 'Y' }
    Request-ZipCleanup $root $work
    if (!(Test-Path $stage.Path)) {throw 'Removed active staging'}
    $stage.Lock.Dispose()
    function Read-Host { 'N' }
    Request-ZipCleanup $root $work
    if (!(Test-Path $stage.Path)) {throw 'Ignored cleanup cancellation'}
    function Read-Host { 'Y' }
    Request-ZipCleanup $root $work
    if (Test-Path $stage.Path) {throw 'Failed stale cleanup'}
    'Direct ZIP tests passed'
} finally {
    $env:TEMP = $oldTemp
    $env:TMP = $oldTmp
    Remove-BackupWorkspace $work
}
