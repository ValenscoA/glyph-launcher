[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$PortableZip,
    [Parameter(Mandatory = $true)][string]$ExpectedVersion,
    [Parameter(Mandatory = $true)][ValidateSet("x86_64", "arm64")][string]$ExpectedArch
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$zipPath = [System.IO.Path]::GetFullPath($PortableZip)
if (-not (Test-Path -LiteralPath $zipPath -PathType Leaf)) {
    throw "portable ZIP not found: $zipPath"
}
$repoRoot = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot ".."))
$verifyScript = Join-Path $PSScriptRoot "verify-windows-binary.ps1"
$work = Join-Path ([System.IO.Path]::GetTempPath()) ("sigilnest-portable-" + [guid]::NewGuid().ToString("N"))
$originalAppData = $env:APPDATA
$originalLocalAppData = $env:LOCALAPPDATA
$originalDataDir = $env:SIGILNEST_DATA_DIR
$originalLegacyDataDir = $env:GLYPH_DATA_DIR
$originalRuneDir = $env:SIGILNEST_RUNE_DIR
$originalLegacyRuneDir = $env:GLYPH_RUNE_DIR
$uninstallKey = "HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\SigilNest.Launcher_is1"
$passed = 0
$failed = 0
$skipped = 0

function Record-Check([string]$name, [scriptblock]$action) {
    try {
        & $action
        $script:passed += 1
        Write-Host "PASS $name"
    } catch {
        $script:failed += 1
        Write-Host "FAIL $name`: $($_.Exception.Message)"
    }
}

function Normalize-WinPath([string]$value) {
    $normalized = $value
    if ($normalized.StartsWith('\\.\')) {
        $normalized = $normalized.Substring(4)
    }
    if ($normalized.StartsWith('\\?\UNC\')) {
        $normalized = '\\' + $normalized.Substring(8)
    } elseif ($normalized.StartsWith('\\?\')) {
        $normalized = $normalized.Substring(4)
    }
    return $normalized.Replace('\', '/').TrimEnd('/')
}

function Invoke-Cli([string]$exe, [string[]]$Arguments, [int]$ExpectedExit = 0, [string]$Description = "command") {
    $global:LASTEXITCODE = 0
    $output = (& $exe @Arguments 2>&1 | Out-String)
    $code = $LASTEXITCODE
    if ($code -ne $ExpectedExit) {
        throw "$Description exited with $code (expected $ExpectedExit): $output"
    }
    return $output
}

function Get-FileVersionNumeric([string]$value) {
    $core = ($value -split '[-+]')[0]
    $parts = @($core.Split('.') | ForEach-Object { [int]$_ })
    while ($parts.Count -lt 3) { $parts += 0 }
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

function Test-Sha256Manifest([string]$root, [string]$manifestName) {
    $manifestPath = Join-Path $root $manifestName
    if (-not (Test-Path -LiteralPath $manifestPath -PathType Leaf)) {
        throw "missing $manifestName"
    }
    $listed = @{}
    foreach ($line in [System.IO.File]::ReadAllLines($manifestPath)) {
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        $match = [regex]::Match($line, "^([0-9a-fA-F]{64})  (.+)$")
        if (-not $match.Success) { throw "invalid SHA256SUMS line: $line" }
        $hash = $match.Groups[1].Value.ToLowerInvariant()
        $relative = $match.Groups[2].Value
        $file = Join-Path $root $relative
        if (-not (Test-Path -LiteralPath $file -PathType Leaf)) {
            throw "SHA256SUMS entry missing: $relative"
        }
        $actual = (Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash.ToLowerInvariant()
        if ($actual -ne $hash) { throw "SHA-256 mismatch for $relative" }
        $listed[$relative.Replace('\', '/')] = $true
    }
    $prefix = $root.TrimEnd('\', '/').Length + 1
    Get-ChildItem -LiteralPath $root -File -Recurse | ForEach-Object {
        $relative = $_.FullName.Substring($prefix).Replace('\', '/')
        if ($relative -ne $manifestName -and -not $listed.ContainsKey($relative)) {
            throw "file not covered by SHA256SUMS: $relative"
        }
    }
}

try {
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    New-Item -ItemType Directory -Force -Path $work | Out-Null
    $zip = [System.IO.Compression.ZipFile]::OpenRead($zipPath)
    try {
        $entryNames = @($zip.Entries | ForEach-Object { $_.FullName.Replace('\', '/') })
    } finally {
        $zip.Dispose()
    }
    $expectedEntries = @(
        "SigilNest/sigilnest.exe",
        "SigilNest/sigilnest-gui.exe",
        "SigilNest/portable.marker",
        "SigilNest/LICENSE",
        "SigilNest/THIRD-PARTY.md",
        "SigilNest/README.txt",
        "SigilNest/build-info.txt",
        "SigilNest/SHA256SUMS"
    )
    foreach ($entry in $expectedEntries) {
        if ($entryNames -notcontains $entry) { throw "portable archive missing $entry" }
    }
    foreach ($entry in $entryNames) {
        if ($entry -match '(?i)(\.jar$|/saves/|/worlds/|accounts\.json|config\.toml|secret|credential|\.pfx$|\.pem$|\.key$)') {
            if (-not $entry.EndsWith("/") ) {
                throw "unexpected sensitive or non-distribution file in portable archive: $entry"
            }
        }
    }

    $extractRoot = Join-Path $work "extract"
    Expand-Archive -LiteralPath $zipPath -DestinationPath $extractRoot -Force
    $portableRoot = Join-Path $extractRoot "SigilNest"
    Test-Sha256Manifest $portableRoot "SHA256SUMS"
    Write-Host "PASS portable-archive-entries-and-checksums"
    $passed += 1

    $app = Join-Path $portableRoot "sigilnest.exe"
    $gui = Join-Path $portableRoot "sigilnest-gui.exe"
    $fileVersion = Get-FileVersionNumeric $ExpectedVersion
    & $verifyScript -Path $app -ExpectedArch $ExpectedArch -ExpectedVersion $ExpectedVersion -ExpectedFileVersion $fileVersion -Role app -ExpectedSubsystem console | ForEach-Object { Write-Host $_ }
    & $verifyScript -Path $gui -ExpectedArch $ExpectedArch -ExpectedVersion $ExpectedVersion -ExpectedFileVersion $fileVersion -Role app -ExpectedSubsystem windows | ForEach-Object { Write-Host $_ }
    Write-Host "PASS portable-binary-architecture-and-resources"
    $passed += 1

    $buildInfo = [System.IO.File]::ReadAllText((Join-Path $portableRoot "build-info.txt"))
    if ($buildInfo -notmatch "version=$([regex]::Escape($ExpectedVersion))" -or
        $buildInfo -notmatch "architecture=$([regex]::Escape($ExpectedArch))" -or
        $buildInfo -notmatch "unsigned; not an official release") {
        throw "malformed build-info.txt"
    }
    if ([System.IO.File]::ReadAllText((Join-Path $portableRoot "portable.marker")) -notmatch "sigilnest-portable-v1") {
        throw "portable.marker is invalid"
    }
    Write-Host "PASS portable-build-metadata"
    $passed += 1

    # Use a path with spaces and Unicode, like a real portable user folder.
    $unicodeRoot = Join-Path $work "Portable Test Ünïcode"
    New-Item -ItemType Directory -Force -Path $unicodeRoot | Out-Null
    $movedFrom = $portableRoot
    $portableRoot = Join-Path $unicodeRoot "SigilNest"
    Move-Item -LiteralPath $movedFrom -Destination $portableRoot
    $app = Join-Path $portableRoot "sigilnest.exe"
    $gui = Join-Path $portableRoot "sigilnest-gui.exe"
    $portableData = Join-Path $portableRoot "data"
    $isolatedAppData = Join-Path $work "isolated-roaming"
    $isolatedLocalAppData = Join-Path $work "isolated-local"
    New-Item -ItemType Directory -Force -Path $isolatedAppData, $isolatedLocalAppData | Out-Null
    $env:APPDATA = $isolatedAppData
    $env:LOCALAPPDATA = $isolatedLocalAppData
    foreach ($name in @("SIGILNEST_DATA_DIR", "GLYPH_DATA_DIR", "SIGILNEST_RUNE_DIR", "GLYPH_RUNE_DIR", "SIGILNEST_KEYRING_TEST_DIR", "GLYPH_KEYRING_TEST_DIR")) {
        Remove-Item "Env:$name" -ErrorAction SilentlyContinue
    }
    $unrelatedCwd = Join-Path $work "unrelated cwd"
    New-Item -ItemType Directory -Force -Path $unrelatedCwd | Out-Null
    Push-Location $unrelatedCwd
    try {
        $versionOut = Invoke-Cli $app @("version") 0 "portable version"
        if ($versionOut -notmatch ("SigilNest " + [regex]::Escape($ExpectedVersion))) { throw "version output: $versionOut" }
        $selfTestOut = Invoke-Cli $app @("self-test") 0 "portable self-test"
        if ($selfTestOut -notmatch "Rune self-test: \d+ checks passed") { throw "self-test output: $selfTestOut" }
        Invoke-Cli $app @("config", "init") 0 "portable config init" | Out-Null
        Invoke-Cli $app @("accounts", "add-offline", "PortableTester") 0 "portable offline account" | Out-Null
        Invoke-Cli $app @("accounts", "select", "PortableTester") 0 "portable offline account select" | Out-Null
        Invoke-Cli $app @("config", "set", "offline_mode", "true") 0 "portable offline mode" | Out-Null
        if (-not (Test-Path -LiteralPath (Join-Path $portableData "config.toml") -PathType Leaf)) { throw "portable config.toml missing" }
        if (-not (Test-Path -LiteralPath (Join-Path $portableData "accounts.json") -PathType Leaf)) { throw "portable accounts.json missing" }
        if (Test-Path -LiteralPath (Join-Path $isolatedAppData "SigilNest")) { throw "portable mode wrote to roaming AppData" }
        if (Test-Path -LiteralPath (Join-Path $isolatedLocalAppData "SigilNest")) { throw "portable mode wrote to local AppData" }
        Write-Host "PASS portable-startup-config-accounts"
        $passed += 1

        $instanceDir = Join-Path $portableData "instances\pdemo"
        New-Item -ItemType Directory -Force -Path (Join-Path $instanceDir "minecraft\saves\world1"), (Join-Path $instanceDir "minecraft\mods"), (Join-Path $instanceDir "minecraft\screenshots") | Out-Null
        [System.IO.File]::WriteAllText((Join-Path $instanceDir "minecraft\saves\world1\level.dat"), "sentinel-world")
        [System.IO.File]::WriteAllText((Join-Path $instanceDir "minecraft\mods\mod.jar.sentinel"), "sentinel-mod")
        [System.IO.File]::WriteAllBytes((Join-Path $instanceDir "minecraft\screenshots\shot.png"), [byte[]](0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A))
        [System.IO.File]::WriteAllText((Join-Path $instanceDir "instance.json"), '{"schema":1,"name":"pdemo","version_id":"1.21.1","version_type":"release","java_required":21}')
        $instancesOut = Invoke-Cli $app @("instances") 0 "portable instances list"
        if ($instancesOut -notmatch "pdemo") { throw "portable instance not listed: $instancesOut" }
        $shortcutPath = Join-Path $work "Portable Shortcut.lnk"
        Invoke-Cli $app @("instance", "shortcut", "pdemo", $shortcutPath) 0 "portable native shortcut" | Out-Null
        if (-not (Test-Path -LiteralPath $shortcutPath -PathType Leaf)) { throw "native shortcut was not created" }
        $shortcutBytes = [System.IO.File]::ReadAllBytes($shortcutPath)
        if ($shortcutBytes.Length -lt 4 -or $shortcutBytes[0] -ne 0x4C -or $shortcutBytes[1] -ne 0 -or $shortcutBytes[2] -ne 0 -or $shortcutBytes[3] -ne 0) {
            throw "shortcut does not have a Shell Link header"
        }
        $shell = New-Object -ComObject WScript.Shell
        $link = $shell.CreateShortcut($shortcutPath)
        if ([System.IO.Path]::GetFullPath($link.TargetPath) -ne [System.IO.Path]::GetFullPath($app)) {
            throw "shortcut target mismatch: $($link.TargetPath) vs $app"
        }
        if ($link.Arguments -notmatch "launch" -or $link.Arguments -notmatch "pdemo") {
            throw "shortcut arguments mismatch: $($link.Arguments)"
        }
        Write-Host "PASS portable-instance-and-native-shortcut"
        $passed += 1

        # Prepare stale managed Java paths, then move the portable folder.
        $staleJava = Join-Path $portableData "java\21\bin\java.exe"
        New-Item -ItemType Directory -Force -Path (Split-Path -Parent $staleJava) | Out-Null
        [System.IO.File]::WriteAllText($staleJava, "fake-java")
        $configPath = Join-Path $portableData "config.toml"
        $configText = [System.IO.File]::ReadAllText($configPath)
        $staleJavaForToml = $staleJava.Replace("'", "")
        $configText = [regex]::Replace($configText, "(?m)^java_path\s*=\s*.*$", ("java_path = '" + $staleJavaForToml + "'"))
        [System.IO.File]::WriteAllText($configPath, $configText)
        $metadataPath = Join-Path $instanceDir "instance.json"
        $metadata = Get-Content -LiteralPath $metadataPath -Raw | ConvertFrom-Json
        $metadata | Add-Member -NotePropertyName java_path -NotePropertyValue $staleJava -Force
        $metadata | Add-Member -NotePropertyName java_major -NotePropertyValue 21 -Force
        $metadata | ConvertTo-Json -Compress | Set-Content -LiteralPath $metadataPath -Encoding utf8

        $movedRoot = Join-Path $work "Moved Portable Ünïcode 2\SigilNest"
        New-Item -ItemType Directory -Force -Path (Split-Path -Parent $movedRoot) | Out-Null
        $moved = $false
        for ($attempt = 0; $attempt -lt 50; $attempt++) {
            try {
                Move-Item -LiteralPath $portableRoot -Destination $movedRoot -ErrorAction Stop
                $moved = $true
                break
            } catch {
                if ($attempt -eq 49) { throw }
                Start-Sleep -Milliseconds 100
            }
        }
        if (-not $moved) { throw "could not move portable directory" }
        $portableRoot = $movedRoot
        $app = Join-Path $portableRoot "sigilnest.exe"
        $portableData = Join-Path $portableRoot "data"
        $accountsOut = Invoke-Cli $app @("accounts", "list") 0 "moved portable accounts"
        if ($accountsOut -notmatch "PortableTester") { throw "portable offline account lost after move: $accountsOut" }
        $instancesOut = Invoke-Cli $app @("instances") 0 "moved portable instances"
        if ($instancesOut -notmatch "pdemo") { throw "portable instance lost after move: $instancesOut" }
        if ([System.IO.File]::ReadAllText((Join-Path $portableData "instances\pdemo\minecraft\saves\world1\level.dat")) -ne "sentinel-world") {
            throw "world data changed after move"
        }
        if (-not (Test-Path -LiteralPath (Join-Path $portableData "instances\pdemo\minecraft\mods\mod.jar.sentinel"))) { throw "mod file lost after move" }
        $configAfter = [System.IO.File]::ReadAllText((Join-Path $portableData "config.toml"))
        $newJava = Join-Path $portableData "java\21\bin\java.exe"
        $javaLine = Get-Content -LiteralPath (Join-Path $portableData "config.toml") |
            Where-Object { $_ -match '^java_path\s*=' } |
            Select-Object -First 1
        $storedJava = ""
        if ($javaLine -match "=\s*'(.*)'\s*$") {
            $storedJava = $Matches[1]
        } elseif ($javaLine -match '=\s*"(.*)"\s*$') {
            $storedJava = $Matches[1].Replace('\\', '\')
        }
        if ((Normalize-WinPath $storedJava) -ne (Normalize-WinPath $newJava)) {
            throw "portable config java_path was not rebased: '$storedJava' vs '$newJava'"
        }
        $metadataAfter = Get-Content -LiteralPath (Join-Path $portableData "instances\pdemo\instance.json") -Raw | ConvertFrom-Json
        if ((Normalize-WinPath ([string]$metadataAfter.java_path)) -ne (Normalize-WinPath $newJava)) {
            throw "portable instance java_path was not rebased: $($metadataAfter.java_path) vs $newJava"
        }
        Write-Host "PASS portable-relocation-and-data-preservation"
        $passed += 1

        # Explicit data directory and environment override precedence.
        $explicitDir = Join-Path $work "explicit data dir"
        Invoke-Cli $app @("--data-dir", $explicitDir, "config", "init") 0 "explicit data-dir override" | Out-Null
        if (-not (Test-Path -LiteralPath (Join-Path $explicitDir "config.toml") -PathType Leaf)) { throw "explicit --data-dir did not receive config" }
        $envDir = Join-Path $work "env data dir"
        $env:SIGILNEST_DATA_DIR = $envDir
        try {
            Invoke-Cli $app @("config", "init") 0 "env data-dir override" | Out-Null
        } finally {
            Remove-Item Env:SIGILNEST_DATA_DIR -ErrorAction SilentlyContinue
        }
        if (-not (Test-Path -LiteralPath (Join-Path $envDir "config.toml") -PathType Leaf)) { throw "SIGILNEST_DATA_DIR did not receive config" }
        Write-Host "PASS portable-data-directory-precedence"
        $passed += 1

        # Explicit --portable without a marker still selects <exe-dir>\data.
        $markerless = Join-Path $work "markerless portable"
        New-Item -ItemType Directory -Force -Path $markerless | Out-Null
        Copy-Item -LiteralPath $app -Destination (Join-Path $markerless "sigilnest.exe")
        $markerlessExe = Join-Path $markerless "sigilnest.exe"
        Invoke-Cli $markerlessExe @("--portable", "config", "init") 0 "explicit --portable" | Out-Null
        if (-not (Test-Path -LiteralPath (Join-Path $markerless "data\config.toml") -PathType Leaf)) { throw "--portable did not use exe-dir data" }
        Write-Host "PASS portable-explicit-flag"
        $passed += 1

        # Conflict, invalid marker, and non-directory storage must fail without fallback.
        $bad = Join-Path $work "bad portable"
        New-Item -ItemType Directory -Force -Path $bad | Out-Null
        Copy-Item -LiteralPath $app -Destination (Join-Path $bad "sigilnest.exe")
        [System.IO.File]::WriteAllText((Join-Path $bad "portable.marker"), "not-a-valid-marker`n")
        $badExe = Join-Path $bad "sigilnest.exe"
        $global:LASTEXITCODE = 0
        $badOut = (& $badExe version 2>&1 | Out-String)
        if ($LASTEXITCODE -eq 0 -or $badOut -notmatch "portable marker") { throw "invalid portable marker was accepted or lacked actionable error: $badOut" }
        if (Test-Path -LiteralPath (Join-Path $isolatedAppData "SigilNest")) { throw "invalid marker fell back to normal AppData" }

        $notDir = Join-Path $work "not-dir-portable"
        New-Item -ItemType Directory -Force -Path $notDir | Out-Null
        Copy-Item -LiteralPath $app -Destination (Join-Path $notDir "sigilnest.exe")
        [System.IO.File]::WriteAllText((Join-Path $notDir "portable.marker"), "sigilnest-portable-v1`n")
        [System.IO.File]::WriteAllText((Join-Path $notDir "data"), "file blocking data directory")
        $global:LASTEXITCODE = 0
        $notDirOut = (& (Join-Path $notDir "sigilnest.exe") version 2>&1 | Out-String)
        if ($LASTEXITCODE -eq 0 -or $notDirOut -notmatch "portable data path") { throw "non-directory portable data path did not fail clearly: $notDirOut" }

        $global:LASTEXITCODE = 0
        $conflictOut = (& $app --portable --data-dir (Join-Path $work "conflict") version 2>&1 | Out-String)
        if ($LASTEXITCODE -eq 0 -or $conflictOut -notmatch "cannot be combined") { throw "conflicting data directory options did not fail clearly: $conflictOut" }
        Write-Host "PASS portable-error-handling"
        $passed += 1

        # Read-only portable storage failure (ACL-deny writes for this user).
        $readonlyRoot = Join-Path $work "readonly-portable"
        New-Item -ItemType Directory -Force -Path $readonlyRoot | Out-Null
        Copy-Item -LiteralPath $app -Destination (Join-Path $readonlyRoot "sigilnest.exe")
        [System.IO.File]::WriteAllText((Join-Path $readonlyRoot "portable.marker"), "sigilnest-portable-v1`n")
        $readonlyData = Join-Path $readonlyRoot "data"
        New-Item -ItemType Directory -Force -Path $readonlyData | Out-Null
        $currentUser = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name
        $aclApplied = $false
        try {
            & icacls.exe $readonlyData /deny "${currentUser}:(OI)(CI)(W)" | Out-Null
            if ($LASTEXITCODE -eq 0) { $aclApplied = $true }
            if ($aclApplied) {
                $global:LASTEXITCODE = 0
                $readonlyExe = Join-Path $readonlyRoot "sigilnest.exe"
                $readonlyOut = (& $readonlyExe version 2>&1 | Out-String)
                if ($LASTEXITCODE -eq 0 -or $readonlyOut -notmatch "not writable") {
                    throw "read-only portable data did not fail clearly: $readonlyOut"
                }
                Write-Host "PASS portable-readonly-storage"
                $passed += 1
            } else {
                Write-Host "SKIP portable-readonly-storage (icacls could not apply ACL in runner environment)"
                $skipped += 1
            }
        } finally {
            if ($aclApplied) {
                & icacls.exe $readonlyData /remove:d $currentUser | Out-Null
            }
        }

        # Verify no installer registration or normal profile migration occurred.
        if (Test-Path -LiteralPath $uninstallKey) { throw "portable mode created an uninstall registry entry" }
        if (Test-Path -LiteralPath (Join-Path $isolatedAppData "SigilNest")) { throw "portable mode created normal roaming data" }
        Write-Host "PASS portable-no-installer-registration"
        $passed += 1
    } finally {
        Pop-Location
    }
} finally {
    $env:APPDATA = $originalAppData
    $env:LOCALAPPDATA = $originalLocalAppData
    if ($null -ne $originalDataDir) { $env:SIGILNEST_DATA_DIR = $originalDataDir } else { Remove-Item Env:SIGILNEST_DATA_DIR -ErrorAction SilentlyContinue }
    if ($null -ne $originalLegacyDataDir) { $env:GLYPH_DATA_DIR = $originalLegacyDataDir } else { Remove-Item Env:GLYPH_DATA_DIR -ErrorAction SilentlyContinue }
    if ($null -ne $originalRuneDir) { $env:SIGILNEST_RUNE_DIR = $originalRuneDir } else { Remove-Item Env:SIGILNEST_RUNE_DIR -ErrorAction SilentlyContinue }
    if ($null -ne $originalLegacyRuneDir) { $env:GLYPH_RUNE_DIR = $originalLegacyRuneDir } else { Remove-Item Env:GLYPH_RUNE_DIR -ErrorAction SilentlyContinue }
    if (Test-Path -LiteralPath $work) {
        # Restore ACLs on any denied directory before cleanup.
        $readonlyDir = Join-Path $work "readonly-portable\data"
        if (Test-Path -LiteralPath $readonlyDir) {
            & icacls.exe $readonlyDir /reset /T /C /Q 2>$null | Out-Null
        }
        Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Write-Host "portable summary: PASS=$passed FAIL=$failed SKIP=$skipped"
if ($failed -ne 0) { exit 1 }
