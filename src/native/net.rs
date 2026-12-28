use std::io;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::LazyLock;
use std::time::Duration;

use reqwest::header::ACCEPT_ENCODING;
use reqwest::Method;
use rune::{ContextError, Module};
use sha1::{Digest, Sha1};
use sha2::Sha256;
use tokio::io::AsyncWriteExt;

use crate::native::crypto::hex_encode;

static CLIENT: LazyLock<Result<reqwest::Client, String>> = LazyLock::new(|| {
    reqwest::Client::builder()
        .user_agent(concat!("SigilNest/", env!("CARGO_PKG_VERSION")))
        .connect_timeout(Duration::from_secs(15))
        .pool_max_idle_per_host(32)
        .no_gzip()
        .build()
        .map_err(|error| error.to_string())
});
static TEMP_COUNTER: AtomicU64 = AtomicU64::new(0);
static OFFLINE_MODE: AtomicBool = AtomicBool::new(false);

fn set_offline_mode(enabled: bool) {
    OFFLINE_MODE.store(enabled, Ordering::SeqCst);
}

fn offline_mode() -> bool {
    OFFLINE_MODE.load(Ordering::SeqCst)
}

fn ensure_online() -> io::Result<()> {
    if offline_mode() {
        return Err(io::Error::other(
            "offline mode is enabled; network access is disabled",
        ));
    }
    Ok(())
}

pub fn module() -> Result<Module, ContextError> {
    let mut m = Module::with_crate_item("sigilnest", ["net"])?;
    m.function("download", download).build()?;
    m.function("download_sha1_bounded", download_sha1_bounded)
        .build()?;
    m.function("download_sha256", download_sha256).build()?;
    m.function("download_sha256_bounded", download_sha256_bounded)
        .build()?;
    m.function("cache_asset", cache_asset).build()?;
    m.function("request", request).build()?;
    m.function("form_encode", form_encode).build()?;
    m.function("set_offline_mode", set_offline_mode).build()?;
    m.function("offline_mode", offline_mode).build()?;
    Ok(m)
}

fn client() -> io::Result<&'static reqwest::Client> {
    match &*CLIENT {
        Ok(client) => Ok(client),
        Err(message) => Err(io::Error::other(message.clone())),
    }
}

async fn download(
    url: String,
    destination: String,
    expected_sha1: String,
    expected_size: i64,
    timeout_secs: i64,
) -> io::Result<i64> {
    download_with_hash(
        url,
        destination,
        expected_sha1,
        expected_size,
        timeout_secs,
        HashAlgorithm::Sha1,
    )
    .await
}

async fn download_sha256(
    url: String,
    destination: String,
    expected_sha256: String,
    expected_size: i64,
    timeout_secs: i64,
) -> io::Result<i64> {
    download_with_hash(
        url,
        destination,
        expected_sha256,
        expected_size,
        timeout_secs,
        HashAlgorithm::Sha256,
    )
    .await
}

async fn download_sha1_bounded(
    url: String,
    destination: String,
    expected_sha1: String,
    max_bytes: i64,
    timeout_secs: i64,
) -> io::Result<i64> {
    download_bounded_with_hash(
        url,
        destination,
        expected_sha1,
        max_bytes,
        timeout_secs,
        HashAlgorithm::Sha1,
    )
    .await
}

async fn download_sha256_bounded(
    url: String,
    destination: String,
    expected_sha256: String,
    max_bytes: i64,
    timeout_secs: i64,
) -> io::Result<i64> {
    download_bounded_with_hash(
        url,
        destination,
        expected_sha256,
        max_bytes,
        timeout_secs,
        HashAlgorithm::Sha256,
    )
    .await
}

#[derive(Clone, Copy)]
enum HashAlgorithm {
    Sha1,
    Sha256,
}

impl HashAlgorithm {
    fn label(self) -> &'static str {
        match self {
            Self::Sha1 => "SHA-1",
            Self::Sha256 => "SHA-256",
        }
    }

    fn expected_len(self) -> usize {
        match self {
            Self::Sha1 => 40,
            Self::Sha256 => 64,
        }
    }

    fn hasher(self) -> Hasher {
        match self {
            Self::Sha1 => Hasher::Sha1(Sha1::new()),
            Self::Sha256 => Hasher::Sha256(Sha256::new()),
        }
    }
}

enum Hasher {
    Sha1(Sha1),
    Sha256(Sha256),
}

impl Hasher {
    fn update(&mut self, data: &[u8]) {
        match self {
            Self::Sha1(hasher) => hasher.update(data),
            Self::Sha256(hasher) => hasher.update(data),
        }
    }

    fn finalize_hex(self) -> String {
        match self {
            Self::Sha1(hasher) => hex_encode(&hasher.finalize()),
            Self::Sha256(hasher) => hex_encode(&hasher.finalize()),
        }
    }
}

async fn download_with_hash(
    url: String,
    destination: String,
    expected_digest: String,
    expected_size: i64,
    timeout_secs: i64,
    algorithm: HashAlgorithm,
) -> io::Result<i64> {
    ensure_online()?;
    if expected_size < 0 {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "expected size must not be negative",
        ));
    }
    if expected_digest.len() != algorithm.expected_len()
        || !expected_digest.bytes().all(|b| b.is_ascii_hexdigit())
    {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            format!(
                "expected {} must be {} hexadecimal characters",
                algorithm.label(),
                algorithm.expected_len()
            ),
        ));
    }

    let destination = PathBuf::from(destination);
    if let Some(parent) = destination.parent() {
        if !parent.as_os_str().is_empty() {
            tokio::fs::create_dir_all(parent).await?;
        }
    }
    let (tmp, file) = create_temp_file(&destination).await?;
    let expected = ExpectedDigest {
        algorithm,
        expected: expected_digest,
    };
    let result = download_to(
        &url,
        &tmp,
        file,
        &destination,
        &expected,
        DownloadLimits {
            expected_size: Some(expected_size),
            max_bytes: expected_size as u64,
        },
        Duration::from_secs(timeout_secs.clamp(1, 3600) as u64),
    )
    .await;

    if result.is_err() {
        let _ = tokio::fs::remove_file(&tmp).await;
    }
    result
}

async fn download_bounded_with_hash(
    url: String,
    destination: String,
    expected_digest: String,
    max_bytes: i64,
    timeout_secs: i64,
    algorithm: HashAlgorithm,
) -> io::Result<i64> {
    ensure_online()?;
    if !(1..=2 * 1024 * 1024 * 1024).contains(&max_bytes) {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "maximum download size must be between 1 and 2147483648 bytes",
        ));
    }
    if expected_digest.len() != algorithm.expected_len()
        || !expected_digest.bytes().all(|b| b.is_ascii_hexdigit())
    {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            format!(
                "expected {} must be {} hexadecimal characters",
                algorithm.label(),
                algorithm.expected_len()
            ),
        ));
    }

    let destination = PathBuf::from(destination);
    if let Some(parent) = destination.parent() {
        if !parent.as_os_str().is_empty() {
            tokio::fs::create_dir_all(parent).await?;
        }
    }
    let (tmp, file) = create_temp_file(&destination).await?;
    let expected = ExpectedDigest {
        algorithm,
        expected: expected_digest,
    };
    let result = download_to(
        &url,
        &tmp,
        file,
        &destination,
        &expected,
        DownloadLimits {
            expected_size: None,
            max_bytes: max_bytes as u64,
        },
        Duration::from_secs(timeout_secs.clamp(1, 3600) as u64),
    )
    .await;
    if result.is_err() {
        let _ = tokio::fs::remove_file(&tmp).await;
    }
    result
}

async fn cache_asset(
    url: String,
    destination: String,
    max_bytes: i64,
    timeout_secs: i64,
) -> io::Result<i64> {
    ensure_online()?;
    if !(url.starts_with("https://") || url.starts_with("http://"))
        || url.bytes().any(|byte| byte < 32 || byte == 127)
    {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "asset URL must be HTTP(S) without control characters",
        ));
    }
    if !(1..=16 * 1024 * 1024).contains(&max_bytes) {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "asset size limit must be between 1 and 16777216 bytes",
        ));
    }
    let destination = PathBuf::from(destination);
    if let Some(parent) = destination.parent() {
        if !parent.as_os_str().is_empty() {
            tokio::fs::create_dir_all(parent).await?;
        }
    }
    let (tmp, file) = create_temp_file(&destination).await?;
    let result = cache_asset_to(
        &url,
        &tmp,
        file,
        &destination,
        max_bytes,
        Duration::from_secs(timeout_secs.clamp(1, 60) as u64),
    )
    .await;
    if result.is_err() {
        let _ = tokio::fs::remove_file(&tmp).await;
    }
    result
}

async fn cache_asset_to(
    url: &str,
    tmp: &Path,
    file: tokio::fs::File,
    destination: &Path,
    max_bytes: i64,
    timeout: Duration,
) -> io::Result<i64> {
    if crate::native::ui::should_cancel() {
        return Err(io::Error::new(
            io::ErrorKind::Interrupted,
            "download cancelled",
        ));
    }
    let mut response = client()?
        .get(url)
        .header(ACCEPT_ENCODING, "identity")
        .timeout(timeout)
        .send()
        .await
        .map_err(|error| io::Error::other(format!("request failed for {url}: {error}")))?;
    let status = response.status();
    if !status.is_success() {
        return Err(io::Error::other(format!("HTTP {status} for {url}")));
    }
    if let Some(length) = response.content_length() {
        if length > max_bytes as u64 {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                format!("asset for {url} exceeds the {max_bytes}-byte limit"),
            ));
        }
    }
    let mut writer = tokio::io::BufWriter::with_capacity(64 * 1024, file);
    let mut total: i64 = 0;
    let transfer = async {
        while let Some(chunk) = response
            .chunk()
            .await
            .map_err(|error| io::Error::other(format!("download failed for {url}: {error}")))?
        {
            if crate::native::ui::should_cancel() {
                return Err(io::Error::new(
                    io::ErrorKind::Interrupted,
                    "download cancelled",
                ));
            }
            total = total
                .checked_add(chunk.len() as i64)
                .ok_or_else(|| io::Error::new(io::ErrorKind::InvalidData, "asset too large"))?;
            if total > max_bytes {
                return Err(io::Error::new(
                    io::ErrorKind::InvalidData,
                    format!("asset for {url} exceeds the {max_bytes}-byte limit"),
                ));
            }
            writer.write_all(&chunk).await?;
        }
        writer.flush().await?;
        Ok(())
    }
    .await;
    drop(writer);
    transfer?;
    if total == 0 {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            format!("asset for {url} was empty"),
        ));
    }
    replace_file(tmp, destination).await?;
    Ok(total)
}

struct ExpectedDigest {
    algorithm: HashAlgorithm,
    expected: String,
}

struct DownloadLimits {
    expected_size: Option<i64>,
    max_bytes: u64,
}

async fn download_to(
    url: &str,
    tmp: &Path,
    file: tokio::fs::File,
    destination: &Path,
    expected: &ExpectedDigest,
    limits: DownloadLimits,
    timeout: Duration,
) -> io::Result<i64> {
    if crate::native::ui::should_cancel() {
        return Err(io::Error::new(
            io::ErrorKind::Interrupted,
            "download cancelled",
        ));
    }
    let mut response = client()?
        .get(url)
        .header(ACCEPT_ENCODING, "identity")
        .timeout(timeout)
        .send()
        .await
        .map_err(|error| io::Error::other(format!("request failed for {url}: {error}")))?;

    let status = response.status();
    if !status.is_success() {
        return Err(io::Error::other(format!("HTTP {status} for {url}")));
    }

    if let Some(length) = response.content_length() {
        if let Some(expected_size) = limits.expected_size {
            if length != expected_size as u64 {
                return Err(io::Error::new(
                    io::ErrorKind::InvalidData,
                    format!(
                        "size mismatch for {url}: expected {expected_size} bytes, server reported {length}"
                    ),
                ));
            }
        } else if length > limits.max_bytes {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                format!(
                    "download for {url} exceeds the {}-byte limit",
                    limits.max_bytes
                ),
            ));
        }
    }

    let mut writer = tokio::io::BufWriter::with_capacity(64 * 1024, file);
    let mut hasher = expected.algorithm.hasher();
    let mut total: i64 = 0;

    let transfer = async {
        while let Some(chunk) = response
            .chunk()
            .await
            .map_err(|error| io::Error::other(format!("download failed for {url}: {error}")))?
        {
            if crate::native::ui::should_cancel() {
                return Err(io::Error::new(
                    io::ErrorKind::Interrupted,
                    "download cancelled",
                ));
            }
            total = total
                .checked_add(chunk.len() as i64)
                .ok_or_else(|| io::Error::new(io::ErrorKind::InvalidData, "download too large"))?;
            if let Some(expected_size) = limits.expected_size {
                if total > expected_size {
                    return Err(io::Error::new(
                        io::ErrorKind::InvalidData,
                        format!(
                            "download for {url} exceeded expected size of {expected_size} bytes"
                        ),
                    ));
                }
            } else if total as u64 > limits.max_bytes {
                return Err(io::Error::new(
                    io::ErrorKind::InvalidData,
                    format!(
                        "download for {url} exceeds the {}-byte limit",
                        limits.max_bytes
                    ),
                ));
            }
            hasher.update(&chunk);
            writer.write_all(&chunk).await?;
        }
        writer.flush().await?;
        Ok(())
    }
    .await;

    drop(writer);
    transfer?;

    if let Some(expected_size) = limits.expected_size {
        if total != expected_size {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                format!(
                    "size mismatch for {url}: expected {expected_size} bytes, received {total}"
                ),
            ));
        }
    }

    let actual_digest = hasher.finalize_hex();
    if !actual_digest.eq_ignore_ascii_case(&expected.expected) {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            format!(
                "{} mismatch for {url}: expected {}, got {actual_digest}",
                expected.algorithm.label(),
                expected.expected
            ),
        ));
    }

    replace_file(tmp, destination).await?;

    Ok(total)
}

async fn create_temp_file(path: &Path) -> io::Result<(PathBuf, tokio::fs::File)> {
    let name = path
        .file_name()
        .and_then(|name| name.to_str())
        .unwrap_or("sigilnest");
    for _ in 0..100 {
        let counter = TEMP_COUNTER.fetch_add(1, Ordering::Relaxed);
        let tmp = path.with_file_name(format!(".{name}.tmp-{}-{counter}", std::process::id()));
        match tokio::fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(&tmp)
            .await
        {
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

async fn unique_backup_path(path: &Path) -> io::Result<PathBuf> {
    let name = path
        .file_name()
        .and_then(|name| name.to_str())
        .unwrap_or("sigilnest");
    for _ in 0..100 {
        let counter = TEMP_COUNTER.fetch_add(1, Ordering::Relaxed);
        let backup = path.with_file_name(format!(".{name}.bak-{}-{counter}", std::process::id()));
        if !tokio::fs::try_exists(&backup).await.unwrap_or(false) {
            return Ok(backup);
        }
    }
    Err(io::Error::new(
        io::ErrorKind::AlreadyExists,
        "could not create a unique backup path",
    ))
}

async fn replace_file(tmp: &Path, destination: &Path) -> io::Result<()> {
    match tokio::fs::rename(tmp, destination).await {
        Ok(()) => Ok(()),
        Err(rename_error) => {
            if !tokio::fs::try_exists(destination).await.unwrap_or(false) {
                return Err(rename_error);
            }
            let backup = unique_backup_path(destination).await?;
            tokio::fs::rename(destination, &backup).await?;
            match tokio::fs::rename(tmp, destination).await {
                Ok(()) => {
                    let _ = tokio::fs::remove_file(&backup).await;
                    Ok(())
                }
                Err(replace_error) => {
                    let restored = tokio::fs::rename(&backup, destination).await;
                    if restored.is_err() {
                        return Err(io::Error::new(
                            replace_error.kind(),
                            format!(
                                "cannot replace '{}': {replace_error}; failed to restore backup '{}'",
                                destination.display(),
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

const MAX_RESPONSE_BYTES: usize = 16 * 1024 * 1024;

async fn request(
    method: String,
    url: String,
    headers: Vec<String>,
    body: String,
    timeout_secs: i64,
) -> io::Result<(i64, String)> {
    request_with_limit(
        &method,
        &url,
        &headers,
        &body,
        timeout_secs,
        MAX_RESPONSE_BYTES,
    )
    .await
}

async fn request_with_limit(
    method: &str,
    url: &str,
    headers: &[String],
    body: &str,
    timeout_secs: i64,
    max_bytes: usize,
) -> io::Result<(i64, String)> {
    ensure_online()?;
    if max_bytes == 0 || max_bytes > MAX_RESPONSE_BYTES {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            format!("response byte limit must be between 1 and {MAX_RESPONSE_BYTES}"),
        ));
    }
    if headers.len() > 32 {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "too many HTTP headers",
        ));
    }
    let method = match method {
        "GET" => Method::GET,
        "POST" => Method::POST,
        _ => {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "unsupported HTTP method; expected GET or POST",
            ))
        }
    };
    let is_get = method == Method::GET;
    let mut builder = client()?
        .request(method, url)
        .header(ACCEPT_ENCODING, "identity")
        .timeout(Duration::from_secs(timeout_secs.clamp(1, 3600) as u64));
    for entry in headers {
        if entry.len() > 8192 || entry.contains('\r') || entry.contains('\n') {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "invalid HTTP header",
            ));
        }
        let Some((name, value)) = entry.split_once(':') else {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "HTTP headers must use 'Name: value'",
            ));
        };
        let name = name.trim();
        let value = value.trim();
        if name.is_empty()
            || name.bytes().any(|byte| byte <= 0x20 || byte >= 0x7f)
            || value.contains('\0')
        {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "invalid HTTP header",
            ));
        }
        builder = builder.header(name, value);
    }
    if !is_get || !body.is_empty() {
        builder = builder.body(body.to_owned());
    }

    let mut response = builder
        .send()
        .await
        .map_err(|error| io::Error::other(format!("request failed for {url}: {error}")))?;
    let status = i64::from(response.status().as_u16());
    if let Some(length) = response.content_length() {
        if length > max_bytes as u64 {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                format!("response from {url} exceeds the {max_bytes}-byte limit"),
            ));
        }
    }
    let mut bytes: Vec<u8> = Vec::new();
    while let Some(chunk) = response
        .chunk()
        .await
        .map_err(|error| io::Error::other(format!("response read failed for {url}: {error}")))?
    {
        if bytes.len().saturating_add(chunk.len()) > max_bytes {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                format!("response from {url} exceeds the {max_bytes}-byte limit"),
            ));
        }
        bytes.extend_from_slice(&chunk);
    }
    let text = String::from_utf8(bytes).map_err(|_| {
        io::Error::new(
            io::ErrorKind::InvalidData,
            format!("response from {url} is not valid UTF-8"),
        )
    })?;
    Ok((status, text))
}

fn form_encode(value: &str) -> String {
    const HEX: &[u8; 16] = b"0123456789ABCDEF";
    let mut out = String::with_capacity(value.len());
    for &byte in value.as_bytes() {
        if byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b'_' | b'.' | b'~') {
            out.push(byte as char);
        } else {
            out.push('%');
            out.push(HEX[(byte >> 4) as usize] as char);
            out.push(HEX[(byte & 0x0f) as usize] as char);
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    use tokio::net::TcpListener;

    async fn serve_once(response: Vec<u8>) -> String {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        tokio::spawn(async move {
            let (mut socket, _) = listener.accept().await.unwrap();
            let mut buffer = [0u8; 2048];
            let _ = socket.read(&mut buffer).await;
            socket.write_all(&response).await.unwrap();
            socket.shutdown().await.unwrap();
        });
        format!("http://{addr}/file")
    }

    fn http_response(status: &str, body: &[u8]) -> Vec<u8> {
        let mut response = format!(
            "HTTP/1.1 {status}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
            body.len()
        )
        .into_bytes();
        response.extend_from_slice(body);
        response
    }

    fn temp_dir(tag: &str) -> PathBuf {
        let counter = TEMP_COUNTER.fetch_add(1, Ordering::Relaxed);
        let root = std::env::temp_dir().join(format!(
            "sigilnest-net-{tag}-{}-{counter}",
            std::process::id()
        ));
        let _ = std::fs::remove_dir_all(&root);
        std::fs::create_dir_all(&root).unwrap();
        root
    }

    #[tokio::test]
    async fn downloads_and_verifies_a_file() {
        let body = b"verified-download-body";
        let url = serve_once(http_response("200 OK", body)).await;
        let sha1 = hex_encode(&Sha1::digest(body));
        let root = temp_dir("ok");
        let destination = root.join("nested/file.bin");

        let bytes = download(
            url,
            destination.to_string_lossy().into_owned(),
            sha1,
            body.len() as i64,
            10,
        )
        .await
        .unwrap();
        assert_eq!(bytes, body.len() as i64);
        assert_eq!(std::fs::read(&destination).unwrap(), body);
        let entries: Vec<_> = std::fs::read_dir(destination.parent().unwrap())
            .unwrap()
            .map(|entry| entry.unwrap().file_name())
            .collect();
        assert_eq!(entries, vec![std::ffi::OsString::from("file.bin")]);
        std::fs::remove_dir_all(&root).unwrap();
    }

    #[tokio::test]
    async fn downloads_and_verifies_sha256() {
        let body = b"sha256-verified-body";
        let digest: String = sha2::Sha256::digest(body)
            .iter()
            .map(|byte| format!("{byte:02x}"))
            .collect();
        let url = serve_once(http_response("200 OK", body)).await;
        let root = temp_dir("sha256");
        let destination = root.join("file.bin");
        let written = download_sha256(
            url,
            destination.to_string_lossy().into_owned(),
            digest,
            body.len() as i64,
            10,
        )
        .await
        .unwrap();
        assert_eq!(written, body.len() as i64);
        assert_eq!(std::fs::read(&destination).unwrap(), body);

        let url = serve_once(http_response("200 OK", b"tampered")).await;
        let mismatch = root.join("mismatch.bin");
        let error = download_sha256(
            url,
            mismatch.to_string_lossy().into_owned(),
            "0".repeat(64),
            8,
            10,
        )
        .await
        .expect_err("SHA-256 mismatch must fail");
        assert_eq!(error.kind(), io::ErrorKind::InvalidData);
        assert!(!mismatch.exists());
        std::fs::remove_dir_all(&root).unwrap();
    }

    #[tokio::test]
    async fn downloads_with_digest_and_size_limit_when_length_unknown() {
        let body = b"bounded-maven-artifact";
        let digest: String = sha2::Sha256::digest(body)
            .iter()
            .map(|byte| format!("{byte:02x}"))
            .collect();
        let url = serve_once(http_response("200 OK", body)).await;
        let root = temp_dir("bounded");
        let destination = root.join("artifact.jar");
        let written = download_sha256_bounded(
            url,
            destination.to_string_lossy().into_owned(),
            digest.clone(),
            1024,
            10,
        )
        .await
        .unwrap();
        assert_eq!(written, body.len() as i64);
        assert_eq!(std::fs::read(&destination).unwrap(), body);

        let url = serve_once(http_response("200 OK", body)).await;
        let too_large = root.join("too-large.jar");
        let error = download_sha256_bounded(
            url,
            too_large.to_string_lossy().into_owned(),
            digest.clone(),
            body.len() as i64 - 1,
            10,
        )
        .await
        .expect_err("size limit must be enforced");
        assert_eq!(error.kind(), io::ErrorKind::InvalidData);
        assert!(!too_large.exists());

        let url = serve_once(http_response("200 OK", body)).await;
        let mismatch = root.join("mismatch-bounded.jar");
        let error = download_sha256_bounded(
            url,
            mismatch.to_string_lossy().into_owned(),
            "0".repeat(64),
            1024,
            10,
        )
        .await
        .expect_err("digest mismatch must fail");
        assert_eq!(error.kind(), io::ErrorKind::InvalidData);
        assert!(!mismatch.exists());
        std::fs::remove_dir_all(&root).unwrap();
    }

    #[tokio::test]
    async fn rejects_digest_mismatch_and_removes_temp_file() {
        let body = b"actual-body";
        let url = serve_once(http_response("200 OK", body)).await;
        let wrong_sha1 = "0".repeat(40);
        let root = temp_dir("sha");
        let destination = root.join("file.bin");

        let error = download(
            url,
            destination.to_string_lossy().into_owned(),
            wrong_sha1,
            body.len() as i64,
            10,
        )
        .await
        .expect_err("digest mismatch must fail");
        assert_eq!(error.kind(), io::ErrorKind::InvalidData);
        assert!(!destination.exists());
        assert_eq!(std::fs::read_dir(&root).unwrap().count(), 0);
        std::fs::remove_dir_all(&root).unwrap();
    }

    #[tokio::test]
    async fn rejects_content_length_mismatch_before_writing() {
        let body = b"short";
        let url = serve_once(http_response("200 OK", body)).await;
        let sha1 = hex_encode(&Sha1::digest(body));
        let root = temp_dir("size");
        let destination = root.join("file.bin");

        let error = download(
            url,
            destination.to_string_lossy().into_owned(),
            sha1,
            body.len() as i64 + 10,
            10,
        )
        .await
        .expect_err("size mismatch must fail");
        assert_eq!(error.kind(), io::ErrorKind::InvalidData);
        assert!(!destination.exists());
        assert_eq!(std::fs::read_dir(&root).unwrap().count(), 0);
        std::fs::remove_dir_all(&root).unwrap();
    }

    #[tokio::test]
    async fn request_reports_status_and_enforces_response_limit() {
        let body = b"hello";
        let url = serve_once(http_response("200 OK", body)).await;
        let error = request_with_limit("GET", &url, &[], "", 10, 4)
            .await
            .expect_err("oversized response must fail");
        assert_eq!(error.kind(), io::ErrorKind::InvalidData);

        let url = serve_once(http_response("404 Not Found", b"missing")).await;
        let (status, text) = request("GET".to_string(), url, Vec::new(), String::new(), 10)
            .await
            .unwrap();
        assert_eq!(status, 404);
        assert_eq!(text, "missing");
    }

    #[tokio::test]
    async fn request_rejects_unsafe_headers_without_sending() {
        let error = request(
            "POST".to_string(),
            "http://127.0.0.1:1/never".to_string(),
            vec!["X-Test: value\r\nInjected: yes".to_string()],
            String::new(),
            1,
        )
        .await
        .expect_err("newline in header must fail");
        assert_eq!(error.kind(), io::ErrorKind::InvalidInput);
    }

    #[test]
    fn form_encodes_oauth_values() {
        assert_eq!(form_encode("abcXYZ019-_.~"), "abcXYZ019-_.~");
        assert_eq!(
            form_encode("XboxLive.signin offline_access"),
            "XboxLive.signin%20offline_access"
        );
        assert_eq!(form_encode("a b+c/✓"), "a%20b%2Bc%2F%E2%9C%93");
    }

    #[tokio::test]
    async fn creates_distinct_exclusive_temporary_files() {
        let root = temp_dir("temp-exclusive");
        let destination = root.join("file.bin");
        let (first_path, first) = create_temp_file(&destination).await.unwrap();
        let (second_path, second) = create_temp_file(&destination).await.unwrap();
        assert_ne!(first_path, second_path);
        assert!(first_path.is_file());
        assert!(second_path.is_file());
        drop(first);
        drop(second);
        std::fs::remove_dir_all(&root).unwrap();
    }

    #[tokio::test]
    async fn reports_http_errors() {
        let url = serve_once(http_response("404 Not Found", b"missing")).await;
        let root = temp_dir("http");
        let destination = root.join("file.bin");
        let error = download(
            url,
            destination.to_string_lossy().into_owned(),
            "0".repeat(40),
            7,
            10,
        )
        .await
        .expect_err("HTTP error must fail");
        assert_eq!(error.kind(), io::ErrorKind::Other);
        assert!(!destination.exists());
        std::fs::remove_dir_all(&root).unwrap();
    }

    #[tokio::test]
    async fn caches_bounded_public_assets_and_rejects_bad_inputs() {
        let root = temp_dir("cache-asset");
        let destination = root.join("avatar.png");
        let url = serve_once(http_response("200 OK", b"skin-bytes")).await;
        let written = cache_asset(
            url.clone(),
            destination.to_string_lossy().into_owned(),
            64,
            10,
        )
        .await
        .unwrap();
        assert_eq!(written, 10);
        assert_eq!(std::fs::read(&destination).unwrap(), b"skin-bytes");

        let invalid_scheme = cache_asset(
            "file:///etc/passwd".to_string(),
            root.join("invalid.png").to_string_lossy().into_owned(),
            64,
            10,
        )
        .await
        .unwrap_err();
        assert_eq!(invalid_scheme.kind(), io::ErrorKind::InvalidInput);
        let invalid_limit = cache_asset(url, destination.to_string_lossy().into_owned(), 0, 10)
            .await
            .unwrap_err();
        assert_eq!(invalid_limit.kind(), io::ErrorKind::InvalidInput);

        let too_large = root.join("too-large.png");
        let url = serve_once(http_response("200 OK", b"0123456789")).await;
        let error = cache_asset(url, too_large.to_string_lossy().into_owned(), 4, 10)
            .await
            .unwrap_err();
        assert_eq!(error.kind(), io::ErrorKind::InvalidData);
        assert!(!too_large.exists());

        let missing = root.join("missing.png");
        let url = serve_once(http_response("404 Not Found", b"missing")).await;
        let error = cache_asset(url, missing.to_string_lossy().into_owned(), 64, 10)
            .await
            .unwrap_err();
        assert_eq!(error.kind(), io::ErrorKind::Other);
        assert!(!missing.exists());

        let empty = root.join("empty.png");
        let url = serve_once(http_response("200 OK", b"")).await;
        let error = cache_asset(url, empty.to_string_lossy().into_owned(), 64, 10)
            .await
            .unwrap_err();
        assert_eq!(error.kind(), io::ErrorKind::InvalidData);
        assert!(!empty.exists());

        std::fs::remove_dir_all(&root).unwrap();
    }
}
