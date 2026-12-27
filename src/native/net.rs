use std::io;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::LazyLock;
use std::time::Duration;

use reqwest::header::ACCEPT_ENCODING;
use rune::{ContextError, Module};
use sha1::{Digest, Sha1};
use tokio::io::AsyncWriteExt;

use crate::native::crypto::hex_encode;

static CLIENT: LazyLock<Result<reqwest::Client, String>> = LazyLock::new(|| {
    reqwest::Client::builder()
        .user_agent(concat!("Glyph/", env!("CARGO_PKG_VERSION")))
        .connect_timeout(Duration::from_secs(15))
        .pool_max_idle_per_host(32)
        .no_gzip()
        .build()
        .map_err(|error| error.to_string())
});
static TEMP_COUNTER: AtomicU64 = AtomicU64::new(0);

pub fn module() -> Result<Module, ContextError> {
    let mut m = Module::with_crate_item("glyph", ["net"])?;
    m.function("download", download).build()?;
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
    if expected_size < 0 {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "expected size must not be negative",
        ));
    }
    if expected_sha1.len() != 40 || !expected_sha1.bytes().all(|b| b.is_ascii_hexdigit()) {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "expected SHA-1 must be 40 hexadecimal characters",
        ));
    }

    let destination = PathBuf::from(destination);
    let tmp = temp_sibling(&destination);
    let result = download_to(
        &url,
        &tmp,
        &destination,
        &expected_sha1,
        expected_size,
        Duration::from_secs(timeout_secs.clamp(1, 3600) as u64),
    )
    .await;

    if result.is_err() {
        let _ = tokio::fs::remove_file(&tmp).await;
    }
    result
}

async fn download_to(
    url: &str,
    tmp: &Path,
    destination: &Path,
    expected_sha1: &str,
    expected_size: i64,
    timeout: Duration,
) -> io::Result<i64> {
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
        if length != expected_size as u64 {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                format!(
                    "size mismatch for {url}: expected {expected_size} bytes, server reported {length}"
                ),
            ));
        }
    }

    if let Some(parent) = destination.parent() {
        if !parent.as_os_str().is_empty() {
            tokio::fs::create_dir_all(parent).await?;
        }
    }

    let file = tokio::fs::File::create(tmp).await?;
    let mut writer = tokio::io::BufWriter::with_capacity(64 * 1024, file);
    let mut hasher = Sha1::new();
    let mut total: i64 = 0;

    let transfer = async {
        while let Some(chunk) = response
            .chunk()
            .await
            .map_err(|error| io::Error::other(format!("download failed for {url}: {error}")))?
        {
            total = total
                .checked_add(chunk.len() as i64)
                .ok_or_else(|| io::Error::new(io::ErrorKind::InvalidData, "download too large"))?;
            if total > expected_size {
                return Err(io::Error::new(
                    io::ErrorKind::InvalidData,
                    format!("download for {url} exceeded expected size of {expected_size} bytes"),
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

    if total != expected_size {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            format!("size mismatch for {url}: expected {expected_size} bytes, received {total}"),
        ));
    }

    let actual_sha1 = hex_encode(&hasher.finalize());
    if !actual_sha1.eq_ignore_ascii_case(expected_sha1) {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            format!("SHA-1 mismatch for {url}: expected {expected_sha1}, got {actual_sha1}"),
        ));
    }

    match tokio::fs::rename(tmp, destination).await {
        Ok(()) => {}
        Err(rename_error) => {
            if tokio::fs::try_exists(destination).await.unwrap_or(false) {
                tokio::fs::remove_file(destination).await?;
                tokio::fs::rename(tmp, destination)
                    .await
                    .map_err(|_| rename_error)?;
            } else {
                return Err(rename_error);
            }
        }
    }

    Ok(total)
}

fn temp_sibling(path: &Path) -> PathBuf {
    let name = path
        .file_name()
        .and_then(|name| name.to_str())
        .unwrap_or("glyph");
    let counter = TEMP_COUNTER.fetch_add(1, Ordering::Relaxed);
    path.with_file_name(format!(".{name}.tmp-{}-{counter}", std::process::id()))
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
        let root =
            std::env::temp_dir().join(format!("glyph-net-{tag}-{}-{counter}", std::process::id()));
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
}
