[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$BinaryDir,
    [Parameter(Mandatory = $true)][string]$Version,
    [Parameter(Mandatory = $true)][ValidateSet("x86_64", "arm64")][string]$Arch,
    [Parameter(Mandatory = $true)][string]$Target,
    [Parameter(Mandatory = $true)][string]$IsccPath,
    [string]$OutputDir = "",
    [string]$Commit = $env:GITHUB_SHA,
    [switch]$InstallerOnly,
    [switch]$PortableOnly
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

if ($Version -notmatch '^[0-9][A-Za-z0-9.+-]{0,63}$') {
    throw "unsafe package version: '$Version'"
}
$binaryDirFull = [System.IO.Path]::GetFullPath($BinaryDir)
$repoRoot = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot ".."))
if ([string]::IsNullOrWhiteSpace($OutputDir)) {
    $OutputDir = Join-Path $repoRoot "dist"
}
$OutputDir = [System.IO.Path]::GetFullPath($OutputDir)
New-Item -ItemType Directory -Force -Path $OutputDir | Out-Null
$verifyScript = Join-Path $PSScriptRoot "verify-windows-binary.ps1"

function Get-FileVersionNumeric([string]$value) {
    $core = ($value -split '[-+]')[0]
    $parts = @($core.Split('.') | ForEach-Object { [int]$_ })
    while ($parts.Count -lt 3) { $parts += 0 }
    if ($parts.Count -gt 3) { throw "version '$value' has too many components" }
    $build = 0
    if ($value.Contains("-")) {
        $suffix = ($value.Substring($value.IndexOf("-") + 1) -split '\+')[0]
        foreach ($token in $suffix.Split('.')) {
            $parsed = 0
            if ([int]::TryParse($token, [ref]$parsed)) { $build = $parsed }
        }
    }
    return "$($parts[0]).$($parts[1]).$($parts[2]).$build"
}

$fileVersion = Get-FileVersionNumeric $Version
if ([string]::IsNullOrWhiteSpace($Commit)) { $Commit = "local" }

$appBinary = Join-Path $binaryDirFull "sigilnest.exe"
$guiBinary = Join-Path $binaryDirFull "sigilnest-gui.exe"
if (-not $PortableOnly) {
    foreach ($required in @($appBinary, $guiBinary)) {
        if (-not (Test-Path -LiteralPath $required -PathType Leaf)) {
            throw "required binary not found: $required"
        }
    }
}

function Write-BuildInfo([string]$path) {
    $rustcVersion = (& rustc --version 2>$null | Out-String).Trim()
    $cargoVersion = (& cargo --version 2>$null | Out-String).Trim()
    $built = ([DateTime]::UtcNow).ToString("yyyy-MM-ddTHH:mm:ssZ")
    $lines = @(
        "SigilNest Windows development distribution (unsigned; not an official release)"
        "version=$Version"
        "file_version=$fileVersion"
        "commit=$Commit"
        "target=$Target"
        "architecture=$Arch"
        "built_utc=$built"
        "rustc=$rustcVersion"
        "cargo=$cargoVersion"
    )
    [System.IO.File]::WriteAllLines($path, $lines, (New-Object System.Text.UTF8Encoding($false)))
}

function Write-StageSha256([string]$stage, [string]$outputName) {
    $lines = New-Object System.Collections.Generic.List[string]
    $prefix = $stage.TrimEnd('\', '/').Length + 1
    Get-ChildItem -LiteralPath $stage -File -Recurse |
        Where-Object { $_.Name -ne $outputName } |
        Sort-Object FullName |
        ForEach-Object {
            $hash = (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
            $relative = $_.FullName.Substring($prefix).Replace('\', '/')
            $lines.Add("$hash  $relative")
        }
    [System.IO.File]::WriteAllLines((Join-Path $stage $outputName), $lines, (New-Object System.Text.UTF8Encoding($false)))
}

$portableZip = $null
if (-not $InstallerOnly) {
    foreach ($required in @($appBinary, $guiBinary)) {
        if (-not (Test-Path -LiteralPath $required -PathType Leaf)) {
            throw "required binary not found: $required"
        }
    }
    & $verifyScript -Path $appBinary -ExpectedArch $Arch -ExpectedVersion $Version -ExpectedFileVersion $fileVersion -Role app -ExpectedSubsystem console | ForEach-Object { Write-Host $_ }
    & $verifyScript -Path $guiBinary -ExpectedArch $Arch -ExpectedVersion $Version -ExpectedFileVersion $fileVersion -Role app -ExpectedSubsystem windows | ForEach-Object { Write-Host $_ }
    $portableParent = Join-Path $repoRoot ("target/windows-distribution/portable-" + $Arch)
    if (Test-Path -LiteralPath $portableParent) { Remove-Item -LiteralPath $portableParent -Recurse -Force }
    $portableRoot = Join-Path $portableParent "SigilNest"
    New-Item -ItemType Directory -Force -Path $portableRoot | Out-Null
    Copy-Item -LiteralPath $appBinary -Destination (Join-Path $portableRoot "sigilnest.exe") -Force
    Copy-Item -LiteralPath $guiBinary -Destination (Join-Path $portableRoot "sigilnest-gui.exe") -Force
    Copy-Item -LiteralPath (Join-Path $repoRoot "LICENSE") -Destination (Join-Path $portableRoot "LICENSE") -Force
    Copy-Item -LiteralPath (Join-Path $repoRoot "THIRD-PARTY.md") -Destination (Join-Path $portableRoot "THIRD-PARTY.md") -Force
    Copy-Item -LiteralPath (Join-Path $repoRoot "packaging/windows/README.txt") -Destination (Join-Path $portableRoot "README.txt") -Force
    [System.IO.File]::WriteAllText((Join-Path $portableRoot "portable.marker"), "sigilnest-portable-v1`n", (New-Object System.Text.UTF8Encoding($false)))
    Write-BuildInfo (Join-Path $portableRoot "build-info.txt")
    Write-StageSha256 $portableRoot "SHA256SUMS"
    $portableZip = Join-Path $OutputDir ("SigilNest-$Version-windows-$Arch-portable.zip")
    if (Test-Path -LiteralPath $portableZip) { Remove-Item -LiteralPath $portableZip -Force }
    Compress-Archive -Path $portableRoot -DestinationPath $portableZip -CompressionLevel Optimal -Force
    if (-not (Test-Path -LiteralPath $portableZip -PathType Leaf)) { throw "portable ZIP was not created: $portableZip" }
    Write-Output "portable_zip=$portableZip"
}

$installer = $null
if (-not $PortableOnly) {
    if (-not (Test-Path -LiteralPath $IsccPath -PathType Leaf)) {
        throw "Inno Setup compiler not found: $IsccPath"
    }
    $installerStage = Join-Path $repoRoot ("target/windows-distribution/installer-" + $Arch)
    if (Test-Path -LiteralPath $installerStage) { Remove-Item -LiteralPath $installerStage -Recurse -Force }
    New-Item -ItemType Directory -Force -Path $installerStage | Out-Null
    Copy-Item -LiteralPath $appBinary -Destination (Join-Path $installerStage "sigilnest.exe") -Force
    Copy-Item -LiteralPath $guiBinary -Destination (Join-Path $installerStage "sigilnest-gui.exe") -Force
    Copy-Item -LiteralPath (Join-Path $repoRoot "LICENSE") -Destination (Join-Path $installerStage "LICENSE") -Force
    Copy-Item -LiteralPath (Join-Path $repoRoot "THIRD-PARTY.md") -Destination (Join-Path $installerStage "THIRD-PARTY.md") -Force
    Copy-Item -LiteralPath (Join-Path $repoRoot "packaging/windows/README.txt") -Destination (Join-Path $installerStage "README.txt") -Force
    Write-BuildInfo (Join-Path $installerStage "build-info.txt")

    $outputBase = "SigilNest-$Version-windows-$Arch-setup"
    $iss = Join-Path $repoRoot "packaging/windows/sigilnest.iss"
    $isccArgs = @(
        "/DMyAppVersion=$Version",
        "/DMyFileVersion=$fileVersion",
        "/DMyArch=$Arch",
        "/DMyOutputBaseFilename=$outputBase",
        "/DSourceDir=$installerStage",
        "/DOutputDir=$OutputDir",
        "/DRepoRoot=$repoRoot",
        $iss
    )
    & $IsccPath @isccArgs
    if ($LASTEXITCODE -ne 0) { throw "Inno Setup compilation failed with exit code $LASTEXITCODE" }
    $installer = Join-Path $OutputDir "$outputBase.exe"
    if (-not (Test-Path -LiteralPath $installer -PathType Leaf)) { throw "installer was not created: $installer" }
    & $verifyScript -Path $installer -ExpectedArch $Arch -ExpectedVersion $Version -ExpectedFileVersion $fileVersion -Role installer | ForEach-Object { Write-Host $_ }
    Write-Output "installer=$installer"
}

$distributionFiles = @()
if ($null -ne $installer) { $distributionFiles += $installer }
if ($null -ne $portableZip) { $distributionFiles += $portableZip }
$checksumPath = Join-Path $OutputDir ("SigilNest-$Version-windows-$Arch-SHA256SUMS.txt")
$checksumLines = New-Object System.Collections.Generic.List[string]
foreach ($file in $distributionFiles) {
    $hash = (Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash.ToLowerInvariant()
    $checksumLines.Add("$hash  $(Split-Path -Leaf $file)")
}
[System.IO.File]::WriteAllLines($checksumPath, $checksumLines, (New-Object System.Text.UTF8Encoding($false)))
Write-Output "checksums=$checksumPath"
Write-Output "package_version=$Version"
Write-Output "file_version=$fileVersion"
Write-Output "architecture=$Arch"
