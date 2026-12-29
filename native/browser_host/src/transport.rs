//! IPC transport layer for the PineVault browser native messaging host.
//!
//! The transport speaks the Chromium Native Messaging framing on every backend:
//!
//! * request/response body prefixed by a 4-byte little-endian `u32` length;
//! * body is a JSON payload (validated by the protocol layer upstream);
//! * body size is capped at [`MAX_FRAME_BODY`] to bound memory and reject
//!   malformed or hostile frames.
//!
//! Backends selected by the endpoint scheme:
//!
//! | Scheme                              | Platform | Backend                                  |
//! |-------------------------------------|----------|------------------------------------------|
//! | `unix:///abs/path.sock`             | Unix     | [`unix_transport::UnixTransport`]        |
//! | `tcp://127.0.0.1:PORT`              | All      | [`TcpTransport`] (loopback only)         |
//! | `pipe://\\.\pipe\pinevault_bridge`   | Windows  | [`windows_transport::PipeTransport`]     |
//!
//! The transport layer never parses the JSON body; it only moves framed bytes
//! and enforces the framing/security limits below.

use std::io::{self, Read, Write};
use std::net::{SocketAddr, TcpStream, ToSocketAddrs};
use std::time::Duration;

#[cfg(unix)]
#[path = "unix_transport.rs"]
mod unix_transport;
#[cfg(unix)]
use unix_transport::UnixTransport;

#[cfg(windows)]
#[path = "windows_transport.rs"]
mod windows_transport;
#[cfg(windows)]
use windows_transport::PipeTransport;

/// Maximum body size accepted for a single frame: 1 MiB.
pub const MAX_FRAME_BODY: usize = 1024 * 1024;

/// Byte length of the Native Messaging length header.
pub(crate) const HEADER_LEN: usize = 4;

/// Endpoint plus per-request timeouts consumed by [`create_transport`].
#[derive(Debug, Clone)]
pub struct TransportConfig {
    /// `unix:///abs/path.sock` | `tcp://127.0.0.1:PORT` | `pipe://\\.\pipe\pinevault_bridge`.
    /// Relative paths are expected to already be resolved against the config
    /// file directory by the caller.
    pub endpoint: String,
    /// Read/write timeout in milliseconds. Defaults to 10000 at the call site;
    /// 0 means "no timeout" for the underlying stream (discouraged).
    pub timeout_ms: u64,
}

/// One framed IPC channel between the native host and the main app / browser
/// bridge.
///
/// Implementations are expected to be stateless across exchanges: the
/// Unix/TCP backends reconnect for every [`exchange`](BridgeTransport::exchange)
/// so a dropped connection cannot leave stale state or partial frames behind.
pub trait BridgeTransport {
    /// Send a complete framed request (`4-byte LE length + JSON body`), then
    /// read one complete framed response and return it in the same `4-byte LE
    /// header + body` layout.
    ///
    /// # Errors
    ///
    /// * [`io::ErrorKind::InvalidInput`] — the request frame itself is malformed
    ///   (too short, declared/actual length mismatch, body over the 1 MiB cap);
    ///   nothing is written to the wire in this case.
    /// * [`io::ErrorKind::InvalidData`] — the response header declares a body
    ///   over the 1 MiB cap; allocation is refused before reading the body.
    /// * Connection / timeout / OS errors are forwarded from the backend.
    fn exchange(&mut self, framed_request: &[u8]) -> io::Result<Vec<u8>>;
}

/// Build a transport for the configured endpoint.
///
/// # Errors
///
/// * [`io::ErrorKind::InvalidInput`] — unknown scheme, malformed `tcp://`
///   `host:port`, or a non-loopback TCP host.
/// * [`io::ErrorKind::Unsupported`] — a scheme the current platform cannot
///   serve (e.g. `unix://` on Windows, `pipe://` on non-Windows).
/// * Backend connection errors (not found, refused, timeout, …).
pub fn create_transport(config: &TransportConfig) -> io::Result<Box<dyn BridgeTransport>> {
    let timeout = Duration::from_millis(config.timeout_ms);

    #[cfg(unix)]
    if let Some(path) = config.endpoint.strip_prefix("unix://") {
        return Ok(Box::new(UnixTransport::connect(path, timeout)?));
    }
    #[cfg(not(unix))]
    if config.endpoint.starts_with("unix://") {
        return Err(io::Error::new(
            io::ErrorKind::Unsupported,
            format!("unix:// endpoint is not supported on this platform: {}", config.endpoint),
        ));
    }

    if let Some(rest) = config.endpoint.strip_prefix("tcp://") {
        return Ok(Box::new(create_tcp_transport(rest, timeout)?));
    }

    #[cfg(windows)]
    {
        if let Some(name) = config.endpoint.strip_prefix("pipe://") {
            return Ok(Box::new(PipeTransport::connect(name, timeout)?));
        }
        // Bare `\\.\pipe\...` without the scheme prefix.
        if config.endpoint.starts_with(r"\\.\pipe\") {
            return Ok(Box::new(PipeTransport::connect(&config.endpoint, timeout)?));
        }
    }

    #[cfg(not(windows))]
    {
        if config.endpoint.starts_with("pipe://") {
            return Err(io::Error::new(
                io::ErrorKind::Unsupported,
                format!("pipe:// named-pipe endpoint is Windows-only: {}", config.endpoint),
            ));
        }
    }

    Err(io::Error::new(
        io::ErrorKind::InvalidInput,
        format!(
            "unsupported endpoint scheme in '{}' (expected unix:///…, tcp://host:port or pipe://…)",
            config.endpoint
        ),
    ))
}

// ---------------------------------------------------------------------------
// Shared frame helpers
// ---------------------------------------------------------------------------

/// Validate an outgoing framed request.
///
/// Returns the declared body length when the frame is well-formed.
fn validate_request_frame(frame: &[u8]) -> io::Result<usize> {
    if frame.len() < HEADER_LEN {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            format!("request frame is {} bytes, shorter than the 4-byte header", frame.len()),
        ));
    }
    let declared = u32::from_le_bytes(frame[0..HEADER_LEN].try_into().unwrap()) as usize;
    if declared > MAX_FRAME_BODY {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            format!(
                "request declares body length {declared} bytes, exceeding the {MAX_FRAME_BODY} byte cap"
            ),
        ));
    }
    let actual = frame.len() - HEADER_LEN;
    if declared != actual {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            format!(
                "request header declares {declared} body bytes but the frame carries {actual} body bytes"
            ),
        ));
    }
    Ok(declared)
}

/// Validate a response length header, refusing bodies over the 1 MiB cap
/// before any allocation happens.
pub(crate) fn validate_response_header(header: [u8; HEADER_LEN]) -> io::Result<usize> {
    let declared = u32::from_le_bytes(header) as usize;
    if declared > MAX_FRAME_BODY {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            format!(
                "response declares body length {declared} bytes, exceeding the {MAX_FRAME_BODY} byte cap; refusing to allocate"
            ),
        ));
    }
    Ok(declared)
}

/// Read one complete framed response from a blocking reader and reassemble
/// it as `header + body`.
fn read_frame<R: Read>(reader: &mut R) -> io::Result<Vec<u8>> {
    let mut header = [0u8; HEADER_LEN];
    reader.read_exact(&mut header)?;
    let declared = validate_response_header(header)?;
    let mut body = vec![0u8; declared];
    reader.read_exact(&mut body)?;
    let mut frame = Vec::with_capacity(HEADER_LEN + declared);
    frame.extend_from_slice(&header);
    frame.append(&mut body);
    Ok(frame)
}

// ---------------------------------------------------------------------------
// TCP loopback transport (all platforms)
// ---------------------------------------------------------------------------

/// Loopback-only TCP transport. Only `127.0.0.1`, `localhost` and `::1` are
/// accepted as hosts so the decrypted IPC channel cannot be exposed to the
/// network.
struct TcpTransport {
    addr: SocketAddr,
    display: String,
    timeout: Duration,
}

fn create_tcp_transport(rest: &str, timeout: Duration) -> io::Result<TcpTransport> {
    let (host, port_str) = rest.rsplit_once(':').ok_or_else(|| {
        io::Error::new(
            io::ErrorKind::InvalidInput,
            format!("tcp:// endpoint must be host:port, got '{rest}'"),
        )
    })?;

    // Strip IPv6 bracket form: `[::1]:1234`.
    let host_clean = host.trim_matches(|c| c == '[' || c == ']');
    match host_clean {
        "127.0.0.1" | "localhost" | "::1" => {}
        other => {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                format!(
                    "tcp host '{other}' is not loopback; only 127.0.0.1, localhost and [::1] are allowed"
                ),
            ));
        }
    }

    let port: u16 = port_str.parse().map_err(|_| {
        io::Error::new(
            io::ErrorKind::InvalidInput,
            format!("tcp port '{port_str}' is not a valid u16 port number"),
        )
    })?;

    // Resolve up front so a bad name fails here with a clear message instead of
    // inside `exchange`. `SocketAddr::from_str` only accepts numeric IPs, so
    // resolve `localhost` here and keep the concrete address for connect.
    let display = format!("{host_clean}:{port}");
    let resolved = display.to_socket_addrs()?.next().ok_or_else(|| {
        io::Error::new(
            io::ErrorKind::InvalidInput,
            format!("tcp endpoint '{display}' does not resolve"),
        )
    })?;

    Ok(TcpTransport {
        addr: resolved,
        display,
        timeout,
    })
}

impl BridgeTransport for TcpTransport {
    fn exchange(&mut self, framed_request: &[u8]) -> io::Result<Vec<u8>> {
        validate_request_frame(framed_request)?;

        let mut stream = TcpStream::connect_timeout(&self.addr, self.timeout)
            .map_err(|e| io::Error::new(e.kind(), format!("connect tcp {}: {e}", self.display)))?;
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

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

#[cfg(test)]
mod tests {
    use super::*;
    use std::path::PathBuf;
    use std::sync::mpsc;

    fn make_frame(body: &[u8]) -> Vec<u8> {
        let mut frame = (body.len() as u32).to_le_bytes().to_vec();
        frame.extend_from_slice(body);
        frame
    }

    fn frame_header(declared: u32) -> Vec<u8> {
        declared.to_le_bytes().to_vec()
    }

    /// Like `Result::expect_err`, but the `Box<dyn BridgeTransport>` Ok type
    /// does not implement `Debug`, so match explicitly instead.
    fn expect_transport_err(config: &TransportConfig) -> io::Error {
        match create_transport(config) {
            Ok(_) => panic!("expected transport creation to fail for '{}'", config.endpoint),
            Err(e) => e,
        }
    }

    /// Short unique socket path under `/tmp`. The per-user temp dir on macOS
    /// expands to a long `/var/folders/...` path that overflows `sun_path`, so
    /// use the short `/tmp` root with a pid-tagged filename.
    fn temp_socket_path(tag: &str) -> PathBuf {
        PathBuf::from("/tmp").join(format!("pv_{tag}_{}.sock", std::process::id()))
    }

    // --- Unix socket round trip ------------------------------------------------

    #[cfg(unix)]
    #[test]
    fn unix_transport_roundtrip_echoes_frame() {
        use std::os::unix::net::UnixListener;
        use std::thread;

        let sock = temp_socket_path("echo");
        let listener = UnixListener::bind(&sock).expect("bind unix socket");

        let request = make_frame(br#"{"cmd":"ping","nonce":"abc123"}"#);
        let request_clone = request.clone();
        let listener_clone = listener.try_clone().expect("clone listener");

        let handle = thread::spawn(move || {
            let (mut stream, _) = listener_clone.accept().expect("accept");
            let mut header = [0u8; HEADER_LEN];
            stream.read_exact(&mut header).expect("read header");
            let len = u32::from_le_bytes(header) as usize;
            let mut body = vec![0u8; len];
            stream.read_exact(&mut body).expect("read body");
            // Echo the identical frame back.
            stream.write_all(&request_clone).expect("write response");
            stream.flush().expect("flush");
        });

        let config = TransportConfig {
            endpoint: format!("unix://{}", sock.display()),
            timeout_ms: 2000,
        };
        let mut transport = create_transport(&config).expect("create unix transport");
        let response = transport.exchange(&request).expect("exchange");
        handle.join().expect("server thread joined");

        assert_eq!(response, request, "unix round-trip must return the identical frame");
    }

    #[cfg(unix)]
    #[test]
    fn unix_transport_reports_missing_socket_as_clear_error() {
        let sock = temp_socket_path("missing");
        let config = TransportConfig {
            endpoint: format!("unix://{}", sock.display()),
            timeout_ms: 1000,
        };
        let mut transport = create_transport(&config).expect("create transport");
        let request = make_frame(b"{}");
        let err = transport.exchange(&request).expect_err("missing socket must fail");
        assert!(format!("{err}").contains("unix socket"), "error should name the socket: {err}");
    }

    // --- TCP loopback round trip ----------------------------------------------

    #[test]
    fn tcp_transport_roundtrip_echoes_frame() {
        use std::net::TcpListener;
        use std::thread;

        let request = make_frame(br#"{"cmd":"ping","nonce":"zzz987"}"#);

        // Bind one listener per host so `localhost` (which may resolve to ::1
        // only on macOS) matches the family the listener actually bound.
        for host in ["127.0.0.1", "localhost"] {
            let listener = TcpListener::bind((host, 0)).expect("bind tcp loopback");
            let port = listener.local_addr().expect("local addr").port();
            let request_clone = request.clone();

            let handle = thread::spawn(move || {
                let (mut stream, _) = listener.accept().expect("accept");
                let mut header = [0u8; HEADER_LEN];
                stream.read_exact(&mut header).expect("read header");
                let len = u32::from_le_bytes(header) as usize;
                let mut body = vec![0u8; len];
                stream.read_exact(&mut body).expect("read body");
                stream.write_all(&request_clone).expect("write response");
                stream.flush().expect("flush");
            });

            let config = TransportConfig {
                endpoint: format!("tcp://{host}:{port}"),
                timeout_ms: 2000,
            };
            let mut transport = create_transport(&config).expect("create tcp transport");
            let response = transport.exchange(&request).expect("exchange");
            assert_eq!(response, request, "tcp round-trip via {host} must return the identical frame");
            handle.join().expect("server thread joined");
        }
    }

    #[test]
    fn tcp_transport_rejects_non_loopback_host() {
        let config = TransportConfig {
            endpoint: "tcp://8.8.8.8:12345".to_string(),
            timeout_ms: 1000,
        };
        let err = expect_transport_err(&config);
        assert_eq!(err.kind(), io::ErrorKind::InvalidInput);
        assert!(format!("{err}").contains("not loopback"));
    }

    #[test]
    fn tcp_transport_rejects_malformed_endpoint() {
        let bad = [
            "tcp://127.0.0.1",
            "tcp://127.0.0.1:abc",
            "tcp://127.0.0.1:70000",
            "tcp://[::1",
        ];
        for endpoint in bad {
            let config = TransportConfig {
                endpoint: endpoint.to_string(),
                timeout_ms: 1000,
            };
            let err = expect_transport_err(&config);
            assert_eq!(err.kind(), io::ErrorKind::InvalidInput, "{endpoint}");
        }
    }

    // --- Request frame validation ---------------------------------------------

    #[test]
    fn rejects_malformed_request_frames_before_writing() {
        // Validation runs before any connect/write, so a dummy tcp endpoint is
        // enough to exercise the rejection path.
        let config = TransportConfig {
            endpoint: "tcp://127.0.0.1:1".to_string(),
            timeout_ms: 1000,
        };
        let mut transport = create_transport(&config).expect("transport");

        let short = vec![0u8; 3];
        let err = transport.exchange(&short).expect_err("short frame rejected");
        assert_eq!(err.kind(), io::ErrorKind::InvalidInput);

        // Declared length != actual body length.
        let mut mismatch = frame_header(100);
        mismatch.extend_from_slice(b"body of 13 bytes");
        let err = transport.exchange(&mismatch).expect_err("mismatch rejected");
        assert_eq!(err.kind(), io::ErrorKind::InvalidInput);

        // Declared body over the 1 MiB cap.
        let mut oversized = frame_header(MAX_FRAME_BODY as u32 + 1);
        oversized.extend_from_slice(b"{}");
        let err = transport.exchange(&oversized).expect_err("oversized rejected");
        assert_eq!(err.kind(), io::ErrorKind::InvalidInput);
    }

    // --- Response header attack -----------------------------------------------

    #[cfg(unix)]
    #[test]
    fn rejects_oversized_response_header_without_hanging() {
        use std::os::unix::net::UnixListener;
        use std::thread;

        let sock = temp_socket_path("evil");
        let listener = UnixListener::bind(&sock).expect("bind");
        let listener_clone = listener.try_clone().expect("clone");

        let (tx, rx) = mpsc::channel();
        let handle = thread::spawn(move || {
            let (mut stream, _) = listener_clone.accept().expect("accept");
            // Drain the request header + body so the client does not block on a
            // half-written request, then advertise a huge body and stop.
            let mut header = [0u8; HEADER_LEN];
            let _ = stream.read_exact(&mut header);
            let len = u32::from_le_bytes(header) as usize;
            let mut body = vec![0u8; len];
            let _ = stream.read_exact(&mut body);
            let _ = stream.write_all(&frame_header(0x7FFFFFFF));
            let _ = tx.send(());
            thread::sleep(Duration::from_millis(200));
        });

        let config = TransportConfig {
            endpoint: format!("unix://{}", sock.display()),
            timeout_ms: 2000,
        };
        let mut transport = create_transport(&config).expect("transport");
        let request = make_frame(b"{}");
        let err = transport.exchange(&request).expect_err("huge response header must fail");
        assert_eq!(err.kind(), io::ErrorKind::InvalidData);
        assert!(format!("{err}").contains("exceeding the"), "error describes the cap: {err}");

        rx.recv_timeout(Duration::from_secs(1)).ok();
        handle.join().expect("server thread joined");
    }

    // --- Scheme / platform guards ---------------------------------------------

    #[test]
    fn rejects_unknown_scheme() {
        let config = TransportConfig {
            endpoint: "http://127.0.0.1:8080".to_string(),
            timeout_ms: 1000,
        };
        let err = expect_transport_err(&config);
        assert_eq!(err.kind(), io::ErrorKind::InvalidInput);
    }

    #[cfg(not(windows))]
    #[test]
    fn rejects_pipe_scheme_on_non_windows() {
        let config = TransportConfig {
            endpoint: r"pipe://\\.\pipe\pinevault_bridge".to_string(),
            timeout_ms: 1000,
        };
        let err = expect_transport_err(&config);
        assert_eq!(err.kind(), io::ErrorKind::Unsupported);
    }

    #[cfg(not(windows))]
    #[test]
    fn rejects_bare_pipe_path_on_non_windows() {
        let config = TransportConfig {
            endpoint: r"\\.\pipe\pinevault_bridge".to_string(),
            timeout_ms: 1000,
        };
        let err = expect_transport_err(&config);
        assert_eq!(err.kind(), io::ErrorKind::InvalidInput);
    }
}
