//! Safe one-time migration of the default data directory from the legacy
//! Glyph name to SigilNest. This is host path bootstrap code: launcher policy
//! remains in Rune. Explicit data-directory overrides and non-default paths are
//! never migrated automatically.

use std::env;
use std::fs::{self, File, OpenOptions};
use std::io::{self, Seek, SeekFrom, Write};
use std::path::{Component, Path, PathBuf};
use std::thread;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use anyhow::{anyhow, bail, Context as _, Result};

const LOCK_NAME: &str = ".sigilnest-migration.lock";
const STAGING_PREFIX: &str = ".sigilnest-migrating-";
const LOCK_WAIT_ATTEMPTS: u32 = 300;

struct MigrationLock {
    _file: File,
}

fn non_empty_env(name: &str) -> Option<PathBuf> {
    env::var_os(name)
        .filter(|value| !value.is_empty())
        .map(PathBuf::from)
}

fn fallback_default_dirs() -> (PathBuf, PathBuf) {
    let cwd = env::current_dir().unwrap_or_else(|_| PathBuf::from("."));
    (cwd.join("sigilnest-data"), cwd.join("glyph-data"))
}

fn platform_default_dirs() -> (PathBuf, PathBuf) {
    if cfg!(target_os = "windows") {
        let base = env::var_os("APPDATA")
            .filter(|value| !value.is_empty())
            .map(PathBuf::from)
            .or_else(|| {
                env::var_os("USERPROFILE")
                    .filter(|value| !value.is_empty())
                    .map(|home| PathBuf::from(home).join("AppData").join("Roaming"))
            });
        return match base {
            Some(base) => (base.join("SigilNest"), base.join("Glyph")),
            None => fallback_default_dirs(),
        };
    }
    if cfg!(target_os = "macos") {
        let base = env::var_os("HOME")
            .filter(|value| !value.is_empty())
            .map(|home| {
                PathBuf::from(home)
                    .join("Library")
                    .join("Application Support")
            });
        return match base {
            Some(base) => (base.join("SigilNest"), base.join("Glyph")),
            None => fallback_default_dirs(),
        };
    }
    let base = env::var_os("XDG_DATA_HOME")
        .filter(|value| !value.is_empty())
        .map(PathBuf::from)
        .or_else(|| {
            env::var_os("HOME")
                .filter(|value| !value.is_empty())
                .map(|home| PathBuf::from(home).join(".local").join("share"))
        });
    match base {
        Some(base) => (base.join("sigilnest"), base.join("glyph")),
        None => fallback_default_dirs(),
    }
}

/// New default data directory without env overrides or migration side effects.
pub(crate) fn default_new_data_dir() -> PathBuf {
    platform_default_dirs().0
}

/// Resolves the default data directory, migrating the known legacy default
/// when no SigilNest directory exists yet. Explicit environment overrides are
/// returned unchanged and never trigger migration.
pub(crate) fn resolve_default_data_dir() -> Result<PathBuf> {
    if let Some(path) = non_empty_env("SIGILNEST_DATA_DIR") {
        return Ok(path);
    }
    if let Some(path) = non_empty_env("GLYPH_DATA_DIR") {
        return Ok(path);
    }
    let (new_dir, legacy_dir) = platform_default_dirs();
    if fs::symlink_metadata(&new_dir).is_ok() {
        return Ok(new_dir);
    }
    if fs::symlink_metadata(&legacy_dir).is_ok() {
        let migrated = migrate_legacy_dir(&legacy_dir, &new_dir)?;
        if migrated {
            write_migration_marker(&new_dir, &legacy_dir)?;
        }
    }
    Ok(new_dir)
}

fn write_migration_marker(new_dir: &Path, legacy_dir: &Path) -> Result<()> {
    let payload = serde_json::json!({
        "schema": 1,
        "legacy_dir": legacy_dir.to_string_lossy(),
        "data_dir": new_dir.to_string_lossy(),
    });
    let marker = new_dir.join(".sigilnest-migration.json");
    let temporary = new_dir.join(format!(".sigilnest-migration-{}.tmp", std::process::id()));
    fs::write(&temporary, serde_json::to_vec(&payload)?)
        .with_context(|| format!("writing migration marker {}", temporary.display()))?;
    fs::rename(&temporary, &marker)
        .with_context(|| format!("installing migration marker {}", marker.display()))?;
    Ok(())
}

fn acquire_lock(parent: &Path) -> Result<MigrationLock> {
    fs::create_dir_all(parent)
        .with_context(|| format!("creating migration parent {}", parent.display()))?;
    let path = parent.join(LOCK_NAME);
    let mut file = OpenOptions::new()
        .create(true)
        .read(true)
        .write(true)
        .truncate(false)
        .open(&path)
        .with_context(|| format!("opening migration lock {}", path.display()))?;
    for attempt in 0..LOCK_WAIT_ATTEMPTS {
        match file.try_lock() {
            Ok(()) => {
                file.set_len(0)
                    .with_context(|| format!("resetting migration lock {}", path.display()))?;
                file.seek(SeekFrom::Start(0))
                    .with_context(|| format!("writing migration lock {}", path.display()))?;
                writeln!(file, "pid={}", std::process::id())
                    .with_context(|| format!("writing migration lock {}", path.display()))?;
                let _ = file.flush();
                return Ok(MigrationLock { _file: file });
            }
            Err(std::fs::TryLockError::WouldBlock) => {
                if attempt + 1 < LOCK_WAIT_ATTEMPTS {
                    thread::sleep(Duration::from_millis(100));
                    continue;
                }
                bail!("another SigilNest data migration is in progress");
            }
            Err(std::fs::TryLockError::Error(error)) => {
                return Err(error)
                    .with_context(|| format!("locking migration lock {}", path.display()));
            }
        }
    }
    bail!("could not acquire SigilNest data migration lock")
}

fn cleanup_staging(parent: &Path) -> Result<()> {
    let entries = match fs::read_dir(parent) {
        Ok(entries) => entries,
        Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(()),
        Err(error) => return Err(error).context("reading migration staging directory"),
    };
    for entry in entries {
        let entry = entry.context("reading migration staging entry")?;
        let name = entry.file_name();
        if !name.to_string_lossy().starts_with(STAGING_PREFIX) {
            continue;
        }
        let path = entry.path();
        let metadata = fs::symlink_metadata(&path)?;
        if metadata.is_dir() && !metadata.file_type().is_symlink() {
            fs::remove_dir_all(&path)
                .with_context(|| format!("cleaning stale migration staging {}", path.display()))?;
        } else {
            fs::remove_file(&path)
                .with_context(|| format!("cleaning stale migration entry {}", path.display()))?;
        }
    }
    Ok(())
}

fn staging_path(parent: &Path) -> PathBuf {
    let now = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|duration| duration.as_nanos())
        .unwrap_or(0);
    parent.join(format!("{STAGING_PREFIX}{}-{now}", std::process::id()))
}

fn validate_relative_symlink(link: &Path, root: &Path) -> Result<()> {
    let target =
        fs::read_link(link).with_context(|| format!("reading symlink {}", link.display()))?;
    if target.is_absolute() {
        bail!("unsafe absolute symlink '{}'", link.display());
    }
    let relative_link = link
        .strip_prefix(root)
        .with_context(|| format!("symlink outside migration root: {}", link.display()))?;
    let mut depth: isize = relative_link
        .parent()
        .map(|p| p.components().count())
        .unwrap_or(0) as isize;
    for component in target.components() {
        match component {
            Component::Normal(_) => depth += 1,
            Component::CurDir => {}
            Component::ParentDir => {
                depth -= 1;
                if depth < 0 {
                    bail!("unsafe escaping symlink '{}'", link.display());
                }
            }
            Component::RootDir | Component::Prefix(_) => {
                bail!("unsafe absolute symlink '{}'", link.display());
            }
        }
    }
    let resolved = link
        .parent()
        .map(|parent| parent.join(&target))
        .unwrap_or_else(|| target.clone());
    let target_metadata = fs::symlink_metadata(&resolved)
        .with_context(|| format!("symlink target missing for {}", link.display()))?;
    if target_metadata.file_type().is_symlink() {
        bail!("chained symlink is not allowed: {}", link.display());
    }
    let canonical_root = fs::canonicalize(root)
        .with_context(|| format!("canonicalizing migration root {}", root.display()))?;
    let canonical_target = fs::canonicalize(&resolved)
        .with_context(|| format!("canonicalizing symlink target for {}", link.display()))?;
    if !canonical_target.starts_with(&canonical_root) {
        bail!("symlink escapes migration root: {}", link.display());
    }
    Ok(())
}

fn copy_regular_file(source: &Path, destination: &Path, metadata: &fs::Metadata) -> Result<()> {
    let mut input = File::open(source).with_context(|| format!("opening {}", source.display()))?;
    let mut output = OpenOptions::new()
        .create_new(true)
        .write(true)
        .open(destination)
        .with_context(|| format!("creating {}", destination.display()))?;
    let copied = io::copy(&mut input, &mut output)
        .with_context(|| format!("copying {}", source.display()))?;
    if copied != metadata.len() {
        bail!(
            "size mismatch copying {}: copied {copied}, expected {}",
            source.display(),
            metadata.len()
        );
    }
    output
        .flush()
        .with_context(|| format!("flushing {}", destination.display()))?;
    fs::set_permissions(destination, metadata.permissions())
        .with_context(|| format!("preserving permissions for {}", destination.display()))?;
    Ok(())
}

fn validate_tree(source: &Path, root: &Path) -> Result<()> {
    let mut entries = fs::read_dir(source)
        .with_context(|| format!("reading directory {}", source.display()))?
        .collect::<Result<Vec<_>, _>>()
        .with_context(|| format!("reading directory {} entries", source.display()))?;
    entries.sort_by_key(|entry| entry.file_name());
    for entry in entries {
        let path = entry.path();
        let metadata =
            fs::symlink_metadata(&path).with_context(|| format!("reading {}", path.display()))?;
        let file_type = metadata.file_type();
        if file_type.is_symlink() {
            validate_relative_symlink(&path, root)?;
        } else if file_type.is_dir() {
            validate_tree(&path, root)?;
        } else if !file_type.is_file() {
            bail!("unsupported file type in legacy data: {}", path.display());
        }
    }
    Ok(())
}

fn copy_tree_with_root(source: &Path, destination: &Path, root: &Path) -> Result<()> {
    let root_metadata =
        fs::symlink_metadata(source).with_context(|| format!("reading {}", source.display()))?;
    if root_metadata.file_type().is_symlink() {
        bail!(
            "refusing to migrate symlinked directory {}",
            source.display()
        );
    }
    if !root_metadata.is_dir() {
        bail!("legacy data path is not a directory: {}", source.display());
    }
    fs::create_dir(destination)
        .with_context(|| format!("creating migration staging {}", destination.display()))?;
    copy_dir_contents_with_root(source, destination, root)?;
    fs::set_permissions(destination, root_metadata.permissions())
        .with_context(|| format!("preserving permissions for {}", destination.display()))?;
    Ok(())
}

fn copy_dir_contents_with_root(source: &Path, destination: &Path, root: &Path) -> Result<()> {
    let mut entries = fs::read_dir(source)
        .with_context(|| format!("reading directory {}", source.display()))?
        .collect::<Result<Vec<_>, _>>()
        .with_context(|| format!("reading directory {} entries", source.display()))?;
    entries.sort_by_key(|entry| entry.file_name());
    for entry in entries {
        let source_path = entry.path();
        let destination_path = destination.join(entry.file_name());
        let metadata = fs::symlink_metadata(&source_path)
            .with_context(|| format!("reading {}", source_path.display()))?;
        let file_type = metadata.file_type();
        if file_type.is_symlink() {
            copy_symlink_with_root(&source_path, &destination_path, root)?;
        } else if file_type.is_dir() {
            fs::create_dir(&destination_path)
                .with_context(|| format!("creating {}", destination_path.display()))?;
            copy_dir_contents_with_root(&source_path, &destination_path, root)?;
            fs::set_permissions(&destination_path, metadata.permissions()).with_context(|| {
                format!("preserving permissions for {}", destination_path.display())
            })?;
        } else if file_type.is_file() {
            copy_regular_file(&source_path, &destination_path, &metadata)?;
        } else {
            bail!(
                "unsupported file type in legacy data: {}",
                source_path.display()
            );
        }
    }
    Ok(())
}

#[cfg(unix)]
fn copy_symlink_with_root(source: &Path, destination: &Path, root: &Path) -> Result<()> {
    validate_relative_symlink(source, root)?;
    let target =
        fs::read_link(source).with_context(|| format!("reading symlink {}", source.display()))?;
    std::os::unix::fs::symlink(&target, destination)
        .with_context(|| format!("creating symlink {}", destination.display()))?;
    Ok(())
}

#[cfg(not(unix))]
fn copy_symlink_with_root(source: &Path, _destination: &Path, _root: &Path) -> Result<()> {
    bail!("refusing to migrate symlink {}", source.display());
}

/// Migrates the known legacy directory to the new directory. Idempotent:
/// if the destination already exists, the legacy directory is left untouched.
/// Safe on the same filesystem via atomic rename, with a validated copy
/// fallback for cross-filesystem migrations.
pub(crate) fn migrate_legacy_dir(legacy: &Path, new: &Path) -> Result<bool> {
    if fs::symlink_metadata(new).is_ok() {
        return Ok(false);
    }
    let legacy_metadata = match fs::symlink_metadata(legacy) {
        Ok(metadata) => metadata,
        Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(false),
        Err(error) => {
            return Err(error).with_context(|| format!("reading legacy data {}", legacy.display()));
        }
    };
    if legacy_metadata.file_type().is_symlink() {
        bail!(
            "refusing to migrate symlinked legacy data directory {}",
            legacy.display()
        );
    }
    if !legacy_metadata.is_dir() {
        bail!("legacy data path is not a directory: {}", legacy.display());
    }
    let parent = new
        .parent()
        .ok_or_else(|| anyhow!("new data directory has no parent: {}", new.display()))?;
    let _lock = acquire_lock(parent)?;
    if fs::symlink_metadata(new).is_ok() {
        return Ok(false);
    }
    if fs::symlink_metadata(legacy).is_err() {
        return Ok(false);
    }
    migrate_legacy_dir_locked(legacy, new, false)?;
    Ok(true)
}

fn migrate_legacy_dir_locked(legacy: &Path, new: &Path, force_copy: bool) -> Result<()> {
    let parent = new
        .parent()
        .ok_or_else(|| anyhow!("new data directory has no parent: {}", new.display()))?;
    cleanup_staging(parent)?;
    validate_tree(legacy, legacy)?;
    if !force_copy {
        match fs::rename(legacy, new) {
            Ok(()) => return Ok(()),
            Err(error) if error.kind() == io::ErrorKind::CrossesDevices => {}
            Err(error) => {
                return Err(error).with_context(|| {
                    format!(
                        "moving legacy data {} to {}",
                        legacy.display(),
                        new.display()
                    )
                });
            }
        }
    }
    let staging = staging_path(parent);
    if let Err(error) = copy_tree_with_root(legacy, &staging, legacy) {
        let _ = fs::remove_dir_all(&staging);
        return Err(error);
    }
    if fs::symlink_metadata(new).is_ok() {
        let _ = fs::remove_dir_all(&staging);
        return Ok(());
    }
    if let Err(error) = fs::rename(&staging, new) {
        let _ = fs::remove_dir_all(&staging);
        return Err(error)
            .with_context(|| format!("installing migrated data at {}", new.display()));
    }
    // The destination is complete and atomic. Failure to remove the legacy
    // tree is non-fatal: the next startup uses the new directory and leaves
    // the old tree intact rather than risking data loss.
    let _ = fs::remove_dir_all(legacy);
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn temp_root(tag: &str) -> PathBuf {
        let nonce = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let path = env::temp_dir().join(format!(
            "sigilnest-migration-{tag}-{}-{nonce}",
            std::process::id()
        ));
        fs::create_dir_all(&path).unwrap();
        path
    }

    #[test]
    fn migrates_same_filesystem_directory_and_preserves_permissions() {
        let root = temp_root("rename");
        let legacy = root.join("glyph");
        let new = root.join("sigilnest");
        fs::create_dir_all(legacy.join("instances/demo")).unwrap();
        fs::write(legacy.join("config.toml"), "theme = 'dark'\n").unwrap();
        fs::write(legacy.join("instances/demo/instance.json"), "{}").unwrap();
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            fs::set_permissions(
                legacy.join("config.toml"),
                fs::Permissions::from_mode(0o600),
            )
            .unwrap();
        }
        migrate_legacy_dir(&legacy, &new).unwrap();
        assert!(!legacy.exists());
        assert_eq!(
            fs::read_to_string(new.join("config.toml")).unwrap(),
            "theme = 'dark'\n"
        );
        assert_eq!(
            fs::read_to_string(new.join("instances/demo/instance.json")).unwrap(),
            "{}"
        );
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let mode = fs::metadata(new.join("config.toml"))
                .unwrap()
                .permissions()
                .mode()
                & 0o777;
            assert_eq!(mode, 0o600);
        }
        // Repeated startup/idempotence.
        migrate_legacy_dir(&legacy, &new).unwrap();
        assert!(new.exists());
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn leaves_both_directories_untouched_when_new_exists() {
        let root = temp_root("both");
        let legacy = root.join("glyph");
        let new = root.join("sigilnest");
        fs::create_dir_all(&legacy).unwrap();
        fs::create_dir_all(&new).unwrap();
        fs::write(legacy.join("legacy.txt"), "old").unwrap();
        fs::write(new.join("current.txt"), "new").unwrap();
        migrate_legacy_dir(&legacy, &new).unwrap();
        assert_eq!(
            fs::read_to_string(legacy.join("legacy.txt")).unwrap(),
            "old"
        );
        assert_eq!(fs::read_to_string(new.join("current.txt")).unwrap(), "new");
        assert!(!new.join("legacy.txt").exists());
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn cross_filesystem_copy_handles_safe_relative_symlink_and_rejects_escape() {
        let root = temp_root("copy");
        let legacy = root.join("glyph");
        let new = root.join("sigilnest");
        fs::create_dir_all(legacy.join("java/21/legal")).unwrap();
        fs::create_dir_all(legacy.join("java/21/java.base")).unwrap();
        fs::write(legacy.join("java/21/legal/LICENSE"), "license").unwrap();
        fs::write(legacy.join("java/21/java.base/LICENSE"), "base-license").unwrap();
        #[cfg(unix)]
        std::os::unix::fs::symlink("../java.base/LICENSE", legacy.join("java/21/legal/link"))
            .unwrap();
        migrate_legacy_dir_locked(&legacy, &new, true).unwrap();
        assert!(new.join("java/21/legal/LICENSE").is_file());
        #[cfg(unix)]
        {
            let target = fs::read_link(new.join("java/21/legal/link")).unwrap();
            assert_eq!(target, PathBuf::from("../java.base/LICENSE"));
            // Also verify a valid internal target in the same directory.
            fs::create_dir_all(root.join("glyph2/a")).unwrap();
            fs::write(root.join("glyph2/a/file"), "data").unwrap();
            std::os::unix::fs::symlink("file", root.join("glyph2/a/link")).unwrap();
            migrate_legacy_dir_locked(&root.join("glyph2"), &root.join("sigilnest2"), true)
                .unwrap();
            assert_eq!(
                fs::read_link(root.join("sigilnest2/a/link")).unwrap(),
                PathBuf::from("file")
            );
            // Escaping and absolute symlinks fail cleanly and leave legacy data.
            fs::create_dir_all(root.join("bad")).unwrap();
            std::os::unix::fs::symlink("../outside", root.join("bad/escape")).unwrap();
            assert!(migrate_legacy_dir_locked(
                &root.join("bad"),
                &root.join("sigilnest-bad"),
                true
            )
            .is_err());
            assert!(root.join("bad/escape").symlink_metadata().is_ok());
            assert!(!root.join("sigilnest-bad").exists());
            std::os::unix::fs::symlink("/etc/passwd", root.join("bad/absolute")).unwrap();
            assert!(migrate_legacy_dir_locked(
                &root.join("bad"),
                &root.join("sigilnest-bad"),
                true
            )
            .is_err());
        }
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn cleans_stale_staging_and_recovers_after_failed_copy() {
        let root = temp_root("recover");
        let legacy = root.join("glyph");
        let new = root.join("sigilnest");
        fs::create_dir_all(&legacy).unwrap();
        fs::write(legacy.join("config.toml"), "x = 1\n").unwrap();
        let stale = root.join(format!("{STAGING_PREFIX}stale"));
        fs::create_dir_all(stale.join("partial")).unwrap();
        fs::write(stale.join("partial/file"), "partial").unwrap();
        migrate_legacy_dir_locked(&legacy, &new, true).unwrap();
        assert!(!stale.exists());
        assert_eq!(
            fs::read_to_string(new.join("config.toml")).unwrap(),
            "x = 1\n"
        );
        assert!(!legacy.exists());
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn rejects_symlinked_legacy_root_without_touching_it() {
        let root = temp_root("symlink-root");
        let real = root.join("real-glyph");
        let legacy = root.join("glyph");
        let new = root.join("sigilnest");
        fs::create_dir_all(&real).unwrap();
        fs::write(real.join("data"), "keep").unwrap();
        #[cfg(unix)]
        std::os::unix::fs::symlink(&real, &legacy).unwrap();
        #[cfg(unix)]
        {
            assert!(migrate_legacy_dir(&legacy, &new).is_err());
            assert!(legacy.symlink_metadata().is_ok());
            assert!(!new.exists());
            assert_eq!(fs::read_to_string(real.join("data")).unwrap(), "keep");
        }
        #[cfg(not(unix))]
        {
            let _ = (real, legacy, new);
        }
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn lock_is_exclusive_and_released_on_drop() {
        let root = temp_root("locks");
        let parent = root.join("parent");
        let lock = acquire_lock(&parent).unwrap();
        let competing = OpenOptions::new()
            .read(true)
            .write(true)
            .open(parent.join(LOCK_NAME))
            .unwrap();
        let error = competing
            .try_lock()
            .expect_err("second migration lock must fail");
        assert!(matches!(error, std::fs::TryLockError::WouldBlock));
        drop(lock);
        competing.try_lock().expect("lock released on drop");
        drop(competing);
        fs::remove_dir_all(root).unwrap();
    }
}
