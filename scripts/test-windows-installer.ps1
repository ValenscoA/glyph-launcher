[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$Installer,
    [Parameter(Mandatory = $true)][string]$OldInstaller,
    [Parameter(Mandatory = $true)][string]$ExpectedVersion,
    [Parameter(Mandatory = $true)][string]$OldVersion,
    [Parameter(Mandatory = $true)][ValidateSet("x86_64", "arm64")][string]$ExpectedArch,
    [string]$DiagnosticDir = "",
    [string]$ReportPath = ""
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$installerPath = [System.IO.Path]::GetFullPath($Installer)
$oldInstallerPath = [System.IO.Path]::GetFullPath($OldInstaller)
foreach ($required in @($installerPath, $oldInstallerPath)) {
    if (-not (Test-Path -LiteralPath $required -PathType Leaf)) {
        throw "installer not found: $required"
    }
}
$verifyScript = Join-Path $PSScriptRoot "verify-windows-binary.ps1"
$guiScript = Join-Path $PSScriptRoot "test-windows-gui.ps1"
$work = Join-Path ([System.IO.Path]::GetTempPath()) ("sigilnest-installer-" + [guid]::NewGuid().ToString("N"))
$diagnostics = if ([string]::IsNullOrWhiteSpace($DiagnosticDir)) { "" } else { [System.IO.Path]::GetFullPath($DiagnosticDir) }
if ($diagnostics) { New-Item -ItemType Directory -Force -Path $diagnostics | Out-Null }
New-Item -ItemType Directory -Force -Path $work | Out-Null
$logs = Join-Path $work "logs"
New-Item -ItemType Directory -Force -Path $logs | Out-Null

$lines = New-Object System.Collections.Generic.List[string]
$passed = 0
$failed = 0
$skipped = 0
$groupName = "SigilNest CI " + [guid]::NewGuid().ToString("N").Substring(0, 8)
$uninstallKey = "HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\SigilNest.Launcher_is1"
$originalDataDir = $env:SIGILNEST_DATA_DIR
$originalLegacyDataDir = $env:GLYPH_DATA_DIR
$originalRuneDir = $env:SIGILNEST_RUNE_DIR
$originalLegacyRuneDir = $env:GLYPH_RUNE_DIR
$realAppData = [Environment]::GetFolderPath("ApplicationData")
$desktopDir = [Environment]::GetFolderPath("DesktopDirectory")
if ([string]::IsNullOrWhiteSpace($desktopDir)) { $desktopDir = [Environment]::GetFolderPath("Desktop") }
if ([string]::IsNullOrWhiteSpace($desktopDir)) { $desktopDir = Join-Path $env:USERPROFILE "Desktop" }
$startMenuPrograms = [Environment]::GetFolderPath("Programs")
if ([string]::IsNullOrWhiteSpace($startMenuPrograms)) { $startMenuPrograms = Join-Path $realAppData "Microsoft\Windows\Start Menu\Programs" }
$installDir = Join-Path $work ("Install Dir Ünïcode\Nested Component With Spaces 1234567890\SigilNest")
$dataDir = Join-Path $work "data"
$unrelatedCwd = Join-Path $work "unrelated cwd"
New-Item -ItemType Directory -Force -Path $unrelatedCwd | Out-Null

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

function Invoke-Process([string]$exe, [string[]]$arguments, [int]$timeoutSeconds = 120) {
    $psi = [System.Diagnostics.ProcessStartInfo]::new()
    $psi.FileName = $exe
    foreach ($argument in $arguments) { [void]$psi.ArgumentList.Add($argument) }
    $psi.UseShellExecute = $false
    $psi.WorkingDirectory = $unrelatedCwd
    $process = [System.Diagnostics.Process]::Start($psi)
    if ($null -eq $process) { throw "failed to start $exe" }
    if (-not $process.WaitForExit($timeoutSeconds * 1000)) {
        try { $process.Kill() } catch {}
        throw "process timed out after $timeoutSeconds seconds: $exe $($arguments -join ' ')"
    }
    return $process.ExitCode
}

function Invoke-Installed([string]$exe, [string[]]$arguments, [int]$expectedExit = 0, [string]$description = "installed command") {
    $global:LASTEXITCODE = 0
    $output = (& $exe --data-dir $dataDir @arguments 2>&1 | Out-String)
    $code = $LASTEXITCODE
    if ($code -ne $expectedExit) { throw "$description exited with $code (expected $expectedExit): $output" }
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

function Get-ShortcutInfo([string]$path) {
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { throw "shortcut missing: $path" }
    $shell = New-Object -ComObject WScript.Shell
    $link = $shell.CreateShortcut($path)
    return @{
        target = [string]$link.TargetPath
        arguments = [string]$link.Arguments
        working_dir = [string]$link.WorkingDirectory
        icon = [string]$link.IconLocation
        description = [string]$link.Description
    }
}

function Get-InstallFiles([string]$dir) {
    $result = @{}
    if (-not (Test-Path -LiteralPath $dir -PathType Leaf) -and -not (Test-Path -LiteralPath $dir -PathType Container)) { return $result }
    $prefix = $dir.TrimEnd('\', '/').Length + 1
    Get-ChildItem -LiteralPath $dir -Recurse -File | Sort-Object FullName | ForEach-Object {
        $result[$_.FullName.Substring($prefix).Replace('\', '/')] = (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
    }
    return $result
}

function Assert-DataPreserved($before, $after, [string]$label) {
    if ($before.Count -ne $after.Count) {
        throw "$label changed file count ($($before.Count) -> $($after.Count))"
    }
    foreach ($key in $before.Keys) {
        if (-not $after.ContainsKey($key)) { throw "$label lost file $key" }
        if ($before[$key] -ne $after[$key]) { throw "$label changed file $key" }
    }
}

function Get-ShortcutFiles([string]$groupName) {
    $groupDir = Join-Path $startMenuPrograms $groupName
    $paths = @()
    if (Test-Path -LiteralPath $groupDir) {
        $paths += @(Get-ChildItem -LiteralPath $groupDir -File | Where-Object { $_.Extension -eq ".lnk" } | ForEach-Object { $_.FullName })
    }
    $desktopLink = Join-Path $desktopDir "SigilNest.lnk"
    if (Test-Path -LiteralPath $desktopLink) { $paths += $desktopLink }
    return $paths
}

function Install-SigilNest([string]$installerFile, [string]$label, [string[]]$extraArgs = @(), [int]$expectedExit = 0) {
    $logPath = Join-Path $logs ("$label.log")
    $arguments = @(
        "/VERYSILENT",
        "/SUPPRESSMSGBOXES",
        "/NORESTART",
        "/SP-",
        "/DIR=$installDir",
        "/GROUP=$groupName",
        "/TASKS=desktopicon",
        "/LOG=$logPath"
    ) + $extraArgs
    $code = Invoke-Process $installerFile $arguments 120
    if ($code -ne $expectedExit) {
        throw "$label installer exited with $code (expected $expectedExit); log: $logPath"
    }
    return $logPath
}

function Uninstall-SigilNest([string]$label, [int]$expectedExit = 0) {
    $uninstallers = @(Get-ChildItem -LiteralPath $installDir -Filter "unins*.exe" -File -ErrorAction SilentlyContinue)
    if ($uninstallers.Count -eq 0) { throw "uninstaller missing in $installDir" }
    $logPath = Join-Path $logs ("$label.log")
    $code = Invoke-Process $uninstallers[0].FullName @("/VERYSILENT", "/SUPPRESSMSGBOXES", "/NORESTART", "/LOG=$logPath") 120
    if ($code -ne $expectedExit) {
        throw "$label uninstaller exited with $code (expected $expectedExit); log: $logPath"
    }
    # Inno Setup's uninstaller relaunches a copy in %TEMP% and its launcher
    # process can return before files/registry cleanup completes.
    $deadline = [DateTime]::UtcNow.AddSeconds(60)
    while ([DateTime]::UtcNow -lt $deadline) {
        $registrationGone = -not (Test-Path -LiteralPath $uninstallKey)
        $remainingUninstaller = @(Get-ChildItem -LiteralPath $installDir -Filter "unins*.exe" -File -ErrorAction SilentlyContinue).Count -gt 0
        if ($registrationGone -and -not $remainingUninstaller) { break }
        Start-Sleep -Milliseconds 250
    }
}

function Test-Registration([string]$expectedVersion) {
    if (-not (Test-Path -LiteralPath $uninstallKey)) { throw "uninstall registry key missing" }
    $entry = Get-ItemProperty -LiteralPath $uninstallKey
    if ([string]$entry.DisplayName -notmatch "SigilNest") { throw "invalid uninstall DisplayName: $($entry.DisplayName)" }
    if ([string]$entry.DisplayVersion -ne $expectedVersion) { throw "uninstall DisplayVersion '$($entry.DisplayVersion)' != '$expectedVersion'" }
    if ([string]$entry.UninstallString -notmatch "unins") { throw "invalid UninstallString: $($entry.UninstallString)" }
    if ($entry.PSObject.Properties.Name -contains "InstallLocation" -and -not [string]::IsNullOrWhiteSpace([string]$entry.InstallLocation)) {
        $normalized = [System.IO.Path]::GetFullPath([string]$entry.InstallLocation).TrimEnd('\')
        if ($normalized -ne $installDir.TrimEnd('\')) { throw "InstallLocation mismatch: $($entry.InstallLocation)" }
    }
}

function Set-IsolatedAppEnvironment {
    foreach ($name in @("SIGILNEST_DATA_DIR", "GLYPH_DATA_DIR", "SIGILNEST_RUNE_DIR", "GLYPH_RUNE_DIR", "SIGILNEST_KEYRING_TEST_DIR", "GLYPH_KEYRING_TEST_DIR")) {
        Remove-Item "Env:$name" -ErrorAction SilentlyContinue
    }
}

try {
    Set-IsolatedAppEnvironment
    New-Item -ItemType Directory -Force -Path $dataDir | Out-Null
    if (Test-Path -LiteralPath (Join-Path $desktopDir "SigilNest.lnk")) { throw "refusing to overwrite pre-existing desktop shortcut" }
    if (Test-Path -LiteralPath $uninstallKey) { throw "refusing to run with a pre-existing SigilNest uninstall registration" }

    $newFileVersion = Get-FileVersionNumeric $ExpectedVersion
    $oldFileVersion = Get-FileVersionNumeric $OldVersion
    & $verifyScript -Path $installerPath -ExpectedArch $ExpectedArch -ExpectedVersion $ExpectedVersion -ExpectedFileVersion $newFileVersion -Role installer | ForEach-Object { Write-Host $_ }
    & $verifyScript -Path $oldInstallerPath -ExpectedArch $ExpectedArch -ExpectedVersion $OldVersion -ExpectedFileVersion $oldFileVersion -Role installer | ForEach-Object { Write-Host $_ }
    Add-Result "PASS" "installer-metadata-and-architecture"

    # Phase 1: clean install of the final package.
    $null = Install-SigilNest $installerPath "clean-install"
    $installedApp = Join-Path $installDir "sigilnest.exe"
    $installedGui = Join-Path $installDir "sigilnest-gui.exe"
    foreach ($file in @("sigilnest.exe", "sigilnest-gui.exe", "LICENSE", "THIRD-PARTY.md", "README.txt", "build-info.txt")) {
        if (-not (Test-Path -LiteralPath (Join-Path $installDir $file) -PathType Leaf)) { throw "installed file missing: $file" }
    }
    if (-not (Test-Path -LiteralPath $installedApp -PathType Leaf)) { throw "installed executable missing" }
    & $verifyScript -Path $installedApp -ExpectedArch $ExpectedArch -ExpectedVersion $ExpectedVersion -ExpectedFileVersion $newFileVersion -Role app -ExpectedSubsystem console | ForEach-Object { Write-Host $_ }
    & $verifyScript -Path $installedGui -ExpectedArch $ExpectedArch -ExpectedVersion $ExpectedVersion -ExpectedFileVersion $newFileVersion -Role app -ExpectedSubsystem windows | ForEach-Object { Write-Host $_ }
    if (-not (Test-Path -LiteralPath (Join-Path $logs "clean-install.log") -PathType Leaf)) { throw "installer log missing" }
    Test-Registration $ExpectedVersion
    $startShortcut = Join-Path (Join-Path $startMenuPrograms $groupName) "SigilNest.lnk"
    $desktopShortcut = Join-Path $desktopDir "SigilNest.lnk"
    $info = Get-ShortcutInfo $startShortcut
    if ([System.IO.Path]::GetFullPath($info.target) -ne [System.IO.Path]::GetFullPath($installedGui)) { throw "Start Menu shortcut target mismatch: $($info.target)" }
    if ($info.working_dir -and ([System.IO.Path]::GetFullPath($info.working_dir) -ne [System.IO.Path]::GetFullPath($installDir))) { throw "Start Menu shortcut working directory mismatch" }
    $desktopInfo = Get-ShortcutInfo $desktopShortcut
    if ([System.IO.Path]::GetFullPath($desktopInfo.target) -ne [System.IO.Path]::GetFullPath($installedGui)) { throw "desktop shortcut target mismatch" }
    Add-Result "PASS" "clean-install-files-shortcuts-registration"

    Push-Location $unrelatedCwd
    try {
        $versionOut = Invoke-Installed $installedApp @("version") 0 "installed version"
        if ($versionOut -notmatch ("SigilNest " + [regex]::Escape($ExpectedVersion))) { throw "installed version output: $versionOut" }
        $selfTestOut = Invoke-Installed $installedApp @("self-test") 0 "installed self-test"
        if ($selfTestOut -notmatch "Rune self-test: \d+ checks passed") { throw "installed self-test output: $selfTestOut" }
        Invoke-Installed $installedApp @("config", "init") 0 "installed config init" | Out-Null
        Invoke-Installed $installedApp @("accounts", "add-offline", "InstalledTester") 0 "installed offline account" | Out-Null
        Invoke-Installed $installedApp @("accounts", "select", "InstalledTester") 0 "installed account select" | Out-Null
        Invoke-Installed $installedApp @("config", "set", "offline_mode", "true") 0 "installed offline mode" | Out-Null
    } finally {
        Pop-Location
    }
    if (-not (Test-Path -LiteralPath (Join-Path $dataDir "config.toml") -PathType Leaf)) { throw "installed app did not create isolated data config.toml" }
    if (-not (Test-Path -LiteralPath (Join-Path $dataDir "accounts.json") -PathType Leaf)) { throw "installed app did not create accounts.json" }
    $defaultOut = (& $installedApp config 2>&1 | Out-String)
    if ($LASTEXITCODE -ne 0) { throw "installed default config query failed: $defaultOut" }
    $expectedDefaultDir = Join-Path $realAppData "SigilNest"
    if ($defaultOut -notmatch [regex]::Escape($expectedDefaultDir)) {
        throw "installed app did not report normal OS data directory '$expectedDefaultDir': $defaultOut"
    }
    Add-Result "PASS" "clean-installed-cli-and-self-tests"

    # Installed GUI smoke where the runner provides an interactive desktop.
    if (Test-Path -LiteralPath $guiScript -PathType Leaf) {
        $guiReport = Join-Path $work "installed-gui-report.txt"
        $global:LASTEXITCODE = 0
        & $guiScript -Binary $installedGui -ExpectedVersion $ExpectedVersion -ReportPath $guiReport
        $guiCode = $LASTEXITCODE
        if (Test-Path -LiteralPath $guiReport) {
            foreach ($line in [System.IO.File]::ReadAllLines($guiReport)) {
                $lines.Add("installed-gui: $line")
                Write-Host "installed-gui: $line"
            }
        }
        if ($guiCode -ne 0) { throw "installed GUI smoke failed; report: $guiReport" }
        if ((Get-Content -LiteralPath $guiReport -Raw) -match "SKIP native-gui-startup") {
            $script:skipped += 1
            Add-Result "INFO" "installed-gui-smoke" "environment skip recorded above"
        } else {
            Add-Result "PASS" "installed-gui-smoke"
        }
    }

    # Seed synthetic user data and an unrelated sentinel in the install directory.
    Set-IsolatedAppEnvironment
    $instanceDir = Join-Path $dataDir "instances\keepme"
    New-Item -ItemType Directory -Force -Path (Join-Path $instanceDir "minecraft\saves\world-sentinel"), (Join-Path $instanceDir "minecraft\mods"), (Join-Path $instanceDir "minecraft\screenshots"), (Join-Path $instanceDir "minecraft\resourcepacks"), (Join-Path $instanceDir "minecraft\shaderpacks"), (Join-Path $dataDir "java\21"), (Join-Path $dataDir "cache\avatars") | Out-Null
    [System.IO.File]::WriteAllText((Join-Path $instanceDir "instance.json"), '{"schema":1,"name":"keepme","version_id":"1.21.1","version_type":"release","icon":"lime","playtime_secs":123,"last_played_unix":1700000000}')
    [System.IO.File]::WriteAllText((Join-Path $instanceDir "minecraft\saves\world-sentinel\level.dat"), "world-sentinel-bytes")
    [System.IO.File]::WriteAllText((Join-Path $instanceDir "minecraft\mods\example-mod.jar.sentinel"), "mod-sentinel-bytes")
    [System.IO.File]::WriteAllText((Join-Path $instanceDir "minecraft\resourcepacks\pack.sentinel"), "resourcepack-sentinel")
    [System.IO.File]::WriteAllText((Join-Path $instanceDir "minecraft\shaderpacks\shader.sentinel"), "shader-sentinel")
    [System.IO.File]::WriteAllBytes((Join-Path $instanceDir "minecraft\screenshots\shot.png"), [byte[]](0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A))
    [System.IO.File]::WriteAllText((Join-Path $dataDir "java\21\.sigilnest-java.json"), '{"schema":1,"major":21,"version":"21-test","vendor":"test","arch":"x86_64","home":"","executable":"bin/java.exe","release_sha256":"00","executable_sha256":"00"}')
    [System.IO.File]::WriteAllText((Join-Path $dataDir "custom-art.txt"), "custom-data-sentinel")
    $installSentinel = Join-Path $installDir "user-created-sentinel.txt"
    [System.IO.File]::WriteAllText($installSentinel, "do not delete unrelated install directory files")
    $dataBeforeReinstall = Get-InstallFiles $dataDir
    $exeBefore = (Get-FileHash -LiteralPath $installedApp -Algorithm SHA256).Hash.ToLowerInvariant()
    $guiBefore = (Get-FileHash -LiteralPath $installedGui -Algorithm SHA256).Hash.ToLowerInvariant()

    # Phase 2: reinstall the same version; data, shortcuts, and registration stay intact.
    $null = Install-SigilNest $installerPath "reinstall-same-version"
    Set-IsolatedAppEnvironment
    $dataAfterReinstall = Get-InstallFiles $dataDir
    Assert-DataPreserved $dataBeforeReinstall $dataAfterReinstall "data after reinstall"
    $reinstallShortcuts = @(Get-ShortcutFiles $groupName)
    if ($reinstallShortcuts.Count -ne 3) { throw "unexpected shortcut count after reinstall: $($reinstallShortcuts.Count)" }
    Test-Registration $ExpectedVersion
    $installedAgain = Invoke-Installed $installedApp @("accounts", "list") 0 "reinstalled accounts list"
    if ($installedAgain -notmatch "InstalledTester") { throw "installed offline account missing after reinstall" }
    Add-Result "PASS" "reinstall-preserves-data-and-single-registration"

    # Remove the clean new install before exercising the old -> new upgrade path.
    Uninstall-SigilNest "clean-uninstall"
    if (Test-Path -LiteralPath $uninstallKey) { throw "uninstall key remained after clean uninstall" }
    if (Test-Path -LiteralPath $installedApp) { throw "installed app remained after clean uninstall" }
    if (Test-Path -LiteralPath $startShortcut) { throw "Start Menu shortcut remained after clean uninstall" }
    if (Test-Path -LiteralPath $desktopShortcut) { throw "desktop shortcut remained after clean uninstall" }
    if (-not (Test-Path -LiteralPath $installSentinel)) { throw "uninstall removed unrelated install-directory sentinel" }
    Assert-DataPreserved $dataBeforeReinstall (Get-InstallFiles $dataDir) "data after clean uninstall"
    Add-Result "PASS" "uninstall-removes-owned-resources-preserves-user-data"

    # Phase 3: install old version, attempt upgrade with a controlled file lock,
    # then complete the normal upgrade and verify preservation.
    $null = Install-SigilNest $oldInstallerPath "old-version-install"
    & $verifyScript -Path $installedApp -ExpectedArch $ExpectedArch -ExpectedVersion $OldVersion -ExpectedFileVersion $oldFileVersion -Role app -ExpectedSubsystem console | ForEach-Object { Write-Host $_ }
    Test-Registration $OldVersion
    $dataBeforeUpgrade = Get-InstallFiles $dataDir
    $oldExeHash = (Get-FileHash -LiteralPath $installedApp -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($oldExeHash -eq $exeBefore) { throw "old and new executables unexpectedly have identical hashes" }

    $lockStream = $null
    try {
        $lockStream = [System.IO.File]::Open($installedApp, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::Read)
        $lockLog = Join-Path $logs "locked-upgrade.log"
        $lockArgs = @("/VERYSILENT", "/SUPPRESSMSGBOXES", "/NORESTART", "/SP-", "/DIR=$installDir", "/GROUP=$groupName", "/TASKS=desktopicon", "/NOCLOSEAPPLICATIONS", "/LOG=$lockLog")
        $lockCode = Invoke-Process $installerPath $lockArgs 120
        if ($lockCode -eq 0) { throw "installer unexpectedly overwrote/closed a locked executable" }
    } finally {
        if ($null -ne $lockStream) { $lockStream.Dispose() }
    }
    Set-IsolatedAppEnvironment
    Assert-DataPreserved $dataBeforeUpgrade (Get-InstallFiles $dataDir) "data after failed locked upgrade"
    if (-not (Test-Path -LiteralPath $installedApp -PathType Leaf)) { throw "failed locked upgrade removed installed executable" }
    Add-Result "PASS" "failed-locked-upgrade-preserves-data-and-recovers"

    $null = Install-SigilNest $installerPath "upgrade-to-new-version"
    & $verifyScript -Path $installedApp -ExpectedArch $ExpectedArch -ExpectedVersion $ExpectedVersion -ExpectedFileVersion $newFileVersion -Role app -ExpectedSubsystem console | ForEach-Object { Write-Host $_ }
    Test-Registration $ExpectedVersion
    Set-IsolatedAppEnvironment
    Assert-DataPreserved $dataBeforeUpgrade (Get-InstallFiles $dataDir) "data after upgrade"
    $upgradeShortcuts = @(Get-ShortcutFiles $groupName)
    if ($upgradeShortcuts.Count -ne 3) { throw "unexpected shortcut count after upgrade: $($upgradeShortcuts.Count)" }
    $upgradedInfo = Get-ShortcutInfo (Join-Path (Join-Path $startMenuPrograms $groupName) "SigilNest.lnk")
    if ([System.IO.Path]::GetFullPath($upgradedInfo.target) -ne [System.IO.Path]::GetFullPath($installedGui)) { throw "upgraded Start Menu shortcut target mismatch" }
    $upgradedOut = Invoke-Installed $installedApp @("accounts", "list") 0 "upgraded accounts list"
    if ($upgradedOut -notmatch "InstalledTester") { throw "installed account missing after upgrade" }
    Add-Result "PASS" "upgrade-updates-version-preserves-data-shortcuts-and-registration"

    # Test F: uninstall preserves all launcher user data and unrelated files;
    # reinstalling restores access; remove it again for cleanup.
    Uninstall-SigilNest "final-uninstall"
    if (Test-Path -LiteralPath $uninstallKey) { throw "uninstall registration remained after final uninstall" }
    foreach ($owned in @("sigilnest.exe", "sigilnest-gui.exe", "LICENSE", "THIRD-PARTY.md", "README.txt", "build-info.txt")) {
        if (Test-Path -LiteralPath (Join-Path $installDir $owned)) { throw "installed file remained after uninstall: $owned" }
    }
    if (@(Get-ChildItem -LiteralPath $installDir -Filter "unins*.exe" -File -ErrorAction SilentlyContinue).Count -ne 0) { throw "uninstaller remained after uninstall" }
    if (Test-Path -LiteralPath $startShortcut) { throw "Start Menu shortcut remained after final uninstall" }
    if (Test-Path -LiteralPath $desktopShortcut) { throw "desktop shortcut remained after final uninstall" }
    if (-not (Test-Path -LiteralPath $installSentinel -PathType Leaf)) { throw "uninstall deleted unrelated sentinel in install directory" }
    Assert-DataPreserved $dataBeforeUpgrade (Get-InstallFiles $dataDir) "data after final uninstall"
    $null = Install-SigilNest $installerPath "reinstall-after-uninstall"
    Set-IsolatedAppEnvironment
    $restoredOut = Invoke-Installed $installedApp @("accounts", "list") 0 "reinstalled after uninstall accounts"
    if ($restoredOut -notmatch "InstalledTester") { throw "reinstall did not restore access to preserved data" }
    Uninstall-SigilNest "cleanup-uninstall"
    if (Test-Path -LiteralPath $uninstallKey) { throw "uninstall registration remained after cleanup uninstall" }
    Add-Result "PASS" "uninstall-preserves-data-and-reinstall-restores-access"
} catch {
    Add-Result "FAIL" "installer-lifecycle" $_.Exception.Message
} finally {
    if ($null -ne $originalDataDir) { $env:SIGILNEST_DATA_DIR = $originalDataDir } else { Remove-Item Env:SIGILNEST_DATA_DIR -ErrorAction SilentlyContinue }
    if ($null -ne $originalLegacyDataDir) { $env:GLYPH_DATA_DIR = $originalLegacyDataDir } else { Remove-Item Env:GLYPH_DATA_DIR -ErrorAction SilentlyContinue }
    if ($null -ne $originalRuneDir) { $env:SIGILNEST_RUNE_DIR = $originalRuneDir } else { Remove-Item Env:SIGILNEST_RUNE_DIR -ErrorAction SilentlyContinue }
    if ($null -ne $originalLegacyRuneDir) { $env:GLYPH_RUNE_DIR = $originalLegacyRuneDir } else { Remove-Item Env:GLYPH_RUNE_DIR -ErrorAction SilentlyContinue }
    if (Test-Path -LiteralPath $installDir) {
        $remainingUninstaller = Get-ChildItem -LiteralPath $installDir -Filter "unins*.exe" -File -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($null -ne $remainingUninstaller) {
            try { $null = Invoke-Process $remainingUninstaller.FullName @("/VERYSILENT", "/SUPPRESSMSGBOXES", "/NORESTART", "/LOG=$(Join-Path $logs 'finally-uninstall.log')") 60 } catch {}
        }
    }
    if ($diagnostics) {
        if (Test-Path -LiteralPath $logs) { Copy-Item -Path (Join-Path $logs "*") -Destination $diagnostics -Recurse -Force -ErrorAction SilentlyContinue }
        $report = if ([string]::IsNullOrWhiteSpace($ReportPath)) { Join-Path $diagnostics "installer-report.txt" } else { $ReportPath }
        $parent = Split-Path -Parent $report
        if (-not [string]::IsNullOrWhiteSpace($parent)) { New-Item -ItemType Directory -Force -Path $parent | Out-Null }
        [System.IO.File]::WriteAllLines($report, $lines, (New-Object System.Text.UTF8Encoding($false)))
    } elseif (-not [string]::IsNullOrWhiteSpace($ReportPath)) {
        $parent = Split-Path -Parent $ReportPath
        if (-not [string]::IsNullOrWhiteSpace($parent)) { New-Item -ItemType Directory -Force -Path $parent | Out-Null }
        [System.IO.File]::WriteAllLines($ReportPath, $lines, (New-Object System.Text.UTF8Encoding($false)))
    }
    if (Test-Path -LiteralPath $work) {
        Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
    }
    $summary = "installer summary: PASS=$passed FAIL=$failed SKIP=$skipped"
    Write-Host $summary
    if ($lines.Count -gt 0 -and $diagnostics) {
        Add-Content -LiteralPath (Join-Path $diagnostics "installer-summary.txt") -Value $summary -Encoding utf8
    }
}

if ($failed -ne 0) { exit 1 }
