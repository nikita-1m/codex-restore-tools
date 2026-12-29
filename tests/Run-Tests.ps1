# Run each suite in a fresh Windows PowerShell process to isolate mocks and loaded types.
param([string]$Filter = '*')
$ErrorActionPreference = 'Stop'
$suites = @(Get-ChildItem -LiteralPath $PSScriptRoot -File -Recurse -Filter 'Test-*.ps1' |
    Where-Object BaseName -Like $Filter | Sort-Object FullName)
if (!$suites.Count) { throw "No test suites matched $Filter" }
$failed = @()
foreach ($suite in $suites) {
    $output = & powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $suite.FullName
    if ($LASTEXITCODE) {
        $output | Write-Host
        $failed += $suite.Name
        Write-Host "FAIL $($suite.Name)"
    } else { Write-Host "PASS $($suite.Name)" }
}
if ($failed.Count) { throw "Failed suites: $($failed -join ', ')" }
Write-Host "All $($suites.Count) suites passed."
