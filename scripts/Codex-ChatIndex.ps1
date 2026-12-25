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
    $Index.Process.StandardInput.WriteLine(($message | ConvertTo-Json -Compress -Depth 8))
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
    param($Index, [string[]]$ChatIds)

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
    return $indexed
}
