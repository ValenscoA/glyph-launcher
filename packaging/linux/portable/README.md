# SigilNest portable Linux archive

This tarball contains a relocatable SigilNest release. It has no installer and
does not depend on the source tree. Extract it anywhere you have permission to
write and run `usr/bin/sigilnest` (or `usr/bin/sigilnest-gui` for the graphical
interface). Executable bits are preserved in the archive.

## Archive contents

- `usr/bin/sigilnest` — command-line launcher.
- `usr/bin/sigilnest-gui` — graphical entrypoint, when included in the build.
- `usr/share/applications/com.sigilnest.launcher.desktop` — desktop entry.
- `usr/share/metainfo/com.sigilnest.launcher.metainfo.xml` — AppStream metadata.
- `usr/share/icons/hicolor/...` — scalable and PNG application icons.
- `usr/share/doc/sigilnest/` — license, third-party notices and documentation.
- `LICENSE`, `THIRD-PARTY.md`, `docs/` — copies of the notices and docs at the
  archive root for easy access.
- `build-info.txt` — version, commit, architecture, build baseline and binary
  checksums from the shared release build.
- `SHA256SUMS` — internal checksums for every file in this archive except the
  checksum file itself.

Verify the download with the sibling `-SHA256SUMS.txt` file, then verify the
extracted tree:

```sh
sha256sum -c SigilNest-<version>-linux-<arch>-SHA256SUMS.txt
tar -xzf SigilNest-<version>-linux-<arch>.tar.gz
cd SigilNest-<version>-linux-<arch>
sha256sum -c SHA256SUMS
```

## Relocatable application files vs. user data

The extracted directory contains **application files only**. It is
relocatable: moving or copying the whole directory keeps the application
working, and no files are written into it during normal use.

Normal user data lives outside the application directory, following the host
policy:

- `$XDG_DATA_HOME/sigilnest` when `XDG_DATA_HOME` is set;
- otherwise `~/.local/share/sigilnest`.

You can also choose an explicit data directory with `--data-dir <path>` or the
`SIGILNEST_DATA_DIR` environment variable. Configuration, instances, downloads
and caches created by normal use stay in that user data directory, never
inside the extracted application tree.

## Portable user-data mode

Portable mode keeps user data beside the executable instead of in the user's
home directory. Enable it in one of two ways:

1. Create a regular file named `portable.marker` next to the executable
   (for example `usr/bin/portable.marker`) containing exactly one line:

   ```text
   sigilnest-portable-v1
   ```

   In this mode the data directory is `<executable-dir>/data` (for the
   standard archive layout, `usr/bin/data`).

2. Pass `--portable` on the command line. The data directory is again
   `<executable-dir>/data`.

Portable mode requires the directory beside the executable to be writable.
It cannot be combined with `--data-dir` or `SIGILNEST_DATA_DIR`; choose one
data-directory mode. If the marker file is malformed, SigilNest exits with an
error instead of falling back to another location.

Portable mode only relocates the data directory. It is intended for USB
drives, removable media or self-contained test copies, not for shared
multi-user installations.

## Credentials and the OS keyring

Portable mode does **not** move or store credentials in plaintext beside the
executable. Real Microsoft authentication continues to use the operating
system keyring (for example Secret Service on Linux) under the existing host
policy. No access tokens, refresh tokens or client secrets are written to
`portable.marker`, to the application directory or to `<exe-dir>/data` as
plaintext files by SigilNest. If no keyring is available, authentication
fails rather than silently saving plaintext credentials.

## Requirements and build baseline

The binaries are built for the Linux baseline recorded in `build-info.txt`
(typically Ubuntu 22.04, glibc 2.35, x86_64 or aarch64). A desktop session and
the usual X11/Wayland/GL libraries are needed only for the graphical
interface; the command-line launcher works headlessly.

## Desktop integration (optional)

The archive is not installed system-wide. To add a desktop launcher manually,
copy or symlink the desktop file, metainfo file and icons into your user
`~/.local/share/...` directories, or run `usr/bin/sigilnest gui` directly.
