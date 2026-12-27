use std::fs::{self, File};
use std::io::{self, Read};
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

#[allow(dead_code)]
fn _assert_read_is_object_safe(_: &mut dyn Read) {}
