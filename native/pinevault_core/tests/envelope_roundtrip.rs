//! Rust 侧回加密 round-trip 测试。
//!
//! 用 Rust `crypto::encrypt_aead` 按 Dart `VaultEnvelope` 相同 schema / AAD /
//! 编码重新封装一个新 vault 信封，再调核心 `unlock_with_password` 解开并比对
//! 明文；同时确认错误密码被 AEAD 拒绝。

use base64::engine::general_purpose::STANDARD;
use base64::Engine;
use pinevault_core::{crypto, format, unlock_with_password};
use serde_json::json;

const PASSWORD: &str = "round-trip-master-password-2026";
const VAULT_ID: &str = "pv-rust-roundtrip-vault";

fn plaintext_vault() -> serde_json::Value {
    json!({
        "id": VAULT_ID,
        "schemaVersion": 4,
        "createdAt": "2026-12-28T08:00:00.000Z",
        "updatedAt": "2026-12-28T08:00:00.000Z",
        "items": [
            {
                "id": "item-roundtrip-1",
                "groupId": "default",
                "type": "login",
                "title": "Rust Round-Trip",
                "username": "rust@example.com",
                "password": "RoundTrip!2026-Secret",
                "urls": ["https://roundtrip.example.com"],
                "notes": "rust-encrypted envelope",
                "tags": ["native"],
                "totp": {
                    "secret": "JBSWY3DPEHPK3PXP",
                    "algorithm": "sha1",
                    "digits": 6,
                    "period": 30,
                    "issuer": "Example",
                    "account": "rust",
                },
                "favorite": true,
                "createdAt": "2026-12-28T08:00:00.000Z",
                "updatedAt": "2026-12-28T08:00:00.000Z",
                "revision": 1,
            }
        ],
        "groups": [],
        "tombstones": [],
        "groupTombstones": [],
    })
}

/// 按 Dart `SodiumCryptoService` 的参数 / AAD / 编码组装信封并加密。
fn encrypt_envelope(plaintext: &serde_json::Value) -> Vec<u8> {
    let salt = [0x11u8; 16];
    let ops: u64 = 2;
    let mem: u64 = 67_108_864; // 64 MiB，libsodium memLimitInteractive（字节）

    let wrapping_key = crypto::derive_vault_key(PASSWORD.as_bytes(), &salt, ops, mem)
        .expect("Argon2id 派生包装密钥");

    let vault_key = [0x44u8; 32];
    let wrapping_nonce = [0x22u8; 24];
    let payload_nonce = [0x33u8; 24];

    // 与 Dart `_associatedData` / `_payloadAssociatedData` 逐字一致。
    let wrapped_aad = format!(
        "PINEVAULT|1|{vault_id}|argon2id13|{salt_b64}|{ops}|{mem}",
        vault_id = VAULT_ID,
        salt_b64 = STANDARD.encode(salt),
        ops = ops,
        mem = mem,
    );
    let payload_aad = format!("PINEVAULT-PAYLOAD|{vault_id}|1", vault_id = VAULT_ID);

    let wrapped = crypto::encrypt_aead(
        &wrapping_key,
        &wrapping_nonce,
        &vault_key,
        wrapped_aad.as_bytes(),
    )
    .expect("包装 vault key 加密失败");

    let plaintext_bytes = serde_json::to_vec(plaintext).expect("明文 JSON 序列化");
    let payload_ct = crypto::encrypt_aead(
        &vault_key,
        &payload_nonce,
        &plaintext_bytes,
        payload_aad.as_bytes(),
    )
    .expect("payload 加密失败");

    let envelope = json!({
        "magic": format::ENVELOPE_MAGIC,
        "version": format::ENVELOPE_VERSION,
        "vaultId": VAULT_ID,
        "kdf": {
            "algorithm": format::KDF_ALGORITHM_ARGON2ID13,
            "salt": STANDARD.encode(salt),
            "operations": ops,
            "memory": mem,
        },
        "wrappedKey": {
            "nonce": STANDARD.encode(wrapping_nonce),
            "ciphertext": STANDARD.encode(wrapped),
        },
        "payload": {
            "nonce": STANDARD.encode(payload_nonce),
            "ciphertext": STANDARD.encode(payload_ct),
        },
    });
    serde_json::to_vec(&envelope).expect("信封 JSON 序列化")
}

#[test]
fn rust_encrypted_envelope_unlocks_and_round_trips() {
    let plaintext = plaintext_vault();
    let envelope = encrypt_envelope(&plaintext);

    let unlocked = unlock_with_password(&envelope, PASSWORD)
        .expect("Rust 自加密信封应能解开");
    assert_eq!(unlocked.vault_json, plaintext, "回加密 round-trip 明文不一致");
    assert_eq!(unlocked.vault_key.to_vec(), [0x44u8; 32]);

    let item = &unlocked.vault_json["items"][0];
    assert_eq!(item["title"], "Rust Round-Trip");
    assert_eq!(item["username"], "rust@example.com");
    assert_eq!(item["password"], "RoundTrip!2026-Secret");
    assert_eq!(item["totp"]["secret"], "JBSWY3DPEHPK3PXP");
}

#[test]
fn rust_encrypted_envelope_rejects_wrong_password() {
    let envelope = encrypt_envelope(&plaintext_vault());
    let result = unlock_with_password(&envelope, "wrong-master-password");
    assert!(result.is_err(), "错误密码不应通过 AEAD 认证");
}
