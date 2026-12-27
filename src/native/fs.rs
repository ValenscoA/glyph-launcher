use std::fs;
use std::io::{self, Write};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};

use rune::{ContextError, Module};

static TEMP_COUNTER: AtomicU64 = AtomicU64::new(0);

pub fn module() -> Result<Module, ContextError> {
    let mut m = Module::with_crate_item("glyph", ["fs"])?;
    m.function("join_path", join_path).build()?;
    m.function("parent_dir", parent_dir).build()?;
    m.function("file_name", file_name).build()?;
    m.function("read_to_string", read_to_string).build()?;
    m.function("write_string", write_string).build()?;
    m.function("exists", exists).build()?;
    m.function("is_file", is_file).build()?;
    m.function("is_dir", is_dir).build()?;
    m.function("create_dir_all", create_dir_all).build()?;
    m.function("list_dir", list_dir).build()?;
    m.function("remove_file", remove_file).build()?;
    m.function("remove_dir_all", remove_dir_all).build()?;
    m.function("canonicalize", canonicalize).build()?;
    m.function("file_size", file_size).build()?;
    Ok(m)
}

fn join_path(base: &str, child: &str) -> String {
    PathBuf::from(base)
        .join(child)
        .to_string_lossy()
        .into_owned()
}

fn parent_dir(path: &str) -> Option<String> {
    Path::new(path)
        .parent()
        .filter(|p| !p.as_os_str().is_empty())
        .map(|p| p.to_string_lossy().into_owned())
}

fn file_name(path: &str) -> Option<String> {
    Path::new(path)
        .file_name()
        .map(|name| name.to_string_lossy().into_owned())
}

fn read_to_string(path: &str) -> io::Result<String> {
    fs::read_to_string(path)
}

fn write_string(path: &str, contents: &str) -> io::Result<()> {
    let path = PathBuf::from(path);
    if let Some(parent) = path.parent() {
        if !parent.as_os_str().is_empty() {
            fs::create_dir_all(parent)?;
        }
    }

    let tmp = temp_sibling(&path);
    let result = (|| -> io::Result<()> {
        let mut file = fs::File::create(&tmp)?;
        file.write_all(contents.as_bytes())?;
        file.flush()?;
        drop(file);

        match fs::rename(&tmp, &path) {
            Ok(()) => Ok(()),
            Err(rename_error) => {
                if path.exists() {
                    fs::remove_file(&path)?;
                    fs::rename(&tmp, &path).map_err(|_| rename_error)
                } else {
                    Err(rename_error)
                }
            }
        }
    })();

    if result.is_err() {
        let _ = fs::remove_file(&tmp);
    }
    result
}

fn temp_sibling(path: &Path) -> PathBuf {
    let name = path
        .file_name()
        .and_then(|name| name.to_str())
        .unwrap_or("glyph");
    let counter = TEMP_COUNTER.fetch_add(1, Ordering::Relaxed);
    path.with_file_name(format!(".{name}.tmp-{}-{counter}", std::process::id()))
}

fn exists(path: &str) -> bool {
    Path::new(path).exists()
}

fn is_file(path: &str) -> bool {
    Path::new(path).is_file()
}

fn is_dir(path: &str) -> bool {
    Path::new(path).is_dir()
}

fn create_dir_all(path: &str) -> io::Result<()> {
    fs::create_dir_all(path)
}

fn list_dir(path: &str) -> io::Result<Vec<String>> {
    let mut entries = Vec::new();
    for entry in fs::read_dir(path)? {
        let entry = entry?;
        entries.push(entry.path().to_string_lossy().into_owned());
    }
    entries.sort();
    Ok(entries)
}

fn remove_file(path: &str) -> io::Result<()> {
    fs::remove_file(path)
}

fn remove_dir_all(path: &str) -> io::Result<()> {
    fs::remove_dir_all(path)
}

fn canonicalize(path: &str) -> io::Result<String> {
    Ok(fs::canonicalize(path)?.to_string_lossy().into_owned())
}

fn file_size(path: &str) -> io::Result<i64> {
    let size = fs::metadata(path)?.len();
    i64::try_from(size).map_err(|_| io::Error::new(io::ErrorKind::InvalidData, "file is too large"))
}
