use std::fs::File;
use std::io::{self, Read};

use md5::Md5;
use rune::{ContextError, Module};
use sha1::{Digest, Sha1};
use sha2::Sha256;

pub fn module() -> Result<Module, ContextError> {
    let mut m = Module::with_crate_item("sigilnest", ["crypto"])?;
    m.function("sha1_string", sha1_string).build()?;
    m.function("sha1_file", sha1_file).build()?;
    m.function("sha256_string", sha256_string).build()?;
    m.function("sha256_file", sha256_file).build()?;
    m.function("md5_hex", md5_hex).build()?;
    Ok(m)
}

fn sha1_string(text: &str) -> String {
    hex_encode(&Sha1::digest(text.as_bytes()))
}

fn sha1_file(path: &str) -> io::Result<String> {
    let mut file = File::open(path)?;
    let mut hasher = Sha1::new();
    let mut buffer = [0u8; 64 * 1024];

    loop {
        let read = file.read(&mut buffer)?;
        if read == 0 {
            break;
        }
        hasher.update(&buffer[..read]);
    }

    Ok(hex_encode(&hasher.finalize()))
}

fn sha256_string(text: &str) -> String {
    hex_encode(&Sha256::digest(text.as_bytes()))
}

/// Generic MD5 digest used by Rune for Minecraft's Java-compatible
/// `UUID.nameUUIDFromBytes` offline profile identifiers. Identity and
/// version/variant formatting policy stay in Rune.
fn md5_hex(text: &str) -> String {
    hex_encode(&Md5::digest(text.as_bytes()))
}

fn sha256_file(path: &str) -> io::Result<String> {
    let mut file = File::open(path)?;
    let mut hasher = Sha256::new();
    let mut buffer = [0u8; 64 * 1024];

    loop {
        let read = file.read(&mut buffer)?;
        if read == 0 {
            break;
        }
        hasher.update(&buffer[..read]);
    }

    Ok(hex_encode(&hasher.finalize()))
}

pub(crate) fn hex_encode(bytes: &[u8]) -> String {
    const DIGITS: &[u8; 16] = b"0123456789abcdef";
    let mut out = String::with_capacity(bytes.len() * 2);
    for &byte in bytes {
        out.push(DIGITS[(byte >> 4) as usize] as char);
        out.push(DIGITS[(byte & 0x0f) as usize] as char);
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn hashes_known_vector() {
        assert_eq!(
            sha1_string("hello world"),
            "2aae6c35c94fcfb415dbe95f408b9ce91ee846ed"
        );
    }

    #[test]
    fn hashes_md5_vectors() {
        assert_eq!(md5_hex("abc"), "900150983cd24fb0d6963f7d28e17f72");
        assert_eq!(
            md5_hex("OfflinePlayer:Steve"),
            "5627dd98e6bebc21f8a8e92344183641"
        );
    }

    #[test]
    fn hashes_file_contents() {
        let path = std::env::temp_dir().join(format!("sigilnest-sha1-{}.txt", std::process::id()));
        std::fs::write(&path, b"hello world").unwrap();
        assert_eq!(
            sha1_file(&path.to_string_lossy()).unwrap(),
            "2aae6c35c94fcfb415dbe95f408b9ce91ee846ed"
        );
        std::fs::remove_file(&path).unwrap();
    }

    #[test]
    fn hashes_sha256_vectors() {
        assert_eq!(
            sha256_string("abc"),
            "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        );
        let path =
            std::env::temp_dir().join(format!("sigilnest-sha256-{}.txt", std::process::id()));
        std::fs::write(&path, b"abc").unwrap();
        assert_eq!(
            sha256_file(&path.to_string_lossy()).unwrap(),
            "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        );
        std::fs::remove_file(&path).unwrap();
    }
}
