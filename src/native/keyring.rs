use std::env;
use std::fs;
use std::io;
use std::path::{Path, PathBuf};

use rune::{ContextError, Module};
use sha1::{Digest, Sha1};

use crate::native::crypto::hex_encode;

pub fn module() -> Result<Module, ContextError> {
    let mut m = Module::with_crate_item("sigilnest", ["keyring"])?;
    m.function("set_secret", set_secret).build()?;
    m.function("get_secret", get_secret).build()?;
    m.function("delete_secret", delete_secret).build()?;
    m.function("available", available).build()?;
    Ok(m)
}

fn available() -> io::Result<()> {
    if test_backend_dir().is_some() {
        return Ok(());
    }
    let entry =
        keyring::Entry::new("sigilnest", "availability-check").map_err(map_keyring_error)?;
    drop(entry);
    Ok(())
}

fn validate(service: &str, account: &str) -> io::Result<()> {
    if service.is_empty() || account.is_empty() {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "keyring service and account must not be empty",
        ));
    }
    if service.len() > 256 || account.len() > 512 {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "keyring service or account is too long",
        ));
    }
    if service.contains('\0') || account.contains('\0') {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "keyring identifiers must not contain NUL",
        ));
    }
    Ok(())
}

fn set_secret(service: &str, account: &str, secret: &str) -> io::Result<()> {
    validate(service, account)?;
    if let Some(dir) = test_backend_dir() {
        return test_set(&dir, service, account, secret);
    }
    let entry = keyring::Entry::new(service, account).map_err(map_keyring_error)?;
    entry.set_password(secret).map_err(map_keyring_error)
}

fn get_secret(service: &str, account: &str) -> io::Result<Option<String>> {
    validate(service, account)?;
    if let Some(dir) = test_backend_dir() {
        return test_get(&dir, service, account);
    }
    let entry = keyring::Entry::new(service, account).map_err(map_keyring_error)?;
    match entry.get_password() {
        Ok(secret) => Ok(Some(secret)),
        Err(keyring::Error::NoEntry) => Ok(None),
        Err(error) => Err(map_keyring_error(error)),
    }
}

fn delete_secret(service: &str, account: &str) -> io::Result<bool> {
    validate(service, account)?;
    if let Some(dir) = test_backend_dir() {
        return test_delete(&dir, service, account);
    }
    let entry = keyring::Entry::new(service, account).map_err(map_keyring_error)?;
    match entry.delete_credential() {
        Ok(()) => Ok(true),
        Err(keyring::Error::NoEntry) => Ok(false),
        Err(error) => Err(map_keyring_error(error)),
    }
}

fn map_keyring_error(error: keyring::Error) -> io::Error {
    // keyring errors describe backend failures, not secret material.
    io::Error::other(format!("OS keyring operation failed: {error}"))
}

// Debug builds use a file-backed store only when explicitly requested by tests.
// Release builds never evaluate this path and always use the OS keyring.
fn test_backend_dir() -> Option<PathBuf> {
    if !cfg!(debug_assertions) {
        return None;
    }
    env::var_os("SIGILNEST_KEYRING_TEST_DIR")
        .filter(|value| !value.is_empty())
        .or_else(|| env::var_os("GLYPH_KEYRING_TEST_DIR").filter(|value| !value.is_empty()))
        .map(PathBuf::from)
}

fn test_path(dir: &Path, service: &str, account: &str) -> PathBuf {
    let mut hasher = Sha1::new();
    hasher.update(service.as_bytes());
    hasher.update([0]);
    hasher.update(account.as_bytes());
    dir.join(format!("{}.secret", hex_encode(&hasher.finalize())))
}

fn test_dir_ready(dir: &Path) -> io::Result<bool> {
    match fs::symlink_metadata(dir) {
        Ok(metadata) if metadata.file_type().is_symlink() => Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "keyring test directory must not be a symlink",
        )),
        Ok(metadata) if metadata.is_dir() => Ok(true),
        Ok(_) => Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "keyring test directory is not a directory",
        )),
        Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(false),
        Err(error) => Err(error),
    }
}

fn test_set(dir: &Path, service: &str, account: &str, secret: &str) -> io::Result<()> {
    if !test_dir_ready(dir)? {
        fs::create_dir_all(dir)?;
    }
    let path = test_path(dir, service, account);
    #[cfg(unix)]
    {
        use std::io::Write;
        use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};
        let mut file = fs::OpenOptions::new()
            .write(true)
            .create(true)
            .truncate(true)
            .mode(0o600)
            .open(&path)?;
        file.write_all(secret.as_bytes())?;
        let mut permissions = file.metadata()?.permissions();
        permissions.set_mode(0o600);
        file.set_permissions(permissions)?;
    }
    #[cfg(not(unix))]
    {
        fs::write(&path, secret.as_bytes())?;
    }
    Ok(())
}

fn test_get(dir: &Path, service: &str, account: &str) -> io::Result<Option<String>> {
    if !test_dir_ready(dir)? {
        return Ok(None);
    }
    let path = test_path(dir, service, account);
    match fs::read_to_string(path) {
        Ok(secret) => Ok(Some(secret)),
        Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(None),
        Err(error) => Err(error),
    }
}

fn test_delete(dir: &Path, service: &str, account: &str) -> io::Result<bool> {
    if !test_dir_ready(dir)? {
        return Ok(false);
    }
    let path = test_path(dir, service, account);
    match fs::remove_file(path) {
        Ok(()) => Ok(true),
        Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(false),
        Err(error) => Err(error),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rejects_empty_or_nul_identifiers() {
        let error = set_secret("", "account", "secret").unwrap_err();
        assert_eq!(error.kind(), io::ErrorKind::InvalidInput);
        let error = set_secret("service", "ac\0count", "secret").unwrap_err();
        assert_eq!(error.kind(), io::ErrorKind::InvalidInput);
    }

    #[test]
    fn os_keyring_roundtrip_when_backend_available() {
        const SECRET: &str = "synthetic-sigilnest-keyring-selftest-value";
        if test_backend_dir().is_some() {
            println!("KEYRING_SELFTEST_RESULT=skipped reason=file_test_backend_enabled");
            return;
        }
        let nonce = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let service = format!("sigilnest-ci-selftest-{}-{nonce}", std::process::id());
        let account = format!("synthetic-account-{nonce}");
        let entry = match keyring::Entry::new(&service, &account) {
            Ok(entry) => entry,
            Err(error) => {
                println!(
                    "KEYRING_SELFTEST_RESULT=skipped reason=cannot-open-native-keyring backend_error={error}"
                );
                return;
            }
        };
        if let Err(error) = entry.set_password(SECRET) {
            println!(
                "KEYRING_SELFTEST_RESULT=skipped reason=native-keyring-write-unavailable backend_error={error}"
            );
            return;
        }
        let read_result = entry.get_password();
        let delete_result = entry.delete_credential();
        let readback = match read_result {
            Ok(value) => value,
            Err(error) => {
                let _ = delete_result;
                panic!("could not read back synthetic credential: {error}");
            }
        };
        if readback != SECRET {
            panic!("native keyring returned unexpected synthetic credential value");
        }
        match delete_result {
            Ok(()) => {}
            Err(error) => panic!("could not delete synthetic credential: {error}"),
        }
        match entry.get_password() {
            Err(keyring::Error::NoEntry) => {}
            Ok(_) => panic!("synthetic credential remained after delete"),
            Err(error) => panic!("could not verify synthetic credential deletion: {error}"),
        }
        println!("KEYRING_SELFTEST_RESULT=passed service_namespace=ci-unique");
    }

    #[test]
    fn debug_test_backend_roundtrips_without_plaintext_filenames() {
        if !cfg!(debug_assertions) {
            return;
        }
        let nonce = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let dir = std::env::temp_dir().join(format!(
            "sigilnest-keyring-test-{}-{nonce}",
            std::process::id()
        ));
        env::set_var("SIGILNEST_KEYRING_TEST_DIR", &dir);
        let result = (|| -> io::Result<()> {
            assert_eq!(get_secret("sigilnest-test", "account:test")?, None);
            set_secret(
                "sigilnest-test",
                "account:test",
                "{\"token\":\"secret-value\"}",
            )?;
            assert_eq!(
                get_secret("sigilnest-test", "account:test")?,
                Some("{\"token\":\"secret-value\"}".to_string())
            );
            let names: Vec<String> = fs::read_dir(&dir)?
                .map(|entry| entry.unwrap().file_name().to_string_lossy().into_owned())
                .collect();
            assert_eq!(names.len(), 1);
            assert!(!names[0].contains("secret-value"));
            #[cfg(unix)]
            {
                use std::os::unix::fs::PermissionsExt;
                let mode = fs::metadata(dir.join(&names[0]))?.permissions().mode() & 0o777;
                assert_eq!(mode, 0o600);
            }
            assert!(delete_secret("sigilnest-test", "account:test")?);
            assert!(!delete_secret("sigilnest-test", "account:test")?);
            assert_eq!(get_secret("sigilnest-test", "account:test")?, None);
            Ok(())
        })();
        let blocked = std::env::temp_dir().join(format!(
            "sigilnest-keyring-blocked-{}-{nonce}",
            std::process::id()
        ));
        fs::write(&blocked, b"not a directory").unwrap();
        env::set_var("SIGILNEST_KEYRING_TEST_DIR", &blocked);
        let get_blocked = get_secret("sigilnest-test", "account:test");
        let set_blocked = set_secret("sigilnest-test", "account:test", "secret");
        let delete_blocked = delete_secret("sigilnest-test", "account:test");
        #[cfg(unix)]
        let (symlink_error, symlink_path) = {
            let real = std::env::temp_dir().join(format!(
                "sigilnest-keyring-real-{}-{nonce}",
                std::process::id()
            ));
            fs::create_dir_all(&real).unwrap();
            let link = std::env::temp_dir().join(format!(
                "sigilnest-keyring-link-{}-{nonce}",
                std::process::id()
            ));
            let _ = fs::remove_file(&link);
            std::os::unix::fs::symlink(&real, &link).unwrap();
            env::set_var("SIGILNEST_KEYRING_TEST_DIR", &link);
            let error = get_secret("sigilnest-test", "account:test");
            (error, (link, real))
        };
        env::remove_var("SIGILNEST_KEYRING_TEST_DIR");
        let _ = fs::remove_file(&blocked);
        let _ = fs::remove_dir_all(&dir);
        result.unwrap();
        assert!(get_blocked.is_err());
        assert!(set_blocked.is_err());
        assert!(delete_blocked.is_err());
        #[cfg(unix)]
        {
            assert!(symlink_error.is_err());
            let _ = fs::remove_file(&symlink_path.0);
            let _ = fs::remove_dir_all(&symlink_path.1);
        }
    }
}
