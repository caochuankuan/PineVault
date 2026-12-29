//! PineVault shared native decrypt core.
//!
//! # Module layout
//!
//! | Module     | Responsibility                                                          |
//! |------------|-------------------------------------------------------------------------|
//! | `format`   | Parse/validate the `.pvlt` JSON envelope and its associated-data strings.|
//! | `crypto`   | Argon2id key derivation and XChaCha20-Poly1305 AEAD primitives.          |
//! | `index`    | Search/summarize entries and resolve items by id inside vault JSON.      |
//! | `passkey`  | P-256 ECDSA assertion generation for stored passkey credentials.         |
//! | `keystore` | Vault key wrapping/export helpers and key material handling.            |
//! | `handle`   | Adaptation layer: orchestrates unlock, owns the unlocked-vault registry.|
//! | `ffi`      | Stable C ABI exported for Swift/Flutter consumption.                     |
//!
//! The cross-module contract (function signatures, JSON shapes, error mapping)
//! is documented in [`CONTRACT.md`](./CONTRACT.md).

pub mod format;
pub mod crypto;
pub mod index;
pub mod passkey;
pub mod keystore;

#[cfg(target_os = "android")]
pub mod android_jni;

mod handle;
mod ffi;

// Re-export the core public types used by downstream Rust callers and by the
// FFI layer. The FFI boundary itself lives in `ffi`.
pub use handle::{
    close, passkey_assertion, register, unlock_with_key, unlock_with_password, CoreError, UnlockedVault,
};

/// Crate-wide result alias.
pub type CoreResult<T> = Result<T, CoreError>;
