[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$Path,
    [Parameter(Mandatory = $true)][ValidateSet("x86_64", "arm64")][string]$ExpectedArch,
    [Parameter(Mandatory = $true)][string]$ExpectedVersion,
    [Parameter(Mandatory = $true)][string]$ExpectedFileVersion,
    [Parameter(Mandatory = $true)][ValidateSet("app", "installer")][string]$Role,
    [ValidateSet("console", "windows", "any")][string]$ExpectedSubsystem = "any"
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$resolved = [System.IO.Path]::GetFullPath($Path)
if (-not (Test-Path -LiteralPath $resolved -PathType Leaf)) {
    throw "binary not found: $resolved"
}

if (-not ("SigilNestPeInspector" -as [type])) {
    Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
using System.Text;

public static class SigilNestPeInspector
{
    private static readonly UTF8Encoding StrictUtf8 = new UTF8Encoding(false, true);
    private const uint LOAD_LIBRARY_AS_DATAFILE = 0x00000002;
    private const uint LOAD_LIBRARY_AS_IMAGE_RESOURCE = 0x00000020;

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern IntPtr LoadLibraryExW(string lpLibFileName, IntPtr hFile, uint dwFlags);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool FreeLibrary(IntPtr hModule);

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern IntPtr FindResourceW(IntPtr hModule, IntPtr lpName, IntPtr lpType);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern uint SizeofResource(IntPtr hModule, IntPtr hResInfo);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern IntPtr LoadResource(IntPtr hModule, IntPtr hResInfo);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern IntPtr LockResource(IntPtr hResData);

    [DllImport("user32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern uint PrivateExtractIconsW(
        string szFileName, int nIconIndex, int cxIcon, int cyIcon,
        IntPtr[] phicon, uint[] piconid, uint nIcons, uint flags);

    [DllImport("user32.dll")]
    private static extern bool DestroyIcon(IntPtr hIcon);

    public static string ReadResource(string path, int resourceId, int resourceType)
    {
        IntPtr module = LoadLibraryExW(path, IntPtr.Zero, LOAD_LIBRARY_AS_DATAFILE | LOAD_LIBRARY_AS_IMAGE_RESOURCE);
        if (module == IntPtr.Zero)
            module = LoadLibraryExW(path, IntPtr.Zero, LOAD_LIBRARY_AS_DATAFILE);
        if (module == IntPtr.Zero)
            throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error(), "LoadLibraryExW failed");
        try
        {
            IntPtr info = FindResourceW(module, new IntPtr(resourceId), new IntPtr(resourceType));
            if (info == IntPtr.Zero)
                return null;
            uint size = SizeofResource(module, info);
            if (size == 0)
                return null;
            IntPtr loaded = LoadResource(module, info);
            if (loaded == IntPtr.Zero)
                throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error(), "LoadResource failed");
            IntPtr pointer = LockResource(loaded);
            if (pointer == IntPtr.Zero)
                throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error(), "LockResource failed");
            byte[] buffer = new byte[size];
            Marshal.Copy(pointer, buffer, 0, checked((int)size));
            string text = StrictUtf8.GetString(buffer);
            if (text.Length > 0 && text[0] == '\uFEFF')
                text = text.Substring(1);
            return text;
        }
        finally
        {
            FreeLibrary(module);
        }
    }

    public static bool HasIconSize(string path, int size)
    {
        IntPtr[] icons = new IntPtr[1];
        uint[] ids = new uint[1];
        uint count = PrivateExtractIconsW(path, 0, size, size, icons, ids, 1, 0);
        bool found = count >= 1 && icons[0] != IntPtr.Zero;
        if (icons[0] != IntPtr.Zero)
            DestroyIcon(icons[0]);
        return found;
    }
}
"@
}

function Get-PeMachine([string]$file) {
    $bytes = [System.IO.File]::ReadAllBytes($file)
    if ($bytes.Length -lt 0x40 -or $bytes[0] -ne 0x4D -or $bytes[1] -ne 0x5A) {
        throw "not a PE executable: $file"
    }
    $offset = [BitConverter]::ToInt32($bytes, 0x3C)
    if ($offset -lt 0 -or ($offset + 6) -ge $bytes.Length) {
        throw "invalid PE header offset in $file"
    }
    $signature = [BitConverter]::ToUInt32($bytes, $offset)
    if ($signature -ne 0x00004550) {
        throw "invalid PE signature in $file"
    }
    $machine = [BitConverter]::ToUInt16($bytes, $offset + 4)
    $subsystemValue = [BitConverter]::ToUInt16($bytes, $offset + 24 + 68)
    $script:PeSubsystem = switch ($subsystemValue) {
        2 { "windows" }
        3 { "console" }
        default { "unknown_$subsystemValue" }
    }
    switch ($machine) {
        0x8664 { return "x86_64" }
        0xAA64 { return "arm64" }
        0xA641 { return "arm64ec" }
        0x014C { return "x86" }
        0xA64E { return "arm64x" }
        default { return ("unknown_{0:X4}" -f $machine) }
    }
}

$script:PeSubsystem = "unknown"
$machine = Get-PeMachine $resolved
if ($ExpectedSubsystem -ne "any" -and $script:PeSubsystem -ne $ExpectedSubsystem) {
    throw "unexpected PE subsystem for ${resolved}: got $($script:PeSubsystem), expected $ExpectedSubsystem"
}
if ($Role -eq "app") {
    if ($machine -ne $ExpectedArch) {
        throw "unexpected executable architecture for ${resolved}: got $machine, expected $ExpectedArch"
    }
} else {
    if ($ExpectedArch -eq "x86_64" -and $machine -ne "x86_64") {
        throw "unexpected x86_64 installer bootstrap architecture: $machine"
    }
    if ($ExpectedArch -eq "arm64" -and @("arm64", "arm64ec", "x86_64") -notcontains $machine) {
        throw "unexpected arm64 installer bootstrap architecture: $machine"
    }
}

$versionInfo = [System.Diagnostics.FileVersionInfo]::GetVersionInfo($resolved)
$productName = ([string]$versionInfo.ProductName).Trim()
$fileDescription = ([string]$versionInfo.FileDescription).Trim()
$companyName = ([string]$versionInfo.CompanyName).Trim()
$legalCopyright = ([string]$versionInfo.LegalCopyright).Trim()
$originalFilename = ([string]$versionInfo.OriginalFilename).Trim()
$productVersion = ([string]$versionInfo.ProductVersion).Trim()
$fileVersion = ([string]$versionInfo.FileVersion).Trim()

if ($productName -notmatch "SigilNest") {
    throw "unexpected ProductName '$productName' in $resolved"
}
if ($companyName -notmatch "SigilNest Contributors") {
    throw "unexpected CompanyName '$companyName' in $resolved"
}
if ($legalCopyright -notmatch "GPL-3\.0-only" -or $legalCopyright -notmatch "SigilNest") {
    throw "unexpected LegalCopyright '$legalCopyright' in $resolved"
}
if ($originalFilename -notmatch "\.exe$") {
    throw "unexpected OriginalFilename '$originalFilename' in $resolved"
}
if ($Role -eq "app") {
    if ($fileDescription -ne "Open-source Minecraft launcher built with Rune and Rust") {
        throw "unexpected FileDescription '$fileDescription' in $resolved"
    }
    if ($originalFilename -notin @("sigilnest.exe", "sigilnest-gui.exe")) {
        throw "unexpected application OriginalFilename '$originalFilename' in $resolved"
    }
} else {
    if ($fileDescription -notmatch "SigilNest") {
        throw "unexpected installer FileDescription '$fileDescription' in $resolved"
    }
}

function Convert-VersionParts([string]$value) {
    $match = [regex]::Match($value, "\d+(\.\d+){0,3}")
    if (-not $match.Success) {
        throw "version value '$value' has no numeric version"
    }
    $parts = $match.Value.Split(".") | ForEach-Object { [int]$_ }
    while ($parts.Count -lt 4) { $parts += 0 }
    return $parts
}
$expectedFileParts = Convert-VersionParts $ExpectedFileVersion
$actualFileParts = @(
    [int]$versionInfo.FileMajorPart,
    [int]$versionInfo.FileMinorPart,
    [int]$versionInfo.FileBuildPart,
    [int]$versionInfo.FilePrivatePart
)
for ($i = 0; $i -lt 4; $i++) {
    if ($actualFileParts[$i] -ne $expectedFileParts[$i]) {
        throw "FileVersion mismatch in ${resolved}: got $fileVersion ($($actualFileParts -join '.')), expected $ExpectedFileVersion"
    }
}
if (-not $productVersion.Contains($ExpectedVersion)) {
    throw "ProductVersion '$productVersion' does not contain expected version '$ExpectedVersion' in $resolved"
}

$manifest = [SigilNestPeInspector]::ReadResource($resolved, 1, 24)
if ([string]::IsNullOrWhiteSpace($manifest)) {
    throw "missing RT_MANIFEST resource in $resolved"
}
if (-not $manifest.StartsWith("<?xml")) {
    throw "invalid manifest in ${resolved}: RT_MANIFEST must begin with an XML declaration at byte 0 (found leading whitespace or unexpected content)"
}
try {
    [xml]$manifestXml = $manifest
} catch {
    throw "invalid manifest XML in ${resolved}: $($_.Exception.Message)"
}
if ($manifestXml.DocumentElement.LocalName -ne "assembly" -or $manifestXml.DocumentElement.NamespaceURI -ne "urn:schemas-microsoft-com:asm.v1") {
    throw "invalid manifest root in ${resolved}: expected assembly element in asm.v1 namespace"
}
if ($Role -eq "app") {
    if ($manifest -notmatch "com\.sigilnest\.launcher") {
        throw "manifest assembly identity missing com.sigilnest.launcher in $resolved"
    }
    if ($manifest -notmatch 'level="asInvoker"' -or $manifest -notmatch 'uiAccess="false"') {
        throw "manifest must request asInvoker without uiAccess in $resolved"
    }
    if ($manifest -notmatch "PerMonitorV2" -or $manifest -notmatch "longPathAware") {
        throw "manifest must declare PerMonitorV2 DPI awareness and longPathAware in $resolved"
    }
    if ($manifest -notmatch "8e0f7a12-bfb3-4fe8-b9a5-48fd50a15a9a") {
        throw "manifest must declare Windows 10/11 supportedOS in $resolved"
    }
}

$iconSizes = if ($Role -eq "app") { @(16, 32, 48, 256) } else { @(16, 32, 48) }
foreach ($size in $iconSizes) {
    if (-not [SigilNestPeInspector]::HasIconSize($resolved, $size)) {
        throw "icon resource missing $size x $size image in $resolved"
    }
}

Write-Output "verified path=$resolved role=$Role machine=$machine subsystem=$($script:PeSubsystem) version=$productVersion file_version=$fileVersion"
if ($Role -eq "installer" -and $ExpectedArch -eq "arm64") {
    Write-Output "installer_bootstrap_architecture=$machine (payload architecture=$ExpectedArch; bootstrapper is not claimed to be native ARM64 unless machine=arm64)"
}
