//! 真实 Dart 加密测试向量解密验证。
//!
//! 读取 `test/fixtures/autofill_vault_vector.pvlt`（Dart `SodiumCryptoService`
//! 真实加密产物）与同名 JSON 向量中的密码 / 密钥 / 明文元数据，走 Rust 核心
//! `handle::unlock_with_password`（内部为 `format` 解析 + Argon2id 派生 +
//! XChaCha20-Poly1305 IETF 两段 AEAD）完整解锁流程，并断言：
//!
//! - 解出的 vault JSON 与 fixture 记录的 `expectedVaultJson` 完全一致；
//! - 派生包装密钥 = fixture `wrappingKeyBase64`，解出的 vault key =
//!   `vaultKeyBase64`（显式核对 KDF / AAD / 密文布局）；
//! - 逐条核对 title / username / password / TOTP secret。
//!
//! 若仓库根目录下的 `.pvlt` 在当前测试工作目录不可见，则回退使用 JSON 内
//! `vaultPvltBase64`（与 `.pvlt` 字节完全相同）。

use base64::engine::general_purpose::STANDARD;
use base64::Engine;
use pinevault_core::{crypto, unlock_with_password};
use serde_json::Value;

fn read_vector_json() -> Value {
    let candidates = [
        "tests/fixtures/autofill_vault_vector.json",
        "../../test/fixtures/autofill_vault_vector.json",
    ];
    for candidate in candidates {
        if let Ok(bytes) = std::fs::read(candidate) {
            return serde_json::from_slice(&bytes)
                .expect("fixture JSON 解析失败");
        }
    }
    panic!("fixture JSON 未找到（已尝试: {candidates:?}）");
}

fn read_pvlt_bytes(vector: &Value) -> Vec<u8> {
    let candidates = [
        "test/fixtures/autofill_vault_vector.pvlt",
        "../../test/fixtures/autofill_vault_vector.pvlt",
    ];
    for candidate in candidates {
        if let Ok(bytes) = std::fs::read(candidate) {
            return bytes;
        }
    }
    // 回退：JSON 内 base64 编码的 .pvlt 字节（与文件逐字节相同）。
    let b64 = vector["vaultPvltBase64"].as_str().expect("缺少 vaultPvltBase64");
    STANDARD.decode(b64).expect("vaultPvltBase64 解码失败")
}

#[test]
fn decrypt_real_dart_vector_matches_expected_plaintext() {
    let vector = read_vector_json();
    let pvlt = read_pvlt_bytes(&vector);

    let password = vector["masterPassword"].as_str().expect("缺少 masterPassword");
    let vault_id = vector["vaultId"].as_str().expect("缺少 vaultId");
    // `plaintextJson` 是加密前的原始明文（含旧版单数 `passkey` 字段）；
    // `expectedVaultJson` 是经过 Dart 模型往返后的形态（丢弃未知字段）。
    let plaintext = &vector["plaintextJson"];
    let expected = &vector["expectedVaultJson"];

    // 1. 走与 FFI `pv_vault_unlock` 相同的解锁路径。
    let unlocked = unlock_with_password(&pvlt, password)
        .expect("主密码解锁失败（KDF/AAD/密文布局与 Dart 不一致）");

    // vaultId 一致性。
    assert_eq!(unlocked.vault_json["id"].as_str(), Some(vault_id));

    // 2. 明文 JSON 与 fixture 记录的原始明文完全一致（语义比对，不依赖字段顺序）。
    assert_eq!(unlocked.vault_json, *plaintext, "解密明文与 plaintextJson 不一致");

    // 3. 显式核对 KDF 派生包装密钥与解出的 vault key。
    let salt = STANDARD
        .decode(vector["kdf"]["salt"].as_str().unwrap())
        .expect("salt 解码失败");
    let ops = vector["kdf"]["operations"].as_i64().unwrap() as u64;
    let mem = vector["kdf"]["memory"].as_i64().unwrap() as u64;
    let derived_wrapping = crypto::derive_vault_key(password.as_bytes(), &salt, ops, mem)
        .expect("Argon2id 派生失败");
    let expected_wrapping = STANDARD
        .decode(vector["wrappingKeyBase64"].as_str().unwrap())
        .expect("wrappingKeyBase64 解码失败");
    assert_eq!(derived_wrapping.to_vec(), expected_wrapping, "包装密钥派生不一致");

    let expected_vault_key = STANDARD
        .decode(vector["vaultKeyBase64"].as_str().unwrap())
        .expect("vaultKeyBase64 解码失败");
    assert_eq!(unlocked.vault_key.to_vec(), expected_vault_key, "vault key 解出不一致");

    // 4. 逐条核对条目关键字段（title / username / password / TOTP secret）。
    let expected_items = expected["items"].as_array().unwrap();
    let actual_items = unlocked.vault_json["items"].as_array().unwrap();
    assert_eq!(actual_items.len(), expected_items.len(), "条目数不一致");
    for (actual, expect) in actual_items.iter().zip(expected_items.iter()) {
        assert_eq!(actual["title"], expect["title"], "title 不一致");
        assert_eq!(actual["username"], expect["username"], "username 不一致");
        assert_eq!(actual["password"], expect["password"], "password 不一致");
        if let Some(expect_totp) = expect.get("totp") {
            assert_eq!(actual["totp"]["secret"], expect_totp["secret"], "TOTP secret 不一致");
        }
    }
}

#[test]
fn wrong_password_rejected_by_real_dart_vector() {
    let vector = read_vector_json();
    let pvlt = read_pvlt_bytes(&vector);
    let result = unlock_with_password(&pvlt, "definitely-wrong-password");
    assert!(result.is_err(), "错误密码不应通过 AEAD 认证");
}
