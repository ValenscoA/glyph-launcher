use std::fs::{self, File, OpenOptions};
use std::io::{self, Read, Seek, SeekFrom, Write};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::UNIX_EPOCH;

use rune::{ContextError, Module};

static TEMP_COUNTER: AtomicU64 = AtomicU64::new(0);
const MAX_COPY_ENTRIES: u64 = 100_000;
const MAX_COPY_BYTES: u64 = 32 * 1024 * 1024 * 1024;
const MAX_TAIL_BYTES: i64 = 16 * 1024 * 1024;

pub fn module() -> Result<Module, ContextError> {
    let mut m = Module::with_crate_item("sigilnest", ["fs"])?;
    m.function("join_path", join_path).build()?;
    m.function("parent_dir", parent_dir).build()?;
    m.function("file_name", file_name).build()?;
    m.function("read_to_string", read_to_string).build()?;
    m.function("write_string", write_string).build()?;
    m.function("exists", exists).build()?;
    m.function("is_file", is_file).build()?;
    m.function("is_dir", is_dir).build()?;
    m.function("create_dir", create_dir).build()?;
    m.function("create_dir_all", create_dir_all).build()?;
    m.function("list_dir", list_dir).build()?;
    m.function("remove_file", remove_file).build()?;
    m.function("remove_dir_all", remove_dir_all).build()?;
    m.function("rename", rename).build()?;
    m.function("canonicalize", canonicalize).build()?;
    m.function("file_size", file_size).build()?;
    m.function("modified_unix", modified_unix).build()?;
    m.function("set_private_permissions", set_private_permissions)
        .build()?;
    m.function("set_executable", set_executable).build()?;
    m.function("is_symlink", is_symlink).build()?;
    m.function("read_tail", read_tail).build()?;
    m.function("copy_tree", copy_tree).build()?;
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
        .unwrap_or("sigilnest");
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
        .unwrap_or("sigilnest");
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

fn rename_with_retry(from: &Path, to: &Path) -> io::Result<()> {
    let mut last_error = None;
    for attempt in 0..4 {
        match fs::rename(from, to) {
            Ok(()) => return Ok(()),
            Err(error) => {
                let retryable = cfg!(target_os = "windows")
                    && matches!(
                        error.kind(),
                        io::ErrorKind::PermissionDenied | io::ErrorKind::WouldBlock
                    );
                if !retryable || attempt == 3 {
                    return Err(error);
                }
                last_error = Some(error);
                std::thread::sleep(std::time::Duration::from_millis(25 * (attempt + 1) as u64));
            }
        }
    }
    Err(last_error.unwrap_or_else(|| io::Error::other("file replacement retry exhausted")))
}

// Windows-only: clearing the read-only attribute is required before replacing
// a destination via the backup/rename fallback. Clippy's cross-platform lint
// assumes this call may run on Unix, which is impossible for this cfg-gated
// function.
#[allow(clippy::permissions_set_readonly_false)]
fn clear_readonly_before_replace(path: &Path) {
    #[cfg(target_os = "windows")]
    if let Ok(metadata) = fs::metadata(path) {
        if metadata.permissions().readonly() {
            let mut permissions = metadata.permissions();
            permissions.set_readonly(false);
            let _ = fs::set_permissions(path, permissions);
        }
    }
    #[cfg(not(target_os = "windows"))]
    let _ = path;
}

fn replace_file(tmp: &Path, path: &Path) -> io::Result<()> {
    match rename_with_retry(tmp, path) {
        Ok(()) => Ok(()),
        Err(rename_error) => {
            if fs::symlink_metadata(path).is_err() {
                return Err(rename_error);
            }
            clear_readonly_before_replace(path);
            let backup = unique_backup_sibling(path)?;
            rename_with_retry(path, &backup)?;
            match rename_with_retry(tmp, path) {
                Ok(()) => {
                    let _ = fs::remove_file(&backup);
                    Ok(())
                }
                Err(replace_error) => {
                    let restored = rename_with_retry(&backup, path);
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

fn set_executable(path: &str) -> io::Result<()> {
    let metadata = fs::metadata(path)?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let mut permissions = metadata.permissions();
        permissions.set_mode(0o755);
        fs::set_permissions(path, permissions)?;
    }
    #[cfg(not(unix))]
    {
        let _ = metadata;
    }
    Ok(())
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

fn create_dir(path: &str) -> io::Result<()> {
    fs::create_dir(path)
}

fn create_dir_all(path: &str) -> io::Result<()> {
    fs::create_dir_all(path)
}

fn modified_unix(path: &str) -> io::Result<i64> {
    let modified = fs::metadata(path)?.modified()?;
    let duration = modified.duration_since(UNIX_EPOCH).map_err(|_| {
        io::Error::new(
            io::ErrorKind::InvalidData,
            "modification time is before the Unix epoch",
        )
    })?;
    i64::try_from(duration.as_secs())
        .map_err(|_| io::Error::new(io::ErrorKind::InvalidData, "modification time overflow"))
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

fn is_symlink(path: &str) -> bool {
    fs::symlink_metadata(path)
        .map(|metadata| metadata.file_type().is_symlink())
        .unwrap_or(false)
}

fn read_tail(path: &str, max_bytes: i64) -> io::Result<String> {
    if !(1..=MAX_TAIL_BYTES).contains(&max_bytes) {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            format!("tail size must be between 1 and {MAX_TAIL_BYTES} bytes"),
        ));
    }
    let mut file = File::open(path)?;
    let length = file.metadata()?.len();
    let max_bytes = max_bytes as u64;
    if length > max_bytes {
        file.seek(SeekFrom::Start(length - max_bytes))?;
    }
    let mut bytes = Vec::with_capacity(max_bytes.min(length) as usize);
    file.read_to_end(&mut bytes)?;
    Ok(String::from_utf8_lossy(&bytes).into_owned())
}

struct CopyState {
    entries: u64,
    bytes: u64,
}

fn copy_tree(source: &str, destination: &str) -> io::Result<i64> {
    let source_path = Path::new(source);
    let source_meta = fs::symlink_metadata(source_path)?;
    if source_meta.file_type().is_symlink() || !source_meta.is_dir() {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "copy source must be a real directory",
        ));
    }
    let destination_path = PathBuf::from(destination);
    if fs::symlink_metadata(&destination_path).is_ok() {
        return Err(io::Error::new(
            io::ErrorKind::AlreadyExists,
            "copy destination already exists",
        ));
    }
    let source_canon = fs::canonicalize(source_path)?;
    let parent = destination_path.parent().ok_or_else(|| {
        io::Error::new(
            io::ErrorKind::InvalidInput,
            "copy destination has no parent directory",
        )
    })?;
    let file_name = destination_path.file_name().ok_or_else(|| {
        io::Error::new(io::ErrorKind::InvalidInput, "copy destination has no name")
    })?;
    let destination_absolute = fs::canonicalize(parent)?.join(file_name);
    if destination_absolute.starts_with(&source_canon) {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "copy destination must not be inside copy source",
        ));
    }
    fs::create_dir(&destination_path)?;
    let mut state = CopyState {
        entries: 0,
        bytes: 0,
    };
    let result = copy_directory(&source_canon, &destination_path, &mut state);
    if result.is_err() {
        let _ = fs::remove_dir_all(&destination_path);
    }
    result?;
    i64::try_from(state.entries)
        .map_err(|_| io::Error::new(io::ErrorKind::InvalidData, "copy entry count overflow"))
}

fn copy_directory(source: &Path, destination: &Path, state: &mut CopyState) -> io::Result<()> {
    for entry in fs::read_dir(source)? {
        let entry = entry?;
        let metadata = fs::symlink_metadata(entry.path())?;
        if metadata.file_type().is_symlink() {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "symbolic links are not allowed in copied trees",
            ));
        }
        state.entries = state.entries.checked_add(1).ok_or_else(|| {
            io::Error::new(io::ErrorKind::InvalidData, "copy entry count overflow")
        })?;
        if state.entries > MAX_COPY_ENTRIES {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                format!("copy tree exceeds {MAX_COPY_ENTRIES} entries"),
            ));
        }
        let target = destination.join(entry.file_name());
        if metadata.is_dir() {
            fs::create_dir(&target)?;
            copy_directory(&entry.path(), &target, state)?;
        } else if metadata.is_file() {
            let size = metadata.len();
            state.bytes = state.bytes.checked_add(size).ok_or_else(|| {
                io::Error::new(io::ErrorKind::InvalidData, "copy byte count overflow")
            })?;
            if state.bytes > MAX_COPY_BYTES {
                return Err(io::Error::new(
                    io::ErrorKind::InvalidData,
                    format!("copy tree exceeds {MAX_COPY_BYTES} bytes"),
                ));
            }
            let mut input = File::open(entry.path())?;
            let mut output = OpenOptions::new()
                .write(true)
                .create_new(true)
                .open(&target)?;
            let copied = io::copy(&mut input, &mut output)?;
            if copied != size {
                return Err(io::Error::new(
                    io::ErrorKind::InvalidData,
                    "copied file size changed during copy",
                ));
            }
        } else {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "special files are not allowed in copied trees",
            ));
        }
    }
    Ok(())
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
        let root = std::env::temp_dir().join(format!(
            "sigilnest-fs-{tag}-{}-{counter}",
            std::process::id()
        ));
        let _ = fs::remove_dir_all(&root);
        fs::create_dir_all(&root).unwrap();
        root
    }

    #[test]
    fn writes_and_overwrites_atomically() {
        let root = temp_root("write");
        let target = root.join("nested").join("config.toml");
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
    fn copies_trees_and_rejects_symlinks_and_nested_destinations() {
        let root = temp_root("copy");
        let source = root.join("source");
        fs::create_dir_all(source.join("nested")).unwrap();
        fs::write(source.join("a.txt"), b"alpha").unwrap();
        fs::write(source.join("nested/b.bin"), [0u8, 1, 2, 3]).unwrap();
        let dest = root.join("dest");
        let count = copy_tree(&source.to_string_lossy(), &dest.to_string_lossy()).unwrap();
        assert_eq!(count, 3);
        assert_eq!(fs::read(dest.join("a.txt")).unwrap(), b"alpha");
        assert_eq!(fs::read(dest.join("nested/b.bin")).unwrap(), [0u8, 1, 2, 3]);
        let inside = source.join("child");
        let error = copy_tree(&source.to_string_lossy(), &inside.to_string_lossy()).unwrap_err();
        assert_eq!(error.kind(), io::ErrorKind::InvalidInput);
        let existing = copy_tree(&source.to_string_lossy(), &dest.to_string_lossy()).unwrap_err();
        assert_eq!(existing.kind(), io::ErrorKind::AlreadyExists);
        #[cfg(unix)]
        {
            std::os::unix::fs::symlink(source.join("a.txt"), source.join("link")).unwrap();
            let symlink_dest = root.join("dest-symlink");
            let error =
                copy_tree(&source.to_string_lossy(), &symlink_dest.to_string_lossy()).unwrap_err();
            assert_eq!(error.kind(), io::ErrorKind::InvalidData);
            assert!(!symlink_dest.exists());
        }
        fs::remove_dir_all(&root).unwrap();
    }

    #[test]
    fn sets_executable_permissions_on_unix() {
        let path = std::env::temp_dir().join(format!(
            "sigilnest-fs-exec-{}-{}.sh",
            std::process::id(),
            TEMP_COUNTER.fetch_add(1, Ordering::Relaxed)
        ));
        fs::write(&path, "#!/bin/sh\n").unwrap();
        set_executable(&path.to_string_lossy()).unwrap();
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let mode = fs::metadata(&path).unwrap().permissions().mode();
            assert_eq!(mode & 0o111, 0o111);
        }
        let _ = fs::remove_file(&path);
    }

    #[test]
    fn reads_bounded_file_tails() {
        let root = temp_root("tail");
        let path = root.join("log.txt");
        fs::write(&path, b"0123456789").unwrap();
        assert_eq!(read_tail(&path.to_string_lossy(), 4).unwrap(), "6789");
        assert_eq!(
            read_tail(&path.to_string_lossy(), 64).unwrap(),
            "0123456789"
        );
        assert!(read_tail(&path.to_string_lossy(), 0).is_err());
        assert!(read_tail(&root.join("missing").to_string_lossy(), 4).is_err());
        #[cfg(unix)]
        {
            let link = root.join("log-link");
            std::os::unix::fs::symlink(&path, &link).unwrap();
            assert!(is_symlink(&link.to_string_lossy()));
            assert!(!is_symlink(&path.to_string_lossy()));
        }
        fs::remove_dir_all(&root).unwrap();
    }

    #[test]
    fn creates_exclusive_directories_and_reports_mtime() {
        let root = temp_root("lock");
        let lock = root.join(".lock");
        create_dir(&lock.to_string_lossy()).unwrap();
        let second = create_dir(&lock.to_string_lossy()).unwrap_err();
        assert_eq!(second.kind(), io::ErrorKind::AlreadyExists);
        let modified = modified_unix(&lock.to_string_lossy()).unwrap();
        assert!(modified > 0);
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
