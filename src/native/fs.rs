use std::fs::{self, File, OpenOptions};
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
    m.function("rename", rename).build()?;
    m.function("canonicalize", canonicalize).build()?;
    m.function("file_size", file_size).build()?;
    m.function("set_private_permissions", set_private_permissions)
        .build()?;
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

    let (tmp, mut file) = create_temp_sibling(&path)?;
    let write_result = (|| -> io::Result<()> {
        file.write_all(contents.as_bytes())?;
        file.flush()?;
        file.sync_all()?;
        Ok(())
    })();
    drop(file);
    if let Err(error) = write_result {
        let _ = fs::remove_file(&tmp);
        return Err(error);
    }

    let result = replace_file(&tmp, &path);
    if result.is_err() {
        let _ = fs::remove_file(&tmp);
    }
    result
}

fn create_temp_sibling(path: &Path) -> io::Result<(PathBuf, File)> {
    let name = path
        .file_name()
        .and_then(|name| name.to_str())
        .unwrap_or("glyph");
    for _ in 0..100 {
        let counter = TEMP_COUNTER.fetch_add(1, Ordering::Relaxed);
        let tmp = path.with_file_name(format!(".{name}.tmp-{}-{counter}", std::process::id()));
        match OpenOptions::new().write(true).create_new(true).open(&tmp) {
            Ok(file) => return Ok((tmp, file)),
            Err(error) if error.kind() == io::ErrorKind::AlreadyExists => continue,
            Err(error) => return Err(error),
        }
    }
    Err(io::Error::new(
        io::ErrorKind::AlreadyExists,
        "could not create a unique temporary file",
    ))
}

fn unique_backup_sibling(path: &Path) -> io::Result<PathBuf> {
    let name = path
        .file_name()
        .and_then(|name| name.to_str())
        .unwrap_or("glyph");
    for _ in 0..100 {
        let counter = TEMP_COUNTER.fetch_add(1, Ordering::Relaxed);
        let backup = path.with_file_name(format!(".{name}.bak-{}-{counter}", std::process::id()));
        if fs::symlink_metadata(&backup).is_err() {
            return Ok(backup);
        }
    }
    Err(io::Error::new(
        io::ErrorKind::AlreadyExists,
        "could not create a unique backup path",
    ))
}

fn replace_file(tmp: &Path, path: &Path) -> io::Result<()> {
    match fs::rename(tmp, path) {
        Ok(()) => Ok(()),
        Err(rename_error) => {
            if fs::symlink_metadata(path).is_err() {
                return Err(rename_error);
            }
            let backup = unique_backup_sibling(path)?;
            fs::rename(path, &backup)?;
            match fs::rename(tmp, path) {
                Ok(()) => {
                    let _ = fs::remove_file(&backup);
                    Ok(())
                }
                Err(replace_error) => {
                    let restored = fs::rename(&backup, path);
                    if restored.is_err() {
                        return Err(io::Error::new(
                            replace_error.kind(),
                            format!(
                                "cannot replace '{}': {replace_error}; failed to restore backup '{}'",
                                path.display(),
                                backup.display()
                            ),
                        ));
                    }
                    Err(replace_error)
                }
            }
        }
    }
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

fn rename(from: &str, to: &str) -> io::Result<()> {
    fs::rename(from, to)
}

fn canonicalize(path: &str) -> io::Result<String> {
    Ok(fs::canonicalize(path)?.to_string_lossy().into_owned())
}

fn file_size(path: &str) -> io::Result<i64> {
    let size = fs::metadata(path)?.len();
    i64::try_from(size).map_err(|_| io::Error::new(io::ErrorKind::InvalidData, "file is too large"))
}

fn set_private_permissions(path: &str) -> io::Result<()> {
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let mut permissions = fs::metadata(path)?.permissions();
        permissions.set_mode(0o600);
        fs::set_permissions(path, permissions)?;
    }
    #[cfg(not(unix))]
    {
        let _ = path;
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn temp_root(tag: &str) -> PathBuf {
        let counter = TEMP_COUNTER.fetch_add(1, Ordering::Relaxed);
        let root =
            std::env::temp_dir().join(format!("glyph-fs-{tag}-{}-{counter}", std::process::id()));
        let _ = fs::remove_dir_all(&root);
        fs::create_dir_all(&root).unwrap();
        root
    }

    #[test]
    fn writes_and_overwrites_atomically() {
        let root = temp_root("write");
        let target = root.join("nested/config.toml");
        write_string(&target.to_string_lossy(), "first").unwrap();
        assert_eq!(read_to_string(&target.to_string_lossy()).unwrap(), "first");
        assert_eq!(file_size(&target.to_string_lossy()).unwrap(), 5);

        write_string(&target.to_string_lossy(), "second").unwrap();
        assert_eq!(read_to_string(&target.to_string_lossy()).unwrap(), "second");
        let entries = list_dir(&root.join("nested").to_string_lossy()).unwrap();
        assert_eq!(entries, vec![target.to_string_lossy().into_owned()]);
        fs::remove_dir_all(&root).unwrap();
    }

    #[test]
    fn creates_distinct_exclusive_temporary_files() {
        let root = temp_root("exclusive");
        let target = root.join("target.toml");
        let (first_path, first) = create_temp_sibling(&target).unwrap();
        let (second_path, second) = create_temp_sibling(&target).unwrap();
        assert_ne!(first_path, second_path);
        assert!(first_path.is_file());
        assert!(second_path.is_file());
        drop(first);
        drop(second);
        assert_eq!(list_dir(&root.to_string_lossy()).unwrap().len(), 2);
        fs::remove_dir_all(&root).unwrap();
    }

    #[cfg(unix)]
    #[test]
    fn sets_private_permissions_on_unix() {
        use std::os::unix::fs::PermissionsExt;
        let root = temp_root("permissions");
        let path = root.join("accounts.json");
        write_string(&path.to_string_lossy(), "{}").unwrap();
        set_private_permissions(&path.to_string_lossy()).unwrap();
        let mode = fs::metadata(&path).unwrap().permissions().mode() & 0o777;
        assert_eq!(mode, 0o600);
        fs::remove_dir_all(&root).unwrap();
    }

    #[test]
    fn lists_directories_in_sorted_order() {
        let root = temp_root("list");
        fs::create_dir_all(root.join("b")).unwrap();
        fs::create_dir_all(root.join("a")).unwrap();
        let entries = list_dir(&root.to_string_lossy()).unwrap();
        assert_eq!(
            entries,
            vec![
                root.join("a").to_string_lossy().into_owned(),
                root.join("b").to_string_lossy().into_owned()
            ]
        );
        assert!(is_dir(&root.to_string_lossy()));
        assert!(exists(&root.to_string_lossy()));
        assert!(!is_file(&root.to_string_lossy()));
        remove_dir_all(&root.to_string_lossy()).unwrap();
        assert!(!exists(&root.to_string_lossy()));
    }
}
