[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$Binary,
    [Parameter(Mandatory = $true)][string]$ExpectedVersion,
    [string]$ReportPath = ""
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$guiPath = [System.IO.Path]::GetFullPath($Binary)
if (-not (Test-Path -LiteralPath $guiPath -PathType Leaf)) {
    throw "GUI binary not found: $guiPath"
}
$work = Join-Path ([System.IO.Path]::GetTempPath()) ("sigilnest-gui-" + [guid]::NewGuid().ToString("N"))
$lines = New-Object System.Collections.Generic.List[string]
$passed = 0
$failed = 0
$skipped = 0
$process = $null
$originalAppData = $env:APPDATA
$originalLocalAppData = $env:LOCALAPPDATA
$originalDataDir = $env:SIGILNEST_DATA_DIR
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

try {
    if (-not ("SigilNestDesktopProbe" -as [type])) {
        Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;

public static class SigilNestDesktopProbe
{
    [DllImport("user32.dll", SetLastError = true)]
    private static extern IntPtr OpenInputDesktop(uint dwFlags, bool fInherit, uint dwDesiredAccess);

    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool CloseDesktop(IntPtr hDesktop);

    public static string Probe()
    {
        IntPtr handle = OpenInputDesktop(0, false, 0x0001);
        if (handle == IntPtr.Zero)
        {
            int error = Marshal.GetLastWin32Error();
            return "unavailable: OpenInputDesktop failed (Win32 error " + error + ")";
        }
        CloseDesktop(handle);
        return "available";
    }
}
"@
    }
    $desktop = [SigilNestDesktopProbe]::Probe()
    Add-Result "INFO" "desktop" $desktop
    if ($desktop -ne "available") {
        Add-Result "SKIP" "native-gui-startup" "environment has no interactive input desktop ($desktop); headless Slint tests and software screenshots remain the GUI evidence"
    } else {
        New-Item -ItemType Directory -Force -Path $work | Out-Null
        $dataDir = Join-Path $work "data"
        $unrelated = Join-Path $work "unrelated cwd"
        $appData = Join-Path $work "roaming"
        $localAppData = Join-Path $work "local"
        New-Item -ItemType Directory -Force -Path $unrelated, $appData, $localAppData | Out-Null
        $env:APPDATA = $appData
        $env:LOCALAPPDATA = $localAppData
        Remove-Item Env:SIGILNEST_DATA_DIR -ErrorAction SilentlyContinue
        Remove-Item Env:GLYPH_DATA_DIR -ErrorAction SilentlyContinue
        Remove-Item Env:SIGILNEST_RUNE_DIR -ErrorAction SilentlyContinue
        Remove-Item Env:GLYPH_RUNE_DIR -ErrorAction SilentlyContinue
        Remove-Item Env:SIGILNEST_KEYRING_TEST_DIR -ErrorAction SilentlyContinue
        Remove-Item Env:GLYPH_KEYRING_TEST_DIR -ErrorAction SilentlyContinue

        $psi = [System.Diagnostics.ProcessStartInfo]::new()
        $psi.FileName = $guiPath
        [void]$psi.ArgumentList.Add("--data-dir")
        [void]$psi.ArgumentList.Add($dataDir)
        $psi.WorkingDirectory = $unrelated
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $false
        $process = [System.Diagnostics.Process]::Start($psi)
        if ($null -eq $process) { throw "failed to start GUI process" }
        $deadline = [DateTime]::UtcNow.AddSeconds(25)
        $handle = [IntPtr]::Zero
        do {
            Start-Sleep -Milliseconds 250
            $process.Refresh()
            if ($process.HasExited) {
                throw "GUI process exited before showing a window (exit code $($process.ExitCode))"
            }
            $handle = $process.MainWindowHandle
        } while ($handle -eq [IntPtr]::Zero -and [DateTime]::UtcNow -lt $deadline)
        if ($handle -eq [IntPtr]::Zero) {
            throw "GUI process stayed alive but no main window handle appeared within 25s"
        }
        $title = [string]$process.MainWindowTitle
        if ($title -notmatch "SigilNest") {
            throw "unexpected GUI window title: '$title'"
        }
        Add-Result "PASS" "native-gui-window" "pid=$($process.Id) title='$title' handle=$handle"

        # Optional UI Automation interaction check; skip with a precise reason when
        # the accessibility tree is not exposed by the environment/build.
        try {
            Add-Type -AssemblyName UIAutomationClient
            Add-Type -AssemblyName UIAutomationTypes
            $root = [System.Windows.Automation.AutomationElement]::RootElement
            $condition = New-Object System.Windows.Automation.PropertyCondition(
                [System.Windows.Automation.AutomationElement]::ProcessIdProperty,
                $process.Id
            )
            $windowElement = $root.FindFirst([System.Windows.Automation.TreeScope]::Children, $condition)
            if ($null -eq $windowElement) {
                Add-Result "SKIP" "native-ui-automation" "UIAutomation did not find the app window in the desktop tree"
            } else {
                $all = $windowElement.FindAll(
                    [System.Windows.Automation.TreeScope]::Descendants,
                    [System.Windows.Automation.Condition]::TrueCondition
                )
                $named = @()
                foreach ($element in $all) {
                    $name = [string]$element.Current.Name
                    if (-not [string]::IsNullOrWhiteSpace($name)) { $named += $name }
                }
                if ($named.Count -eq 0) {
                    Add-Result "SKIP" "native-ui-automation" "window found but no named UIAutomation controls were exposed"
                } else {
                    Add-Result "PASS" "native-ui-automation" "exposed $($named.Count) named controls (window root verified)"
                }
            }
        } catch {
            Add-Result "SKIP" "native-ui-automation" "UIAutomation unavailable: $($_.Exception.Message)"
        }

        if (-not $process.CloseMainWindow()) {
            throw "CloseMainWindow could not signal the SigilNest window"
        }
        if (-not $process.WaitForExit(15000)) {
            throw "SigilNest GUI did not exit within 15s after a graceful close request"
        }
        Add-Result "PASS" "native-gui-graceful-close" "exit_code=$($process.ExitCode)"
    }
} catch {
    Add-Result "FAIL" "native-gui-startup" $_.Exception.Message
} finally {
    if ($null -ne $process -and -not $process.HasExited) {
        try { $process.Kill() } catch {}
        try { [void]$process.WaitForExit(5000) } catch {}
    }
    $env:APPDATA = $originalAppData
    $env:LOCALAPPDATA = $originalLocalAppData
    if ($null -ne $originalDataDir) { $env:SIGILNEST_DATA_DIR = $originalDataDir } else { Remove-Item Env:SIGILNEST_DATA_DIR -ErrorAction SilentlyContinue }
    if ($null -ne $originalRuneDir) { $env:SIGILNEST_RUNE_DIR = $originalRuneDir } else { Remove-Item Env:SIGILNEST_RUNE_DIR -ErrorAction SilentlyContinue }
    if ($null -ne $originalLegacyRuneDir) { $env:GLYPH_RUNE_DIR = $originalLegacyRuneDir } else { Remove-Item Env:GLYPH_RUNE_DIR -ErrorAction SilentlyContinue }
    if ($null -ne $originalKeyring) { $env:SIGILNEST_KEYRING_TEST_DIR = $originalKeyring } else { Remove-Item Env:SIGILNEST_KEYRING_TEST_DIR -ErrorAction SilentlyContinue }
    if (Test-Path -LiteralPath $work) {
        Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
    }
    $summary = "GUI native summary: PASS=$passed FAIL=$failed SKIP=$skipped"
    $lines.Add($summary)
    Write-Host $summary
    $report = if ([string]::IsNullOrWhiteSpace($ReportPath)) {
        Join-Path ([System.IO.Path]::GetTempPath()) "sigilnest-native-gui-report.txt"
    } else {
        $ReportPath
    }
    $parent = Split-Path -Parent $report
    if (-not [string]::IsNullOrWhiteSpace($parent)) { New-Item -ItemType Directory -Force -Path $parent | Out-Null }
    [System.IO.File]::WriteAllLines($report, $lines, (New-Object System.Text.UTF8Encoding($false)))
}

if ($failed -ne 0) {
    throw "native Windows GUI verification failed"
}
