//! Platform-independent wrapping of a VaultKey under a device-protected KEK.
//!
//! This module intentionally contains **no** OS keychain / Keystore / Windows
//! Hello / Secure Enclave calls. The caller obtains the 32-byte KEK from such
//! a platform mechanism and hands it over here; this module only performs the
//! pure-Rust cryptographic wrapping and unwrapping.
//!
//! # Envelope layout ([`WrappedVaultKeyEnvelope`])
//!
//! | Field         | Length            | Meaning                                            |
//! |---------------|-------------------|----------------------------------------------------|
//! | `version`     | 1 byte            | Format version, bound into the AEAD additional data |
//! | `kdf_salt`    | 32 bytes          | Salt for the passphrase-derived KEK fallback        |
//! | `nonce`       | 24 bytes          | XChaCha20 nonce, freshly generated per wrap        |
//! | `wrapped_key` | 48 bytes          | 32-byte encrypted VaultKey + 16-byte Poly1305 tag  |
//! | `aad`         | variable          | Caller-chosen authenticated data (e.g. vault id)   |
//!
//! The AEAD additional data is assembled from a fixed purpose string, the
//! format version, the KDF salt and the caller AAD, so an envelope produced for
//! one purpose, version or context cannot be substituted into another.
//!
//! # Crate dependencies (already declared in the enclosing Cargo.toml)
//!
//! `serde` (derive), `chacha20poly1305` 0.10, `argon2` 0.5, `thiserror` 2;
//! `serde_json` is used by the in-file tests.
//!
//! Secret material is zeroized on drop via a hand-written volatile write; this
//! module does not assume the `zeroize` crate is available.

use argon2::{Algorithm, Argon2, ParamsBuilder, Version};
use chacha20poly1305::aead::{AeadCore, AeadInPlace, KeyInit, OsRng};
use chacha20poly1305::{Key, XChaCha20Poly1305, XNonce};
use serde::{Deserialize, Serialize};
use std::sync::atomic::{fence, Ordering};

/// Length in bytes of the VaultKey and the KEK (256 bits).
pub const KEY_LEN: usize = 32;
/// Length in bytes of the KDF salt stored in an envelope.
pub const KDF_SALT_LEN: usize = 32;
/// Length in bytes of the XChaCha20 nonce.
pub const XCHACHA_NONCE_LEN: usize = 24;
/// Length in bytes of the Poly1305 authentication tag.
pub const POLY1305_TAG_LEN: usize = 16;

/// Current envelope format version.
pub const CURRENT_VERSION: u8 = 1;

/// Fixed purpose label bound into the AEAD additional data.
///
/// It prevents an envelope produced for a different key-management purpose
/// (e.g. a raw payload encryption key) from being accepted here.
const PURPOSE: &[u8] = b"pinevault.vault-key-envelope/v1";

/// Errors returned by the keystore wrapping/unwraping operations.
#[derive(Debug, thiserror::Error, Clone, Copy, PartialEq, Eq)]
pub enum KeystoreError {
    /// The supplied KEK is not exactly 32 bytes.
    #[error("KEK must be exactly 32 bytes")]
    InvalidKekLength,
    /// The supplied VaultKey is not exactly 32 bytes.
    #[error("VaultKey must be exactly 32 bytes")]
    InvalidVaultKeyLength,
    /// The envelope is malformed (bad field lengths or unsupported version).
    #[error("envelope is malformed or uses an unsupported version")]
    InvalidEnvelope,
    /// The KDF salt is too short for Argon2id.
    #[error("KDF salt is too short")]
    InvalidKdfSalt,
    /// AEAD encryption failed.
    #[error("AEAD encryption failed")]
    EncryptionFailed,
    /// AEAD decryption failed: wrong KEK, wrong AAD, or tampered data.
    #[error("AEAD decryption failed (wrong KEK/AAD or tampered data)")]
    DecryptionFailed,
    /// The passphrase-to-KEK KDF failed.
    #[error("passphrase KDF failed")]
    KdfFailed,
}

/// Authenticated, serializable envelope holding a wrapped VaultKey.
///
/// Obtain via [`wrap_vault_key`]; pass to [`unwrap_vault_key`]. The raw VaultKey
/// is **never** stored here, only its ciphertext and authentication tag.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct WrappedVaultKeyEnvelope {
    version: u8,
    kdf_salt: Vec<u8>,
    nonce: Vec<u8>,
    wrapped_key: Vec<u8>,
    aad: Vec<u8>,
}

impl WrappedVaultKeyEnvelope {
    /// Format version of this envelope.
    pub fn version(&self) -> u8 {
        self.version
    }

    /// KDF salt associated with the passphrase-derived KEK fallback.
    pub fn kdf_salt(&self) -> &[u8] {
        &self.kdf_salt
    }

    /// XChaCha20 nonce used for wrapping.
    pub fn nonce(&self) -> &[u8] {
        &self.nonce
    }

    /// Encrypted VaultKey followed by the Poly1305 tag.
    pub fn wrapped_key(&self) -> &[u8] {
        &self.wrapped_key
    }

    /// Caller-chosen authenticated data bound into the AEAD.
    pub fn aad(&self) -> &[u8] {
        &self.aad
    }
}

/// Assemble the AEAD additional data from the purpose label, version, salt and
/// caller AAD. All four are authenticated, so tampering with any of them
/// invalidates the Poly1305 tag.
fn build_aad(version: u8, salt: &[u8], user_aad: &[u8]) -> Vec<u8> {
    let mut ad = Vec::with_capacity(PURPOSE.len() + 1 + salt.len() + user_aad.len());
    ad.extend_from_slice(PURPOSE);
    ad.push(version);
    ad.extend_from_slice(salt);
    ad.extend_from_slice(user_aad);
    ad
}

/// Volatile-zero a byte slice, then emit a fence so the optimizer cannot elide
/// the writes. Stand-in for the `zeroize` crate, which is not assumed here.
fn zeroize_secret(buf: &mut [u8]) {
    for byte in buf.iter_mut() {
        // SAFETY: `byte` is an exclusive, ordinary reference to an owned byte;
        // the volatile write has no side effects beyond clearing it.
        unsafe {
            std::ptr::write_volatile(byte, 0);
        }
    }
    fence(Ordering::SeqCst);
}

/// A 32-byte secret (VaultKey/KEK) that overwrites its own memory on drop.
///
/// Long-lived key material should be held in this type rather than a raw
/// `[u8; 32]` so the bytes are cleared when the value goes out of scope.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SecretKey32 {
    bytes: [u8; KEY_LEN],
}

impl SecretKey32 {
    /// Wrap an existing 32-byte array.
    pub fn from_array(bytes: [u8; KEY_LEN]) -> Self {
        Self { bytes }
    }

    /// Borrow the secret bytes.
    pub fn expose(&self) -> &[u8; KEY_LEN] {
        &self.bytes
    }
}

impl AsRef<[u8]> for SecretKey32 {
    fn as_ref(&self) -> &[u8] {
        &self.bytes
    }
}

impl Drop for SecretKey32 {
    fn drop(&mut self) {
        zeroize_secret(&mut self.bytes);
    }
}

/// KDF parameters for the passphrase-derived KEK fallback (Argon2id).
#[derive(Clone, Copy, Debug)]
pub struct KdfParams {
    /// Memory cost in kibibytes.
    pub memory_cost_kib: u32,
    /// Number of passes over the memory.
    pub iterations: u32,
    /// Degree of parallelism.
    pub parallelism: u32,
}

impl Default for KdfParams {
    fn default() -> Self {
        // Conservative Argon2id v19 defaults: 64 MiB memory, 3 passes, 1 lane.
        Self {
            memory_cost_kib: 65_536,
            iterations: 3,
            parallelism: 1,
        }
    }
}

/// Wrap a 32-byte VaultKey under a 32-byte KEK using XChaCha20-Poly1305.
///
/// The KEK is normally a device-protected key (Android Keystore, iOS Keychain,
/// Windows Hello/DPAPI, Secure Enclave-derived). A fresh random salt and nonce
/// are generated on every call, so wrapping the same VaultKey twice yields
/// different envelopes.
///
/// `aad` is caller-chosen authenticated context (for example the vault id);
/// it is not encrypted, but any change to it makes unwrapping fail.
pub fn wrap_vault_key(
    kek: &[u8; KEY_LEN],
    vault_key: &[u8; KEY_LEN],
    aad: &[u8],
) -> Result<WrappedVaultKeyEnvelope, KeystoreError> {
    if kek.len() != KEY_LEN {
        return Err(KeystoreError::InvalidKekLength);
    }
    if vault_key.len() != KEY_LEN {
        return Err(KeystoreError::InvalidVaultKeyLength);
    }

    let salt = XChaCha20Poly1305::generate_key(&mut OsRng);
    let nonce = XChaCha20Poly1305::generate_nonce(&mut OsRng);

    let ad = build_aad(CURRENT_VERSION, salt.as_slice(), aad);
    let cipher = XChaCha20Poly1305::new(Key::from_slice(kek));

    let mut buffer = vault_key.to_vec();
    cipher
        .encrypt_in_place(&nonce, &ad, &mut buffer)
        .map_err(|_| KeystoreError::EncryptionFailed)?;

    Ok(WrappedVaultKeyEnvelope {
        version: CURRENT_VERSION,
        kdf_salt: salt.to_vec(),
        nonce: nonce.to_vec(),
        wrapped_key: buffer,
        aad: aad.to_vec(),
    })
}

/// Unwrap a VaultKey from an [`WrappedVaultKeyEnvelope`] using the same KEK.
///
/// Fails with [`KeystoreError::DecryptionFailed`] when the KEK is wrong, the
/// AAD does not match, or any field of the envelope has been tampered with.
/// Fails with [`KeystoreError::InvalidEnvelope`] when the field lengths are
/// wrong or the version is not supported.
pub fn unwrap_vault_key(
    kek: &[u8; KEY_LEN],
    envelope: &WrappedVaultKeyEnvelope,
) -> Result<SecretKey32, KeystoreError> {
    if kek.len() != KEY_LEN {
        return Err(KeystoreError::InvalidKekLength);
    }
    if envelope.kdf_salt.len() != KDF_SALT_LEN {
        return Err(KeystoreError::InvalidEnvelope);
    }
    if envelope.nonce.len() != XCHACHA_NONCE_LEN {
        return Err(KeystoreError::InvalidEnvelope);
    }
    if envelope.wrapped_key.len() != KEY_LEN + POLY1305_TAG_LEN {
        return Err(KeystoreError::InvalidEnvelope);
    }
    if envelope.version != CURRENT_VERSION {
        return Err(KeystoreError::InvalidEnvelope);
    }

    let ad = build_aad(envelope.version, &envelope.kdf_salt, &envelope.aad);
    let nonce = XNonce::from_slice(&envelope.nonce);
    let cipher = XChaCha20Poly1305::new(Key::from_slice(kek));

    let mut buffer = envelope.wrapped_key.clone();
    cipher
        .decrypt_in_place(nonce, &ad, &mut buffer)
        .map_err(|_| KeystoreError::DecryptionFailed)?;

    let mut out = [0u8; KEY_LEN];
    out.copy_from_slice(&buffer);
    Ok(SecretKey32::from_array(out))
}

/// Derive a 32-byte KEK from a passphrase using Argon2id (v19).
///
/// This is the fallback path when the VaultKey is protected by a passphrase
/// instead of a device-bound secret. The returned KEK can then be passed to
/// [`wrap_vault_key`]. `salt` should be a fresh random value persisted
/// alongside the envelope.
pub fn derive_kek_from_passphrase(
    passphrase: &[u8],
    salt: &[u8],
    params: &KdfParams,
) -> Result<[u8; KEY_LEN], KeystoreError> {
    if salt.len() < 8 {
        return Err(KeystoreError::InvalidKdfSalt);
    }

    let argon_params = ParamsBuilder::new()
        .m_cost(params.memory_cost_kib)
        .t_cost(params.iterations)
        .p_cost(params.parallelism)
        .output_len(KEY_LEN)
        .build()
        .map_err(|_| KeystoreError::KdfFailed)?;

    let hasher = Argon2::new(Algorithm::Argon2id, Version::V0x13, argon_params);
    let mut out = [0u8; KEY_LEN];
    hasher
        .hash_password_into(passphrase, salt, &mut out)
        .map_err(|_| KeystoreError::KdfFailed)?;
    Ok(out)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json;

    fn fixed_array<const N: usize>(value: u8) -> [u8; N] {
        [value; N]
    }

    #[test]
    fn wrap_then_unwrap_roundtrip() {
        let kek = fixed_array(0x11);
        let vault_key = fixed_array(0x7a);
        let aad = b"vault-id-001";

        let envelope = wrap_vault_key(&kek, &vault_key, aad).expect("wrap");
        let restored = unwrap_vault_key(&kek, &envelope).expect("unwrap");

        assert_eq!(restored.expose(), &vault_key);
        assert_eq!(envelope.version(), CURRENT_VERSION);
        assert_eq!(envelope.kdf_salt().len(), KDF_SALT_LEN);
        assert_eq!(envelope.nonce().len(), XCHACHA_NONCE_LEN);
        assert_eq!(
            envelope.wrapped_key().len(),
            KEY_LEN + POLY1305_TAG_LEN
        );
    }

    #[test]
    fn repeated_wraps_use_fresh_salt_and_nonce() {
        let kek = fixed_array(0x22);
        let vault_key = fixed_array(0x33);

        let e1 = wrap_vault_key(&kek, &vault_key, b"ctx").unwrap();
        let e2 = wrap_vault_key(&kek, &vault_key, b"ctx").unwrap();

        assert_ne!(e1.kdf_salt(), e2.kdf_salt());
        assert_ne!(e1.nonce(), e2.nonce());
        assert_ne!(e1.wrapped_key(), e2.wrapped_key());

        // Both still unwrap to the same VaultKey.
        assert_eq!(unwrap_vault_key(&kek, &e1).unwrap().expose(), &vault_key);
        assert_eq!(unwrap_vault_key(&kek, &e2).unwrap().expose(), &vault_key);
    }

    #[test]
    fn wrong_kek_fails() {
        let kek = fixed_array(0x44);
        let wrong_kek = fixed_array(0x45);
        let envelope = wrap_vault_key(&kek, &fixed_array(0x01), b"aad").unwrap();

        let result = unwrap_vault_key(&wrong_kek, &envelope);
        assert_eq!(result, Err(KeystoreError::DecryptionFailed));
    }

    #[test]
    fn wrong_aad_fails() {
        let kek = fixed_array(0x55);
        let mut envelope = wrap_vault_key(&kek, &fixed_array(0x02), b"original-aad").unwrap();
        // Swap in a different authenticated context.
        envelope = WrappedVaultKeyEnvelope {
            aad: b"forged-aad".to_vec(),
            ..envelope
        };

        let result = unwrap_vault_key(&kek, &envelope);
        assert_eq!(result, Err(KeystoreError::DecryptionFailed));
    }

    #[test]
    fn tampered_wrapped_key_fails() {
        let kek = fixed_array(0x66);
        let mut envelope = wrap_vault_key(&kek, &fixed_array(0x03), b"aad").unwrap();

        let mut bytes = envelope.wrapped_key().to_vec();
        bytes[0] ^= 0xff;
        envelope = WrappedVaultKeyEnvelope {
            wrapped_key: bytes,
            ..envelope
        };

        assert_eq!(
            unwrap_vault_key(&kek, &envelope),
            Err(KeystoreError::DecryptionFailed)
        );
    }

    #[test]
    fn tampered_nonce_fails() {
        let kek = fixed_array(0x67);
        let mut envelope = wrap_vault_key(&kek, &fixed_array(0x04), b"aad").unwrap();

        let mut nonce = envelope.nonce().to_vec();
        nonce[5] ^= 0x01;
        envelope = WrappedVaultKeyEnvelope {
            nonce,
            ..envelope
        };

        assert_eq!(
            unwrap_vault_key(&kek, &envelope),
            Err(KeystoreError::DecryptionFailed)
        );
    }

    #[test]
    fn tampered_salt_fails() {
        let kek = fixed_array(0x68);
        let mut envelope = wrap_vault_key(&kek, &fixed_array(0x05), b"aad").unwrap();

        let mut salt = envelope.kdf_salt().to_vec();
        salt[10] ^= 0x80;
        envelope = WrappedVaultKeyEnvelope {
            kdf_salt: salt,
            ..envelope
        };

        assert_eq!(
            unwrap_vault_key(&kek, &envelope),
            Err(KeystoreError::DecryptionFailed)
        );
    }

    #[test]
    fn unsupported_version_fails() {
        let kek = fixed_array(0x77);
        let envelope = wrap_vault_key(&kek, &fixed_array(0x06), b"aad").unwrap();
        let forged = WrappedVaultKeyEnvelope {
            version: CURRENT_VERSION + 1,
            ..envelope
        };

        assert_eq!(
            unwrap_vault_key(&kek, &forged),
            Err(KeystoreError::InvalidEnvelope)
        );
    }

    #[test]
    fn malformed_envelope_field_lengths_fails() {
        let kek = fixed_array(0x78);
        let envelope = wrap_vault_key(&kek, &fixed_array(0x07), b"aad").unwrap();

        let bad = WrappedVaultKeyEnvelope {
            nonce: envelope.nonce()[..XCHACHA_NONCE_LEN - 1].to_vec(),
            ..envelope
        };
        assert_eq!(
            unwrap_vault_key(&kek, &bad),
            Err(KeystoreError::InvalidEnvelope)
        );
    }

    #[test]
    fn fixed_size_signatures_accept_32_byte_keys() {
        // The public signatures are fixed-size, so length is enforced at
        // compile time; the runtime checks in wrap_vault_key are defensive.
        let kek = fixed_array::<KEY_LEN>(0x09);
        let vk = fixed_array::<KEY_LEN>(0x0a);
        let envelope = wrap_vault_key(&kek, &vk, b"aad").expect("wrap");
        assert_eq!(
            unwrap_vault_key(&kek, &envelope).unwrap().expose(),
            &vk
        );
    }

    #[test]
    fn serde_roundtrip_preserves_unwrap() {
        let kek = fixed_array(0x88);
        let vault_key = fixed_array(0x09);
        let envelope = wrap_vault_key(&kek, &vault_key, b"vault-id").unwrap();

        let json = serde_json::to_string(&envelope).expect("serialize");
        let decoded: WrappedVaultKeyEnvelope =
            serde_json::from_str(&json).expect("deserialize");

        assert_eq!(decoded.expose_debug_fields(), envelope.expose_debug_fields());
        assert_eq!(
            unwrap_vault_key(&kek, &decoded).unwrap().expose(),
            &vault_key
        );
    }

    #[test]
    fn passphrase_kek_is_stable_and_salt_sensitive() {
        let salt = fixed_array::<KDF_SALT_LEN>(0xab);
        let params = KdfParams::default();

        let kek_a = derive_kek_from_passphrase(b"correct horse battery staple", &salt, &params)
            .expect("derive");
        let kek_b = derive_kek_from_passphrase(b"correct horse battery staple", &salt, &params)
            .expect("derive again");
        assert_eq!(kek_a, kek_b);

        let other_salt = fixed_array::<KDF_SALT_LEN>(0xcd);
        let kek_c =
            derive_kek_from_passphrase(b"correct horse battery staple", &other_salt, &params)
                .expect("derive other salt");
        assert_ne!(kek_a, kek_c);

        // A KEK derived from the passphrase can wrap and unwrap a VaultKey.
        let envelope = wrap_vault_key(&kek_a, &fixed_array(0x0a), b"passphrase-ctx").unwrap();
        assert_eq!(
            unwrap_vault_key(&kek_a, &envelope).unwrap().expose(),
            &fixed_array(0x0a)
        );
    }

    impl WrappedVaultKeyEnvelope {
        /// Test-only comparison helper over every stored field.
        fn expose_debug_fields(&self) -> (u8, &[u8], &[u8], &[u8], &[u8]) {
            (
                self.version,
                &self.kdf_salt,
                &self.nonce,
                &self.wrapped_key,
                &self.aad,
            )
        }
    }
}
