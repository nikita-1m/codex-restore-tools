function Resolve-MergeCodexCli {
    param([string]$Scratch)

    $cli = Get-Command codex.exe -CommandType Application -ErrorAction SilentlyContinue
    if ($cli) { return $cli.Source }

    $bin = Join-Path $env:LOCALAPPDATA 'OpenAI\Codex\bin'
    if (Test-Path -LiteralPath $bin -PathType Container) {
        $cli = Get-ChildItem -LiteralPath $bin -File -Filter 'codex.exe' -Recurse |
            Sort-Object LastWriteTime -Descending | Select-Object -First 1
        if ($cli) { return $cli.FullName }
    }

    # WindowsApps can allow reading the packaged CLI but deny launching it in place.
    if (Get-Command Get-AppxPackage -ErrorAction SilentlyContinue) {
        $package = Get-AppxPackage -Name OpenAI.Codex -ErrorAction SilentlyContinue |
            Sort-Object Version -Descending | Select-Object -First 1
        if ($package.InstallLocation) {
            $source = Join-Path $package.InstallLocation 'app\resources\codex.exe'
            if (Test-Path -LiteralPath $source -PathType Leaf) {
                $copy = Join-Path $Scratch 'codex.exe'
                [IO.File]::Copy($source, $copy)
                if ((Get-FileHash -LiteralPath $copy).Hash -ne (Get-FileHash -LiteralPath $source).Hash) {
                    throw 'Could not verify the temporary Codex CLI copy.'
                }
                Write-Host 'Using the CLI bundled with the installed Codex desktop app.'
                return $copy
            }
        }
    }
    throw 'Codex CLI unavailable for this Windows account. Install the Codex CLI or add its folder to PATH, then retry C.'
}


function Start-CodexChatIndex {
    param([string]$CodexRoot, [switch]$Isolated)

    $startInfo = New-Object System.Diagnostics.ProcessStartInfo
    $startInfo.FileName = $script:mergeCodexCli
    $startInfo.Arguments = 'app-server --listen stdio:// -c analytics.enabled=false'
    $startInfo.WorkingDirectory = $CodexRoot
    $startInfo.EnvironmentVariables['CODEX_HOME'] = $CodexRoot
    if ($Isolated) {
        $startInfo.EnvironmentVariables['CODEX_SQLITE_HOME'] = $CodexRoot
    }
    $startInfo.UseShellExecute = $false
    $startInfo.CreateNoWindow = $true
    $startInfo.RedirectStandardInput = $true
    $startInfo.RedirectStandardOutput = $true
    $startInfo.RedirectStandardError = $true
    $startInfo.StandardOutputEncoding = [Text.Encoding]::UTF8
    $startInfo.StandardErrorEncoding = [Text.Encoding]::UTF8

    $process = [Diagnostics.Process]::Start($startInfo)
    $index = [pscustomobject]@{
        Process = $process
        ErrorOutput = $process.StandardError.ReadToEndAsync()
        RequestId = 0
    }
    try {
        $null = Invoke-CodexIndexRequest $index 'initialize' @{
            capabilities = @{ experimentalApi = $true }
            clientInfo = @{ name = 'codex_backup_merge'; version = '1.0' }
        }
        $index.Process.StandardInput.WriteLine('{"method":"initialized"}')
        return $index
    } catch {
        Stop-CodexChatIndex $index
        throw
    }
}

function Stop-CodexChatIndex {
    param($Index)

    try {
        $Index.Process.StandardInput.Close()
        if (!$Index.Process.WaitForExit(10000)) {
            $Index.Process.Kill()
            $Index.Process.WaitForExit()
        }
    } finally {
        $Index.Process.Dispose()
    }
}

function Invoke-CodexIndexRequest {
    param($Index, [string]$Method, [hashtable]$Parameters)

    $Index.RequestId++
    $message = @{ id = $Index.RequestId; method = $Method; params = $Parameters }
    # Windows PowerShell can encode stdin using a legacy console code page.
    # JSON escapes preserve Unicode titles (including surrogate pairs) over that pipe.
    $json = $message | ConvertTo-Json -Compress -Depth 8
    $json = [regex]::Replace($json, '[^\x00-\x7F]', { param($m) '\u{0:x4}' -f [int][char]$m.Value })
    $Index.Process.StandardInput.WriteLine($json)
    $timer = [Diagnostics.Stopwatch]::StartNew()
    do {
        $line = $Index.Process.StandardOutput.ReadLineAsync()
        $remaining = [Math]::Max(0, 60000 - $timer.ElapsedMilliseconds)
        if (!$line.Wait([int]$remaining)) {
            throw "Codex timed out during $Method."
        }
        $value = $line.GetAwaiter().GetResult()
        if ($null -eq $value) {
            throw "Codex closed its connection during $Method."
        }
        $response = $value | ConvertFrom-Json
    } until ($response.id -eq $Index.RequestId)

    if ($response.error) {
        throw "Codex $Method failed. $($response.error.message)"
    }
    return $response.result
}

function Get-IndexedCodexChats {
    param($Index, [string[]]$ChatIds, $Changes = @())

    $sourceKinds = @('cli', 'vscode', 'exec', 'appServer', 'subAgent', 'subAgentReview',
        'subAgentCompact', 'subAgentThreadSpawn', 'subAgentOther', 'unknown')
    $indexed = @{}
    for ($offset = 0; $offset -lt $ChatIds.Count; $offset += 100) {
        $batch = @($ChatIds | Select-Object -Skip $offset -First 100)
        foreach ($archived in $false, $true) {
            $result = Invoke-CodexIndexRequest $Index 'thread/list' @{
                useStateDbOnly = $true
                includedThreadIds = $batch
                sourceKinds = $sourceKinds
                archived = $archived
                modelProviders = @()
                limit = 100
            }
            foreach ($chat in $result.data) {
                if ($chat.id -notin $batch) {
                    throw 'This Codex build did not honor the chat ID filter. Update the desktop app and retry.'
                }
                $indexed[$chat.id] = $archived
            }
        }
    }
    # Attached side chats and spawned agents have different parent filters.
    foreach ($field in 'ParentId', 'SpawnParentId') {
        $groups = $Changes | Where-Object -Property $field | Group-Object -Property $field
        foreach ($group in $groups) {
            foreach ($archived in $false, $true) {
                $params = @{ useStateDbOnly = $true; archived = $archived; modelProviders = @(); limit = 100 }
                if ($field -eq 'ParentId') {
                    $params.attachedToThreadId = $group.Name
                } else {
                    $params.parentThreadId = $group.Name
                    $params.sourceKinds = $sourceKinds
                }
                $seen = @{}
                do {
                    $result = Invoke-CodexIndexRequest $Index 'thread/list' $params
                    foreach ($chat in $result.data) {
                        if ($field -eq 'ParentId' -and $chat.attachedToThreadId -ne $group.Name) {
                            throw 'Codex returned an unrelated side chat.'
                        }
                        if ($chat.id -in $group.Group.Id) { $indexed[$chat.id] = $archived }
                    }
                    $params.cursor = $result.nextCursor
                    if ($params.cursor) {
                        if ($seen[$params.cursor]) { throw 'Codex repeated a thread list cursor.' }
                        $seen[$params.cursor] = $true
                    }
                } while ($params.cursor)
            }
        }
    }
    return $indexed
}
