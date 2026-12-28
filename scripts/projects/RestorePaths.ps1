function Invoke-RestorePathMigration {
    param([array]$Plan, [string]$Contents, [switch]$Apply)
    $homeItem = $Plan | Where-Object CodexHome
    $folder = if ($Apply) { $homeItem.Stage } else { $homeItem.Source }
    if (!(Test-Path -LiteralPath "$folder\state_5.sqlite" -PathType Leaf)) { return }
    $manifest = Join-Path $Contents 'SOURCE-PATHS.txt'
    if (!(Test-Path -LiteralPath $manifest -PathType Leaf)) {
        Write-Warning 'Legacy backup without source paths. Cannot automatically map chat locations.'
        return
    }
    $sources = @{}
    foreach ($line in Get-Content -LiteralPath $manifest -Encoding UTF8) {
        if ($line -match '^(.+?) -> (.+)$') { $sources.Add($Matches[1], $Matches[2]) }
    }
    $origin = $sources[$homeItem.Key]
    if (!$origin) { throw 'Missing Codex home in SOURCE-PATHS.txt.' }
    # Same-location restores should not open or checkpoint the copied databases.
    $changed = @($Plan | Where-Object {
        $sources.ContainsKey($_.Key) -and $sources[$_.Key].TrimEnd('\') -ne $_.Target.TrimEnd('\')
    })
    if (!$changed.Count) { return }
    if ($env:CODEX_SQLITE_HOME -and $env:CODEX_SQLITE_HOME.TrimEnd('\') -ne $homeItem.Target) {
        throw 'A separate CODEX_SQLITE_HOME is configured. The restored chat database would not be used.'
    }
    if (!('CodexRestore.Migration' -as [type])) {
        $code = [IO.File]::ReadAllText("$PSScriptRoot\RestorePaths.cs")
        Add-Type -TypeDefinition $code -ReferencedAssemblies System.Web.Extensions,System.Core
    }
    $migration = [CodexRestore.Migration]::new()
    foreach ($item in $Plan) {
        if (!$sources.ContainsKey($item.Key)) { continue }
        $physical = if ($Apply) { $item.Stage } else { $item.Source }
        $migration.Add($sources[$item.Key], $item.Target, $physical, $item.CodexHome)
    }

    # SQLite may update shared-memory files even during a read. Never open the source database.
    $scratch = $null
    try {
        $databaseFolder = $folder
        if (!$Apply) {
            $scratch = New-BackupWorkspace
            $databaseFolder = $scratch
        }
        foreach ($name in 'state_5.sqlite','.codex-global-state.sqlite') {
            foreach ($suffix in '','-wal','-shm','-journal') {
                $file = Join-Path $folder ($name + $suffix)
                if (!(Test-Path -LiteralPath $file)) { continue }
                $entry = Get-Item -LiteralPath $file -Force
                if ($entry.PSIsContainer -or ($entry.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
                    throw "Unexpected database link or folder: $file"
                }
                if (!$Apply -and $suffix -ne '-shm') {
                    [IO.File]::Copy($file, (Join-Path $scratch $entry.Name))
                }
            }
        }
        $migration.Run($databaseFolder, $Apply.IsPresent)
        $label = if ($Apply) { 'Updated staged paths' } else { 'Automatic path migration' }
        Write-Host "$label  $origin -> $($homeItem.Target)" -ForegroundColor Cyan
        Write-Host "  Chats $($migration.Chats)    Working folders $($migration.Directories)    Project roots $($migration.Projects)    Sidebar settings $($migration.Sidebar)"
        if ($migration.Missing.Count) {
            Write-Host "  Kept $($migration.Missing.Count) unavailable folder paths and their associations." -ForegroundColor Yellow
        }
        return $migration
    } catch {
        throw "Path migration failed before activation. $($_.Exception.GetBaseException().Message)"
    } finally {
        if ($scratch) { Remove-BackupWorkspace $scratch }
    }
}
