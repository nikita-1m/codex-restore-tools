$ErrorActionPreference='Stop'
. "$PSScriptRoot\..\scripts\backup\DirectZip.ps1"
foreach ($code in 39,112,53,64,67,1231,5) {
    $errorCode = -2147024896 + $code
    $cause = [IO.IOException]::new('Original storage error', $errorCode)
    $message=Get-BackupFailureMessage ([Exception]::new('wrapper',$cause))
    if ($message -notlike '*Original storage error') { throw 'Lost OS detail' }
    if ($code -eq 5) {
        if ($message -ne 'Original storage error') { throw 'Misclassified access failure' }
    } elseif ($code -in 39,112) {
        if ($message -notlike 'Disk full*') { throw "Missed full disk $code" }
    } elseif ($message -notlike 'Network share unavailable*') { throw "Missed share failure $code" }
}
function Get-BackupFreeSpace($path) { if ($path -eq '\\server\missing') { return }; 150 }
$local=Get-ZipSpaceWarnings ([IO.Path]::GetTempPath()) 100
if ($local -notmatch 'share this drive') { throw 'Overlooked two ZIPs on one drive' }
$remote=@(Get-ZipSpaceWarnings '\\server\missing' 200)
if ($remote.Count -ne 2 -or !($remote -match 'could not be checked') -or !($remote -match 'insufficient')) {
    throw 'Missing temporary or destination space warning'
}
