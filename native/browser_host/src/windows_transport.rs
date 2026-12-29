//! Windows named-pipe backend for the PineVault bridge transport.
//!
//! Connects to a local named pipe (`\\.\pipe\pinevault_bridge` by default)
//! through the `windows-sys` raw FFI surface. The pipe is opened in blocking
//! (non-overlapped) mode; the OS handle is wrapped in an RAII guard that
//! closes the handle on drop via std's [`OwnedHandle`].
//!
//! Byte read/write go through std's [`File`] wrapper, which itself issues the
//! kernel32 `ReadFile`/`WriteFile` syscalls; `FlushFileBuffers` is called
//! explicitly on the raw handle. This module is compiled only under
//! `cfg(windows)`; the macOS build never sees the Windows API calls.

use std::fs::File;
use std::io::{self, Read, Write};
use std::os::windows::io::{AsRawHandle, FromRawHandle, OwnedHandle};
use std::time::Duration;

use windows_sys::Win32::Foundation::{
    ERROR_PIPE_BUSY, GENERIC_READ, GENERIC_WRITE, HANDLE, INVALID_HANDLE_VALUE,
};
use windows_sys::Win32::Storage::FileSystem::{CreateFileW, FlushFileBuffers, OPEN_EXISTING};
use windows_sys::Win32::System::Pipes::WaitNamedPipeW;

/// RAII guard around the Windows pipe handle. On drop the inner
/// [`OwnedHandle`] (owned by [`File`]) closes the handle via `CloseHandle`
/// exactly once.
struct PipeHandle(File);

/// Named-pipe transport connected to the local bridge service.
pub(crate) struct PipeTransport {
    file: PipeHandle,
}

impl PipeTransport {
    /// Open the named pipe.
    ///
    /// `name` is either `\\.\pipe\pinevault_bridge` directly, or the portion
    /// after a `pipe://` prefix. On `ERROR_PIPE_BUSY` the client waits on
    /// `WaitNamedPipeW` for at most `timeout` and retries the open once.
    pub(crate) fn connect(name: &str, timeout: Duration) -> io::Result<Self> {
        let pipe_name = normalize_pipe_name(name)?;
        let wide = to_wide(&pipe_name);

        let handle = open_pipe(&wide, timeout)?;
        // SAFETY: `handle` is a valid, uniquely-owned pipe handle returned by
        // `CreateFileW`; `OwnedHandle` closes it exactly once on drop.
        let owned = unsafe { OwnedHandle::from_raw_handle(handle) };
        Ok(Self {
            file: PipeHandle(File::from(owned)),
        })
    }
}

/// Validate and normalize a pipe endpoint to the canonical `\\.\pipe\...`
/// form expected by `CreateFileW` / `WaitNamedPipeW`.
fn normalize_pipe_name(name: &str) -> io::Result<String> {
    let trimmed = name.trim();
    if trimmed.is_empty() {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "pipe:// endpoint has an empty pipe name",
        ));
    }
    if trimmed.starts_with(r"\\.\pipe\") {
        Ok(trimmed.to_owned())
    } else {
        Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            format!("named pipe path must start with '\\\\.\\pipe\\', got '{trimmed}'"),
        ))
    }
}

/// Encode the name as a NUL-terminated UTF-16 wide string.
fn to_wide(name: &str) -> Vec<u16> {
    name.encode_utf16().chain(std::iter::once(0)).collect()
}

/// Maximum wait (milliseconds) handed to `WaitNamedPipeW` while the named pipe
/// is busy; 0 maps to an infinite wait.
const INFINITE_WAIT_MS: u32 = 0xFFFFFFFF;

/// Open the pipe, retrying once after `WaitNamedPipeW` when it is busy.
fn open_pipe(wide: &[u16], timeout: Duration) -> io::Result<HANDLE> {
    let timeout_ms = match timeout.as_millis() {
        0 => INFINITE_WAIT_MS,
        millis => millis.min(INFINITE_WAIT_MS as u128) as u32,
    };

    // SAFETY: `wide` is a NUL-terminated wide string that outlives the call;
    // security attributes are NULL (default descriptor), blocking mode, no
    // template file.
    let attempt = unsafe {
        CreateFileW(
            wide.as_ptr(),
            GENERIC_READ | GENERIC_WRITE,
            0,
            std::ptr::null(),
            OPEN_EXISTING,
            0,
            std::ptr::null_mut(),
        )
    };

    if attempt != INVALID_HANDLE_VALUE {
        return Ok(attempt);
    }

    let err = io::Error::last_os_error();
    if err.raw_os_error() != Some(ERROR_PIPE_BUSY as i32) {
        return Err(err);
    }

    // Pipe exists but is busy (another client holding it). Wait for it to
    // become available, then retry the open once.
    // SAFETY: `wide` remains a valid NUL-terminated wide string for the call.
    let waited = unsafe { WaitNamedPipeW(wide.as_ptr(), timeout_ms) };
    if waited == 0 {
        // Still busy after the wait, or the wait timed out.
        return Err(io::Error::new(
            io::ErrorKind::TimedOut,
            format!("named pipe is busy after waiting {timeout_ms} ms: {err}"),
        ));
    }

    // SAFETY: same as above.
    let retry = unsafe {
        CreateFileW(
            wide.as_ptr(),
            GENERIC_READ | GENERIC_WRITE,
            0,
            std::ptr::null(),
            OPEN_EXISTING,
            0,
            std::ptr::null_mut(),
        )
    };
    if retry == INVALID_HANDLE_VALUE {
        return Err(io::Error::last_os_error());
    }
    Ok(retry)
}

/// Read one framed response from the pipe: 4-byte LE header + validated body.
fn read_pipe_frame(file: &mut File) -> io::Result<Vec<u8>> {
    let mut header = [0u8; crate::transport::HEADER_LEN];
    file.read_exact(&mut header)?;

    let declared = crate::transport::validate_response_header(header)?;
    let mut body = vec![0u8; declared];
    file.read_exact(&mut body)?;

    let mut frame = Vec::with_capacity(crate::transport::HEADER_LEN + declared);
    frame.extend_from_slice(&header);
    frame.append(&mut body);
    Ok(frame)
}

impl crate::transport::BridgeTransport for PipeTransport {
    fn exchange(&mut self, framed_request: &[u8]) -> io::Result<Vec<u8>> {
        crate::transport::validate_request_frame(framed_request)?;

        self.file.0.write_all(framed_request)?;

        // Make sure the request reaches the server before waiting on the
        // response; the server reads from the client write half.
        // SAFETY: the owned handle is open and non-null for this call.
        let flushed = unsafe { FlushFileBuffers(self.file.0.as_raw_handle()) };
        if flushed == 0 {
            return Err(io::Error::last_os_error());
        }

        let response = read_pipe_frame(&mut self.file.0)?;
        Ok(response)
    }
}
