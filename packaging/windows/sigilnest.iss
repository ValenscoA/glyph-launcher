; SigilNest Windows installer definition (Inno Setup 7.1.1, GPL-3.0-only).
; The installer is unsigned in the M4.4.2 development pipeline.

#ifndef MyAppVersion
  #define MyAppVersion "0.1.0"
#endif
#ifndef MyFileVersion
  #define MyFileVersion "0.1.0.0"
#endif
#ifndef MyArch
  #define MyArch "x86_64"
#endif
#ifndef MyOutputBaseFilename
  #define MyOutputBaseFilename "SigilNest-setup"
#endif
#ifndef SourceDir
  #define SourceDir "."
#endif
#ifndef OutputDir
  #define OutputDir "."
#endif
#ifndef RepoRoot
  #define RepoRoot "."
#endif

#if MyArch == "x86_64"
  #define ArchitecturesAllowed "x64os"
  #define ArchitecturesInstallIn64BitMode "x64compatible"
#elif MyArch == "arm64"
  #define ArchitecturesAllowed "arm64"
  #define ArchitecturesInstallIn64BitMode "arm64"
#else
  #error Unsupported MyArch for SigilNest installer
#endif

[Setup]
; Stable installer identity: do not change this AppId across versions.
AppId=SigilNest.Launcher
AppName=SigilNest
AppVersion={#MyAppVersion}
AppVerName=SigilNest {#MyAppVersion}
AppPublisher=SigilNest Contributors
AppPublisherURL=https://sigilnest.com
AppSupportURL=https://github.com/ValenscoA/sigilnest
AppUpdatesURL=https://github.com/ValenscoA/sigilnest
DefaultDirName={localappdata}\Programs\SigilNest
DefaultGroupName=SigilNest
; Inno ignores /GROUP when DisableProgramGroupPage is yes. Keep the page
; enabled so silent installs can use an isolated group via /GROUP while
; normal interactive installs still offer the standard Start Menu folder page.
DisableProgramGroupPage=no
AllowNoIcons=yes
PrivilegesRequired=lowest
UsePreviousAppDir=yes
UsePreviousGroup=yes
UsePreviousTasks=yes
SetupArchitecture=x64
ArchitecturesAllowed={#ArchitecturesAllowed}
ArchitecturesInstallIn64BitMode={#ArchitecturesInstallIn64BitMode}
OutputDir={#OutputDir}
OutputBaseFilename={#MyOutputBaseFilename}
SetupIconFile={#RepoRoot}\assets\branding\sigilnest.ico
UninstallDisplayIcon={app}\sigilnest-gui.exe
UninstallDisplayName=SigilNest
UninstallDisplaySize=64
LicenseFile={#RepoRoot}\LICENSE
Compression=lzma2/max
SolidCompression=yes
WizardStyle=modern
DisableWelcomePage=no
DisableFinishedPage=no
ShowLanguageDialog=no
CloseApplications=yes
CloseApplicationsFilter=*.exe,*.dll,*.chm
RestartApplications=no
ChangesAssociations=no
ChangesEnvironment=no
VersionInfoVersion={#MyFileVersion}
VersionInfoProductVersion={#MyFileVersion}
VersionInfoProductTextVersion={#MyAppVersion}
VersionInfoTextVersion={#MyAppVersion}
VersionInfoCompany=SigilNest Contributors
VersionInfoCopyright=Copyright (c) SigilNest Contributors. Licensed under GPL-3.0-only.
VersionInfoDescription=SigilNest Setup
VersionInfoProductName=SigilNest
VersionInfoOriginalFileName={#MyOutputBaseFilename}.exe

[Languages]
Name: "english"; MessagesFile: "compiler:Default.isl"

[Tasks]
Name: "desktopicon"; Description: "Create a &desktop shortcut"; GroupDescription: "Additional icons:"; Flags: unchecked

[Files]
Source: "{#SourceDir}\sigilnest.exe"; DestDir: "{app}"; Flags: ignoreversion
Source: "{#SourceDir}\sigilnest-gui.exe"; DestDir: "{app}"; Flags: ignoreversion
Source: "{#SourceDir}\LICENSE"; DestDir: "{app}"; Flags: ignoreversion
Source: "{#SourceDir}\THIRD-PARTY.md"; DestDir: "{app}"; Flags: ignoreversion
Source: "{#SourceDir}\README.txt"; DestDir: "{app}"; Flags: ignoreversion
Source: "{#SourceDir}\build-info.txt"; DestDir: "{app}"; Flags: ignoreversion

[Icons]
Name: "{group}\SigilNest"; Filename: "{app}\sigilnest-gui.exe"; WorkingDir: "{app}"; IconFilename: "{app}\sigilnest-gui.exe"; Comment: "Launch SigilNest"
Name: "{group}\Uninstall SigilNest"; Filename: "{uninstallexe}"; Comment: "Uninstall SigilNest"
Name: "{autodesktop}\SigilNest"; Filename: "{app}\sigilnest-gui.exe"; WorkingDir: "{app}"; IconFilename: "{app}\sigilnest-gui.exe"; Comment: "Launch SigilNest"; Tasks: desktopicon

[Run]
Filename: "{app}\sigilnest-gui.exe"; Description: "Launch SigilNest"; Flags: nowait postinstall skipifsilent
