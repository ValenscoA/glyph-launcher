use std::collections::HashSet;
use std::fs::{self, File, OpenOptions};
use std::io::{self, Read};
use std::path::{Component, Path, PathBuf};

use flate2::read::GzDecoder;
use rune::{ContextError, Module};
use tar::Archive;
use zip::ZipArchive;

const MAX_ENTRIES: usize = 20_000;
const MAX_TOTAL_UNCOMPRESSED: u64 = 1024 * 1024 * 1024;

pub fn module() -> Result<Module, ContextError> {
    let mut m = Module::with_crate_item("sigilnest", ["archive"])?;
    m.function("extract_zip", extract_zip).build()?;
    m.function("extract_tar_gz", extract_tar_gz).build()?;
    m.function("read_zip_text", read_zip_text).build()?;
    Ok(m)
}

fn extract_zip(
    archive_path: &str,
    destination: &str,
    exclude_prefixes: Vec<String>,
) -> io::Result<i64> {
    let file = File::open(archive_path)?;
    let mut archive = ZipArchive::new(file)
        .map_err(|error| io::Error::new(io::ErrorKind::InvalidData, error.to_string()))?;

    if archive.len() > MAX_ENTRIES {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            format!("archive has too many entries: {}", archive.len()),
        ));
    }

    let destination = PathBuf::from(destination);
    fs::create_dir_all(&destination)?;
    let mut extracted: i64 = 0;
    let mut total_size: u64 = 0;
    let mut seen_fold: HashSet<String> = HashSet::new();

    for index in 0..archive.len() {
        let mut entry = archive
            .by_index(index)
            .map_err(|error| io::Error::new(io::ErrorKind::InvalidData, error.to_string()))?;
        let raw_name = entry
            .name()
            .map_err(|error| io::Error::new(io::ErrorKind::InvalidData, error.to_string()))?
            .into_owned();
        let clean = safe_relative_path(&raw_name).ok_or_else(|| {
            io::Error::new(
                io::ErrorKind::InvalidData,
                format!("unsafe path in archive: {raw_name}"),
            )
        })?;
        if entry.is_symlink() {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                format!("symbolic link entry in archive: {raw_name}"),
            ));
        }

        if clean.as_os_str().is_empty() {
            continue;
        }
        if !seen_fold.insert(portable_collision_key(&clean)) {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                format!("duplicate or case-colliding path in archive: {raw_name}"),
            ));
        }

        let normalized = clean.to_string_lossy().replace('\\', "/");
        if exclude_prefixes
            .iter()
            .any(|prefix| !prefix.is_empty() && normalized.starts_with(prefix))
        {
            continue;
        }

        let output = destination.join(&clean);
        if entry.is_dir() {
            fs::create_dir_all(&output)?;
            continue;
        }

        total_size = total_size
            .checked_add(entry.size())
            .filter(|size| *size <= MAX_TOTAL_UNCOMPRESSED)
            .ok_or_else(|| {
                io::Error::new(
                    io::ErrorKind::InvalidData,
                    "archive exceeds uncompressed size limit",
                )
            })?;

        if let Some(parent) = output.parent() {
            fs::create_dir_all(parent)?;
        }
        let mut out = OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(&output)
            .map_err(|error| {
                io::Error::new(
                    error.kind(),
                    format!(
                        "cannot create extracted file '{}': {error}",
                        output.display()
                    ),
                )
            })?;
        let copied = io::copy(&mut entry, &mut out)?;
        if copied != entry.size() {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                format!(
                    "archive entry '{raw_name}' size mismatch: expected {}, extracted {copied}",
                    entry.size()
                ),
            ));
        }
        extracted += 1;
    }

    Ok(extracted)
}

fn read_zip_text(archive_path: &str, entry_name: &str, max_bytes: i64) -> io::Result<String> {
    if !(1..=1024 * 1024).contains(&max_bytes) {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "text entry size limit must be between 1 and 1048576 bytes",
        ));
    }
    let safe = safe_relative_path(entry_name).ok_or_else(|| {
        io::Error::new(
            io::ErrorKind::InvalidInput,
            "archive entry name must be a safe relative path",
        )
    })?;
    let file = File::open(archive_path)?;
    let mut archive = ZipArchive::new(file)
        .map_err(|error| io::Error::new(io::ErrorKind::InvalidData, error.to_string()))?;
    if archive.len() > MAX_ENTRIES {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            format!("archive has too many entries: {}", archive.len()),
        ));
    }
    let normalized = safe.to_string_lossy().replace('\\', "/");
    let mut entry = archive
        .by_name(&normalized)
        .map_err(|error| io::Error::new(io::ErrorKind::InvalidData, error.to_string()))?;
    if entry.is_symlink() {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            "archive text entry must not be a symlink",
        ));
    }
    if entry.size() > max_bytes as u64 {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            format!("archive text entry exceeds the {max_bytes}-byte limit"),
        ));
    }
    let mut bytes = Vec::new();
    entry
        .by_ref()
        .take(max_bytes as u64 + 1)
        .read_to_end(&mut bytes)?;
    if bytes.len() as u64 > max_bytes as u64 {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            format!("archive text entry exceeds the {max_bytes}-byte limit"),
        ));
    }
    String::from_utf8(bytes).map_err(|_| {
        io::Error::new(
            io::ErrorKind::InvalidData,
            "archive text entry is not valid UTF-8",
        )
    })
}

fn extract_tar_gz(
    archive_path: &str,
    destination: &str,
    exclude_prefixes: Vec<String>,
) -> io::Result<i64> {
    let file = File::open(archive_path)?;
    let decoder = GzDecoder::new(file);
    let mut archive = Archive::new(decoder);
    let destination = PathBuf::from(destination);
    fs::create_dir_all(&destination)?;
    let entries = archive
        .entries()
        .map_err(|error| io::Error::new(io::ErrorKind::InvalidData, error.to_string()))?;
    let mut extracted: i64 = 0;
    let mut total_size: u64 = 0;
    let mut entry_count: usize = 0;
    let mut seen: HashSet<String> = HashSet::new();
    let mut pending_links: Vec<(PathBuf, String)> = Vec::new();

    for next in entries {
        let mut entry =
            next.map_err(|error| io::Error::new(io::ErrorKind::InvalidData, error.to_string()))?;
        entry_count += 1;
        if entry_count > MAX_ENTRIES {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                format!("archive has more than {MAX_ENTRIES} entries"),
            ));
        }
        let raw_bytes = entry.path_bytes();
        let raw_name = std::str::from_utf8(&raw_bytes)
            .map_err(|_| {
                io::Error::new(
                    io::ErrorKind::InvalidData,
                    "archive entry path is not valid UTF-8",
                )
            })?
            .to_string();
        let clean = safe_relative_path(&raw_name).ok_or_else(|| {
            io::Error::new(
                io::ErrorKind::InvalidData,
                format!("unsafe path in archive: {raw_name}"),
            )
        })?;
        if clean.as_os_str().is_empty() {
            continue;
        }
        if !seen.insert(portable_collision_key(&clean)) {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                format!("duplicate or case-colliding path in archive: {raw_name}"),
            ));
        }

        let normalized = clean.to_string_lossy().replace('\\', "/");
        if exclude_prefixes
            .iter()
            .any(|prefix| !prefix.is_empty() && normalized.starts_with(prefix))
        {
            continue;
        }

        let entry_type = entry.header().entry_type();
        let output = destination.join(&clean);
        if entry_type.is_dir() {
            fs::create_dir_all(&output)?;
            continue;
        }
        if entry_type.is_symlink() {
            if !cfg!(unix) {
                return Err(io::Error::new(
                    io::ErrorKind::InvalidData,
                    format!("symbolic link entry is unsupported on this platform: {raw_name}"),
                ));
            }
            let target_bytes = entry.link_name_bytes().ok_or_else(|| {
                io::Error::new(
                    io::ErrorKind::InvalidData,
                    format!("symbolic link entry has no target: {raw_name}"),
                )
            })?;
            let target = std::str::from_utf8(&target_bytes)
                .map_err(|_| {
                    io::Error::new(
                        io::ErrorKind::InvalidData,
                        format!("symbolic link target is not valid UTF-8: {raw_name}"),
                    )
                })?
                .to_string();
            if resolve_symlink_target(&clean, &target).is_none() {
                return Err(io::Error::new(
                    io::ErrorKind::InvalidData,
                    format!("unsafe symbolic link target in archive: {raw_name} -> {target}"),
                ));
            }
            pending_links.push((clean, target));
            continue;
        }
        if !entry_type.is_file() {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                format!("unsupported entry type in archive: {raw_name}"),
            ));
        }

        let declared_size = entry.size();
        total_size = total_size
            .checked_add(declared_size)
            .filter(|size| *size <= MAX_TOTAL_UNCOMPRESSED)
            .ok_or_else(|| {
                io::Error::new(
                    io::ErrorKind::InvalidData,
                    "archive exceeds uncompressed size limit",
                )
            })?;

        if let Some(parent) = output.parent() {
            fs::create_dir_all(parent)?;
        }
        let mut out = OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(&output)
            .map_err(|error| {
                io::Error::new(
                    error.kind(),
                    format!(
                        "cannot create extracted file '{}': {error}",
                        output.display()
                    ),
                )
            })?;
        let copied = io::copy(&mut entry, &mut out)?;
        if copied != declared_size {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                format!(
                    "archive entry '{raw_name}' size mismatch: expected {declared_size}, extracted {copied}"
                ),
            ));
        }
        drop(out);
        let mode = entry.header().mode().unwrap_or(0o644);
        apply_file_mode(&output, mode)?;
        extracted += 1;
    }

    #[cfg(unix)]
    {
        let destination_canon = fs::canonicalize(&destination)?;
        for (link_path, target) in pending_links {
            let resolved = resolve_symlink_target(&link_path, &target).ok_or_else(|| {
                io::Error::new(
                    io::ErrorKind::InvalidData,
                    format!(
                        "unsafe symbolic link target in archive: {} -> {target}",
                        link_path.display()
                    ),
                )
            })?;
            let target_path = destination.join(&resolved);
            let target_meta = fs::symlink_metadata(&target_path).map_err(|error| {
                io::Error::new(
                    io::ErrorKind::InvalidData,
                    format!(
                        "symbolic link target '{}' is missing or unreadable: {error}",
                        target_path.display()
                    ),
                )
            })?;
            if target_meta.file_type().is_symlink() {
                return Err(io::Error::new(
                    io::ErrorKind::InvalidData,
                    format!(
                        "symbolic link target must not itself be a symbolic link: '{}'",
                        target_path.display()
                    ),
                ));
            }
            let target_canon = fs::canonicalize(&target_path)?;
            if !target_canon.starts_with(&destination_canon) {
                return Err(io::Error::new(
                    io::ErrorKind::InvalidData,
                    format!(
                        "symbolic link target escapes destination: {} -> {target}",
                        link_path.display()
                    ),
                ));
            }
            let output = destination.join(&link_path);
            if fs::symlink_metadata(&output).is_ok() {
                return Err(io::Error::new(
                    io::ErrorKind::AlreadyExists,
                    format!("symbolic link destination exists: {}", output.display()),
                ));
            }
            if let Some(parent) = output.parent() {
                fs::create_dir_all(parent)?;
            }
            std::os::unix::fs::symlink(Path::new(&target), &output)?;
            extracted += 1;
        }
    }
    #[cfg(not(unix))]
    {
        // Symbolic link entries are rejected above on non-Unix targets, so no
        // pending links can exist here; keep the binding used without creating
        // an unreachable loop body.
        let _ = pending_links;
    }

    Ok(extracted)
}

fn resolve_symlink_target(link_path: &Path, target: &str) -> Option<PathBuf> {
    if target.is_empty()
        || target.starts_with('/')
        || target.contains('\\')
        || target.contains(':')
        || target.bytes().any(|byte| byte < 0x20 || byte == 0x7f)
    {
        return None;
    }
    let parent = link_path.parent()?;
    let mut parts: Vec<std::ffi::OsString> = Vec::new();
    for component in parent.components() {
        match component {
            Component::Normal(part) => parts.push(part.to_os_string()),
            Component::CurDir => {}
            _ => return None,
        }
    }
    for component in Path::new(target).components() {
        match component {
            Component::Normal(part) => parts.push(part.to_os_string()),
            Component::CurDir => {}
            Component::ParentDir => {
                parts.pop()?;
            }
            Component::RootDir | Component::Prefix(_) => return None,
        }
    }
    if parts.is_empty() {
        return None;
    }
    let mut resolved = PathBuf::new();
    for part in parts {
        resolved.push(part);
    }
    Some(resolved)
}

fn apply_file_mode(path: &Path, mode: u32) -> io::Result<()> {
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let sanitized = if mode & 0o777 == 0 {
            0o644
        } else {
            (mode & 0o755) | 0o600
        };
        fs::set_permissions(path, fs::Permissions::from_mode(sanitized))?;
    }
    #[cfg(not(unix))]
    {
        let _ = (path, mode);
    }
    Ok(())
}

fn safe_relative_path(name: &str) -> Option<PathBuf> {
    if name.is_empty() {
        return None;
    }

    let normalized = name.replace('\\', "/");
    let path = Path::new(&normalized);
    if path.is_absolute() || normalized.starts_with('/') {
        return None;
    }
    if normalized.bytes().any(|byte| byte < 0x20 || byte == 0x7f) || normalized.contains(':') {
        return None;
    }

    let mut clean = PathBuf::new();
    for component in path.components() {
        match component {
            Component::Normal(part) => {
                let text = part.to_str()?;
                if is_windows_unsafe_component(text) {
                    return None;
                }
                clean.push(part);
            }
            Component::CurDir => {}
            Component::ParentDir | Component::RootDir | Component::Prefix(_) => return None,
        }
    }
    Some(clean)
}

fn is_windows_unsafe_component(component: &str) -> bool {
    if component.ends_with('.') || component.ends_with(' ') {
        return true;
    }
    let stem = component
        .split('.')
        .next()
        .unwrap_or(component)
        .to_ascii_uppercase();
    matches!(
        stem.as_str(),
        "CON" | "PRN" | "AUX" | "NUL" | "CONIN$" | "CONOUT$" | "CLOCK$"
    ) || (stem.len() == 4
        && (stem.starts_with("COM") || stem.starts_with("LPT"))
        && stem.as_bytes()[3].is_ascii_digit()
        && stem.as_bytes()[3] != b'0')
}

fn portable_collision_key(path: &Path) -> String {
    path.to_string_lossy().replace('\\', "/").to_lowercase()
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::{Cursor, Write};
    use zip::write::SimpleFileOptions;

    fn build_zip(entries: &[(&str, &[u8])]) -> Vec<u8> {
        let cursor = Cursor::new(Vec::new());
        let mut writer = zip::ZipWriter::new(cursor);
        let options =
            SimpleFileOptions::default().compression_method(zip::CompressionMethod::Deflated);
        for (name, bytes) in entries {
            writer.start_file(*name, options).unwrap();
            writer.write_all(bytes).unwrap();
        }
        writer.finish().unwrap().into_inner()
    }

    #[test]
    fn validates_relative_paths() {
        assert!(safe_relative_path("a/b/c.dll").is_some());
        assert!(safe_relative_path("../evil").is_none());
        assert!(safe_relative_path("a/../../evil").is_none());
        assert!(safe_relative_path("/etc/passwd").is_none());
        assert!(safe_relative_path("C:\\Windows\\evil.dll").is_none());
        assert_eq!(
            safe_relative_path("a\\b"),
            Some(PathBuf::from("a").join("b"))
        );
        assert!(safe_relative_path("").is_none());
        assert!(safe_relative_path("C:evil.dll").is_none());
        assert!(safe_relative_path("a/C:evil.dll").is_none());
        assert!(safe_relative_path("a/b\0c").is_none());
        assert!(safe_relative_path("CON").is_none());
        assert!(safe_relative_path("nested/aux.txt").is_none());
        assert!(safe_relative_path("CONIN$").is_none());
        assert!(safe_relative_path("trailing.").is_none());
        assert!(safe_relative_path("trailing ").is_none());
        assert_eq!(
            portable_collision_key(Path::new("Textures/Stone.png")),
            portable_collision_key(Path::new("textures/stone.PNG"))
        );
    }

    #[test]
    fn rejects_case_colliding_entries() {
        let root =
            std::env::temp_dir().join(format!("sigilnest-archive-case-{}", std::process::id()));
        let _ = fs::remove_dir_all(&root);
        fs::create_dir_all(&root).unwrap();
        let archive_path = root.join("case.zip");
        fs::write(
            &archive_path,
            build_zip(&[("Textures/stone.png", b"a"), ("textures/STONE.PNG", b"b")]),
        )
        .unwrap();
        let out = root.join("out");
        let error = extract_zip(
            &archive_path.to_string_lossy(),
            &out.to_string_lossy(),
            Vec::new(),
        )
        .expect_err("case-colliding entries must be rejected");
        assert_eq!(error.kind(), io::ErrorKind::InvalidData);
        fs::remove_dir_all(&root).unwrap();
    }

    #[test]
    fn extracts_files_and_honors_excludes() {
        let root = std::env::temp_dir().join(format!("sigilnest-archive-{}", std::process::id()));
        let _ = fs::remove_dir_all(&root);
        fs::create_dir_all(&root).unwrap();
        let archive_path = root.join("natives.jar");
        fs::write(
            &archive_path,
            build_zip(&[
                ("linux/x64/libtest.so", b"native-bytes"),
                ("META-INF/MANIFEST.MF", b"manifest"),
                ("skip/ignored.txt", b"ignored"),
            ]),
        )
        .unwrap();

        let out = root.join("out");
        let extracted = extract_zip(
            &archive_path.to_string_lossy(),
            &out.to_string_lossy(),
            vec!["META-INF/".to_string(), "skip/".to_string()],
        )
        .unwrap();
        assert_eq!(extracted, 1);
        assert_eq!(
            fs::read(out.join("linux/x64/libtest.so")).unwrap(),
            b"native-bytes"
        );
        assert!(!out.join("META-INF/MANIFEST.MF").exists());
        assert!(!out.join("skip/ignored.txt").exists());
        fs::remove_dir_all(&root).unwrap();
    }

    #[test]
    fn rejects_symlink_entries() {
        let root =
            std::env::temp_dir().join(format!("sigilnest-archive-symlink-{}", std::process::id()));
        let _ = fs::remove_dir_all(&root);
        fs::create_dir_all(&root).unwrap();
        let archive_path = root.join("symlink.zip");
        let cursor = Cursor::new(Vec::new());
        let mut writer = zip::ZipWriter::new(cursor);
        let options =
            SimpleFileOptions::default().compression_method(zip::CompressionMethod::Stored);
        writer.add_symlink("link", "/etc/passwd", options).unwrap();
        let bytes = writer.finish().unwrap().into_inner();
        fs::write(&archive_path, bytes).unwrap();
        let out = root.join("out");
        let error = extract_zip(
            &archive_path.to_string_lossy(),
            &out.to_string_lossy(),
            Vec::new(),
        )
        .expect_err("symlink entry must be rejected");
        assert_eq!(error.kind(), io::ErrorKind::InvalidData);
        assert!(!out.join("link").exists());
        fs::remove_dir_all(&root).unwrap();
    }

    #[test]
    fn rejects_existing_destination_files_without_overwriting() {
        let root =
            std::env::temp_dir().join(format!("sigilnest-archive-existing-{}", std::process::id()));
        let _ = fs::remove_dir_all(&root);
        fs::create_dir_all(&root).unwrap();
        let archive_path = root.join("existing.zip");
        fs::write(&archive_path, build_zip(&[("same.txt", b"from-archive")])).unwrap();
        let out = root.join("out");
        fs::create_dir_all(&out).unwrap();
        fs::write(out.join("same.txt"), b"preexisting").unwrap();
        let error = extract_zip(
            &archive_path.to_string_lossy(),
            &out.to_string_lossy(),
            Vec::new(),
        )
        .expect_err("existing destination file must not be overwritten");
        assert_eq!(error.kind(), io::ErrorKind::AlreadyExists);
        assert_eq!(fs::read(out.join("same.txt")).unwrap(), b"preexisting");
        fs::remove_dir_all(&root).unwrap();
    }

    #[test]
    fn rejects_parent_traversal_entries() {
        let root =
            std::env::temp_dir().join(format!("sigilnest-archive-evil-{}", std::process::id()));
        let _ = fs::remove_dir_all(&root);
        fs::create_dir_all(&root).unwrap();
        let archive_path = root.join("evil.zip");
        let bytes = build_zip(&[("../escape.txt", b"nope")]);
        fs::write(&archive_path, bytes).unwrap();
        let out = root.join("out");
        let error = extract_zip(
            &archive_path.to_string_lossy(),
            &out.to_string_lossy(),
            Vec::new(),
        )
        .expect_err("parent traversal must be rejected");
        assert_eq!(error.kind(), io::ErrorKind::InvalidData);
        assert!(!root.join("escape.txt").exists());
        fs::remove_dir_all(&root).unwrap();
    }

    struct TarTestEntry<'a> {
        name: &'a str,
        kind: tar::EntryType,
        mode: u32,
        data: &'a [u8],
        link: &'a str,
    }

    fn build_tar_gz(entries: &[TarTestEntry]) -> Vec<u8> {
        let encoder = flate2::write::GzEncoder::new(Vec::new(), flate2::Compression::default());
        let mut builder = tar::Builder::new(encoder);
        for entry in entries {
            let mut header = tar::Header::new_gnu();
            {
                let gnu = header.as_gnu_mut().unwrap();
                let name = entry.name.as_bytes();
                gnu.name[..name.len()].copy_from_slice(name);
                if !entry.link.is_empty() {
                    let link = entry.link.as_bytes();
                    gnu.linkname[..link.len()].copy_from_slice(link);
                }
            }
            header.set_entry_type(entry.kind);
            header.set_size(entry.data.len() as u64);
            header.set_mode(entry.mode);
            header.set_cksum();
            builder.append(&header, entry.data).unwrap();
        }
        builder.into_inner().unwrap().finish().unwrap()
    }

    fn tar_temp(tag: &str) -> PathBuf {
        let root = std::env::temp_dir().join(format!("sigilnest-tar-{tag}-{}", std::process::id()));
        let _ = fs::remove_dir_all(&root);
        fs::create_dir_all(&root).unwrap();
        root
    }

    #[test]
    fn extracts_tar_gz_files_and_executable_modes() {
        let root = tar_temp("files");
        let archive_path = root.join("jdk.tar.gz");
        let bytes = build_tar_gz(&[
            TarTestEntry {
                name: "jdk-21/",
                kind: tar::EntryType::Directory,
                mode: 0o755,
                data: b"",
                link: "",
            },
            TarTestEntry {
                name: "jdk-21/bin/tool",
                kind: tar::EntryType::Regular,
                mode: 0o755,
                data: b"#!/bin/sh\n",
                link: "",
            },
            TarTestEntry {
                name: "jdk-21/release",
                kind: tar::EntryType::Regular,
                mode: 0o644,
                data: b"JAVA_VERSION=\"21\"\n",
                link: "",
            },
        ]);
        fs::write(&archive_path, bytes).unwrap();
        let out = root.join("out");
        let extracted = extract_tar_gz(
            &archive_path.to_string_lossy(),
            &out.to_string_lossy(),
            Vec::new(),
        )
        .unwrap();
        assert_eq!(extracted, 2);
        assert_eq!(
            fs::read(out.join("jdk-21/bin/tool")).unwrap(),
            b"#!/bin/sh\n"
        );
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let mode = fs::metadata(out.join("jdk-21/bin/tool"))
                .unwrap()
                .permissions()
                .mode();
            assert_ne!(mode & 0o111, 0);
        }
        fs::remove_dir_all(&root).unwrap();
    }

    #[test]
    fn tar_gz_rejects_traversal_duplicates_and_existing_files() {
        let root = tar_temp("reject");
        let traversal = root.join("traversal.tar.gz");
        fs::write(
            &traversal,
            build_tar_gz(&[TarTestEntry {
                name: "../escape.txt",
                kind: tar::EntryType::Regular,
                mode: 0o644,
                data: b"nope",
                link: "",
            }]),
        )
        .unwrap();
        let out = root.join("out-traversal");
        let error = extract_tar_gz(
            &traversal.to_string_lossy(),
            &out.to_string_lossy(),
            Vec::new(),
        )
        .expect_err("tar traversal must be rejected");
        assert_eq!(error.kind(), io::ErrorKind::InvalidData);
        assert!(!root.join("escape.txt").exists());

        let duplicate = root.join("duplicate.tar.gz");
        fs::write(
            &duplicate,
            build_tar_gz(&[
                TarTestEntry {
                    name: "jdk/one.txt",
                    kind: tar::EntryType::Regular,
                    mode: 0o644,
                    data: b"one",
                    link: "",
                },
                TarTestEntry {
                    name: "jdk/one.txt",
                    kind: tar::EntryType::Regular,
                    mode: 0o644,
                    data: b"two",
                    link: "",
                },
            ]),
        )
        .unwrap();
        let duplicate_out = root.join("out-duplicate");
        let error = extract_tar_gz(
            &duplicate.to_string_lossy(),
            &duplicate_out.to_string_lossy(),
            Vec::new(),
        )
        .expect_err("duplicate tar entries must be rejected");
        assert_eq!(error.kind(), io::ErrorKind::InvalidData);

        let existing = root.join("existing.tar.gz");
        fs::write(
            &existing,
            build_tar_gz(&[TarTestEntry {
                name: "jdk/existing.txt",
                kind: tar::EntryType::Regular,
                mode: 0o644,
                data: b"from-archive",
                link: "",
            }]),
        )
        .unwrap();
        let existing_out = root.join("out-existing");
        fs::create_dir_all(existing_out.join("jdk")).unwrap();
        fs::write(existing_out.join("jdk/existing.txt"), b"preexisting").unwrap();
        let error = extract_tar_gz(
            &existing.to_string_lossy(),
            &existing_out.to_string_lossy(),
            Vec::new(),
        )
        .expect_err("existing tar destination file must not be overwritten");
        assert_eq!(error.kind(), io::ErrorKind::AlreadyExists);
        assert_eq!(
            fs::read(existing_out.join("jdk/existing.txt")).unwrap(),
            b"preexisting"
        );
        fs::remove_dir_all(&root).unwrap();
    }

    #[test]
    fn tar_gz_rejects_hardlinks_and_unsafe_symlinks() {
        let root = tar_temp("links");
        let hardlink = root.join("hardlink.tar.gz");
        fs::write(
            &hardlink,
            build_tar_gz(&[TarTestEntry {
                name: "jdk/hardlink",
                kind: tar::EntryType::Link,
                mode: 0o644,
                data: b"",
                link: "jdk/target",
            }]),
        )
        .unwrap();
        let error = extract_tar_gz(
            &hardlink.to_string_lossy(),
            &root.join("out-hardlink").to_string_lossy(),
            Vec::new(),
        )
        .expect_err("hard link entries must be rejected");
        assert_eq!(error.kind(), io::ErrorKind::InvalidData);

        let escaping = root.join("escaping.tar.gz");
        fs::write(
            &escaping,
            build_tar_gz(&[TarTestEntry {
                name: "jdk/evil-link",
                kind: tar::EntryType::Symlink,
                mode: 0o777,
                data: b"",
                link: "../../outside",
            }]),
        )
        .unwrap();
        let error = extract_tar_gz(
            &escaping.to_string_lossy(),
            &root.join("out-escaping").to_string_lossy(),
            Vec::new(),
        )
        .expect_err("escaping symlink must be rejected");
        assert_eq!(error.kind(), io::ErrorKind::InvalidData);
        fs::remove_dir_all(&root).unwrap();
    }

    #[test]
    fn reads_bounded_zip_text_entries() {
        let root =
            std::env::temp_dir().join(format!("sigilnest-archive-text-{}", std::process::id()));
        let _ = fs::remove_dir_all(&root);
        fs::create_dir_all(&root).unwrap();
        let archive_path = root.join("text.zip");
        let bytes = build_zip(&[
            (
                "META-INF/MANIFEST.MF",
                b"Manifest-Version: 1.0\nMain-Class: a.b.Main\n",
            ),
            ("large.txt", &[b'x'; 128]),
        ]);
        fs::write(&archive_path, bytes).unwrap();
        let archive_text = archive_path.to_string_lossy().into_owned();
        let manifest = read_zip_text(&archive_text, "META-INF/MANIFEST.MF", 1024).unwrap();
        assert!(manifest.contains("Main-Class: a.b.Main"));
        let error = read_zip_text(&archive_text, "large.txt", 64).expect_err("size limit");
        assert_eq!(error.kind(), io::ErrorKind::InvalidData);
        let error = read_zip_text(&archive_text, "../escape", 1024).expect_err("traversal");
        assert_eq!(error.kind(), io::ErrorKind::InvalidInput);
        let error = read_zip_text(&archive_text, "missing.txt", 1024).expect_err("missing");
        assert_eq!(error.kind(), io::ErrorKind::InvalidData);
        fs::remove_dir_all(&root).unwrap();
    }

    #[cfg(unix)]
    #[test]
    fn tar_gz_extracts_safe_internal_symlinks() {
        let root = tar_temp("safe-link");
        let archive_path = root.join("jdk.tar.gz");
        fs::write(
            &archive_path,
            build_tar_gz(&[
                TarTestEntry {
                    name: "jdk/legal/java.base/LICENSE",
                    kind: tar::EntryType::Regular,
                    mode: 0o644,
                    data: b"license-text",
                    link: "",
                },
                TarTestEntry {
                    name: "jdk/legal/java.xml/LICENSE",
                    kind: tar::EntryType::Symlink,
                    mode: 0o777,
                    data: b"",
                    link: "../java.base/LICENSE",
                },
            ]),
        )
        .unwrap();
        let out = root.join("out");
        let extracted = extract_tar_gz(
            &archive_path.to_string_lossy(),
            &out.to_string_lossy(),
            Vec::new(),
        )
        .unwrap();
        assert_eq!(extracted, 2);
        let link = out.join("jdk/legal/java.xml/LICENSE");
        assert!(fs::symlink_metadata(&link)
            .unwrap()
            .file_type()
            .is_symlink());
        assert_eq!(fs::read(&link).unwrap(), b"license-text");
        fs::remove_dir_all(&root).unwrap();
    }
}
