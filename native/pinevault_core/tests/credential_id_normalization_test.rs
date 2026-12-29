//! credentialId 编码归一化匹配测试。
//!
//! 背景（#83）：早期实现把存储的 `credentialId` 与传入的凭证 id 做纯字符串
//! 相等比较。存储若为标准 Base64（带 `=` 填充）而传入是 Base64URL 无填充，
//! 二者字符串不同就会 `NotFound`；旧库历史数据也可能以 hex 形式落库。
//!
//! 本测试覆盖：
//! 1. 同一原始字节在 b64url-no-pad / b64url 带填充 / 标准 b64 无填充 / 标准
//!    b64 带填充 / hex 小写 / hex 大写之间交叉等价；
//! 2. 不同字节（即便 Base64 字符串相近）、垃圾字符串、空串、超长串不误判；
//! 3. 经 handle 层 `passkey_assertion` 与 C ABI `pv_vault_passkey_assertion`，
//!    用与存储不同编码形式的凭证 id 传入时能匹配到同一凭证并进入签名阶段；
//!    rpId / RP hash 等安全校验不在此放松。

use std::ffi::{CStr, CString};
use std::os::raw::c_char;

use base64::engine::general_purpose::{STANDARD, STANDARD_NO_PAD, URL_SAFE, URL_SAFE_NO_PAD};
use base64::Engine;
use ciborium::value::{Integer, Value as CborValue};
use p256::ecdsa::signature::hazmat::PrehashVerifier;
use p256::ecdsa::{Signature, SigningKey, VerifyingKey};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};

use pinevault_core::{crypto, format, passkey_assertion, register, unlock_with_password, CoreError};

// ---------------------------------------------------------------------------
// 确定性测试密钥与 COSE 编码（与 passkey_lifecycle_e2e 同一套子派生方式）
// ---------------------------------------------------------------------------

const PASSWORD: &str = "idnorm-master-password-2026-12-28";
const VAULT_ID: &str = "pv-idnorm-vault";
const ORIGIN: &str = "https://example.com";
const KDF_OPS: u32 = 1;
const KDF_MEM_BYTES: u32 = 16 * 1024 * 1024;

fn signing_key(seed: &[u8]) -> SigningKey {
    let digest = Sha256::digest(seed);
    SigningKey::from_slice(&digest).expect("测试私钥标量合法")
}

fn cose_key(n: i128) -> CborValue {
    CborValue::Integer(Integer::try_from(n).unwrap_or(Integer::from(0u8)))
}

fn encode_cose_public(x: &[u8], y: &[u8]) -> Vec<u8> {
    let map = vec![
        (cose_key(1), cose_key(2)),
        (cose_key(3), cose_key(-7)),
        (cose_key(-1), cose_key(1)),
        (cose_key(-2), CborValue::Bytes(x.to_vec())),
        (cose_key(-3), CborValue::Bytes(y.to_vec())),
    ];
    let mut out = Vec::new();
    ciborium::into_writer(&CborValue::Map(map), &mut out).expect("COSE 公钥编码");
    out
}

fn encode_cose_private(signing: &SigningKey, x: &[u8], y: &[u8]) -> Vec<u8> {
    let d = signing.to_bytes();
    let map = vec![
        (cose_key(1), cose_key(2)),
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

fn hex_encode(b: &[u8]) -> String {
    b.iter().map(|x| format!("{:02x}", x)).collect()
}

// ---------------------------------------------------------------------------
// 临时信封封装
// ---------------------------------------------------------------------------

fn seal_vault(plaintext: &Value) -> (Vec<u8>, std::path::PathBuf) {
    let salt = [0x2cu8; 16];
    let wrapping_key = crypto::derive_vault_key(
        PASSWORD.as_bytes(),
        &salt,
        KDF_OPS as u64,
        KDF_MEM_BYTES as u64,
    )
    .expect("Argon2id 派生包装密钥");
    let vault_key = [0x5cu8; 32];
    let wrapping_nonce = [0x2bu8; 24];
    let payload_nonce = [0x3bu8; 24];

    let wrapped_aad = format!(
        "PINEVAULT|1|{vault_id}|argon2id13|{salt_b64}|{ops}|{mem}",
        vault_id = VAULT_ID,
        salt_b64 = STANDARD.encode(&salt),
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
            "salt": STANDARD.encode(&salt),
            "operations": KDF_OPS,
            "memory": KDF_MEM_BYTES,
        },
        "wrappedKey": {
            "nonce": STANDARD.encode(&wrapping_nonce),
            "ciphertext": STANDARD.encode(&wrapped),
        },
        "payload": {
            "nonce": STANDARD.encode(&payload_nonce),
            "ciphertext": STANDARD.encode(&payload_ct),
        },
    });

    let bytes = serde_json::to_vec(&envelope).expect("envelope JSON 序列化");
    let n = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap()
        .as_nanos();
    let mut p = std::env::temp_dir();
    p.push(format!("pinevault-idnorm-{}-{}.pvlt", std::process::id(), n));
    std::fs::write(&p, &bytes).expect("写入临时 .pvlt");
    (bytes, p)
}

/// 构造一条凭证 JSON：`credentialId` 以指定编码字符串落库；私钥为确定性 COSE。
fn make_credential_json(seed: &[u8], stored_id: &str, rp_id: &str) -> (Value, VerifyingKey) {
    let signing = signing_key(seed);
    let verifying = signing.verifying_key().clone();
    let sec1 = verifying.to_sec1_bytes();
    let x = sec1[1..33].to_vec();
    let y = sec1[33..65].to_vec();
    let cose_private = encode_cose_private(&signing, &x, &y);
    let cose_public = encode_cose_public(&x, &y);

    let json = json!({
        "credentialId": stored_id,
        "rpId": rp_id,
        "userHandle": URL_SAFE_NO_PAD.encode(b"idnorm-user"),
        "username": "idnorm@example.com",
        "privateKeyCoseOrPkcs8": URL_SAFE_NO_PAD.encode(&cose_private),
        "publicKeyCose": URL_SAFE_NO_PAD.encode(&cose_public),
        "signCount": 3,
        "transports": ["internal"],
        "createdAt": "2026-12-28T08:00:00.000Z",
    });
    (json, verifying)
}

fn plaintext_vault(cred: &Value) -> Value {
    json!({
        "id": VAULT_ID,
        "schemaVersion": 4,
        "createdAt": "2026-12-28T08:00:00.000Z",
        "updatedAt": "2026-12-28T08:00:00.000Z",
        "items": [
            {
                "id": "item-idnorm",
                "groupId": "default",
                "type": "login",
                "title": "IdNorm",
                "username": "idnorm@example.com",
                "password": "item-password",
                "notes": "credentialId normalization e2e",
                "urls": [ORIGIN],
                "favorite": false,
                "revision": 1,
                "createdAt": "2026-12-28T08:00:00.000Z",
                "updatedAt": "2026-12-28T08:00:00.000Z",
                "passkeys": [cred.clone()],
            }
        ],
        "groups": [],
        "tombstones": [],
        "groupTombstones": [],
    })
}

fn verify_assertion(verifying: &VerifyingKey, assertion: &pinevault_core::passkey::Assertion, hash: &[u8]) {
    let ad = URL_SAFE_NO_PAD
        .decode(assertion.authenticator_data.trim_end_matches('='))
        .expect("authenticatorData 解码");
    let sig_der = URL_SAFE_NO_PAD
        .decode(assertion.signature.trim_end_matches('='))
        .expect("签名解码");
    let mut to_be_signed = ad.clone();
    to_be_signed.extend_from_slice(hash);
    let digest = Sha256::digest(&to_be_signed);
    let sig = Signature::from_slice(&der_to_fixed(&sig_der)).expect("DER -> 64B 签名");
    verifying.verify_prehash(&digest, &sig).expect("公钥验签通过");
}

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

// ---------------------------------------------------------------------------
// 1) 归一化规则单元测试
// ---------------------------------------------------------------------------

/// 同一 32 字节凭证 id 的六种编码形式两两交叉等价。
#[test]
fn same_id_cross_encoding_forms_match() {
    let raw: Vec<u8> = (0u8..32).collect();
    let forms = [
        ("b64url-no-pad", URL_SAFE_NO_PAD.encode(&raw)),
        ("b64url-padded", URL_SAFE.encode(&raw)),
        ("std-b64-no-pad", STANDARD_NO_PAD.encode(&raw)),
        ("std-b64-padded", STANDARD.encode(&raw)),
        ("hex-lower", hex_encode(&raw)),
        ("hex-upper", hex_encode(&raw).to_uppercase()),
    ];

    for (la, a) in &forms {
        for (lb, b) in &forms {
            assert!(
                pinevault_core::passkey::credential_id_matches(a, b),
                "{} ↔ {} 应匹配",
                la,
                lb
            );
        }
    }
}

/// 不同字节的凭证 id 即使 Base64 字符串相近也不得匹配。
#[test]
fn different_id_does_not_match() {
    let raw_a: Vec<u8> = (0u8..32).collect();
    let mut raw_b = raw_a.clone();
    raw_b[31] ^= 0xff;

    let a_forms = [
        URL_SAFE_NO_PAD.encode(&raw_a),
        STANDARD.encode(&raw_a),
        hex_encode(&raw_a),
    ];
    let b_forms = [
        URL_SAFE_NO_PAD.encode(&raw_b),
        STANDARD.encode(&raw_b),
        hex_encode(&raw_b),
    ];
    for a in &a_forms {
        for b in &b_forms {
            assert!(
                !pinevault_core::passkey::credential_id_matches(a, b),
                "不同凭证 {} ↔ {} 不应匹配",
                a,
                b
            );
        }
    }
}

/// 垃圾 / 空 / 超长输入不误判相等。
#[test]
fn garbage_and_edge_inputs_rejected() {
    let raw: Vec<u8> = (0u8..32).collect();
    let real = STANDARD.encode(&raw);

    let garbage = [
        "not-a-credential-id!",
        "***",
        "abc",
        "=====",
        "äöü",
        "",
        "  ",
    ];
    for g in garbage {
        assert!(!pinevault_core::passkey::credential_id_matches(&real, g));
        assert!(!pinevault_core::passkey::credential_id_matches(g, &real));
    }

    let over_len = "A".repeat(257);
    assert!(!pinevault_core::passkey::credential_id_matches(&real, &over_len));

    // 两侧都不是合法编码时返回 false。
    assert!(!pinevault_core::passkey::credential_id_matches("zzz-zzz", "***??"));
}

/// fixture 风格的 16 字节标准 Base64 带填充串，与其 b64url-no-pad / hex 等价。
#[test]
fn fixture_style_padded_base64_normalizes() {
    // 对应 test/fixtures/autofill_vault_vector.json 中的 16 字节向量形态。
    let raw: Vec<u8> = (1u8..=16).collect();
    let std_padded = STANDARD.encode(&raw); // "AQIDBAUGBwgJCgsMDQ4PEA=="
    let b64u = URL_SAFE_NO_PAD.encode(&raw);
    let hex = hex_encode(&raw);

    assert!(pinevault_core::passkey::credential_id_matches(&std_padded, &b64u));
    assert!(pinevault_core::passkey::credential_id_matches(&std_padded, &hex));
    assert!(pinevault_core::passkey::credential_id_matches(&hex, &b64u));
    assert_eq!(std_padded, "AQIDBAUGBwgJCgsMDQ4PEA==");
}

// ---------------------------------------------------------------------------
// 2) handle 层：存储标准 Base64 填充，传入其它编码形式可匹配并验签
// ---------------------------------------------------------------------------

/// 存储为标准 Base64 带填充；传入 b64url-no-pad / hex 都能定位到同一凭证，
/// 用其真实私钥签名并由对应公钥独立验签。
#[test]
fn handle_layer_matches_across_encoding_forms() {
    let raw_id: Vec<u8> = (0x55u8..0x75).collect(); // 32 字节
    let stored_std_padded = STANDARD.encode(&raw_id);
    let stored_std_padded_b64u = URL_SAFE_NO_PAD.encode(&raw_id);
    let stored_hex = hex_encode(&raw_id);

    let (cred, verifying) = make_credential_json(b"idnorm-seed", &stored_std_padded, "example.com");
    let plaintext = plaintext_vault(&cred);
    let (envelope, path) = seal_vault(&plaintext);
    let unlocked = unlock_with_password(&envelope, PASSWORD).expect("解锁");
    let handle = register(unlocked);

    let client_data_json = r#"{"type":"webauthn.get","challenge":"idnorm","origin":"https://example.com"}"#;
    let hash = Sha256::digest(client_data_json.as_bytes()).to_vec();

    for input in [
        &stored_std_padded_b64u,
        &stored_hex,
        &stored_std_padded,
    ] {
        let assertion = passkey_assertion(&handle, input, &hash, ORIGIN)
            .expect("应匹配到凭证并进入签名阶段");
        verify_assertion(&verifying, &assertion, &hash);
    }

    // 不同凭证 id（标准 b64 形态）必须 NotFound，不跨凭证选钥。
    let other_raw: Vec<u8> = (0x90u8..0xb0).collect();
    let err = passkey_assertion(&handle, &STANDARD.encode(&other_raw), &hash, ORIGIN)
        .expect_err("未知凭证 id 应报错");
    assert!(matches!(err, CoreError::NotFound));

    let _ = std::fs::remove_file(&path);
}

// ---------------------------------------------------------------------------
// 3) C ABI：存储标准 Base64 填充，传入 hex 形式经 FFI 匹配并验签
// ---------------------------------------------------------------------------

#[test]
fn c_abi_matches_across_encoding_forms() {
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

    let raw_id: Vec<u8> = (0x66u8..0x86).collect();
    let stored_std_padded = STANDARD.encode(&raw_id);
    let stored_hex = hex_encode(&raw_id);

    let (cred, verifying) = make_credential_json(b"idnorm-ffi-seed", &stored_std_padded, "example.com");
    let plaintext = plaintext_vault(&cred);
    let (envelope, path) = seal_vault(&plaintext);

    let pw = CString::new(PASSWORD).expect("CString password");
    let unlock_ptr = unsafe { pv_vault_unlock(envelope.as_ptr(), envelope.len(), pw.as_ptr()) };
    let unlock_text = unsafe { CStr::from_ptr(unlock_ptr) }.to_str().expect("UTF-8").to_owned();
    let unlock_resp: Value = serde_json::from_str(&unlock_text).expect("unlock 响应 JSON");
    assert!(unlock_resp["ok"].as_bool().expect("ok 字段"));
    let handle = unlock_resp["handle"].as_str().expect("handle 非空").to_owned();
    let handle_c = CString::new(handle.as_str()).unwrap();

    let client_data_json = r#"{"type":"webauthn.get","challenge":"ffi-idnorm","origin":"https://example.com"}"#;
    let hash = Sha256::digest(client_data_json.as_bytes()).to_vec();
    let hash_b64 = STANDARD.encode(&hash); // FFI 层按标准 Base64 解码 clientDataHash。
    let hash_c = CString::new(hash_b64).unwrap();
    let origin_c = CString::new(ORIGIN).unwrap();

    // 传入 hex 形式的凭证 id（存储为标准 Base64 填充），应匹配到凭证。
    let cred_c = CString::new(stored_hex.as_str()).unwrap();
    let assert_ptr = unsafe {
        pv_vault_passkey_assertion(handle_c.as_ptr(), cred_c.as_ptr(), hash_c.as_ptr(), origin_c.as_ptr())
    };
    let assert_text = unsafe { CStr::from_ptr(assert_ptr) }.to_str().expect("UTF-8").to_owned();
    let assert_resp: Value = serde_json::from_str(&assert_text).expect("assertion 响应 JSON");
    assert!(
        assert_resp["ok"].as_bool().expect("ok 字段"),
        "FFI 应匹配到凭证并签名: {assert_text}"
    );

    let av = &assert_resp["assertion"];
    let assertion = pinevault_core::passkey::PasskeyAssertion {
        credential_id: av["credentialId"].as_str().unwrap().to_owned(),
        authenticator_data: av["authenticatorData"].as_str().unwrap().to_owned(),
        signature: av["signature"].as_str().unwrap().to_owned(),
        user_handle: av["userHandle"].as_str().map(|s| s.to_owned()),
        client_data_hash: av["clientDataHash"].as_str().unwrap().to_owned(),
        client_data_json: None,
    };
    verify_assertion(&verifying, &assertion, &hash);

    // 未知凭证 id 经 FFI 应返回错误（not ok）。
    let bad_c = CString::new("ffffffffffffffffffffffffffffffffffffffff").unwrap();
    let bad_ptr = unsafe {
        pv_vault_passkey_assertion(handle_c.as_ptr(), bad_c.as_ptr(), hash_c.as_ptr(), origin_c.as_ptr())
    };
    let bad_text = unsafe { CStr::from_ptr(bad_ptr) }.to_str().expect("UTF-8").to_owned();
    let bad_resp: Value = serde_json::from_str(&bad_text).expect("错误响应 JSON");
    assert!(!bad_resp["ok"].as_bool().expect("ok 字段"));

    unsafe {
        pv_free_string(unlock_ptr);
        pv_free_string(assert_ptr);
        pv_free_string(bad_ptr);
        pv_close_handle(handle_c.as_ptr());
    }
    let _ = std::fs::remove_file(&path);
}
