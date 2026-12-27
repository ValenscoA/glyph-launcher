use std::fs::{self, File};
use std::io;
use std::path::{Component, Path, PathBuf};

use rune::{ContextError, Module};
use zip::ZipArchive;

const MAX_ENTRIES: usize = 20_000;
const MAX_TOTAL_UNCOMPRESSED: u64 = 1024 * 1024 * 1024;

pub fn module() -> Result<Module, ContextError> {
    let mut m = Module::with_crate_item("glyph", ["archive"])?;
    m.function("extract_zip", extract_zip).build()?;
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

        if clean.as_os_str().is_empty() {
            continue;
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
        let mut out = File::create(&output)?;
        io::copy(&mut entry, &mut out)?;
        extracted += 1;
    }

    Ok(extracted)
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
    let bytes = normalized.as_bytes();
    if bytes.len() >= 2 && bytes[0].is_ascii_alphabetic() && bytes[1] == b':' {
        return None;
    }

    let mut clean = PathBuf::new();
    for component in path.components() {
        match component {
            Component::Normal(part) => clean.push(part),
            Component::CurDir => {}
            Component::ParentDir | Component::RootDir | Component::Prefix(_) => return None,
        }
    }
    Some(clean)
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
    }

    #[test]
    fn extracts_files_and_honors_excludes() {
        let root = std::env::temp_dir().join(format!("glyph-archive-{}", std::process::id()));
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
    fn rejects_parent_traversal_entries() {
        let root = std::env::temp_dir().join(format!("glyph-archive-evil-{}", std::process::id()));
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
}
