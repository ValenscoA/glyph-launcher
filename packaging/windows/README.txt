SigilNest - open-source Minecraft launcher built with Rune and Rust
=================================================================

This is an unsigned experimental development build. Do not disable
SmartScreen, Windows Defender, User Account Control, or other security
settings to run it. Verify the SHA-256 checksums in SHA256SUMS before use.

Portable edition
----------------

This folder is a portable SigilNest installation. The portable.marker file
selects explicit portable mode. Launch the graphical application with:

    sigilnest-gui.exe

The console-compatible command-line application is:

    sigilnest.exe --help

The launcher stores portable data in the "data" directory next to the
executables. Moving the entire folder keeps configuration, instances,
worlds, mods, managed Java runtimes, and local offline accounts together.
The launcher rebases stale managed Java paths that belong to the portable
data layout; externally selected absolute paths are preserved.

Data-directory precedence
-------------------------

1. Explicit --data-dir <path>
2. SIGILNEST_DATA_DIR (or legacy GLYPH_DATA_DIR)
3. Portable mode (--portable or portable.marker), using <folder>\data
4. Normal per-user SigilNest data directory (%APPDATA%\SigilNest)

Passing --portable together with --data-dir or a data-directory environment
override is rejected as a conflicting data-directory request. An invalid
portable marker, a non-directory data path, or an unwritable portable data
directory is reported as an error; the launcher never silently falls back
to a normal per-user data directory.

Portable mode does not create installer registry entries, Start Menu
entries, or shortcuts automatically. It is not a background service and
does not require administrator privileges.

Credentials
-----------

Microsoft access and refresh tokens are never written to portable files.
They remain in the operating system keyring (Windows Credential Manager).
Portable mode uses a keyring namespace derived from the portable folder
location so unrelated installations do not share or overwrite credentials.
Moving the portable folder to another location or copying it to another
Windows user profile/machine can therefore require signing in to Microsoft
again. Local offline profiles are stored in accounts.json inside the
portable data directory and remain usable without a system keyring.

Files
-----

sigilnest-gui.exe   GUI-subsystem launcher (no console window)
sigilnest.exe       console-subsystem CLI entry point (preserves piping/exit codes)
portable.marker     portable-mode marker
LICENSE             GPL-3.0-only license text
THIRD-PARTY.md      dependency attribution summary
build-info.txt      build commit, target, architecture, and version metadata
SHA256SUMS          checksums for the files in this folder
README.txt          this file

License and source
------------------

SigilNest is licensed GPL-3.0-only.
Source and documentation: https://github.com/ValenscoA/sigilnest
Website: https://sigilnest.com
