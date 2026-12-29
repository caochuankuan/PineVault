//! 端到端 passkey 断言流程测试：模拟 FFI `pv_vault_unlock` →
//! `pv_vault_passkey_assertion` 的完整链路——注册解锁后的 vault，按 credentialId
//! 在 `passkeys[]` 数组中定位凭证，生成 ES256 断言并用公钥验签通过。

use base64::Engine;
use p256::ecdsa::signature::hazmat::PrehashVerifier;
use p256::ecdsa::Signature;
use pinevault_core::{passkey_assertion, register, UnlockedVault};
use serde_json::json;
use sha2::{Digest, Sha256};

/// 由固定摘要派生确定性 P-256 签名密钥（与单元测试同一套种子方式）。
fn test_signing_key() -> p256::ecdsa::SigningKey {
    let seed = Sha256::digest(b"pinevault-passkey-handle-flow-seed");
    p256::ecdsa::SigningKey::from_slice(&seed).expect("测试私钥标量合法")
}

fn b64u(data: &[u8]) -> String {
    use base64::engine::general_purpose::URL_SAFE_NO_PAD;
    URL_SAFE_NO_PAD.encode(data)
}

#[test]
fn handle_level_passkey_assertion_generates_verifiable_signature() {
    let signing = test_signing_key();
    let verifying = signing.verifying_key();
    let secret = p256::SecretKey::from_slice(&signing.to_bytes()).expect("构造 SecretKey");
    use p256::pkcs8::EncodePrivateKey;
    let pkcs8_der = secret
        .to_pkcs8_der()
        .expect("导出 PKCS#8 DER")
        .as_bytes()
        .to_vec();

    let credential_id = "cred-handle-flow-1";
    let vault_json = json!({
        "id": "pv-handle-flow-vault",
        "schemaVersion": 4,
        "createdAt": "2026-12-28T08:00:00.000Z",
        "updatedAt": "2026-12-28T08:00:00.000Z",
        "items": [
            {
                "id": "item-passkey-flow",
                "groupId": "default",
                "type": "login",
                "title": "Passkey Flow",
                "username": "flow@example.com",
                "password": "flow-pass",
                "urls": ["https://example.com"],
                "notes": "handle 层断言流程",
                "tags": ["native"],
                "favorite": false,
                "createdAt": "2026-12-28T08:00:00.000Z",
                "updatedAt": "2026-12-28T08:00:00.000Z",
                "revision": 1,
                "passkeys": [
                    {
                        "credentialId": credential_id,
                        "rpId": "example.com",
                        "userHandle": b64u(b"flow-user-handle"),
                        "username": "flow@example.com",
                        "privateKeyCoseOrPkcs8": b64u(&pkcs8_der),
                        "publicKeyCose": "pub",
                        "signCount": 5,
                        "transports": ["internal"],
                        "createdAt": "2026-12-28T08:00:00.000Z",
                    }
                ]
            }
        ],
        "groups": [],
        "tombstones": [],
        "groupTombstones": [],
    });

    let unlocked = UnlockedVault {
        vault_json,
        vault_key: [0x44u8; 32],
    };
    let handle = register(unlocked);

    let client_data_json =
        r#"{"type":"webauthn.get","challenge":"handle-flow-challenge","origin":"https://example.com"}"#;
    let client_data_hash = Sha256::digest(client_data_json.as_bytes()).to_vec();

    let assertion = passkey_assertion(&handle, credential_id, &client_data_hash, "https://example.com")
        .expect("handle 层应生成断言");

    assert_eq!(assertion.credential_id, credential_id);

    // 解码 authenticatorData / 签名并按 WebAuthn 输入结构验签。
    let authenticator_data = base64::engine::general_purpose::URL_SAFE_NO_PAD
        .decode(&assertion.authenticator_data)
        .expect("authenticatorData 解码");
    let signature_der = base64::engine::general_purpose::URL_SAFE_NO_PAD
        .decode(&assertion.signature)
        .expect("signature 解码");

    let mut to_be_signed = authenticator_data.clone();
    to_be_signed.extend_from_slice(&client_data_hash);
    let digest = Sha256::digest(&to_be_signed);

    // DER -> fixed 64 字节（r‖s）。
    assert_eq!(signature_der[0], 0x30);
    let (seq, _) = split_tlv(&signature_der[1..]);
    let (r, rest) = split_integer(seq);
    let (s, _) = split_integer(rest);
    let mut fixed = Vec::with_capacity(64);
    fixed.extend_from_slice(&pad32(r));
    fixed.extend_from_slice(&pad32(s));
    let sig = Signature::from_slice(&fixed).expect("回构 ECDSA 签名");

    verifying
        .verify_prehash(&digest, &sig)
        .expect("公钥验签通过");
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
    assert_eq!(bytes[0], 0x02, "应为 INTEGER");
    let (content, rest) = split_tlv(&bytes[1..]);
    (content, rest)
}

fn pad32(raw: &[u8]) -> Vec<u8> {
    let mut out = vec![0u8; 32];
    let start = raw.len().saturating_sub(32);
    out.copy_from_slice(&raw[start..]);
    out
}
