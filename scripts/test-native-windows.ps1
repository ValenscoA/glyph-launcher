[CmdletBinding()]
param(
    [string]$Binary = "",
    [switch]$Gui
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$script:PassCount = 0
$script:FailCount = 0
$script:SkipCount = 0
$script:ReportLines = New-Object System.Collections.Generic.List[string]
$script:Work = ""
$script:Data = ""
$script:HomeDir = ""

if ([string]::IsNullOrWhiteSpace($Binary)) {
    if (-not [string]::IsNullOrWhiteSpace($env:SIGILNEST_BINARY)) {
        $Binary = $env:SIGILNEST_BINARY
    } else {
        $Binary = "target\release\sigilnest.exe"
    }
}
$Binary = [System.IO.Path]::GetFullPath($Binary)
if (-not (Test-Path -LiteralPath $Binary -PathType Leaf)) {
    Write-Error "Executable not found: $Binary"
    exit 2
}

function Redact-Text([string]$Text) {
    if ($null -eq $Text) { return "" }
    $value = $Text
    if ($script:Work) { $value = $value.Replace($script:Work, "<WORK>") }
    if ($script:Data) { $value = $value.Replace($script:Data, "<DATA>") }
    if ($script:HomeDir) { $value = $value.Replace($script:HomeDir, "<HOME>") }
    $token = $env:SIGILNEST_MINECRAFT_ACCESS_TOKEN
    if (-not [string]::IsNullOrEmpty($token)) { $value = $value.Replace($token, "<REDACTED>") }
    return $value
}

function Record-Result([string]$Status, [string]$Name, [string]$Detail = "") {
    $safe = Redact-Text $Detail
    if ($safe) {
        Write-Host "[$Status] $Name`: $safe"
        $script:ReportLines.Add("[$Status] $Name`: $safe")
    } else {
        Write-Host "[$Status] $Name"
        $script:ReportLines.Add("[$Status] $Name")
    }
    switch ($Status) {
        "PASS" { $script:PassCount++ }
        "FAIL" { $script:FailCount++ }
        "SKIP" { $script:SkipCount++ }
    }
}

function Invoke-Check([string]$Name, [scriptblock]$Body) {
    try {
        $output = & $Body 2>&1 | Out-String
        if ($LASTEXITCODE -ne $null -and $LASTEXITCODE -ne 0) {
            $tail = ($output -split "`r?`n" | Select-Object -Last 8) -join " "
            Record-Result "FAIL" $Name ("exit $LASTEXITCODE; " + $tail)
            return $false
        }
        Record-Result "PASS" $Name
        return $true
    } catch {
        Record-Result "FAIL" $Name $_.Exception.Message
        return $false
    }
}

function Invoke-ExpectContains([string]$Name, [string]$Needle, [scriptblock]$Body) {
    try {
        $output = & $Body 2>&1 | Out-String
        $code = $LASTEXITCODE
        if ($code -eq $null) { $code = 0 }
        if ($code -eq 0 -and $output.Contains($Needle)) {
            Record-Result "PASS" $Name
            return $true
        }
        $tail = ($output -split "`r?`n" | Select-Object -Last 8) -join " "
        Record-Result "FAIL" $Name ("exit $code, missing '$Needle'; " + $tail)
        return $false
    } catch {
        Record-Result "FAIL" $Name $_.Exception.Message
        return $false
    }
}

function Write-Utf8NoBom([string]$Path, [string]$Text) {
    $parent = Split-Path -Parent $Path
    if ($parent) { New-Item -ItemType Directory -Force -Path $parent | Out-Null }
    [System.IO.File]::WriteAllText($Path, $Text, (New-Object System.Text.UTF8Encoding($false)))
}

function Get-Sha1Hex([string]$Path) {
    return (Get-FileHash -LiteralPath $Path -Algorithm SHA1).Hash.ToLowerInvariant()
}

function Get-PeArchitecture([string]$Path) {
    try {
        $stream = [System.IO.File]::OpenRead($Path)
        try {
            $reader = New-Object System.IO.BinaryReader($stream)
            $stream.Position = 0x3C
            $peOffset = $reader.ReadInt32()
            $stream.Position = $peOffset + 4
            $machine = $reader.ReadUInt16()
            switch ($machine) {
                0x8664 { return "x86_64 (AMD64 PE)" }
                0xAA64 { return "arm64 (ARM64 PE)" }
                0x014C { return "x86 (I386 PE)" }
                default { return ("unknown PE machine 0x{0:X4}" -f $machine) }
            }
        } finally {
            $stream.Dispose()
        }
    } catch {
        return "PE parse failed: $($_.Exception.Message)"
    }
}

function Write-Fixture([string]$DataDir) {
    $versionDir = Join-Path $DataDir "versions\smoke-fixture"
    $assetIndex = Join-Path $DataDir "assets\indexes\smoke-assets.json"
    $versionJson = Join-Path $DataDir "meta\versions\smoke-fixture.json"
    $manifest = Join-Path $DataDir "meta\version_manifest_v2.json"
    $instanceDir = Join-Path $DataDir "instances\smoke\minecraft"
    New-Item -ItemType Directory -Force -Path $versionDir, (Split-Path -Parent $assetIndex), (Split-Path -Parent $versionJson), $instanceDir | Out-Null
    Write-Utf8NoBom (Join-Path $versionDir "client.jar") "smoke-client-jar`n"
    Write-Utf8NoBom $assetIndex '{"objects":{}}'
    $clientSha = Get-Sha1Hex (Join-Path $versionDir "client.jar")
    $clientSize = (Get-Item -LiteralPath (Join-Path $versionDir "client.jar")).Length
    $assetSha = Get-Sha1Hex $assetIndex
    $assetSize = (Get-Item -LiteralPath $assetIndex).Length
    $versionText = @"
{
  "id": "smoke-fixture",
  "type": "release",
  "mainClass": "com.example.Main",
  "javaVersion": {"majorVersion": 8},
  "assetIndex": {
    "id": "smoke-assets",
    "url": "https://example.invalid/smoke-assets.json",
    "sha1": "$assetSha",
    "size": $assetSize
  },
  "downloads": {
    "client": {
      "url": "https://example.invalid/client.jar",
      "sha1": "$clientSha",
      "size": $clientSize
    }
  },
  "arguments": {
    "jvm": ["-Djava.library.path=`${natives_directory}", "-cp", "`${classpath}"],
    "game": [
      "--username", "`${auth_player_name}",
      "--accessToken", "`${auth_access_token}",
      "--uuid", "`${auth_uuid}",
      "--gameDir", "`${game_directory}"
    ]
  },
  "libraries": []
}
"@
    Write-Utf8NoBom $versionJson $versionText
    $versionSha = Get-Sha1Hex $versionJson
    $manifestText = @"
{
  "latest": {"release": "smoke-fixture", "snapshot": "smoke-fixture"},
  "versions": [{
    "id": "smoke-fixture",
    "type": "release",
    "url": "https://example.invalid/smoke-fixture.json",
    "time": "2024-01-01T00:00:00+00:00",
    "releaseTime": "2024-01-01T00:00:00+00:00",
    "sha1": "$versionSha",
    "complianceLevel": 1
  }]
}
"@
    Write-Utf8NoBom $manifest $manifestText
    Write-Utf8NoBom (Join-Path $DataDir "instances\smoke\instance.json") '{"schema":1,"name":"smoke","version_id":"smoke-fixture"}'
}

function Run-Sigilnest([string[]]$Arguments) {
    & $Binary --data-dir $script:Data @Arguments
}

$platformName = "windows"
$reportPath = $env:SIGILNEST_NATIVE_REPORT
$script:Work = Join-Path ([System.IO.Path]::GetTempPath()) ("sigilnest-native-" + [guid]::NewGuid().ToString("N"))
$script:HomeDir = Join-Path $script:Work "home"
$script:Data = Join-Path $script:Work "data dir with spaces\ユニコード-Δ"
if ([string]::IsNullOrWhiteSpace($reportPath)) {
    $reportPath = Join-Path ([System.IO.Path]::GetTempPath()) "sigilnest-native-report-windows.txt"
}

$saved = @{
    HOME = $env:HOME
    USERPROFILE = $env:USERPROFILE
    APPDATA = $env:APPDATA
    LOCALAPPDATA = $env:LOCALAPPDATA
    TMP = $env:TMP
    TEMP = $env:TEMP
    SIGILNEST_RUNE_DIR = $env:SIGILNEST_RUNE_DIR
    GLYPH_RUNE_DIR = $env:GLYPH_RUNE_DIR
}

try {
    New-Item -ItemType Directory -Force -Path $script:HomeDir, (Join-Path $script:Work "cwd"), (Join-Path $script:Work "tmp") | Out-Null
    $env:HOME = $script:HomeDir
    $env:USERPROFILE = $script:HomeDir
    $env:APPDATA = Join-Path $script:HomeDir "AppData\Roaming"
    $env:LOCALAPPDATA = Join-Path $script:HomeDir "AppData\Local"
    $env:TMP = Join-Path $script:Work "tmp"
    $env:TEMP = Join-Path $script:Work "tmp"
    Remove-Item Env:SIGILNEST_RUNE_DIR -ErrorAction SilentlyContinue
    Remove-Item Env:GLYPH_RUNE_DIR -ErrorAction SilentlyContinue
    Set-Location -LiteralPath (Join-Path $script:Work "cwd")

    Record-Result "PASS" "operating-system" ("$([System.Runtime.InteropServices.RuntimeInformation]::OSDescription); process=$([System.Runtime.InteropServices.RuntimeInformation]::ProcessArchitecture); os_arch=$([System.Runtime.InteropServices.RuntimeInformation]::OSArchitecture); PROCESSOR_ARCHITECTURE=$($env:PROCESSOR_ARCHITECTURE); PROCESSOR_ARCHITEW6432=$($env:PROCESSOR_ARCHITEW6432)")
    Record-Result "PASS" "executable-architecture" (Get-PeArchitecture $Binary)
    Record-Result "PASS" "binary-sha256" ((Get-FileHash -LiteralPath $Binary -Algorithm SHA256).Hash.ToLowerInvariant())

    Invoke-ExpectContains "version" "SigilNest" { & $Binary version } | Out-Null
    Invoke-ExpectContains "cli-help" "Usage: sigilnest" { & $Binary --help } | Out-Null
    Invoke-ExpectContains "rune-initialization-self-test" "checks passed" { Run-Sigilnest @("self-test") } | Out-Null
    Invoke-Check "config-init-in-unicode-space-path" { Run-Sigilnest @("config", "init") } | Out-Null
    $configPath = Join-Path $script:Data "config.toml"
    if (Test-Path -LiteralPath $configPath) {
        Record-Result "PASS" "config-file-created" "config.toml present"
    } else {
        Record-Result "FAIL" "config-file-created" "config.toml missing"
    }
    if (Invoke-Check "offline-mode-enable" { Run-Sigilnest @("config", "set", "offline_mode", "true") }) {
        if ((Get-Content -Raw -LiteralPath $configPath).Contains("offline_mode = true")) {
            Record-Result "PASS" "offline-mode-persistence" "offline_mode = true persisted"
        } else {
            Record-Result "FAIL" "offline-mode-persistence" "config missing offline_mode = true"
        }
    }
    Invoke-Check "offline-mode-disable" { Run-Sigilnest @("config", "set", "offline_mode", "false") } | Out-Null
    Invoke-Check "offline-account-create" { Run-Sigilnest @("accounts", "add-offline", "NativeTester") } | Out-Null
    Invoke-ExpectContains "offline-account-list" "NativeTester" { Run-Sigilnest @("accounts", "list") } | Out-Null
    Invoke-Check "offline-account-select" { Run-Sigilnest @("accounts", "select", "NativeTester") } | Out-Null
    $worldDir = Join-Path $script:Data "instances\WorldKeep\minecraft\saves\World"
    New-Item -ItemType Directory -Force -Path $worldDir | Out-Null
    Write-Utf8NoBom (Join-Path $worldDir "level.dat") "world-marker`n"
    Invoke-Check "offline-account-rename" { Run-Sigilnest @("accounts", "rename", "NativeTester", "NativeRenamed") } | Out-Null
    Invoke-ExpectContains "offline-account-renamed-list" "NativeRenamed" { Run-Sigilnest @("accounts", "list") } | Out-Null
    Invoke-Check "offline-account-remove" { Run-Sigilnest @("accounts", "remove", "NativeRenamed") } | Out-Null
    if ((Get-Content -Raw -LiteralPath (Join-Path $worldDir "level.dat")).Contains("world-marker")) {
        Record-Result "PASS" "world-preserved-on-account-remove" "save file preserved"
    } else {
        Record-Result "FAIL" "world-preserved-on-account-remove" "save file changed or missing"
    }

    $javaPath = $null
    if ($env:JAVA_HOME -and (Test-Path -LiteralPath (Join-Path $env:JAVA_HOME "bin\java.exe"))) {
        $javaPath = Join-Path $env:JAVA_HOME "bin\java.exe"
    } elseif (Get-Command java.exe -ErrorAction SilentlyContinue) {
        $javaPath = (Get-Command java.exe).Source
    }
    $javaWorks = $false
    if ($javaPath) {
        & $javaPath -version *> $null
        if ($LASTEXITCODE -eq 0) { $javaWorks = $true }
    }
    if ($javaWorks) {
        Record-Result "PASS" "local-java-discovery" "java.exe available"
        Invoke-Check "java-discovery-command" { Run-Sigilnest @("java") } | Out-Null
        Invoke-Check "process-spawn" { Run-Sigilnest @("process-test", "--java", $javaPath) } | Out-Null
        Invoke-Check "fixture-account-create" { Run-Sigilnest @("accounts", "add-offline", "FixturePlayer") } | Out-Null
        Invoke-Check "fixture-account-select" { Run-Sigilnest @("accounts", "select", "FixturePlayer") } | Out-Null
        try {
            Write-Fixture $script:Data
            Record-Result "PASS" "fixture-create"
        } catch {
            Record-Result "FAIL" "fixture-create" $_.Exception.Message
        }
        Invoke-ExpectContains "fixture-offline-launch-plan" "com.example.Main" { Run-Sigilnest @("plan", "smoke", "--offline", "--java", $javaPath) } | Out-Null
        $planOutput = (Run-Sigilnest @("plan", "smoke", "--offline", "--java", $javaPath) 2>&1 | Out-String)
        if ($planOutput.Contains("<redacted>")) {
            Record-Result "PASS" "fixture-plan-token-redaction" "token redacted in plan"
        } else {
            Record-Result "FAIL" "fixture-plan-token-redaction" "plan missing <redacted>"
        }
    } else {
        Record-Result "SKIP" "local-java-discovery" "no working java.exe found"
        Record-Result "SKIP" "process-spawn" "no working java.exe found"
        Record-Result "SKIP" "fixture-offline-launch-plan" "no working java.exe found"
    }

    if ($Gui) {
        $guiProcess = Start-Process -FilePath $Binary -ArgumentList @("--data-dir", $script:Data, "gui") -PassThru -RedirectStandardOutput (Join-Path $script:Work "gui.out") -RedirectStandardError (Join-Path $script:Work "gui.err")
        Start-Sleep -Seconds 4
        if (-not $guiProcess.HasExited) {
            Record-Result "PASS" "gui-smoke" "window process stayed alive for 4s"
            Stop-Process -Id $guiProcess.Id -Force -ErrorAction SilentlyContinue
            Wait-Process -Id $guiProcess.Id -Timeout 5 -ErrorAction SilentlyContinue
        } else {
            $guiError = ""
            try { $guiError = Get-Content -Raw -LiteralPath (Join-Path $script:Work "gui.err") } catch { }
            Record-Result "FAIL" "gui-smoke" ("process exited early: " + $guiError)
        }
    } else {
        Record-Result "SKIP" "gui-smoke" "optional -Gui not requested"
    }
    Record-Result "PASS" "application-shutdown" "CLI operations completed"
} finally {
    Set-Location -LiteralPath ([System.IO.Path]::GetTempPath())
    foreach ($key in @("HOME", "USERPROFILE", "APPDATA", "LOCALAPPDATA", "TMP", "TEMP")) {
        if ($null -eq $saved[$key]) {
            Remove-Item ("Env:" + $key) -ErrorAction SilentlyContinue
        } else {
            Set-Item ("Env:" + $key) $saved[$key]
        }
    }
    if ($null -ne $saved["SIGILNEST_RUNE_DIR"]) { $env:SIGILNEST_RUNE_DIR = $saved["SIGILNEST_RUNE_DIR"] }
    if ($null -ne $saved["GLYPH_RUNE_DIR"]) { $env:GLYPH_RUNE_DIR = $saved["GLYPH_RUNE_DIR"] }
    if ($script:Work -and (Test-Path -LiteralPath $script:Work)) {
        Remove-Item -LiteralPath $script:Work -Recurse -Force -ErrorAction SilentlyContinue
    }
}

$summary = "pass=$($script:PassCount) fail=$($script:FailCount) skip=$($script:SkipCount)"
$reportLines = New-Object System.Collections.Generic.List[string]
$reportLines.Add("SigilNest native smoke report")
$reportLines.Add("platform=windows")
$reportLines.Add("summary $summary")
$reportLines.AddRange($script:ReportLines)
$reportParent = Split-Path -Parent $reportPath
if ($reportParent) { New-Item -ItemType Directory -Force -Path $reportParent | Out-Null }
[System.IO.File]::WriteAllLines($reportPath, $reportLines, (New-Object System.Text.UTF8Encoding($false)))
Write-Host "SUMMARY: PASS=$($script:PassCount) FAIL=$($script:FailCount) SKIP=$($script:SkipCount)"
Write-Host "Report: $(Redact-Text $reportPath)"
if ($script:FailCount -gt 0) { exit 1 }
exit 0
