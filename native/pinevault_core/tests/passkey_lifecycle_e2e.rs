//! Passkey 全生命周期 E2E 测试：
//!
//! 1. 在测试内自造 P-256 密钥对（确定性种子），按 Dart 兼容 JSON 写入一条含
//!    `passkeys[]` 的 vault 明文；
//! 2. 用真实 Argon2id13 + XChaCha20-Poly1305 封装成与 `vault.pvlt` 相同 schema 的
//!    envelope JSON，写入临时 `.pvlt` 文件；
//! 3. `unlock_with_password` 解锁，`register` 进入进程内注册表，再经
//!    `passkey_assertion` 生成 ES256 断言；
//! 4. 从存储的 `publicKeyCose` 解析 P-256 公钥，对 DER ECDSA 签名做**独立验签**；
//! 5. 负向 / 边界用例：未知 credentialId / 未知 handle、非 32 字节 clientDataHash、
//!    两个不同 rpId 的凭证按 credentialId 选钥、signCount 内存内不递增；
//! 6. 额外走一遍 C ABI（`pv_vault_unlock` / `pv_vault_passkey_assertion` /
//!    `pv_free_string` / `pv_close_handle`），覆盖 FFI JSON 序列化层。
//!
//! 说明（读源码后确认）：crate 内**没有**“生成新 Passkey 凭据”的公开入口——
//! `register` 只是把已解锁的 vault 放入句柄注册表（见 `handle.rs`），不生成密钥；
//! 私钥/公钥材料由上层（App / Dart 侧）生成后持久化进条目 JSON。本测试据此在测试
//! 内自造密钥，不编造调用任何注册生成接口。
//!
//! 仅使用 crate 常规依赖（p256 / sha2 / ciborium / base64 / serde_json / rand 未用），
//! 不引入 `[dev-dependencies]`；临时文件走 `std::env::temp_dir()`。

use std::ffi::{CStr, CString};
use std::os::raw::c_char;
use std::sync::atomic::{AtomicUsize, Ordering};

use base64::engine::general_purpose::{STANDARD, URL_SAFE_NO_PAD};
use base64::Engine;
use ciborium::value::{Integer, Value as CborValue};
use p256::ecdsa::signature::hazmat::PrehashVerifier;
use p256::ecdsa::{Signature, SigningKey, VerifyingKey};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};

use pinevault_core::{crypto, format, passkey_assertion, register, unlock_with_password, CoreError};

// ---------------------------------------------------------------------------
// 常量与确定性测试密钥
// ---------------------------------------------------------------------------

const PASSWORD: &str = "e2e-master-password-2026-12-28";
const VAULT_ID: &str = "pv-passkey-e2e-vault";
const ORIGIN_A: &str = "https://example.com";
const ORIGIN_B: &str = "https://auth.example.org";

/// Argon2id 测试参数（降低 ops/memory 以加速；AAD 仍按 envelope 真实公式拼装）。
const KDF_OPS: u32 = 1;
const KDF_MEM_BYTES: u32 = 16 * 1024 * 1024; // 16 MiB

static SEQ: AtomicUsize = AtomicUsize::new(0);

fn b64u(data: &[u8]) -> String {
    URL_SAFE_NO_PAD.encode(data)
}

fn b64u_decode(s: &str) -> Vec<u8> {
    URL_SAFE_NO_PAD.decode(s.trim_end_matches('=')).unwrap()
}

fn b64std(data: &[u8]) -> String {
    STANDARD.encode(data)
}

/// 由固定摘要派生确定性 P-256 签名密钥（与 passkey 模块单元测试同一种子方式）。
fn signing_key(seed: &[u8]) -> SigningKey {
    let digest = Sha256::digest(seed);
    SigningKey::from_slice(&digest).expect("测试私钥标量合法")
}

fn cose_int(n: i128) -> Integer {
    Integer::try_from(n).unwrap_or(Integer::from(0u8))
}

fn cose_key(n: i128) -> CborValue {
    CborValue::Integer(cose_int(n))
}

/// 编码 COSE 公钥（不含 d），结构与 `passkey.rs` 的 `encode_cose_public` 一致。
fn encode_cose_public(x: &[u8], y: &[u8]) -> Vec<u8> {
    let map = vec![
        (cose_key(1), CborValue::Integer(2.into())), // kty = EC2
        (cose_key(3), cose_key(-7)),                 // alg = ES256
        (cose_key(-1), cose_key(1)),                  // crv = P-256
        (cose_key(-2), CborValue::Bytes(x.to_vec())),
        (cose_key(-3), CborValue::Bytes(y.to_vec())),
    ];
    let mut out = Vec::new();
    ciborium::into_writer(&CborValue::Map(map), &mut out).expect("COSE 公钥编码");
    out
}

/// 编码 COSE 私钥（含 d），统一字段 `privateKeyCoseOrPkcs8`。
fn encode_cose_private(signing: &SigningKey, x: &[u8], y: &[u8]) -> Vec<u8> {
    let d = signing.to_bytes();
    let map = vec![
        (cose_key(1), CborValue::Integer(2.into())),
        (cose_key(3), cose_key(-7)),
        (cose_key(-1), cose_key(1)),
        (cose_key(-2), CborValue::Bytes(x.to_vec())),
        (cose_key(-3), CborValue::Bytes(y.to_vec())),
        (cose_key(-4), CborValue::Bytes(d.to_vec())),
    ];
    let mut out = Vec::new();
    ciborium::into_writer(&CborValue::Map(map), &mut out).expect("COSE 私钥编码");
    out
}

/// 从 COSE 公钥解析 x / y（各 32 字节）。
fn decode_cose_public(cose: &[u8]) -> (Vec<u8>, Vec<u8>) {
    let value: CborValue = ciborium::from_reader(cose).expect("COSE 公钥 CBOR 解码");
    let map = match value {
        CborValue::Map(m) => m,
        _ => panic!("COSE 公钥不是 CBOR map"),
    };
    let lookup = |label: i128| {
        map.iter()
            .find(|(k, _)| matches!(k, CborValue::Integer(i) if i128::from(*i) == label))
            .map(|(_, v)| v)
    };
    let x = match lookup(-2).expect("COSE 公钥缺 x(-2)") {
        CborValue::Bytes(b) => b.clone(),
        _ => panic!("COSE x 不是字节串"),
    };
    let y = match lookup(-3).expect("COSE 公钥缺 y(-3)") {
        CborValue::Bytes(b) => b.clone(),
        _ => panic!("COSE y 不是字节串"),
    };
    (x, y)
}

/// 由 COSE 公钥字节构造 `VerifyingKey`。
fn verifying_key_from_cose(cose_b64u: &str) -> VerifyingKey {
    let cose = b64u_decode(cose_b64u);
    let (x, y) = decode_cose_public(&cose);
    let mut sec1 = Vec::with_capacity(65);
    sec1.push(0x04);
    sec1.extend_from_slice(&x);
    sec1.extend_from_slice(&y);
    VerifyingKey::from_sec1_bytes(&sec1).expect("由 COSE 公钥构造验证密钥")
}

struct Credential {
    verifying: VerifyingKey,
    json: Value,
}

/// 自造一条 P-256 凭证，序列化为条目 `passkeys[]` 内的 JSON 对象。
fn make_credential(
    seed: &[u8],
    credential_id: &str,
    rp_id: &str,
    user_handle: &str,
    username: &str,
    sign_count: u32,
) -> Credential {
    let signing = signing_key(seed);
    let verifying = signing.verifying_key().clone();
    let sec1 = verifying.to_sec1_bytes();
    let x = sec1[1..33].to_vec();
    let y = sec1[33..65].to_vec();
    let cose_private = encode_cose_private(&signing, &x, &y);
    let cose_public = encode_cose_public(&x, &y);

    let json = json!({
        "credentialId": credential_id,
        "rpId": rp_id,
        "userHandle": b64u(user_handle.as_bytes()),
        "username": username,
        "privateKeyCoseOrPkcs8": b64u(&cose_private),
        "publicKeyCose": b64u(&cose_public),
        "signCount": sign_count,
        "transports": ["internal"],
        "createdAt": "2026-12-28T08:00:00.000Z",
    });
    Credential { verifying, json }
}

// ---------------------------------------------------------------------------
// 临时文件与 envelope 封装
// ---------------------------------------------------------------------------

fn temp_path() -> std::path::PathBuf {
    let n = SEQ.fetch_add(1, Ordering::SeqCst);
    let mut p = std::env::temp_dir();
    p.push(format!("pinevault-passkey-e2e-{}-{}.pvlt", std::process::id(), n));
    p
}

/// 按 Dart `VaultEnvelope` 相同 schema / AAD / 编码封装 vault 明文，写入临时文件并
/// 返回 (envelope 字节, 临时文件路径)。
fn seal_vault(plaintext: &Value) -> (Vec<u8>, std::path::PathBuf) {
    let salt = [0x23u8; 16];
    let wrapping_key = crypto::derive_vault_key(PASSWORD.as_bytes(), &salt, KDF_OPS as u64, KDF_MEM_BYTES as u64)
        .expect("Argon2id 派生包装密钥");
    let vault_key = [0x55u8; 32];
    let wrapping_nonce = [0x2au8; 24];
    let payload_nonce = [0x3bu8; 24];

    // 与 format.rs 的 wrapped_key_aad / payload_aad 逐字一致。
    let wrapped_aad = format!(
        "PINEVAULT|1|{vault_id}|argon2id13|{salt_b64}|{ops}|{mem}",
        vault_id = VAULT_ID,
        salt_b64 = b64std(&salt),
        ops = KDF_OPS,
        mem = KDF_MEM_BYTES,
    );
    let payload_aad = format!("PINEVAULT-PAYLOAD|{vault_id}|1", vault_id = VAULT_ID);

    let wrapped = crypto::encrypt_aead(&wrapping_key, &wrapping_nonce, &vault_key, wrapped_aad.as_bytes())
        .expect("包装 vault key 加密");
    let plaintext_bytes = serde_json::to_vec(plaintext).expect("明文 JSON 序列化");
    let payload_ct = crypto::encrypt_aead(&vault_key, &payload_nonce, &plaintext_bytes, payload_aad.as_bytes())
        .expect("payload 加密");

    let envelope = json!({
        "magic": format::ENVELOPE_MAGIC,
        "version": format::ENVELOPE_VERSION,
        "vaultId": VAULT_ID,
        "kdf": {
            "algorithm": format::KDF_ALGORITHM_ARGON2ID13,
            "salt": b64std(&salt),
            "operations": KDF_OPS,
            "memory": KDF_MEM_BYTES,
        },
        "wrappedKey": {
            "nonce": b64std(&wrapping_nonce),
            "ciphertext": b64std(&wrapped),
        },
        "payload": {
            "nonce": b64std(&payload_nonce),
            "ciphertext": b64std(&payload_ct),
        },
    });

    let bytes = serde_json::to_vec(&envelope).expect("envelope JSON 序列化");
    let path = temp_path();
    std::fs::write(&path, &bytes).expect("写入临时 .pvlt 文件");
    (bytes, path)
}

fn plaintext_vault(cred_a: &Value, cred_b: &Value) -> Value {
    json!({
        "id": VAULT_ID,
        "schemaVersion": 4,
        "createdAt": "2026-12-28T08:00:00.000Z",
        "updatedAt": "2026-12-28T08:00:00.000Z",
        "items": [
            {
                "id": "item-e2e-passkey",
                "groupId": "default",
                "type": "login",
                "title": "E2E Passkey",
                "username": "e2e@example.com",
                "password": "e2e-item-password",
                "urls": [ORIGIN_A, ORIGIN_B],
                "notes": "passkey 生命周期 E2E",
                "tags": ["native"],
                "favorite": false,
                "createdAt": "2026-12-28T08:00:00.000Z",
                "updatedAt": "2026-12-28T08:00:00.000Z",
                "revision": 1,
                "passkeys": [cred_a.clone(), cred_b.clone()],
            }
        ],
        "groups": [],
        "tombstones": [],
        "groupTombstones": [],
    })
}

// ---------------------------------------------------------------------------
// DER / 签名解析辅助
// ---------------------------------------------------------------------------

fn split_tlv(bytes: &[u8]) -> (&[u8], &[u8]) {
    let (len, header) = split_length(bytes);
    (&bytes[header..header + len], &bytes[header + len..])
}

fn split_length(bytes: &[u8]) -> (usize, usize) {
    let first = bytes[0] as usize;
    if first < 0x80 {
        (first, 1)
    } else {
        let n = first & 0x7f;
        let mut len = 0usize;
        for b in &bytes[1..1 + n] {
            len = (len << 8) | *b as usize;
        }
        (len, 1 + n)
    }
}

fn split_integer(bytes: &[u8]) -> (&[u8], &[u8]) {
    assert_eq!(bytes[0], 0x02, "应为 DER INTEGER");
    let (content, rest) = split_tlv(&bytes[1..]);
    (content, rest)
}

fn pad32(raw: &[u8]) -> Vec<u8> {
    let mut out = vec![0u8; 32];
    let start = raw.len().saturating_sub(32);
    out.copy_from_slice(&raw[start..]);
    out
}

/// DER ECDSA 签名 -> 固定 64 字节（r‖s），用于回构 `Signature` 验签。
fn der_to_fixed(der: &[u8]) -> Vec<u8> {
    assert_eq!(der[0], 0x30, "DER 应为 SEQUENCE");
    let (seq, _) = split_tlv(&der[1..]);
    let (r, rest) = split_integer(seq);
    let (s, _) = split_integer(rest);
    let mut out = Vec::with_capacity(64);
    out.extend_from_slice(&pad32(r));
    out.extend_from_slice(&pad32(s));
    out
}

/// 断言签名：签名输入 = authenticatorData ‖ clientDataHash，先 SHA-256 再做 ES256 预哈希验签。
fn verify_assertion(
    verifying: &VerifyingKey,
    assertion: &pinevault_core::passkey::Assertion,
    client_data_hash: &[u8],
) -> Result<(), String> {
    let ad = b64u_decode(&assertion.authenticator_data);
    let sig_der = b64u_decode(&assertion.signature);

    let mut to_be_signed = ad.clone();
    to_be_signed.extend_from_slice(client_data_hash);
    let digest = Sha256::digest(&to_be_signed);

    let sig = Signature::from_slice(&der_to_fixed(&sig_der)).map_err(|e| e.to_string())?;
    verifying.verify_prehash(&digest, &sig).map_err(|e| e.to_string())
}

/// 从 authenticatorData 大端解出 signCount（字节 33..37）。
fn sign_count_of(authenticator_data: &str) -> u32 {
    let ad = b64u_decode(authenticator_data);
    u32::from_be_bytes(ad[33..37].try_into().expect("authenticatorData 长度不足"))
}

// ---------------------------------------------------------------------------
// 用例
// ---------------------------------------------------------------------------

/// 生命周期正向流：明文 vault → 临时 .pvlt 信封 → 解锁 → 注册表 → 断言 → 独立验签。
#[test]
fn lifecycle_envelope_unlocks_and_assertion_verifies() {
    let cred_a = make_credential(b"e2e-seed-a", "cred-e2e-a", "example.com", "user-a", "alice@example.com", 7);
    let cred_b = make_credential(b"e2e-seed-b", "cred-e2e-b", "auth.example.org", "user-b", "bob@auth.example.org", 12);
    let plaintext = plaintext_vault(&cred_a.json, &cred_b.json);

    let (envelope, path) = seal_vault(&plaintext);
    // 从磁盘读回文件字节，模拟真实 .pvlt 打开流程。
    let disk_bytes = std::fs::read(&path).expect("读回临时 .pvlt");
    assert_eq!(disk_bytes, envelope);

    let unlocked = unlock_with_password(&disk_bytes, PASSWORD).expect("真实密码应解开信封");
    assert_eq!(unlocked.vault_json, plaintext, "解密回环明文不一致");

    // 错误密码必须被 AEAD 拒绝。
    assert!(unlock_with_password(&disk_bytes, "wrong-password").is_err());

    let handle = register(unlocked);
    let client_data_json = r#"{"type":"webauthn.get","challenge":"e2e-challenge","origin":"https://example.com"}"#;
    let client_data_hash = Sha256::digest(client_data_json.as_bytes()).to_vec();

    let assertion = passkey_assertion(&handle, "cred-e2e-a", &client_data_hash, ORIGIN_A)
        .expect("handle 层应生成断言");

    assert_eq!(assertion.credential_id, "cred-e2e-a");
    assert_eq!(assertion.client_data_hash, b64u(&client_data_hash));
    assert_eq!(assertion.user_handle, Some(b64u(b"user-a")));

    // authenticatorData 结构：rpIdHash ‖ flags(UP|UV) ‖ signCount(BE u32)。
    let ad = b64u_decode(&assertion.authenticator_data);
    assert_eq!(ad.len(), 32 + 1 + 4, "rpIdHash ‖ flags ‖ signCount");
    assert_eq!(ad[0..32].to_vec(), Sha256::digest(b"example.com").to_vec());
    assert_eq!(ad[32], 0x01 | 0x04, "flags = UP|UV");
    assert_eq!(sign_count_of(&assertion.authenticator_data), 7);

    // 用条目里持久化的 publicKeyCose 解析公钥做独立验签。
    let stored_pubkey = cred_a.json["publicKeyCose"]
        .as_str()
        .expect("publicKeyCose 存在");
    let verifying = verifying_key_from_cose(stored_pubkey);
    verify_assertion(&verifying, &assertion, &client_data_hash).expect("公钥验签通过");

    let _ = std::fs::remove_file(&path);
}

/// 错误输入必须验签失败：错误 clientDataHash / 篡改 1 字节 authenticatorData / 错误公钥。
#[test]
fn tampered_challenge_or_authenticator_data_or_key_fails_verification() {
    let cred_a = make_credential(b"e2e-seed-a", "cred-e2e-a", "example.com", "user-a", "alice@example.com", 7);
    let cred_b = make_credential(b"e2e-seed-b", "cred-e2e-b", "auth.example.org", "user-b", "bob@auth.example.org", 12);
    let (envelope, path) = seal_vault(&plaintext_vault(&cred_a.json, &cred_b.json));
    let unlocked = unlock_with_password(&envelope, PASSWORD).expect("解锁");
    let handle = register(unlocked);

    let client_data_json = r#"{"type":"webauthn.get","challenge":"e2e-tamper","origin":"https://example.com"}"#;
    let client_data_hash = Sha256::digest(client_data_json.as_bytes()).to_vec();
    let assertion = passkey_assertion(&handle, "cred-e2e-a", &client_data_hash, ORIGIN_A)
        .expect("断言生成");

    // 正确公钥 + 正确数据应通过（基线）。
    verify_assertion(&cred_a.verifying, &assertion, &client_data_hash).expect("基线验签通过");

    // 1) 翻转 clientDataHash 最后一字节：验签必须失败。
    let mut bad_hash = client_data_hash.clone();
    bad_hash[31] ^= 0xff;
    assert!(verify_assertion(&cred_a.verifying, &assertion, &bad_hash).is_err());

    // 2) 篡改 authenticatorData 1 字节后重构 to_be_signed：验签必须失败。
    let ad = b64u_decode(&assertion.authenticator_data);
    let mut bad_ad = ad.clone();
    bad_ad[0] ^= 0x01;
    let mut to_be_signed = bad_ad;
    to_be_signed.extend_from_slice(&client_data_hash);
    let digest = Sha256::digest(&to_be_signed);
    let sig = Signature::from_slice(&der_to_fixed(&b64u_decode(&assertion.signature))).unwrap();
    assert!(cred_a.verifying.verify_prehash(&digest, &sig).is_err());

    // 3) 用另一个 rpId 的公钥验签：必须失败。
    assert!(verify_assertion(&cred_b.verifying, &assertion, &client_data_hash).is_err());

    let _ = std::fs::remove_file(&path);
}

/// 同一 item 两个不同 rpId 的凭证：按 credentialId 选钥，各自公钥验签通过、交叉失败。
#[test]
fn two_rpids_select_correct_private_key() {
    let cred_a = make_credential(b"e2e-seed-a", "cred-e2e-a", "example.com", "user-a", "alice@example.com", 7);
    let cred_b = make_credential(b"e2e-seed-b", "cred-e2e-b", "auth.example.org", "user-b", "bob@auth.example.org", 12);
    let (envelope, path) = seal_vault(&plaintext_vault(&cred_a.json, &cred_b.json));
    let unlocked = unlock_with_password(&envelope, PASSWORD).expect("解锁");
    let handle = register(unlocked);

    let hash_a = Sha256::digest(r#"{"type":"webauthn.get","challenge":"c-a","origin":"https://example.com"}"#).to_vec();
    let hash_b = Sha256::digest(r#"{"type":"webauthn.get","challenge":"c-b","origin":"https://auth.example.org"}"#).to_vec();

    let assertion_a = passkey_assertion(&handle, "cred-e2e-a", &hash_a, ORIGIN_A).expect("A 断言");
    let assertion_b = passkey_assertion(&handle, "cred-e2e-b", &hash_b, ORIGIN_B).expect("B 断言");

    // authenticatorData 内 rpIdHash 绑定各自 rpId。
    let ad_a = b64u_decode(&assertion_a.authenticator_data);
    let ad_b = b64u_decode(&assertion_b.authenticator_data);
    assert_eq!(ad_a[0..32].to_vec(), Sha256::digest(b"example.com").to_vec());
    assert_eq!(ad_b[0..32].to_vec(), Sha256::digest(b"auth.example.org").to_vec());

    // 各自公钥验签通过；交叉公钥失败。
    verify_assertion(&cred_a.verifying, &assertion_a, &hash_a).expect("A 公钥验 A 签名");
    verify_assertion(&cred_b.verifying, &assertion_b, &hash_b).expect("B 公钥验 B 签名");
    assert!(verify_assertion(&cred_b.verifying, &assertion_a, &hash_a).is_err());
    assert!(verify_assertion(&cred_a.verifying, &assertion_b, &hash_b).is_err());

    let _ = std::fs::remove_file(&path);
}

/// 不存在的 credentialId / 未知 handle：返回错误，且错误信息不泄露其它凭证。
#[test]
fn unknown_credential_and_handle_report_error() {
    let cred_a = make_credential(b"e2e-seed-a", "cred-e2e-a", "example.com", "user-a", "alice@example.com", 7);
    let cred_b = make_credential(b"e2e-seed-b", "cred-e2e-b", "auth.example.org", "user-b", "bob@auth.example.org", 12);
    let (envelope, path) = seal_vault(&plaintext_vault(&cred_a.json, &cred_b.json));
    let unlocked = unlock_with_password(&envelope, PASSWORD).expect("解锁");
    let handle = register(unlocked);

    let hash = Sha256::digest(b"challenge-unknown").to_vec();
    let err = passkey_assertion(&handle, "cred-does-not-exist", &hash, ORIGIN_A)
        .expect_err("未知 credentialId 应报错");
    assert!(matches!(err, CoreError::NotFound));
    // 错误消息不得携带其它凭证 id / 私钥线索。
    let msg = err.to_string();
    assert!(!msg.contains("cred-e2e-a"));
    assert!(!msg.contains("cred-e2e-b"));

    let err = passkey_assertion("pv-handle-unknown", "cred-e2e-a", &hash, ORIGIN_A)
        .expect_err("未知 handle 应报错");
    assert!(matches!(err, CoreError::UnknownHandle));

    let _ = std::fs::remove_file(&path);
}

/// 非 32 字节 clientDataHash：实测行为——passkey 模块在 `build_assertion` 内校验长度，
/// 非 32 字节返回 `PasskeyError::Hash`（映射为 `CoreError::Passkey`），被拒绝。
#[test]
fn non_32_byte_client_data_hash_is_rejected() {
    let cred_a = make_credential(b"e2e-seed-a", "cred-e2e-a", "example.com", "user-a", "alice@example.com", 7);
    let cred_b = make_credential(b"e2e-seed-b", "cred-e2e-b", "auth.example.org", "user-b", "bob@auth.example.org", 12);
    let (envelope, path) = seal_vault(&plaintext_vault(&cred_a.json, &cred_b.json));
    let unlocked = unlock_with_password(&envelope, PASSWORD).expect("解锁");
    let handle = register(unlocked);

    let short_hash = vec![0xabu8; 10]; // 非 32 字节
    let err = passkey_assertion(&handle, "cred-e2e-a", &short_hash, ORIGIN_A)
        .expect_err("10 字节 hash 应被拒绝");
    assert!(matches!(err, CoreError::Passkey(_)));
    assert!(err.to_string().contains("32"), "错误应提示 32 字节 SHA-256");

    let _ = std::fs::remove_file(&path);
}

/// signCount：当前实现从存储 JSON 读取，断言时**内存内不递增**，也不回写 vault；
/// 连续两次断言返回的 signCount 相同。
#[test]
fn sign_count_does_not_increment_in_memory() {
    let cred_a = make_credential(b"e2e-seed-a", "cred-e2e-a", "example.com", "user-a", "alice@example.com", 7);
    let cred_b = make_credential(b"e2e-seed-b", "cred-e2e-b", "auth.example.org", "user-b", "bob@auth.example.org", 12);
    let (envelope, path) = seal_vault(&plaintext_vault(&cred_a.json, &cred_b.json));
    let unlocked = unlock_with_password(&envelope, PASSWORD).expect("解锁");
    let handle = register(unlocked);

    let hash1 = Sha256::digest(b"challenge-count-1").to_vec();
    let hash2 = Sha256::digest(b"challenge-count-2").to_vec();
    let a1 = passkey_assertion(&handle, "cred-e2e-a", &hash1, ORIGIN_A).expect("第一次断言");
    let a2 = passkey_assertion(&handle, "cred-e2e-a", &hash2, ORIGIN_A).expect("第二次断言");

    let c1 = sign_count_of(&a1.authenticator_data);
    let c2 = sign_count_of(&a2.authenticator_data);
    assert_eq!(c1, 7, "第一次断言沿用存储值");
    assert_eq!(c2, c1, "第二次断言未在内存内递增");
    assert!(!(c2 > c1), "当前实现不递增 signCount");

    let _ = std::fs::remove_file(&path);
}

/// C ABI 包络：`pv_vault_unlock` → `pv_vault_passkey_assertion` → 独立验签 → 释放。
#[test]
fn c_abi_unlock_and_assertion_envelope() {
    let cred_a = make_credential(b"e2e-seed-a", "cred-e2e-a", "example.com", "user-a", "alice@example.com", 7);
    let cred_b = make_credential(b"e2e-seed-b", "cred-e2e-b", "auth.example.org", "user-b", "bob@auth.example.org", 12);
    let (envelope, path) = seal_vault(&plaintext_vault(&cred_a.json, &cred_b.json));

    extern "C" {
        fn pv_vault_unlock(bytes: *const u8, len: usize, password: *const c_char) -> *mut c_char;
        fn pv_vault_passkey_assertion(
            handle: *const c_char,
            credential_id: *const c_char,
            hash_b64: *const c_char,
            origin: *const c_char,
        ) -> *mut c_char;
        fn pv_free_string(ptr: *mut c_char);
        fn pv_close_handle(handle: *const c_char);
    }

    let pw = CString::new(PASSWORD).expect("CString password");
    let unlock_ptr = unsafe { pv_vault_unlock(envelope.as_ptr(), envelope.len(), pw.as_ptr()) };
    let unlock_text = unsafe { CStr::from_ptr(unlock_ptr) }.to_str().expect("UTF-8 响应").to_owned();
    let unlock_resp: Value = serde_json::from_str(&unlock_text).expect("unlock 响应 JSON");
    assert!(unlock_resp["ok"].as_bool().expect("ok 字段"));
    let handle = unlock_resp["handle"].as_str().expect("handle 非空").to_owned();
    let handle_c = CString::new(handle.as_str()).unwrap();

    let client_data_json = r#"{"type":"webauthn.get","challenge":"ffi-challenge","origin":"https://example.com"}"#;
    let client_data_hash = Sha256::digest(client_data_json.as_bytes()).to_vec();
    let hash_b64 = STANDARD.encode(&client_data_hash); // FFI 层按标准 Base64 解码。
    let hash_c = CString::new(hash_b64).unwrap();
    let origin_c = CString::new(ORIGIN_A).unwrap();
    let cred_c = CString::new("cred-e2e-a").unwrap();

    let assert_ptr = unsafe {
        pv_vault_passkey_assertion(handle_c.as_ptr(), cred_c.as_ptr(), hash_c.as_ptr(), origin_c.as_ptr())
    };
    let assert_text = unsafe { CStr::from_ptr(assert_ptr) }.to_str().expect("UTF-8 响应").to_owned();
    let assert_resp: Value = serde_json::from_str(&assert_text).expect("assertion 响应 JSON");
    assert!(assert_resp["ok"].as_bool().expect("ok 字段"));

    let assertion_value = &assert_resp["assertion"];
    let assertion = pinevault_core::passkey::PasskeyAssertion {
        credential_id: assertion_value["credentialId"].as_str().unwrap().to_owned(),
        authenticator_data: assertion_value["authenticatorData"].as_str().unwrap().to_owned(),
        signature: assertion_value["signature"].as_str().unwrap().to_owned(),
        user_handle: assertion_value["userHandle"].as_str().map(|s| s.to_owned()),
        client_data_hash: assertion_value["clientDataHash"].as_str().unwrap().to_owned(),
        client_data_json: None,
    };

    assert_eq!(assertion.credential_id, "cred-e2e-a");
    verify_assertion(&cred_a.verifying, &assertion, &client_data_hash).expect("FFI 断言公钥验签通过");

    unsafe {
        pv_free_string(unlock_ptr);
        pv_free_string(assert_ptr);
        pv_close_handle(handle_c.as_ptr());
    }

    let _ = std::fs::remove_file(&path);
}
