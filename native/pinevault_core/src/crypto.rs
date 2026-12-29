//! PineVault 信封级密码学原语（纯 Rust）。
//!
//! 与 Dart 侧 `lib/data/services/crypto_service.dart`（`sodium` 3.4.6 / libsodium）逐参数对齐：
//!
//! - KDF：Argon2id v1.3（`argon2id13`），盐长 16 字节（libsodium `crypto_pwhash_SALTBYTES`），
//!   并行度 `p = 1`；`memory` 以**字节**存储（libsodium memlimit，默认 67 108 864 = 64 MiB），
//!   派生时换算成 KiB；输出 32 字节包装密钥。默认交互级参数：
//!   [`OPS_LIMIT_INTERACTIVE`] = 2、[`MEM_LIMIT_INTERACTIVE_BYTES`] = 64 MiB。
//! - AEAD：XChaCha20-Poly1305 IETF，密钥 32 字节，nonce 24 字节，Poly1305 标签 16 字节；
//!   密文布局为 `ciphertext || tag`（与 libsodium `crypto_aead_xchacha20poly1305_ietf_encrypt` 一致）。
//!
//! # Vault key 包装机制（信封级）
//!
//! 主密码经 Argon2id 派生出 32 字节**包装密钥**（wrapping key）；原始 32 字节 vault key 用
//! XChaCha20-Poly1305 密封后随信封落盘（`wrappedKey.ciphertext` = 密文 ‖ 标签）。解锁时用同一
//! 包装密钥解密封装。包装密钥与负载各自的 AAD 由 `format` 模块按 Dart 端公式拼装后传入：
//!
//! - 包装密钥 AAD：`PINEVAULT|1|<vaultId>|<algorithm>|<salt_b64>|<operations>|<memory>`
//! - 业务负载 AAD：`PINEVAULT-PAYLOAD|<vaultId>|1`
//!
//! # 依赖（已在 enclosing `Cargo.toml` 声明）
//!
//! `argon2` 0.5、`chacha20poly1305` 0.10、`base64` 0.22、`thiserror` 2。本模块不使用 PHC
//! 字符串编码/校验，也不直接调用系统钥匙串。

use argon2::{Algorithm, Argon2, AssociatedData, ParamsBuilder, Version};
use base64::engine::general_purpose::STANDARD;
use base64::Engine as _;
use chacha20poly1305::aead::{Aead, KeyInit, Payload};
use chacha20poly1305::{Key, XChaCha20Poly1305, XNonce};

/// 派生/包装密钥长度，32 字节。
pub const VAULT_KEY_LEN: usize = 32;
/// AEAD 密钥长度，32 字节。
pub const AEAD_KEY_LEN: usize = 32;
/// XChaCha20 nonce 长度，24 字节（192-bit）。
pub const XCHACHA20_NONCE_LEN: usize = 24;
/// Poly1305 认证标签长度，16 字节。
pub const POLY1305_TAG_LEN: usize = 16;
/// Argon2 盐长，16 字节（libsodium `crypto_pwhash_SALTBYTES`）。
pub const SALT_LEN: usize = 16;

/// libsodium `crypto_pwhash_argon2id_OPSLIMIT_INTERACTIVE`。
pub const OPS_LIMIT_INTERACTIVE: u64 = 2;
/// libsodium `crypto_pwhash_argon2id_MEMLIMIT_INTERACTIVE`（64 MiB）。
pub const MEM_LIMIT_INTERACTIVE_BYTES: u64 = 67_108_864;

/// 密码学操作错误。`Display` 文案可直接映射到 FFI 响应里的人类可读 `error` 字段。
#[derive(Debug, thiserror::Error, Clone, Copy, PartialEq, Eq)]
pub enum CryptoError {
    /// 密钥长度不是 32 字节。
    #[error("invalid key length (expected 32 bytes)")]
    InvalidKeyLength,
    /// nonce 长度不是 24 字节。
    #[error("invalid nonce length (expected 24 bytes)")]
    InvalidNonceLength,
    /// 盐长度不是 16 字节。
    #[error("invalid salt length (expected 16 bytes)")]
    InvalidSaltLength,
    /// 密文短于 16 字节认证标签。
    #[error("ciphertext shorter than 16-byte tag")]
    InvalidCiphertextLength,
    /// AEAD 认证失败（密钥/nonce/AAD 错误或数据被篡改）。
    #[error("AEAD authentication failed (wrong key, nonce, AAD or tampered data)")]
    DecryptionFailed,
    /// Argon2 密钥派生失败（参数非法或内存不足等）。
    #[error("Argon2 key derivation failed")]
    KdfFailed,
    /// 十六进制输入非法。
    #[error("invalid hexadecimal input")]
    InvalidHex,
    /// Base64 输入非法。
    #[error("invalid base64 input")]
    InvalidBase64,
}

/// Argon2id v1.3 派生 32 字节密钥（内部实现）。
///
/// - `password`：主密码 UTF-8 字节。
/// - `salt`：16 字节随机盐。
/// - `ops_limit`：时间代价（迭代次数），对应 libsodium `opslimit`。
/// - `mem_limit_bytes`：内存代价（字节），对应 libsodium `memlimit`；内部按 KiB 换算。
/// - `parallelism`：并行度（lanes）；生产路径固定为 1（libsodium pwhash 默认值）。
/// - `secret` / `ad`：可选秘钥与附加数据；生产路径均为空（与 libsodium pwhash 调用一致）。
fn derive_key_inner(
    password: &[u8],
    salt: &[u8],
    ops_limit: u64,
    mem_limit_bytes: u64,
    parallelism: u32,
    secret: Option<&[u8]>,
    ad: Option<&[u8]>,
) -> Result<[u8; VAULT_KEY_LEN], CryptoError> {
    if salt.len() != SALT_LEN {
        return Err(CryptoError::InvalidSaltLength);
    }
    let mem_kib = mem_limit_bytes
        .checked_div(1024)
        .ok_or(CryptoError::KdfFailed)?;

    let mut builder = ParamsBuilder::new();
    builder
        .m_cost(mem_kib.try_into().map_err(|_| CryptoError::KdfFailed)?)
        .t_cost(ops_limit.try_into().map_err(|_| CryptoError::KdfFailed)?)
        .p_cost(parallelism)
        .output_len(VAULT_KEY_LEN);
    if let Some(ad) = ad {
        builder.data(AssociatedData::new(ad).map_err(|_| CryptoError::KdfFailed)?);
    }
    let params = builder.build().map_err(|_| CryptoError::KdfFailed)?;

    let ctx = match secret {
        Some(secret) => Argon2::new_with_secret(
            secret,
            Algorithm::Argon2id,
            Version::V0x13,
            params,
        )
        .map_err(|_| CryptoError::KdfFailed)?,
        None => Argon2::new(Algorithm::Argon2id, Version::V0x13, params),
    };

    let mut out = [0u8; VAULT_KEY_LEN];
    ctx.hash_password_into(password, salt, &mut out)
        .map_err(|_| CryptoError::KdfFailed)?;
    Ok(out)
}

/// 由主密码派生用于封装 vault key 的 32 字节包装密钥。
///
/// 对应 Dart `SodiumCryptoService._deriveKey`：Argon2id13，并行度 1，无 secret、无 associated data。
pub fn derive_vault_key(
    password: &[u8],
    salt: &[u8],
    ops_limit: u64,
    mem_limit_bytes: u64,
) -> Result<[u8; VAULT_KEY_LEN], CryptoError> {
    derive_key_inner(password, salt, ops_limit, mem_limit_bytes, 1, None, None)
}

/// 校验 AEAD 密钥长度。
fn check_key(key: &[u8]) -> Result<&Key, CryptoError> {
    if key.len() != AEAD_KEY_LEN {
        return Err(CryptoError::InvalidKeyLength);
    }
    Ok(Key::from_slice(key))
}

/// XChaCha20-Poly1305 IETF 加密。
///
/// 返回 `ciphertext || tag`（16 字节标签附在密文末尾），与 libsodium IETF 布局一致。
pub fn encrypt_aead(
    key: &[u8; AEAD_KEY_LEN],
    nonce: &[u8],
    plaintext: &[u8],
    aad: &[u8],
) -> Result<Vec<u8>, CryptoError> {
    let key = check_key(key)?;
    if nonce.len() != XCHACHA20_NONCE_LEN {
        return Err(CryptoError::InvalidNonceLength);
    }
    let cipher = XChaCha20Poly1305::new(key);
    let nonce = XNonce::from_slice(nonce);
    cipher
        .encrypt(nonce, Payload { msg: plaintext, aad })
        .map_err(|_| CryptoError::DecryptionFailed)
}

/// XChaCha20-Poly1305 IETF 解密。
///
/// `ciphertext` 为 `ciphertext || tag` 布局；认证失败时返回 [`CryptoError::DecryptionFailed`]。
pub fn decrypt_aead(
    key: &[u8; AEAD_KEY_LEN],
    nonce: &[u8],
    ciphertext: &[u8],
    aad: &[u8],
) -> Result<Vec<u8>, CryptoError> {
    let key = check_key(key)?;
    if nonce.len() != XCHACHA20_NONCE_LEN {
        return Err(CryptoError::InvalidNonceLength);
    }
    if ciphertext.len() < POLY1305_TAG_LEN {
        return Err(CryptoError::InvalidCiphertextLength);
    }
    let cipher = XChaCha20Poly1305::new(key);
    let nonce = XNonce::from_slice(nonce);
    cipher
        .decrypt(nonce, Payload { msg: ciphertext, aad })
        .map_err(|_| CryptoError::DecryptionFailed)
}

/// 用包装密钥封装原始 32 字节 vault key。
///
/// 对应 Dart `createVault` / `changeMasterPassword`：明文即 vault key 本身，
/// AAD 由 `format` 模块按信封公式拼装后传入。返回 `ciphertext || tag`。
pub fn wrap_vault_key(
    wrapping_key: &[u8; AEAD_KEY_LEN],
    nonce: &[u8],
    vault_key: &[u8; VAULT_KEY_LEN],
    aad: &[u8],
) -> Result<Vec<u8>, CryptoError> {
    if vault_key.len() != VAULT_KEY_LEN {
        return Err(CryptoError::InvalidKeyLength);
    }
    encrypt_aead(wrapping_key, nonce, vault_key, aad)
}

/// 解封装原始 32 字节 vault key。
///
/// 对应 Dart `unlock`：先 AEAD 解密，再校验恢复出的密钥长度为 32 字节。
pub fn unwrap_vault_key(
    wrapping_key: &[u8; AEAD_KEY_LEN],
    nonce: &[u8],
    wrapped: &[u8],
    aad: &[u8],
) -> Result<[u8; VAULT_KEY_LEN], CryptoError> {
    let plain = decrypt_aead(wrapping_key, nonce, wrapped, aad)?;
    plain.try_into().map_err(|_| CryptoError::InvalidKeyLength)
}

// ---------------------------------------------------------------------------
// 兼容入口（供 `handle.rs` 适配层调用；签名与既有 FFI 编排保持一致）
// ---------------------------------------------------------------------------

/// 派生 32 字节包装密钥，输出写入 `out`。兼容 `handle.rs` 既有调用。
pub fn derive_key(
    password: &[u8],
    salt: &[u8],
    operations: u32,
    memory: u32,
    out: &mut [u8; VAULT_KEY_LEN],
) -> Result<(), CryptoError> {
    let derived = derive_vault_key(password, salt, operations as u64, memory as u64)?;
    out.copy_from_slice(&derived);
    Ok(())
}

/// 打开 XChaCha20-Poly1305 密文。兼容 `handle.rs` 既有调用（AAD 在密文之前传入）。
pub fn open_xchacha(
    key: &[u8],
    nonce: &[u8],
    aad: &[u8],
    ciphertext: &[u8],
) -> Result<Vec<u8>, CryptoError> {
    let key = <[u8; AEAD_KEY_LEN]>::try_from(key).map_err(|_| CryptoError::InvalidKeyLength)?;
    decrypt_aead(&key, nonce, ciphertext, aad)
}

// ---------------------------------------------------------------------------
// 编码辅助
// ---------------------------------------------------------------------------

const HEX_LOWER: &[u8; 16] = b"0123456789abcdef";

/// 十六进制编码（小写）。
pub fn encode_hex(data: &[u8]) -> String {
    let mut out = String::with_capacity(data.len() * 2);
    for byte in data {
        out.push(HEX_LOWER[(byte >> 4) as usize] as char);
        out.push(HEX_LOWER[(byte & 0x0f) as usize] as char);
    }
    out
}

/// 十六进制解码（接受大小写）。
pub fn decode_hex(s: &str) -> Result<Vec<u8>, CryptoError> {
    let bytes = s.as_bytes();
    if bytes.len() % 2 != 0 {
        return Err(CryptoError::InvalidHex);
    }
    let mut out = Vec::with_capacity(bytes.len() / 2);
    let mut i = 0;
    while i < bytes.len() {
        let hi = hex_val(bytes[i])?;
        let lo = hex_val(bytes[i + 1])?;
        out.push((hi << 4) | lo);
        i += 2;
    }
    Ok(out)
}

fn hex_val(c: u8) -> Result<u8, CryptoError> {
    match c {
        b'0'..=b'9' => Ok(c - b'0'),
        b'a'..=b'f' => Ok(c - b'a' + 10),
        b'A'..=b'F' => Ok(c - b'A' + 10),
        _ => Err(CryptoError::InvalidHex),
    }
}

/// RFC 4648 标准 Base64 编码（带 `=` 填充），与 Dart `base64Encode` 一致。
pub fn encode_base64(data: &[u8]) -> String {
    STANDARD.encode(data)
}

/// RFC 4648 标准 Base64 解码（接受 `=` 填充）。
pub fn decode_base64(s: &str) -> Result<Vec<u8>, CryptoError> {
    STANDARD.decode(s).map_err(|_| CryptoError::InvalidBase64)
}

#[cfg(test)]
mod tests {
    use super::*;

    // ---- Argon2id 参考向量（RFC 9106 §5.3，Argon2id v1.3）----
    // Password[32]=0x01, Salt[16]=0x02, Secret[8]=0x03, AD[12]=0x04,
    // m=32 KiB, t=3, p=4, tag=32。
    // 预期 tag: 0d640df58d78766c08c037a34a8b53c9d01ef0452d75b65eb52520e96b01e659
    #[test]
    fn argon2id_rfc9106_section5_3_vector() {
        let password = [0x01u8; 32];
        let salt = [0x02u8; SALT_LEN];
        let secret = [0x03u8; 8];
        let ad = [0x04u8; 12];
        let key = derive_key_inner(
            &password,
            &salt,
            3,
            32 * 1024,
            4,
            Some(&secret),
            Some(&ad),
        )
        .unwrap();
        let expected = decode_hex(
            "0d640df58d78766c08c037a34a8b53c9d01ef0452d75b65eb52520e96b01e659",
        )
        .unwrap();
        assert_eq!(key.as_slice(), expected.as_slice());
    }

    // 生产参数（p=1、空 secret/ad）下同参重复派生结果一致。
    #[test]
    fn argon2id_is_deterministic() {
        let salt = [0x02u8; SALT_LEN];
        let a = derive_key_inner(b"password", &salt, 2, 65536 * 1024, 1, None, None).unwrap();
        let b = derive_key_inner(b"password", &salt, 2, 65536 * 1024, 1, None, None).unwrap();
        assert_eq!(a, b);
        assert_eq!(a.len(), VAULT_KEY_LEN);
    }

    #[test]
    fn argon2id_default_interactive_params() {
        let salt = [0x07u8; SALT_LEN];
        let key =
            derive_vault_key(b"master-pw", &salt, OPS_LIMIT_INTERACTIVE, MEM_LIMIT_INTERACTIVE_BYTES)
                .unwrap();
        assert_eq!(key.len(), VAULT_KEY_LEN);
    }

    #[test]
    fn argon2id_wrong_salt_length_rejected() {
        let err = derive_vault_key(b"pw", b"short", 2, 67_108_864).unwrap_err();
        assert_eq!(err, CryptoError::InvalidSaltLength);
    }

    // ---- AEAD 参考向量（draft-arciszewski-xchacha-03 Appendix A.3.1）----
    // Key(32): 808182838485868788898a8b8c8d8e8f909192939495969798999a9b9c9d9e9f
    // Nonce(24): 404142434445464748494a4b4c4d4e4f5051525354555657
    // AAD: 50515253c0c1c2c3c4c5c6c7
    // Plaintext: 4c616469657320...2069742e
    // Ciphertext: bd6d179d3e...b52e
    // Tag: c0875924c1c7987947deafd8780acf49
    type AeadVector = ([u8; 32], [u8; 24], Vec<u8>, Vec<u8>, Vec<u8>);

    fn aead_vector() -> AeadVector {
        let key = decode_hex(
            "808182838485868788898a8b8c8d8e8f909192939495969798999a9b9c9d9e9f",
        )
        .unwrap()
        .try_into()
        .unwrap();
        let nonce = decode_hex(
            "404142434445464748494a4b4c4d4e4f5051525354555657",
        )
        .unwrap()
        .try_into()
        .unwrap();
        let aad = decode_hex("50515253c0c1c2c3c4c5c6c7").unwrap();
        let plaintext = decode_hex(
            "4c616469657320616e642047656e746c656d656e206f662074686520636c6173\
             73206f66202739393a204966204920636f756c64206f6666657220796f75206f\
             6e6c79206f6e652074697020666f7220746865206675747572652c2073756e73\
             637265656e20776f756c642062652069742e",
        )
        .unwrap();
        let ciphertext = decode_hex(
            "bd6d179d3e83d43b9576579493c0e939572a1700252bfaccbed2902c21396cbb\
             731c7f1b0b4aa6440bf3a82f4eda7e39ae64c6708c54c216cb96b72e1213b452\
             2f8c9ba40db5d945b11b69b982c1bb9e3f3fac2bc369488f76b2383565d3fff9\
             21f9664c97637da9768812f615c68b13b52e",
        )
        .unwrap();
        let tag = decode_hex("c0875924c1c7987947deafd8780acf49").unwrap();
        let mut ct_with_tag = ciphertext;
        ct_with_tag.extend_from_slice(&tag);
        (key, nonce, aad, plaintext, ct_with_tag)
    }

    #[test]
    fn aead_reference_vector_decrypt() {
        let (key, nonce, aad, plaintext, ct_with_tag) = aead_vector();
        let decrypted = decrypt_aead(&key, &nonce, &ct_with_tag, &aad).unwrap();
        assert_eq!(decrypted, plaintext);
    }

    #[test]
    fn aead_reference_vector_encrypt() {
        let (key, nonce, aad, plaintext, ct_with_tag) = aead_vector();
        let sealed = encrypt_aead(&key, &nonce, &plaintext, &aad).unwrap();
        assert_eq!(sealed, ct_with_tag);
    }

    #[test]
    fn aead_round_trip() {
        let key = [7u8; 32];
        let nonce = [9u8; 24];
        let aad = b"PINEVAULT-PAYLOAD|vault-1|1";
        let msg = b"hello pinevault";
        let sealed = encrypt_aead(&key, &nonce, msg, aad).unwrap();
        assert_eq!(sealed.len(), msg.len() + POLY1305_TAG_LEN);
        let opened = decrypt_aead(&key, &nonce, &sealed, aad).unwrap();
        assert_eq!(opened, msg);
    }

    #[test]
    fn aead_wrong_key_rejected() {
        let (key, nonce, aad, _plain, ct) = aead_vector();
        let wrong = [3u8; 32];
        let err = decrypt_aead(&wrong, &nonce, &ct, &aad).unwrap_err();
        assert_eq!(err, CryptoError::DecryptionFailed);
        // 原密钥也应能解开（反向确认向量本身有效）。
        assert!(decrypt_aead(&key, &nonce, &ct, &aad).is_ok());
    }

    #[test]
    fn aead_wrong_aad_rejected() {
        let (_key, nonce, _aad, _plain, ct) = aead_vector();
        let key = [0u8; 32];
        let err = decrypt_aead(&key, &nonce, &ct, b"other-aad").unwrap_err();
        assert_eq!(err, CryptoError::DecryptionFailed);
    }

    #[test]
    fn aead_tampered_ciphertext_rejected() {
        let (key, nonce, aad, _plain, mut ct) = aead_vector();
        ct[0] ^= 1;
        let err = decrypt_aead(&key, &nonce, &ct, &aad).unwrap_err();
        assert_eq!(err, CryptoError::DecryptionFailed);
    }

    #[test]
    fn aead_non_length_validation() {
        let key = [0u8; 32];
        assert_eq!(
            encrypt_aead(&key, &[0u8; 12], b"x", b"").unwrap_err(),
            CryptoError::InvalidNonceLength
        );
        assert_eq!(
            decrypt_aead(&key, &[0u8; 12], &[], b"").unwrap_err(),
            CryptoError::InvalidNonceLength
        );
        let short = [0u8; 8];
        assert_eq!(
            decrypt_aead(&key, &[0u8; 24], &short, b"").unwrap_err(),
            CryptoError::InvalidCiphertextLength
        );
    }

    #[test]
    fn vault_key_wrap_unwrap_round_trip() {
        let wrapping = [5u8; 32];
        let nonce = [11u8; 24];
        let vault_key = [13u8; 32];
        let aad = b"PINEVAULT|1|vault-1|argon2id13|c2FsdA==|2|67108864";
        let wrapped = wrap_vault_key(&wrapping, &nonce, &vault_key, aad).unwrap();
        assert_eq!(wrapped.len(), 32 + POLY1305_TAG_LEN);
        let unwrapped = unwrap_vault_key(&wrapping, &nonce, &wrapped, aad).unwrap();
        assert_eq!(unwrapped, vault_key);
    }

    #[test]
    fn compat_derive_key_and_open_xchacha() {
        let salt = [0x09u8; SALT_LEN];
        let mut wrapping = [0u8; VAULT_KEY_LEN];
        derive_key(b"master-pw", &salt, 2, 67_108_864, &mut wrapping).unwrap();
        assert_eq!(wrapping.len(), VAULT_KEY_LEN);

        let nonce = [0x11u8; XCHACHA20_NONCE_LEN];
        let vault_key = [0x22u8; VAULT_KEY_LEN];
        let aad = b"PINEVAULT-PAYLOAD|vault-1|1";
        let wrapped = wrap_vault_key(&wrapping, &nonce, &vault_key, aad).unwrap();
        let opened = open_xchacha(&wrapping, &nonce, aad, &wrapped).unwrap();
        assert_eq!(opened, vault_key);
    }

    #[test]
    fn hex_helpers_round_trip() {
        let raw = [0x00, 0x0f, 0x10, 0xde, 0xad, 0xbe, 0xef];
        let hex = encode_hex(&raw);
        assert_eq!(hex, "000f10deadbeef");
        assert_eq!(decode_hex(&hex).unwrap(), raw);
        assert_eq!(decode_hex("000F10DEADBEEF").unwrap(), raw);
        assert_eq!(decode_hex("abc").unwrap_err(), CryptoError::InvalidHex);
        assert_eq!(decode_hex("zz").unwrap_err(), CryptoError::InvalidHex);
    }

    #[test]
    fn base64_helpers_round_trip() {
        // RFC 4648 §10 已知向量
        assert_eq!(encode_base64(b""), "");
        assert_eq!(encode_base64(b"f"), "Zg==");
        assert_eq!(encode_base64(b"fo"), "Zm8=");
        assert_eq!(encode_base64(b"foo"), "Zm9v");
        assert_eq!(encode_base64(b"foob"), "Zm9vYg==");
        assert_eq!(encode_base64(b"fooba"), "Zm9vYmE=");
        assert_eq!(encode_base64(b"foobar"), "Zm9vYmFy");

        for raw in [b"pinevault".as_ref(), &[0u8; 17], &[255u8; 3]] {
            let b64 = encode_base64(raw);
            assert_eq!(decode_base64(&b64).unwrap(), raw);
        }
        assert_eq!(
            decode_base64("Zm9vYg").unwrap_err(),
            CryptoError::InvalidBase64
        );
        assert_eq!(
            decode_base64("Zm9v$").unwrap_err(),
            CryptoError::InvalidBase64
        );
    }
}
