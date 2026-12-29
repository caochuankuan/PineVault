//! Unix domain socket backend for the PineVault bridge transport.
//!
//! Every [`exchange`](BridgeTransport::exchange) opens a fresh
//! [`UnixStream`]: reconnecting per exchange keeps the channel stateless so a
//! half-finished frame or a server-side close cannot leave stale state on the
//! next request. The main app is expected to keep the socket listener alive
//! between exchanges.

use std::io::{self, Write};
use std::os::unix::net::UnixStream;
use std::time::Duration;

use crate::transport::{read_frame, validate_request_frame, BridgeTransport};

/// Conservative `sun_path` capacity: Linux is 108 bytes, macOS is 104, so
/// 104 is the safe cross-platform ceiling for a filesystem path.
const MAX_SUN_PATH_LEN: usize = 104;

/// Unix-domain-socket transport.
pub(crate) struct UnixTransport {
    path: String,
    timeout: Duration,
}

impl UnixTransport {
    /// Validate the endpoint path up front; the actual socket connection is
    /// made per exchange in [`BridgeTransport::exchange`].
    pub(crate) fn connect(path: &str, timeout: Duration) -> io::Result<Self> {
        let trimmed = path.trim_start_matches('/');
        if trimmed.is_empty() {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "unix:// endpoint has an empty socket path",
            ));
        }

        let path_bytes = path.as_bytes();
        if path_bytes.len() >= MAX_SUN_PATH_LEN {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                format!(
                    "unix socket path is {} bytes, exceeding the {MAX_SUN_PATH_LEN} byte sun_path limit: '{}'",
                    path_bytes.len(),
                    path
                ),
            ));
        }

        if path_bytes.contains(&0) {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                format!("unix socket path contains an interior NUL: '{path}'"),
            ));
        }

        Ok(Self {
            path: path.to_owned(),
            timeout,
        })
    }
}

impl BridgeTransport for UnixTransport {
    fn exchange(&mut self, framed_request: &[u8]) -> io::Result<Vec<u8>> {
        validate_request_frame(framed_request)?;

        // A fresh stream per exchange. A stale socket file (present on disk but
        // no listener attached) surfaces here as a connection refused / no such
        // file error; wrap it so the path is visible in the message.
        let mut stream = UnixStream::connect(&self.path).map_err(|e| {
            let detail = match e.kind() {
                io::ErrorKind::NotFound => "socket file not found (stale path or server not started)",
                io::ErrorKind::ConnectionRefused => "connection refused (socket exists but no listener; stale socket file?)",
                io::ErrorKind::PermissionDenied => "permission denied on the socket file",
                io::ErrorKind::InvalidInput => "invalid socket path (too long or malformed)",
                _ => "failed to connect to the unix socket",
            };
            io::Error::new(
                e.kind(),
                format!("connect unix socket '{}': {detail}: {e}", self.path),
            )
        })?;

        stream
            .set_read_timeout(Some(self.timeout))
            .map_err(|e| io::Error::new(e.kind(), format!("set read timeout: {e}")))?;
        stream
            .set_write_timeout(Some(self.timeout))
            .map_err(|e| io::Error::new(e.kind(), format!("set write timeout: {e}")))?;

        stream.write_all(framed_request)?;
        stream.flush()?;

        let response = read_frame(&mut stream)?;
        Ok(response)
    }
}
