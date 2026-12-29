[CmdletBinding()]
param(
    [string]$ReportPath = ""
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$repoRoot = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot ".."))
Push-Location $repoRoot
try {
    $global:LASTEXITCODE = 0
    $output = (& cargo test --locked --lib native::keyring::tests::os_keyring_roundtrip_when_backend_available -- --nocapture --test-threads=1 2>&1 | Out-String)
    $code = $LASTEXITCODE
} finally {
    Pop-Location
}
Write-Host $output
$report = if ([string]::IsNullOrWhiteSpace($ReportPath)) {
    Join-Path ([System.IO.Path]::GetTempPath()) "sigilnest-credential-report.txt"
} else {
    $ReportPath
}
$summaryLines = New-Object System.Collections.Generic.List[string]
$status = ""
if ($code -eq 0) {
    if ($output -match "KEYRING_SELFTEST_RESULT=passed") {
        $status = "PASS"
        $summaryLines.Add("PASS native-credential-manager: synthetic unique service namespace roundtrip and cleanup verified")
    } elseif ($output -match "KEYRING_SELFTEST_RESULT=skipped reason=([^\r\n]+)") {
        $status = "SKIP"
        $reason = $Matches[1].Trim()
        $summaryLines.Add("SKIP native-credential-manager: $reason")
    } elseif ($output -match "KEYRING_SELFTEST_RESULT=skipped") {
        $status = "SKIP"
        $summaryLines.Add("SKIP native-credential-manager: backend unavailable (see output for reason)")
    } else {
        $status = "FAIL"
        $summaryLines.Add("FAIL native-credential-manager: test passed without reporting a credential backend result")
    }
} else {
    $status = "FAIL"
    $summaryLines.Add("FAIL native-credential-manager: cargo test exited with $code")
}
$summaryLines.Add("credential summary: status=$status")
foreach ($line in $summaryLines) {
    Write-Host $line
}
$parent = Split-Path -Parent $report
if (-not [string]::IsNullOrWhiteSpace($parent)) { New-Item -ItemType Directory -Force -Path $parent | Out-Null }
[System.IO.File]::WriteAllLines($report, $summaryLines, (New-Object System.Text.UTF8Encoding($false)))
if ($status -eq "FAIL") { exit 1 }
