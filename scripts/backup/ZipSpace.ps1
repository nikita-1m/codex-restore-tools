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


function Get-ZipSpaceWarnings {
    param([string]$DestinationRoot,[long]$Bytes)
    $temp = [IO.Path]::GetTempPath()
    $localFree = Get-BackupFreeSpace $temp
    $destFree = Get-BackupFreeSpace $DestinationRoot
    # Budget for an incompressible archive. Both copies coexist during verification.
    if ($null -eq $localFree) { 'Temporary disk space could not be checked.' }
    elseif ($localFree -lt $Bytes) { 'Temporary disk space may be insufficient for the local ZIP.' }
    if ($null -eq $destFree) { 'Destination space could not be checked.' }
    elseif ($destFree -lt $Bytes) { 'The uncompressed size exceeds available destination space.' }
    elseif ([IO.Path]::GetPathRoot($temp) -eq [IO.Path]::GetPathRoot($DestinationRoot) -and $destFree -lt 2 * $Bytes) {
        'Space may be tight while the temporary and final ZIPs share this drive.'
    }
}
