//! Stable C ABI exported for Swift/Flutter consumption.
//!
//! Every public symbol here must stay in lock-step with
//! `include/pinevault_core.h`. The FFI boundary:
//!
//! * converts raw C pointers into UTF-8 strings / byte slices;
//! * runs the core operation through [`crate::handle`];
//! * returns a NUL-terminated UTF-8 JSON string allocated by Rust, released
//!   with [`pv_free_string`];
//! * catches panics so a Rust failure never unwinds into the Swift side.
//!
//! Response shape:
//!
//! ```json
//! { "ok": true,  "...domain field": "..." }
//! { "ok": false, "error": "human-readable reason" }
//! ```

use std::ffi::{CStr, CString};
use std::os::raw::c_char;
use std::panic::{catch_unwind, AssertUnwindSafe};

use base64::Engine as _;
use serde_json::{json, Value};

use crate::handle::{self, CoreError};

// ---------------------------------------------------------------------------
// Pointer / JSON helpers
// ---------------------------------------------------------------------------

/// Parse a non-NULL C string as UTF-8; the slice is valid for the call scope.
///
/// # Safety
/// The caller must guarantee that `ptr` points to a NUL-terminated byte buffer
/// valid for the duration of this call; the bytes must be UTF-8. A `NULL`
/// pointer is reported as a [`CoreError::BadRequest`] rather than dereferenced.
unsafe fn cstr<'a>(ptr: *const c_char) -> Result<&'a str, CoreError> {
    if ptr.is_null() {
        return Err(CoreError::BadRequest("null string argument".into()));
    }
    CStr::from_ptr(ptr)
        .to_str()
        .map_err(|e| CoreError::BadRequest(e.to_string()))
}

/// Parse a nullable C string; `NULL` or an empty string maps to `None`.
///
/// # Safety
/// When non-NULL, `ptr` must point to a NUL-terminated, UTF-8 byte buffer valid
/// for the duration of this call.
unsafe fn cstr_opt(ptr: *const c_char) -> Result<Option<String>, CoreError> {
    if ptr.is_null() {
        return Ok(None);
    }
    let s = CStr::from_ptr(ptr)
        .to_str()
        .map_err(|e| CoreError::BadRequest(e.to_string()))?;
    Ok(if s.is_empty() { None } else { Some(s.to_owned()) })
}

/// Read a byte slice from a raw pointer/length pair.
///
/// # Safety
/// When `len > 0`, `ptr` must be non-NULL, properly aligned and valid for the
/// `len` byte range. A NULL pointer with a non-zero length is reported as a
/// [`CoreError::BadRequest`] instead of constructing a raw slice. When
/// `len == 0` the returned empty slice is a static empty slice: the pointer
/// is never dereferenced, so a NULL pointer paired with length zero is safe.
unsafe fn bytes_from<'a>(ptr: *const u8, len: usize) -> Result<&'a [u8], CoreError> {
    if len == 0 {
        return Ok(&[]);
    }
    if ptr.is_null() {
        return Err(CoreError::BadRequest("null bytes argument".into()));
    }
    Ok(std::slice::from_raw_parts(ptr, len))
}

/// Serialize a response value into a Rust-allocated C string.
fn into_cstring(value: Value) -> *mut c_char {
    let text = serde_json::to_string(&value)
        .unwrap_or_else(|_| "{\"ok\":false,\"error\":\"json encode failed\"}".to_string());
    CString::new(text)
        .unwrap_or_else(|_| CString::new("{\"ok\":false,\"error\":\"response contains NUL\"}").unwrap())
        .into_raw()
}

/// Attach `ok: true` to a success value, or produce an error envelope.
fn finish(result: Result<Value, CoreError>) -> *mut c_char {
    let value = match result {
        Ok(mut v) => {
            v["ok"] = json!(true);
            v
        }
        Err(e) => json!({"ok": false, "error": e.to_string()}),
    };
    into_cstring(value)
}

fn panic_response(_: Box<dyn std::any::Any>) -> *mut c_char {
    into_cstring(json!({"ok": false, "error": "internal panic in native core"}))
}

// ---------------------------------------------------------------------------
// Exports
// ---------------------------------------------------------------------------

/// Unlock a `.pvlt` envelope with a master password.
#[no_mangle]
pub extern "C" fn pv_vault_unlock(
    bytes: *const u8,
    len: usize,
    password_utf8: *const c_char,
) -> *mut c_char {
    catch_unwind(AssertUnwindSafe(|| {
        finish(|| -> Result<Value, CoreError> {
            let bytes = unsafe { bytes_from(bytes, len) }?;
            let password = unsafe { cstr(password_utf8) }?;
            let unlocked = handle::unlock_with_password(bytes, password)?;
            let vault_id = unlocked
                .vault_json
                .get("id")
                .and_then(|v| v.as_str())
                .unwrap_or_default()
                .to_string();
            let handle_id = handle::register(unlocked);
            Ok(json!({"handle": handle_id, "vaultId": vault_id}))
        }())
    }))
    .unwrap_or_else(|payload| panic_response(payload))
}

/// Unlock a `.pvlt` envelope directly with a base64 vault key.
#[no_mangle]
pub extern "C" fn pv_vault_unlock_with_key(
    bytes: *const u8,
    len: usize,
    vault_key_b64: *const c_char,
) -> *mut c_char {
    catch_unwind(AssertUnwindSafe(|| {
        finish(|| -> Result<Value, CoreError> {
            let bytes = unsafe { bytes_from(bytes, len) }?;
            let vault_key_b64 = unsafe { cstr(vault_key_b64) }?;
            let unlocked = handle::unlock_with_key(bytes, vault_key_b64)?;
            let vault_id = unlocked
                .vault_json
                .get("id")
                .and_then(|v| v.as_str())
                .unwrap_or_default()
                .to_string();
            let handle_id = handle::register(unlocked);
            Ok(json!({"handle": handle_id, "vaultId": vault_id}))
        }())
    }))
    .unwrap_or_else(|payload| panic_response(payload))
}

/// List entries in an open vault, optionally filtered by `query_utf8`.
#[no_mangle]
pub extern "C" fn pv_vault_list_entries(
    handle: *const c_char,
    query_utf8: *const c_char,
) -> *mut c_char {
    catch_unwind(AssertUnwindSafe(|| {
        finish(|| -> Result<Value, CoreError> {
            let handle = unsafe { cstr(handle) }?;
            let query = unsafe { cstr_opt(query_utf8) }?;
            let entries = handle::list_entries(handle, query.as_deref())?;
            Ok(json!({"entries": entries}))
        }())
    }))
    .unwrap_or_else(|payload| panic_response(payload))
}

/// Fetch one entry by id.
#[no_mangle]
pub extern "C" fn pv_vault_get_item(handle: *const c_char, id_utf8: *const c_char) -> *mut c_char {
    catch_unwind(AssertUnwindSafe(|| {
        finish(|| -> Result<Value, CoreError> {
            let handle = unsafe { cstr(handle) }?;
            let id = unsafe { cstr(id_utf8) }?;
            let item = handle::get_item(handle, id)?;
            Ok(json!({"item": item}))
        }())
    }))
    .unwrap_or_else(|payload| panic_response(payload))
}

/// Produce a passkey assertion for the entry matching the credential id.
#[no_mangle]
pub extern "C" fn pv_vault_passkey_assertion(
    handle: *const c_char,
    credential_id_utf8: *const c_char,
    client_data_hash_b64: *const c_char,
    origin_utf8: *const c_char,
) -> *mut c_char {
    catch_unwind(AssertUnwindSafe(|| {
        finish(|| -> Result<Value, CoreError> {
            let handle = unsafe { cstr(handle) }?;
            let credential_id = unsafe { cstr(credential_id_utf8) }?;
            let hash_b64 = unsafe { cstr(client_data_hash_b64) }?;
            let origin = unsafe { cstr(origin_utf8) }?;
            let client_data_hash = base64::engine::general_purpose::STANDARD
                .decode(hash_b64.trim())
                .map_err(|e| CoreError::BadRequest(e.to_string()))?;
            let assertion =
                handle::passkey_assertion(handle, credential_id, &client_data_hash, origin)?;
            let assertion_value =
                serde_json::to_value(&assertion).map_err(|e| CoreError::Other(e.to_string()))?;
            Ok(json!({"assertion": assertion_value}))
        }())
    }))
    .unwrap_or_else(|payload| panic_response(payload))
}

/// Run the crypto self-test; `request_json` may be NULL/empty.
#[no_mangle]
pub extern "C" fn pv_crypto_self_test(request_json: *const c_char) -> *mut c_char {
    catch_unwind(AssertUnwindSafe(|| {
        finish(|| -> Result<Value, CoreError> {
            let raw = unsafe { cstr_opt(request_json) }?;
            let request = match raw {
                Some(s) => Some(
                    serde_json::from_str::<Value>(&s)
                        .map_err(|e| CoreError::BadRequest(e.to_string()))?,
                ),
                None => None,
            };
            let report = handle::self_test(request.as_ref())?;
            Ok(json!({"report": report}))
        }())
    }))
    .unwrap_or_else(|payload| panic_response(payload))
}

/// Release a string returned by any `pv_*` function. NULL is ignored.
///
/// # Contract
/// `ptr` must either be NULL, or a pointer previously returned (and not yet
/// released) by one of the `pv_*` string-returning functions. Freeing a pointer
/// that was not allocated by this crate, or releasing the same pointer twice,
/// is undefined behavior and is not guarded against.
#[no_mangle]
pub extern "C" fn pv_free_string(ptr: *mut c_char) {
    if !ptr.is_null() {
        let _ = unsafe { CString::from_raw(ptr) };
    }
}

/// Close an open vault handle. NULL/unknown handles are ignored.
///
/// The handle id is an opaque UTF-8 string owned by the Rust registry; this
/// function only removes the registry entry, so closing an unknown handle or
/// closing the same handle twice is a safe, idempotent no-op (there is no raw
/// pointer to free, and no use-after-free is possible).
#[no_mangle]
pub extern "C" fn pv_close_handle(handle: *const c_char) {
    let _ = catch_unwind(AssertUnwindSafe(|| {
        if let Ok(h) = unsafe { cstr(handle) } {
            handle::close(h);
        }
    }));
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn free_null_is_safe() {
        pv_free_string(std::ptr::null_mut());
    }

    #[test]
    fn close_null_and_unknown_handle_are_safe() {
        pv_close_handle(std::ptr::null());
        let unknown = CString::new("pv-unknown").unwrap();
        pv_close_handle(unknown.as_ptr());
    }

    #[test]
    fn finish_attaches_ok_flag_and_error_envelope() {
        let ok_ptr = finish(Ok(json!({"entries": []})));
        let ok_text = unsafe { CStr::from_ptr(ok_ptr) }.to_str().unwrap();
        assert!(ok_text.contains("\"ok\":true"));
        assert!(ok_text.contains("\"entries\":[]"));
        pv_free_string(ok_ptr);

        let err_ptr = finish(Err(CoreError::NotFound));
        let err_text = unsafe { CStr::from_ptr(err_ptr) }.to_str().unwrap();
        assert!(err_text.contains("\"ok\":false"));
        assert!(err_text.contains("not found"));
        pv_free_string(err_ptr);
    }

    #[test]
    fn panic_response_is_a_valid_json_envelope() {
        let ptr = panic_response(Box::new(()));
        let text = unsafe { CStr::from_ptr(ptr) }.to_str().unwrap();
        assert!(text.contains("\"ok\":false"));
        pv_free_string(ptr);
    }
}
