[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$Binary,
    [Parameter(Mandatory = $true)][string]$ArtifactName,
    [Parameter(Mandatory = $true)][string]$Target,
    [Parameter(Mandatory = $true)][string]$TestingDoc
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$binaryPath = [System.IO.Path]::GetFullPath($Binary)
if (-not (Test-Path -LiteralPath $binaryPath -PathType Leaf)) {
    Write-Error "binary not found: $binaryPath"
    exit 1
}
$repoRoot = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot ".."))
$distDir = Join-Path $repoRoot "dist"
$stage = Join-Path $repoRoot ("target\ci-package\" + $ArtifactName)
if (Test-Path -LiteralPath $stage) { Remove-Item -LiteralPath $stage -Recurse -Force }
New-Item -ItemType Directory -Force -Path $stage, $distDir | Out-Null

$binaryName = Split-Path -Leaf $binaryPath
Copy-Item -LiteralPath $binaryPath -Destination (Join-Path $stage $binaryName) -Force
Copy-Item -LiteralPath (Join-Path $repoRoot "LICENSE") -Destination (Join-Path $stage "LICENSE") -Force
$thirdParty = Join-Path $repoRoot "THIRD-PARTY.md"
if (Test-Path -LiteralPath $thirdParty) {
    Copy-Item -LiteralPath $thirdParty -Destination (Join-Path $stage "THIRD-PARTY.md") -Force
}
$testingPath = Join-Path $repoRoot $TestingDoc
if (Test-Path -LiteralPath $testingPath) {
    Copy-Item -LiteralPath $testingPath -Destination (Join-Path $stage (Split-Path -Leaf $testingPath)) -Force
}
$scriptsDir = Join-Path $stage "scripts"
New-Item -ItemType Directory -Force -Path $scriptsDir | Out-Null
Copy-Item -LiteralPath (Join-Path $repoRoot "scripts\test-native-windows.ps1") -Destination (Join-Path $scriptsDir "test-native-windows.ps1") -Force
$commit = if ($env:GITHUB_SHA) { $env:GITHUB_SHA } else { "local" }
$rustcVersion = (& rustc --version 2>$null | Out-String).Trim()
$cargoVersion = (& cargo --version 2>$null | Out-String).Trim()
$buildInfo = @(
    "SigilNest CI development artifact (not an official release)"
    "commit=$commit"
    "target=$Target"
    "binary=$binaryName"
    "built_utc=$(([DateTime]::UtcNow).ToString('yyyy-MM-ddTHH:mm:ssZ'))"
    "rustc=$rustcVersion"
    "cargo=$cargoVersion"
)
[System.IO.File]::WriteAllLines((Join-Path $stage "build-info.txt"), $buildInfo, (New-Object System.Text.UTF8Encoding($false)))

$checksumLines = New-Object System.Collections.Generic.List[string]
$stagePrefix = $stage.TrimEnd('\', '/').Length + 1
Get-ChildItem -LiteralPath $stage -File -Recurse | Where-Object { $_.Name -ne "SHA256SUMS" } | Sort-Object FullName | ForEach-Object {
    $hash = (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
    $relative = $_.FullName.Substring($stagePrefix).Replace('\', '/')
    $checksumLines.Add("$hash  $relative")
}
[System.IO.File]::WriteAllLines((Join-Path $stage "SHA256SUMS"), $checksumLines, (New-Object System.Text.UTF8Encoding($false)))

$archivePath = Join-Path $distDir ($ArtifactName + ".zip")
if (Test-Path -LiteralPath $archivePath) { Remove-Item -LiteralPath $archivePath -Force }
Compress-Archive -Path (Join-Path $stage "*") -DestinationPath $archivePath -CompressionLevel Optimal -Force
Write-Output $archivePath
