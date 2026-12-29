[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$Binary,
    [Parameter(Mandatory = $true)][int[]]$Majors,
    [switch]$Repair,
    [string]$ReportPath = ""
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$exe = [System.IO.Path]::GetFullPath($Binary)
if (-not (Test-Path -LiteralPath $exe -PathType Leaf)) {
    throw "SigilNest binary not found: $exe"
}
$work = Join-Path ([System.IO.Path]::GetTempPath()) ("sigilnest-java-" + [guid]::NewGuid().ToString("N"))
$dataDir = Join-Path $work "data"
$unrelatedCwd = Join-Path $work "unrelated cwd"
New-Item -ItemType Directory -Force -Path $dataDir, $unrelatedCwd | Out-Null
$lines = New-Object System.Collections.Generic.List[string]
$passed = 0
$failed = 0
$skipped = 0
$originalDataDir = $env:SIGILNEST_DATA_DIR
$originalLegacyDataDir = $env:GLYPH_DATA_DIR
$originalRuneDir = $env:SIGILNEST_RUNE_DIR
$originalLegacyRuneDir = $env:GLYPH_RUNE_DIR
$originalKeyring = $env:SIGILNEST_KEYRING_TEST_DIR

function Add-Result([string]$status, [string]$name, [string]$detail = "") {
    $line = if ($detail) { "$status $name`: $detail" } else { "$status $name" }
    $script:lines.Add($line)
    Write-Host $line
    switch ($status) {
        "PASS" { $script:passed += 1 }
        "FAIL" { $script:failed += 1 }
        "SKIP" { $script:skipped += 1 }
    }
}

function Invoke-SigilNest([string[]]$arguments, [int]$expectedExit = 0, [string]$description = "sigilnest") {
    $global:LASTEXITCODE = 0
    $output = (& $exe @arguments 2>&1 | Out-String)
    $code = $LASTEXITCODE
    if ($code -ne $expectedExit) { throw "$description exited with $code (expected $expectedExit): $output" }
    return $output
}

function Get-SystemJavaSnapshot {
    $snapshot = @()
    if (-not [string]::IsNullOrWhiteSpace($env:JAVA_HOME)) {
        $candidate = Join-Path $env:JAVA_HOME "bin\java.exe"
        if (Test-Path -LiteralPath $candidate -PathType Leaf) {
            $snapshot += "JAVA_HOME:${candidate}:$((Get-FileHash -LiteralPath $candidate -Algorithm SHA256).Hash.ToLowerInvariant())"
        }
    }
    $pathJava = Get-Command java.exe -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($null -ne $pathJava -and $pathJava.Source) {
        if (Test-Path -LiteralPath $pathJava.Source -PathType Leaf) {
            $snapshot += "PATH:$($pathJava.Source):$((Get-FileHash -LiteralPath $pathJava.Source -Algorithm SHA256).Hash.ToLowerInvariant())"
        }
    }
    return @($snapshot | Sort-Object)
}

try {
    foreach ($name in @("SIGILNEST_DATA_DIR", "GLYPH_DATA_DIR", "SIGILNEST_RUNE_DIR", "GLYPH_RUNE_DIR", "SIGILNEST_KEYRING_TEST_DIR", "GLYPH_KEYRING_TEST_DIR")) {
        Remove-Item "Env:$name" -ErrorAction SilentlyContinue
    }
    Push-Location $unrelatedCwd
    try {
        $beforeSystem = Get-SystemJavaSnapshot
        $javaMajorRoot = Join-Path $dataDir "java"

        foreach ($major in $Majors) {
            $prefix = "java-$major"
            try {
                $installOut = Invoke-SigilNest @("--data-dir", $dataDir, "java", "install", "$major") 0 "java install $major"
                $installedExe = Join-Path $javaMajorRoot ("$major\bin\java.exe")
                $markerPath = Join-Path $javaMajorRoot ("$major\.sigilnest-java.json")
                if (-not (Test-Path -LiteralPath $installedExe -PathType Leaf)) { throw "managed java.exe missing after install" }
                if (-not (Test-Path -LiteralPath $markerPath -PathType Leaf)) { throw "managed Java marker missing after install" }
                $marker = Get-Content -LiteralPath $markerPath -Raw | ConvertFrom-Json
                if ([int]$marker.major -ne $major) { throw "marker major mismatch" }
                if ([string]::IsNullOrWhiteSpace([string]$marker.archive_sha256) -or [string]::IsNullOrWhiteSpace([string]$marker.executable_sha256)) {
                    throw "marker checksums missing"
                }
                if ([string]::IsNullOrWhiteSpace([string]$marker.os) -or [string]::IsNullOrWhiteSpace([string]$marker.arch)) {
                    throw "marker os/arch missing"
                }
                if ($marker.os -ne "windows") { throw "marker os is not windows: $($marker.os)" }
                $processOut = Invoke-SigilNest @("--data-dir", $dataDir, "process-test", "--java", $installedExe) 0 "process-test Java $major"
                if ($processOut -notmatch "Java process exited with code 0") { throw "java -version did not exit 0: $processOut" }
                $listOut = Invoke-SigilNest @("--data-dir", $dataDir, "java") 0 "java list after install $major"
                if ($listOut -notmatch ("Java " + $major) -or $listOut -notmatch "\[managed\]") {
                    throw "installed runtime not listed as managed: $listOut"
                }
                Add-Result "PASS" "$prefix-install-and-execute" "managed runtime verified, size/SHA-256 validated by installer, java -version exited 0"

                if ($Repair -and $major -eq $Majors[0]) {
                    $releasePath = Join-Path $javaMajorRoot ("$major\release")
                    if (-not (Test-Path -LiteralPath $releasePath -PathType Leaf)) { throw "release file missing before corruption test" }
                    Add-Content -LiteralPath $releasePath -Value "# corruption sentinel" -Encoding utf8
                    $corruptList = Invoke-SigilNest @("--data-dir", $dataDir, "java") 0 "java list after corruption"
                    if ($corruptList -notmatch "needs repair") { throw "corruption not detected in java list: $corruptList" }
                    $repairOut = Invoke-SigilNest @("--data-dir", $dataDir, "java", "repair", "$major") 0 "java repair $major"
                    $repairedList = Invoke-SigilNest @("--data-dir", $dataDir, "java") 0 "java list after repair"
                    if ($repairedList -match "\[managed, needs repair\]") { throw "runtime still needs repair after repair: $repairedList" }
                    $processOutAfterRepair = Invoke-SigilNest @("--data-dir", $dataDir, "process-test", "--java", $installedExe) 0 "process-test after repair"
                    if ($processOutAfterRepair -notmatch "Java process exited with code 0") { throw "repaired runtime did not execute" }
                    Add-Result "PASS" "$prefix-corruption-detection-and-repair"
                }

                $removeOut = Invoke-SigilNest @("--data-dir", $dataDir, "java", "remove", "$major") 0 "java remove $major"
                if (Test-Path -LiteralPath (Join-Path $javaMajorRoot "$major")) { throw "managed runtime directory remained after remove" }
                $listAfterRemove = Invoke-SigilNest @("--data-dir", $dataDir, "java") 0 "java list after remove"
                if ($listAfterRemove -match ("\[managed\].*Java " + $major) -or $listAfterRemove -match ("Java " + $major + ".*\[managed\]")) {
                    throw "removed runtime still listed as managed"
                }
                Add-Result "PASS" "$prefix-remove" "managed runtime removed and no longer listed as managed"
            } catch {
                $message = $_.Exception.Message
                if ($message -match "no Adoptium Temurin JDK is available") {
                    Add-Result "SKIP" "$prefix-install" $message
                } else {
                    Add-Result "FAIL" "$prefix" $message
                }
            }
        }

        $afterSystem = Get-SystemJavaSnapshot
        if (($beforeSystem -join "`n") -ne ($afterSystem -join "`n")) {
            throw "unrelated system Java installation changed during managed Java operations"
        }
        Add-Result "PASS" "unrelated-system-java-unchanged"
    } finally {
        Pop-Location
    }
} catch {
    Add-Result "FAIL" "windows-java-integration" $_.Exception.Message
} finally {
    if ($null -ne $originalDataDir) { $env:SIGILNEST_DATA_DIR = $originalDataDir } else { Remove-Item Env:SIGILNEST_DATA_DIR -ErrorAction SilentlyContinue }
    if ($null -ne $originalLegacyDataDir) { $env:GLYPH_DATA_DIR = $originalLegacyDataDir } else { Remove-Item Env:GLYPH_DATA_DIR -ErrorAction SilentlyContinue }
    if ($null -ne $originalRuneDir) { $env:SIGILNEST_RUNE_DIR = $originalRuneDir } else { Remove-Item Env:SIGILNEST_RUNE_DIR -ErrorAction SilentlyContinue }
    if ($null -ne $originalLegacyRuneDir) { $env:GLYPH_RUNE_DIR = $originalLegacyRuneDir } else { Remove-Item Env:GLYPH_RUNE_DIR -ErrorAction SilentlyContinue }
    if ($null -ne $originalKeyring) { $env:SIGILNEST_KEYRING_TEST_DIR = $originalKeyring } else { Remove-Item Env:SIGILNEST_KEYRING_TEST_DIR -ErrorAction SilentlyContinue }
    if (Test-Path -LiteralPath $work) {
        Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
    }
    $summary = "windows java summary: PASS=$passed FAIL=$failed SKIP=$skipped"
    $lines.Add($summary)
    Write-Host $summary
    $report = if ([string]::IsNullOrWhiteSpace($ReportPath)) {
        Join-Path ([System.IO.Path]::GetTempPath()) "sigilnest-windows-java-report.txt"
    } else {
        $ReportPath
    }
    $parent = Split-Path -Parent $report
    if (-not [string]::IsNullOrWhiteSpace($parent)) { New-Item -ItemType Directory -Force -Path $parent | Out-Null }
    [System.IO.File]::WriteAllLines($report, $lines, (New-Object System.Text.UTF8Encoding($false)))
}

if ($failed -ne 0) { exit 1 }
