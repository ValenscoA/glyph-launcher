//! Small, scoped macOS architecture/OS primitives.
//!
//! Launcher policy (which architecture to offer or launch, bundle layout
//! decisions) remains in Rune. This module only wraps OS architecture queries
//! and pure Mach-O/app-bundle parsing used by the host and native diagnostics.
//! It compiles on every target: macOS-only calls are `cfg`-gated and return
//! conservative defaults elsewhere.

#![allow(dead_code)]

use std::ffi::OsStr;
use std::fs::File;
use std::io::{self, Read};
use std::path::{Component, Path, PathBuf};

/// Maximum number of architecture entries accepted in a universal Mach-O header.
const MAX_FAT_ARCHS: usize = 64;
/// Bounded prefix read by [`executable_macho_architectures`]: enough for a fat
/// header plus a full 64-entry `fat_arch_64` table (8 + 64 * 32 = 2056 bytes).
const MAX_MACHO_PREFIX: usize = 4096;

const FAT_HEADER_LEN: usize = 8;
const FAT_ARCH_ENTRY_LEN: usize = 20;
const FAT_ARCH_64_ENTRY_LEN: usize = 32;
const THIN_HEADER_32_LEN: usize = 28;
const THIN_HEADER_64_LEN: usize = 32;

const CPU_ARCH_ABI64: u32 = 0x0100_0000;
const CPU_TYPE_X86: u32 = 7;
const CPU_TYPE_X86_64: u32 = CPU_TYPE_X86 | CPU_ARCH_ABI64;
const CPU_TYPE_ARM: u32 = 12;
const CPU_TYPE_ARM64: u32 = CPU_TYPE_ARM | CPU_ARCH_ABI64;

// Magic values read as big-endian u32s from the first four file bytes.
const FAT_MAGIC_BE: u32 = 0xcafe_babe;
const FAT_MAGIC_64_BE: u32 = 0xcafe_babf;
const MH_MAGIC_32_LE: u32 = 0xcefa_edfe;
const MH_MAGIC_64_LE: u32 = 0xcffa_edfe;
const MH_MAGIC_32_BE: u32 = 0xfeed_face;
const MH_MAGIC_64_BE: u32 = 0xfeed_facf;

#[cfg(target_os = "macos")]
fn sysctl_flag(key: &str) -> bool {
    use std::process::{Command, Stdio};

    match Command::new("sysctl")
        .args(["-in", key])
        .stdin(Stdio::null())
        .stderr(Stdio::null())
        .output()
    {
        Ok(output) => {
            output.status.success() && String::from_utf8_lossy(&output.stdout).trim() == "1"
        }
        Err(_) => false,
    }
}

/// True when the host hardware is Apple Silicon (`hw.optional.arm64` is 1).
///
/// On Intel Macs and non-macOS targets this is always false.
#[cfg(target_os = "macos")]
pub(crate) fn hardware_arm64() -> bool {
    sysctl_flag("hw.optional.arm64")
}

#[cfg(not(target_os = "macos"))]
pub(crate) fn hardware_arm64() -> bool {
    false
}

/// True when this process is running under Rosetta translation on macOS
/// (`sysctl.proc_translated` is 1). Always false on non-macOS targets.
#[cfg(target_os = "macos")]
pub(crate) fn process_translated() -> bool {
    sysctl_flag("sysctl.proc_translated")
}

#[cfg(not(target_os = "macos"))]
pub(crate) fn process_translated() -> bool {
    false
}

/// Hardware architecture token (`arm64` or `x86_64`) matching the token
/// vocabulary of `platform::normalize_mc_arch`.
///
/// On macOS this reflects the hardware rather than the process: an x86_64
/// executable running under Rosetta on Apple Silicon reports `arm64`.
#[cfg(target_os = "macos")]
pub(crate) fn host_arch() -> String {
    if hardware_arm64() {
        "arm64".to_string()
    } else {
        "x86_64".to_string()
    }
}

#[cfg(not(target_os = "macos"))]
pub(crate) fn host_arch() -> String {
    crate::native::platform::normalize_mc_arch(std::env::consts::ARCH)
}

/// Native architecture token; a stable alias of [`host_arch`] for the host
/// platform wiring and diagnostics.
pub(crate) fn native_arch() -> String {
    host_arch()
}

/// True only for an x86_64 process running under Rosetta on Apple Silicon.
#[cfg(target_os = "macos")]
pub(crate) fn rosetta_active() -> bool {
    cfg!(target_arch = "x86_64") && hardware_arm64() && process_translated()
}

#[cfg(not(target_os = "macos"))]
pub(crate) fn rosetta_active() -> bool {
    false
}

fn truncated(what: &str) -> io::Error {
    io::Error::new(io::ErrorKind::UnexpectedEof, format!("truncated {what}"))
}

fn cpu_arch_token(cputype: u32) -> io::Result<&'static str> {
    match cputype {
        CPU_TYPE_ARM64 => Ok("arm64"),
        CPU_TYPE_X86_64 => Ok("x86_64"),
        CPU_TYPE_ARM => Ok("arm32"),
        CPU_TYPE_X86 => Ok("x86"),
        _ => Err(io::Error::new(
            io::ErrorKind::InvalidData,
            format!("unsupported Mach-O CPU type 0x{cputype:08x}"),
        )),
    }
}

fn parse_thin(bytes: &[u8], header_len: usize, little_endian: bool) -> io::Result<Vec<String>> {
    if bytes.len() < header_len {
        return Err(truncated("thin Mach-O header"));
    }
    let raw = [bytes[4], bytes[5], bytes[6], bytes[7]];
    let cputype = if little_endian {
        u32::from_le_bytes(raw)
    } else {
        u32::from_be_bytes(raw)
    };
    Ok(vec![cpu_arch_token(cputype)?.to_string()])
}

fn parse_fat(bytes: &[u8], entry_len: usize) -> io::Result<Vec<String>> {
    if bytes.len() < FAT_HEADER_LEN {
        return Err(truncated("universal Mach-O header"));
    }
    let count = u32::from_be_bytes([bytes[4], bytes[5], bytes[6], bytes[7]]) as usize;
    if count == 0 {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            "universal Mach-O declares no architectures",
        ));
    }
    if count > MAX_FAT_ARCHS {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            format!("universal Mach-O declares {count} architectures (limit {MAX_FAT_ARCHS})"),
        ));
    }
    let table_len = FAT_HEADER_LEN + count * entry_len;
    if bytes.len() < table_len {
        return Err(truncated("universal Mach-O architecture table"));
    }
    let mut tokens = Vec::with_capacity(count);
    for index in 0..count {
        let offset = FAT_HEADER_LEN + index * entry_len;
        let cputype = u32::from_be_bytes([
            bytes[offset],
            bytes[offset + 1],
            bytes[offset + 2],
            bytes[offset + 3],
        ]);
        tokens.push(cpu_arch_token(cputype)?.to_string());
    }
    tokens.sort();
    tokens.dedup();
    Ok(tokens)
}

/// Parses Mach-O architecture tokens from in-memory bytes.
///
/// Supports 32/64-bit thin Mach-O headers in either byte order and big-endian
/// `fat_header`/`fat_arch`/`fat_arch_64` universal binaries. Only the header and
/// architecture table are inspected; slice payloads need not be present. Returns
/// sorted unique tokens (`arm64`, `x86_64`, `arm32`, `x86`), or an `io::Error`
/// for truncated or unsupported input.
pub(crate) fn macho_architectures(bytes: &[u8]) -> io::Result<Vec<String>> {
    if bytes.len() < 4 {
        return Err(truncated("Mach-O magic"));
    }
    let magic = u32::from_be_bytes([bytes[0], bytes[1], bytes[2], bytes[3]]);
    match magic {
        FAT_MAGIC_BE => parse_fat(bytes, FAT_ARCH_ENTRY_LEN),
        FAT_MAGIC_64_BE => parse_fat(bytes, FAT_ARCH_64_ENTRY_LEN),
        MH_MAGIC_32_LE => parse_thin(bytes, THIN_HEADER_32_LEN, true),
        MH_MAGIC_64_LE => parse_thin(bytes, THIN_HEADER_64_LEN, true),
        MH_MAGIC_32_BE => parse_thin(bytes, THIN_HEADER_32_LEN, false),
        MH_MAGIC_64_BE => parse_thin(bytes, THIN_HEADER_64_LEN, false),
        _ => Err(io::Error::new(
            io::ErrorKind::InvalidData,
            "unsupported Mach-O magic number",
        )),
    }
}

/// Reads a bounded prefix of `path` and parses its Mach-O architectures.
///
/// Never loads the full binary: at most [`MAX_MACHO_PREFIX`] bytes are read,
/// which covers a `fat_header` plus a full architecture table.
pub(crate) fn executable_macho_architectures(path: &Path) -> io::Result<Vec<String>> {
    let mut reader = File::open(path)?.take(MAX_MACHO_PREFIX as u64);
    let mut prefix = Vec::with_capacity(MAX_MACHO_PREFIX);
    reader.read_to_end(&mut prefix)?;
    macho_architectures(&prefix)
}

/// Returns the `*.app` root when `exe` is `.../X.app/Contents/MacOS/<name>`.
///
/// Purely lexical (no filesystem access) and rejects `..` components, bundles
/// named only `.app`, and paths with extra components below `MacOS`.
pub(crate) fn app_bundle_root_for_exe(exe: &Path) -> Option<PathBuf> {
    let components: Vec<Component<'_>> = exe.components().collect();
    if components
        .iter()
        .any(|component| matches!(component, Component::ParentDir))
    {
        return None;
    }
    let count = components.len();
    if count < 4 {
        return None;
    }
    let Component::Normal(_) = components[count - 1] else {
        return None;
    };
    let Component::Normal(macos) = components[count - 2] else {
        return None;
    };
    if macos != OsStr::new("MacOS") {
        return None;
    }
    let Component::Normal(contents) = components[count - 3] else {
        return None;
    };
    if contents != OsStr::new("Contents") {
        return None;
    }
    let Component::Normal(app) = components[count - 4] else {
        return None;
    };
    let app = app.to_str()?;
    if app.len() <= 4 || !app.ends_with(".app") {
        return None;
    }
    Some(exe.parent()?.parent()?.parent()?.to_path_buf())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;

    const MACHO_MAGIC_32_LE: [u8; 4] = [0xce, 0xfa, 0xed, 0xfe];
    const MACHO_MAGIC_64_LE: [u8; 4] = [0xcf, 0xfa, 0xed, 0xfe];
    const MACHO_MAGIC_32_BE: [u8; 4] = [0xfe, 0xed, 0xfa, 0xce];
    const MACHO_MAGIC_64_BE: [u8; 4] = [0xfe, 0xed, 0xfa, 0xcf];

    fn temp_dir(name: &str) -> PathBuf {
        let dir =
            std::env::temp_dir().join(format!("sigilnest-macos-{}-{name}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    fn thin_header(
        magic: [u8; 4],
        header_len: usize,
        cputype: u32,
        little_endian: bool,
    ) -> Vec<u8> {
        let mut bytes = vec![0u8; header_len];
        bytes[..4].copy_from_slice(&magic);
        let raw = if little_endian {
            cputype.to_le_bytes()
        } else {
            cputype.to_be_bytes()
        };
        bytes[4..8].copy_from_slice(&raw);
        bytes
    }

    fn fat_header(entry_len: usize, cputypes: &[u32]) -> Vec<u8> {
        let mut bytes = vec![0u8; FAT_HEADER_LEN + cputypes.len() * entry_len];
        let magic = if entry_len == FAT_ARCH_64_ENTRY_LEN {
            [0xca, 0xfe, 0xba, 0xbf]
        } else {
            [0xca, 0xfe, 0xba, 0xbe]
        };
        bytes[..4].copy_from_slice(&magic);
        bytes[4..8].copy_from_slice(&(cputypes.len() as u32).to_be_bytes());
        for (index, cputype) in cputypes.iter().copied().enumerate() {
            let offset = FAT_HEADER_LEN + index * entry_len;
            bytes[offset..offset + 4].copy_from_slice(&cputype.to_be_bytes());
            // Payload offsets/sizes point far past the bounded prefix read by
            // `executable_macho_architectures`; the parser only needs the table.
            if entry_len == FAT_ARCH_64_ENTRY_LEN {
                bytes[offset + 8..offset + 16].copy_from_slice(&u64::MAX.to_be_bytes());
                bytes[offset + 16..offset + 24].copy_from_slice(&u64::MAX.to_be_bytes());
            } else {
                bytes[offset + 8..offset + 12].copy_from_slice(&u32::MAX.to_be_bytes());
                bytes[offset + 12..offset + 16].copy_from_slice(&u32::MAX.to_be_bytes());
            }
        }
        bytes
    }

    #[test]
    fn reports_hardware_and_process_architecture() {
        let host = host_arch();
        assert!(
            host == "arm64" || host == "x86_64",
            "unexpected host architecture: {host}"
        );
        assert_eq!(native_arch(), host);
        if rosetta_active() {
            assert!(hardware_arm64());
            assert!(process_translated());
            assert_eq!(host, "arm64");
        }
        #[cfg(not(target_os = "macos"))]
        {
            assert!(!hardware_arm64());
            assert!(!process_translated());
            assert!(!rosetta_active());
        }
    }

    #[test]
    fn parses_thin_macho_headers() {
        assert_eq!(
            macho_architectures(&thin_header(
                MACHO_MAGIC_64_LE,
                THIN_HEADER_64_LEN,
                CPU_TYPE_ARM64,
                true
            ))
            .unwrap(),
            vec!["arm64"]
        );
        assert_eq!(
            macho_architectures(&thin_header(
                MACHO_MAGIC_64_LE,
                THIN_HEADER_64_LEN,
                CPU_TYPE_X86_64,
                true
            ))
            .unwrap(),
            vec!["x86_64"]
        );
        assert_eq!(
            macho_architectures(&thin_header(
                MACHO_MAGIC_32_LE,
                THIN_HEADER_32_LEN,
                CPU_TYPE_X86,
                true
            ))
            .unwrap(),
            vec!["x86"]
        );
        assert_eq!(
            macho_architectures(&thin_header(
                MACHO_MAGIC_32_LE,
                THIN_HEADER_32_LEN,
                CPU_TYPE_ARM,
                true
            ))
            .unwrap(),
            vec!["arm32"]
        );
        assert_eq!(
            macho_architectures(&thin_header(
                MACHO_MAGIC_64_BE,
                THIN_HEADER_64_LEN,
                CPU_TYPE_X86_64,
                false
            ))
            .unwrap(),
            vec!["x86_64"]
        );
        assert_eq!(
            macho_architectures(&thin_header(
                MACHO_MAGIC_32_BE,
                THIN_HEADER_32_LEN,
                CPU_TYPE_ARM,
                false
            ))
            .unwrap(),
            vec!["arm32"]
        );
    }

    #[test]
    fn parses_universal_macho_headers() {
        let fat = fat_header(FAT_ARCH_ENTRY_LEN, &[CPU_TYPE_X86_64, CPU_TYPE_ARM64]);
        assert_eq!(macho_architectures(&fat).unwrap(), vec!["arm64", "x86_64"]);

        let with_duplicates = fat_header(
            FAT_ARCH_ENTRY_LEN,
            &[CPU_TYPE_ARM64, CPU_TYPE_X86, CPU_TYPE_ARM, CPU_TYPE_ARM64],
        );
        assert_eq!(
            macho_architectures(&with_duplicates).unwrap(),
            vec!["arm32", "arm64", "x86"]
        );

        let fat64 = fat_header(FAT_ARCH_64_ENTRY_LEN, &[CPU_TYPE_ARM64]);
        assert_eq!(macho_architectures(&fat64).unwrap(), vec!["arm64"]);
    }

    #[test]
    fn rejects_malformed_macho_headers() {
        assert_eq!(
            macho_architectures(&[]).unwrap_err().kind(),
            io::ErrorKind::UnexpectedEof
        );
        assert_eq!(
            macho_architectures(&[0xcf, 0xfa, 0xed]).unwrap_err().kind(),
            io::ErrorKind::UnexpectedEof
        );
        assert_eq!(
            macho_architectures(b"not a mach-o binary at all")
                .unwrap_err()
                .kind(),
            io::ErrorKind::InvalidData
        );

        let thin = thin_header(MACHO_MAGIC_64_LE, THIN_HEADER_64_LEN, CPU_TYPE_ARM64, true);
        assert_eq!(
            macho_architectures(&thin[..THIN_HEADER_64_LEN - 1])
                .unwrap_err()
                .kind(),
            io::ErrorKind::UnexpectedEof
        );
        let thin32 = thin_header(MACHO_MAGIC_32_LE, THIN_HEADER_32_LEN, CPU_TYPE_X86, true);
        assert_eq!(
            macho_architectures(&thin32[..THIN_HEADER_32_LEN - 1])
                .unwrap_err()
                .kind(),
            io::ErrorKind::UnexpectedEof
        );
        let unsupported = thin_header(MACHO_MAGIC_64_LE, THIN_HEADER_64_LEN, 0xdead_beef, true);
        assert_eq!(
            macho_architectures(&unsupported).unwrap_err().kind(),
            io::ErrorKind::InvalidData
        );

        assert_eq!(
            macho_architectures(&[0xca, 0xfe, 0xba, 0xbe])
                .unwrap_err()
                .kind(),
            io::ErrorKind::UnexpectedEof
        );
        let zero_archs = [0xca, 0xfe, 0xba, 0xbe, 0, 0, 0, 0];
        assert_eq!(
            macho_architectures(&zero_archs).unwrap_err().kind(),
            io::ErrorKind::InvalidData
        );
        let mut too_many = [0xca, 0xfe, 0xba, 0xbe, 0, 0, 0, 0];
        too_many[7] = (MAX_FAT_ARCHS as u8) + 1;
        assert_eq!(
            macho_architectures(&too_many).unwrap_err().kind(),
            io::ErrorKind::InvalidData
        );
        let mut truncated_table = fat_header(FAT_ARCH_ENTRY_LEN, &[CPU_TYPE_ARM64]);
        truncated_table.pop();
        assert_eq!(
            macho_architectures(&truncated_table).unwrap_err().kind(),
            io::ErrorKind::UnexpectedEof
        );
        let unsupported_fat = fat_header(FAT_ARCH_ENTRY_LEN, &[CPU_TYPE_ARM64, 0xdead_beef]);
        assert_eq!(
            macho_architectures(&unsupported_fat).unwrap_err().kind(),
            io::ErrorKind::InvalidData
        );
        // Java class files share 0xcafebabe; a short class header must not parse.
        assert_eq!(
            macho_architectures(&[0xca, 0xfe, 0xba, 0xbe, 0x00, 0x00, 0x00, 0x3d])
                .unwrap_err()
                .kind(),
            io::ErrorKind::UnexpectedEof
        );
    }

    #[test]
    fn reads_macho_architectures_from_bounded_file_prefix() {
        let dir = temp_dir("macho-file");
        let thin_path = dir.join("thin-arm64");
        fs::write(
            &thin_path,
            thin_header(MACHO_MAGIC_64_LE, THIN_HEADER_64_LEN, CPU_TYPE_ARM64, true),
        )
        .unwrap();
        assert_eq!(
            executable_macho_architectures(&thin_path).unwrap(),
            vec!["arm64"]
        );

        // A universal binary whose slice payloads live far beyond the prefix.
        let fat_path = dir.join("universal");
        let mut universal = fat_header(FAT_ARCH_ENTRY_LEN, &[CPU_TYPE_X86_64, CPU_TYPE_ARM64]);
        universal.resize(64 * 1024, 0);
        fs::write(&fat_path, &universal).unwrap();
        assert_eq!(
            executable_macho_architectures(&fat_path).unwrap(),
            vec!["arm64", "x86_64"]
        );

        let text_path = dir.join("not-macho");
        fs::write(&text_path, b"#!/bin/sh\necho hi\n").unwrap();
        assert_eq!(
            executable_macho_architectures(&text_path)
                .unwrap_err()
                .kind(),
            io::ErrorKind::InvalidData
        );

        let empty_path = dir.join("empty");
        fs::write(&empty_path, b"").unwrap();
        assert_eq!(
            executable_macho_architectures(&empty_path)
                .unwrap_err()
                .kind(),
            io::ErrorKind::UnexpectedEof
        );

        let missing = dir.join("missing");
        assert_eq!(
            executable_macho_architectures(&missing).unwrap_err().kind(),
            io::ErrorKind::NotFound
        );

        fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn extracts_app_bundle_root_lexically() {
        let found = app_bundle_root_for_exe(Path::new(
            "/Applications/SigilNest.app/Contents/MacOS/sigilnest",
        ));
        assert_eq!(found, Some(PathBuf::from("/Applications/SigilNest.app")));

        let relative = app_bundle_root_for_exe(Path::new(
            "dist/macos/SigilNest.app/Contents/MacOS/sigilnest",
        ));
        assert_eq!(relative, Some(PathBuf::from("dist/macos/SigilNest.app")));

        let bare_relative =
            app_bundle_root_for_exe(Path::new("SigilNest.app/Contents/MacOS/sigilnest"));
        assert_eq!(bare_relative, Some(PathBuf::from("SigilNest.app")));

        let spaced = app_bundle_root_for_exe(Path::new(
            "/opt/My Apps/Sigil Nest.app/Contents/MacOS/sigilnest",
        ));
        assert_eq!(spaced, Some(PathBuf::from("/opt/My Apps/Sigil Nest.app")));

        // Nonexistent paths still resolve: the helper is purely lexical.
        let lexical = app_bundle_root_for_exe(Path::new(
            "/nonexistent/Lexical.app/Contents/MacOS/sigilnest",
        ));
        assert_eq!(lexical, Some(PathBuf::from("/nonexistent/Lexical.app")));

        for candidate in [
            "/Applications/SigilNest.app/Contents/Resources/sigilnest",
            "/Applications/SigilNest.app/Contents/MacOS",
            "/Applications/SigilNest.app/Contents/MacOS/sub/sigilnest",
            "/Applications/SigilNest.app/Contents/MacOS/../MacOS/sigilnest",
            "/Applications/SigilNest.app/Contents/macOS/sigilnest",
            "/Applications/.app/Contents/MacOS/sigilnest",
            "/Applications/SigilNest.app/Contents/MacOS/",
            "/usr/bin/sigilnest",
            "sigilnest",
            "",
        ] {
            assert_eq!(
                app_bundle_root_for_exe(Path::new(candidate)),
                None,
                "unexpected bundle root for {candidate:?}"
            );
        }
    }
}
