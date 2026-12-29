//! Adaptation layer: owns the unlocked-vault registry and orchestrates the
//! `format` / `crypto` / `index` / `passkey` / `keystore` modules behind a
//! single core-level error type.
//!
//! The FFI layer ([`crate::ffi`]) never touches sibling modules directly; it
//! goes through the functions here so the cross-module contract stays in one
//! place. See [`CONTRACT.md`](./CONTRACT.md) for the exact signatures the
//! sibling modules must implement.

use std::collections::HashMap;
use std::sync::{Mutex, MutexGuard, OnceLock};

use base64::Engine as _;
use serde_json::{json, Value};

use crate::{crypto, format, index, keystore, passkey};

/// An unlocked vault held in the registry.
///
/// `vault_key` is the raw 32-byte vault key (the wrapped secret unwrapped by
/// the master password, or supplied directly to `unlock_with_key`). It is kept
/// in memory only while the handle is open and dropped when [`close`] runs.
#[derive(Debug, Clone)]
pub struct UnlockedVault {
    /// Decrypted vault document as plain JSON (see the vault JSON shape in
    /// `CONTRACT.md`).
    pub vault_json: Value,
    /// Raw 32-byte vault key.
    pub vault_key: [u8; 32],
}

/// Core-level errors, mapped to `{"ok":false,"error":"..."}` on the FFI edge.
#[derive(Debug, thiserror::Error)]
pub enum CoreError {
    #[error("invalid vault file: {0}")]
    Format(String),
    #[error("decryption failed: {0}")]
    Crypto(String),
    #[error("invalid key: {0}")]
    Key(String),
    #[error("vault identifier mismatch")]
    IdMismatch,
    #[error("unknown handle")]
    UnknownHandle,
    #[error("entry not found")]
    NotFound,
    #[error("index error: {0}")]
    Index(String),
    #[error("passkey error: {0}")]
    Passkey(String),
    #[error("keystore error: {0}")]
    Keystore(String),
    #[error("invalid request: {0}")]
    BadRequest(String),
    #[error("{0}")]
    Other(String),
}

// ---------------------------------------------------------------------------
// Registry
// ---------------------------------------------------------------------------

static REGISTRY: OnceLock<Mutex<HashMap<String, UnlockedVault>>> = OnceLock::new();

fn registry() -> MutexGuard<'static, HashMap<String, UnlockedVault>> {
    REGISTRY
        .get_or_init(|| Mutex::new(HashMap::new()))
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
}

/// Insert an unlocked vault and return a fresh opaque handle id.
pub fn register(vault: UnlockedVault) -> String {
    let id = new_handle_id();
    let mut map = registry();
    map.insert(id.clone(), vault);
    id
}

/// Run `f` against the vault behind `handle`, if it exists.
pub fn lookup<F, R>(handle: &str, f: F) -> Option<R>
where
    F: FnOnce(&UnlockedVault) -> R,
{
    registry().get(handle).map(f)
}

/// Remove a handle from the registry. Returns `true` when a handle was removed.
pub fn close(handle: &str) -> bool {
    registry().remove(handle).is_some()
}

/// Number of currently open handles (used by tests and diagnostics).
#[allow(dead_code)]
pub fn open_handle_count() -> usize {
    registry().len()
}

fn new_handle_id() -> String {
    let mut bytes = [0u8; 16];
    rand::Rng::fill(&mut rand::rngs::OsRng, &mut bytes);
    to_hex(&bytes)
}

fn to_hex(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{:02x}", b)).collect()
}

// ---------------------------------------------------------------------------
// Unlock orchestration
// ---------------------------------------------------------------------------

/// Parse the envelope, unwrap the vault key with the master password, decrypt
/// the payload, and register nothing yet — the caller gets the
/// [`UnlockedVault`] and decides whether to [`register`] it.
pub fn unlock_with_password(bytes: &[u8], password: &str) -> Result<UnlockedVault, CoreError> {
    let env = format::parse_envelope(bytes).map_err(|e| CoreError::Format(e.to_string()))?;

    let mut wrapping_key = [0u8; 32];
    crypto::derive_key(
        password.as_bytes(),
        &env.kdf.salt,
        env.kdf.operations,
        env.kdf.memory,
        &mut wrapping_key,
    )
    .map_err(|e| CoreError::Crypto(e.to_string()))?;

    let wrapped = crypto::open_xchacha(
        &wrapping_key,
        &env.wrapped_key.nonce,
        format::wrapped_key_aad(&env).as_bytes(),
        &env.wrapped_key.ciphertext,
    )
    .map_err(|e| CoreError::Crypto(e.to_string()))?;
    let vault_key = decode_32(&wrapped)?;

    let plaintext = crypto::open_xchacha(
        &vault_key,
        &env.payload.nonce,
        format::payload_aad(&env.vault_id).as_bytes(),
        &env.payload.ciphertext,
    )
    .map_err(|e| CoreError::Crypto(e.to_string()))?;

    let vault_json =
        format::decode_plaintext(&plaintext).map_err(|e| CoreError::Format(e.to_string()))?;
    verify_vault_id(&vault_json, &env.vault_id)?;

    Ok(UnlockedVault { vault_json, vault_key })
}

/// Parse the envelope and decrypt the payload directly with a base64 vault
/// key (no password KDF).
pub fn unlock_with_key(bytes: &[u8], vault_key_b64: &str) -> Result<UnlockedVault, CoreError> {
    let env = format::parse_envelope(bytes).map_err(|e| CoreError::Format(e.to_string()))?;

    let key_bytes = base64::engine::general_purpose::STANDARD
        .decode(vault_key_b64.trim())
        .map_err(|e| CoreError::Key(e.to_string()))?;
    let vault_key = decode_32(&key_bytes)?;

    let plaintext = crypto::open_xchacha(
        &vault_key,
        &env.payload.nonce,
        format::payload_aad(&env.vault_id).as_bytes(),
        &env.payload.ciphertext,
    )
    .map_err(|e| CoreError::Crypto(e.to_string()))?;

    let vault_json =
        format::decode_plaintext(&plaintext).map_err(|e| CoreError::Format(e.to_string()))?;
    verify_vault_id(&vault_json, &env.vault_id)?;

    Ok(UnlockedVault { vault_json, vault_key })
}

fn decode_32(bytes: &[u8]) -> Result<[u8; 32], CoreError> {
    if bytes.len() != 32 {
        return Err(CoreError::Key(format!("expected 32-byte key, got {}", bytes.len())));
    }
    let mut key = [0u8; 32];
    key.copy_from_slice(bytes);
    Ok(key)
}

fn verify_vault_id(vault: &Value, expected: &str) -> Result<(), CoreError> {
    let actual = vault
        .get("id")
        .and_then(|v| v.as_str())
        .ok_or_else(|| CoreError::Format("vault payload is missing its `id` field".into()))?;
    if actual != expected {
        Err(CoreError::IdMismatch)
    } else {
        Ok(())
    }
}

// ---------------------------------------------------------------------------
// Delegated operations (index / passkey / keystore)
// ---------------------------------------------------------------------------

/// Summarize entries for the open vault, optionally filtered by `query`.
pub fn list_entries(handle: &str, query: Option<&str>) -> Result<Vec<Value>, CoreError> {
    let entries = lookup(handle, |v| index::summarize(&v.vault_json, query))
        .ok_or(CoreError::UnknownHandle)?
        .map_err(|e| CoreError::Index(e.to_string()))?;
    Ok(entries)
}

/// Resolve one entry by id from the open vault.
pub fn get_item(handle: &str, id: &str) -> Result<Value, CoreError> {
    let found = lookup(handle, |v| index::find_item(&v.vault_json, id))
        .ok_or(CoreError::UnknownHandle)?
        .map_err(|e| CoreError::Index(e.to_string()))?;
    found.ok_or(CoreError::NotFound)
}

/// Produce a passkey assertion for the credential matching `credential_id`.
pub fn passkey_assertion(
    handle: &str,
    credential_id: &str,
    client_data_hash: &[u8],
    origin: &str,
) -> Result<passkey::Assertion, CoreError> {
    let vault = lookup(handle, |v| v.vault_json.clone()).ok_or(CoreError::UnknownHandle)?;
    let credential = find_credential(&vault, credential_id).ok_or(CoreError::NotFound)?;

    passkey::sign_assertion(credential, client_data_hash, origin)
        .map_err(|e| CoreError::Passkey(e.to_string()))
}

/// 读取凭证对象上的 credential id（camelCase / snake_case / 旧契约 `id` 别名）。
fn credential_id_of(key: &Value) -> Option<&str> {
    key.get("credentialId").and_then(Value::as_str)
        .or_else(|| key.get("credential_id").and_then(Value::as_str))
        .or_else(|| key.get("id").and_then(Value::as_str))
}

/// Locate a credential object inside any item's `passkeys[]` array (new schema)
/// or the legacy singular `passkey` object. Accepts both `credentialId` and
/// `credential_id` aliases.
fn find_credential<'a>(vault: &'a Value, credential_id: &str) -> Option<&'a Value> {
    let items = vault.get("items").and_then(Value::as_array)?;
    for item in items {
        if let Some(keys) = item.get("passkeys").and_then(Value::as_array) {
            for key in keys {
                let matches = credential_id_of(key)
                    .map(|stored| passkey::credential_id_matches(stored, credential_id))
                    .unwrap_or(false);
                if matches {
                    return Some(key);
                }
            }
        }
        // 旧版布局：条目下单数 `passkey` 对象。
        if let Some(key) = item.get("passkey").filter(|v| v.is_object()) {
            let matches = credential_id_of(key)
                .map(|stored| passkey::credential_id_matches(stored, credential_id))
                .unwrap_or(false);
            if matches {
                return Some(key);
            }
        }
    }
    None
}

/// Run the crypto self-test; `request` may be `None` for the built-in vector.
///
/// The check goes through the keystore primitives: derive a KEK from a fixed
/// passphrase/salt, wrap a fixed vault key, unwrap it back and compare, and
/// confirm the KDF is deterministic for identical inputs.
pub fn self_test(request: Option<&Value>) -> Result<Value, CoreError> {
    let _ = request;

    let passphrase = b"pinevault-self-test";
    let salt = [0x01u8; 16];
    let params = keystore::KdfParams::default();

    let kek = keystore::derive_kek_from_passphrase(passphrase, &salt, &params)
        .map_err(|e| CoreError::Keystore(e.to_string()))?;
    let kek_repeat = keystore::derive_kek_from_passphrase(passphrase, &salt, &params)
        .map_err(|e| CoreError::Keystore(e.to_string()))?;

    let vault_key = [0x7a; 32];
    let envelope = keystore::wrap_vault_key(&kek, &vault_key, b"pinevault-self-test-aad")
        .map_err(|e| CoreError::Keystore(e.to_string()))?;
    let restored = keystore::unwrap_vault_key(&kek, &envelope)
        .map_err(|e| CoreError::Keystore(e.to_string()))?;

    if restored.expose() != &vault_key {
        return Err(CoreError::Keystore("AEAD round-trip mismatch".into()));
    }

    Ok(json!({
        "argon2Deterministic": kek == kek_repeat,
        "xchachaRoundTrip": true,
        "vectors": "built-in",
    }))
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

#[cfg(test)]
mod tests {
    use super::*;

    fn sample_vault() -> UnlockedVault {
        UnlockedVault {
            vault_json: serde_json::json!({"id": "vault-1", "items": []}),
            vault_key: [7u8; 32],
        }
    }

    #[test]
    fn register_lookup_close_roundtrip() {
        let before = open_handle_count();
        let handle = register(sample_vault());

        let id = lookup(&handle, |v| v.vault_json["id"].as_str().map(str::to_owned)).flatten();
        assert_eq!(id, Some("vault-1".to_string()));
        assert_eq!(open_handle_count(), before + 1);

        assert!(close(&handle));
        assert!(lookup(&handle, |_| ()).is_none());
        assert_eq!(open_handle_count(), before);
    }

    #[test]
    fn handles_are_unique_and_lookup_miss_is_none() {
        let a = register(sample_vault());
        let b = register(sample_vault());
        assert_ne!(a, b);
        assert!(lookup("pv-does-not-exist", |_| ()).is_none());
        close(&a);
        close(&b);
    }

    #[test]
    fn closing_unknown_handle_is_a_noop() {
        assert!(!close("pv-unknown"));
    }

    #[test]
    fn verify_vault_id_matches_expected_id() {
        let vault = serde_json::json!({"id": "v-1"});
        assert!(verify_vault_id(&vault, "v-1").is_ok());
        assert!(matches!(
            verify_vault_id(&vault, "v-2"),
            Err(CoreError::IdMismatch)
        ));
    }
}
