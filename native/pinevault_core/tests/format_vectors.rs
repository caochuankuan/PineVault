//! 解析层向量测试（自构造 fixture，不依赖尚未落地的 crypto 解密路径）。
//!
//! 与 `src/format.rs` 内联单测互补：这里从集成视角覆盖公开 API
//! (`parse_envelope` / `decode_plaintext`)，向量形状对齐 Dart 端
//! `test/fixtures/_gen_vector_test.dart` 生成的 envelope / plaintext JSON。

use base64::engine::general_purpose::STANDARD;
use base64::Engine;
use pinevault_core::format::{
    decode_plaintext, parse_envelope, ENVELOPE_MAGIC, ENVELOPE_VERSION,
    KDF_ALGORITHM_ARGON2ID13,
};
use serde_json::json;

fn b64(data: &[u8]) -> String {
    STANDARD.encode(data)
}

/// 与 Dart `VaultCodec.encodeEnvelope` 同形的合法 envelope（密文为占位零字节，仅测解析）。
fn envelope_vector() -> Vec<u8> {
    let env = json!({
        "magic": ENVELOPE_MAGIC,
        "version": ENVELOPE_VERSION,
        "vaultId": "pv-native-test-vault",
        "kdf": {
            "algorithm": KDF_ALGORITHM_ARGON2ID13,
            "salt": b64(&vec![7u8; 16]),
            "operations": 3,
            "memory": 67_108_864,
        },
        "wrappedKey": {
            "nonce": b64(&vec![1u8; 24]),
            "ciphertext": b64(&vec![2u8; 48]),
        },
        "payload": {
            "nonce": b64(&vec![3u8; 24]),
            "ciphertext": b64(&vec![4u8; 32]),
        },
    });
    serde_json::to_vec(&env).unwrap()
}

/// 与 Dart `Vault.toJson` 同形的明文 vault：旧版条目 + TOTP + camelCase Passkey。
fn plaintext_vector() -> serde_json::Value {
    json!({
        "id": "pv-native-test-vault",
        "schemaVersion": 4,
        "createdAt": "2026-12-28T08:00:00.000Z",
        "updatedAt": "2026-12-28T08:00:00.000Z",
        "items": [
            {
                "id": "item-login-1",
                "groupId": "default",
                "type": "login",
                "title": "Example Login",
                "username": "alice@example.com",
                "password": "CorrectHorseBatteryStaple!2026",
                "urls": ["https://login.example.com/account", "com.example.app"],
                "notes": "native fixture",
                "tags": ["work"],
                "totp": {
                    "secret": "JBSWY3DPEHPK3PXP",
                    "algorithm": "sha1",
                    "digits": 6,
                    "period": 30,
                    "issuer": "Example",
                    "account": "alice",
                },
                "passkeys": [
                    {
                        "credentialId": "cid-abc",
                        "rpId": "example.com",
                        "userHandle": "handle-abc",
                        "username": "alice@example.com",
                        "privateKeyCoseOrPkcs8": "priv-cose",
                        "publicKeyCose": "pub-cose",
                        "signCount": 2,
                        "transports": ["internal", "hybrid"],
                        "createdAt": "2026-12-28T08:00:00.000Z",
                    }
                ],
                "favorite": true,
                "createdAt": "2026-12-28T08:00:00.000Z",
                "updatedAt": "2026-12-28T08:00:00.000Z",
                "revision": 1,
            },
            // 旧版条目：缺 groupId / tags / totp / passkeys。
            {
                "id": "item-old-1",
                "type": "secureNote",
                "title": "Legacy Note",
                "username": "",
                "password": "",
                "urls": [],
                "notes": "legacy",
                "favorite": false,
                "createdAt": "2026-12-28T08:00:00.000Z",
                "updatedAt": "2026-12-28T08:00:00.000Z",
                "revision": 0,
            }
        ],
        "groups": [],
        "tombstones": [],
        "groupTombstones": [],
    })
}

#[test]
fn envelope_vector_round_trips_parse() {
    let env = parse_envelope(&envelope_vector()).expect("valid envelope");
    assert_eq!(env.vault_id, "pv-native-test-vault");
    assert_eq!(env.kdf.algorithm, KDF_ALGORITHM_ARGON2ID13);
    assert_eq!(env.kdf.salt.len(), 16);
    assert_eq!(env.wrapped_key.nonce.len(), 24);
    assert_eq!(env.wrapped_key.ciphertext.len(), 48);
    assert_eq!(env.payload.nonce.len(), 24);
    assert_eq!(env.payload.ciphertext.len(), 32);
}

#[test]
fn plaintext_vector_decodes_and_keeps_extension_fields() {
    let plain = serde_json::to_vec(&plaintext_vector()).unwrap();
    let value = decode_plaintext(&plain).expect("valid plaintext vault");

    let items = value["items"].as_array().unwrap();
    assert_eq!(items.len(), 2);

    let login = &items[0];
    assert_eq!(login["totp"]["secret"], "JBSWY3DPEHPK3PXP");
    assert_eq!(login["passkeys"].as_array().unwrap().len(), 1);
    assert_eq!(login["passkeys"][0]["signCount"], 2);

    // 未知扩展字段原样保留（前向兼容，例如未来 Passkey 附加元数据）。
    let mut extended = plaintext_vector();
    extended["futurePasskeyMeta"] = json!({"platform": "android"});
    let plain_ext = serde_json::to_vec(&extended).unwrap();
    let value_ext = decode_plaintext(&plain_ext).unwrap();
    assert_eq!(value_ext["futurePasskeyMeta"]["platform"], json!("android"));
}

#[test]
fn envelope_vector_rejects_garbage() {
    let garbage = json!({
        "magic": "NOT-PINE",
        "version": 99,
        "vaultId": "x",
        "kdf": {"algorithm": "pbkdf2", "salt": "AA", "operations": 1, "memory": 1},
        "wrappedKey": {"nonce": "AA", "ciphertext": "AA"},
        "payload": {"nonce": "AA", "ciphertext": "AA"},
    });
    let err = parse_envelope(&serde_json::to_vec(&garbage).unwrap()).unwrap_err();
    assert!(format!("{err}").contains("magic"));
}
