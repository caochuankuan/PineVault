//! PineVault `.pvlt` 外层 envelope 解析与解密后明文 JSON 兼容解析。
//!
//! # 格式结论（对照 Dart 端实现）
//!
//! 经核对 `lib/data/services/crypto_service.dart`、`lib/data/services/vault_file_service.dart`、
//! `lib/data/serialization/vault_codec.dart`、`lib/data/models/vault_envelope.dart`
//! 以及 `lib/domain/models/vault*.dart`，**当前版本的 `vault.pvlt` 不是二进制帧，而是
//! UTF-8 编码的 JSON envelope**：文件整体是一个 JSON 对象，只有 `kdf.salt`、
//! 各 `nonce`、各 `ciphertext` 字段以标准 Base64（RFC 4648 普通字母表，带 `=` 填充）
//! 内嵌。不存在自定义魔数头、长度前缀或分块二进制帧。
//!
//! ## Envelope JSON 结构（`VaultEnvelope`）
//!
//! ```json
//! {
//!   "magic": "PINEVAULT",
//!   "version": 1,
//!   "vaultId": "uuid",
//!   "kdf": {
//!     "algorithm": "argon2id13",
//!     "salt": "base64(16B)",
//!     "operations": 3,
//!     "memory": 67108864
//!   },
//!   "wrappedKey": { "nonce": "base64(24B)", "ciphertext": "base64(32B+16B tag)" },
//!   "payload":    { "nonce": "base64(24B)", "ciphertext": "base64(plaintext+16B tag)" }
//! }
//! ```
//!
//! 与 Dart `VaultEnvelope.fromJson` 一致的硬性校验：
//!
//! - `magic` 必须等于 `PINEVAULT`；
//! - `version` 必须等于 `1`；
//! - `kdf.algorithm` 必须等于 `argon2id13`；
//! - `kdf` / `wrappedKey` / `payload` 必须为对象，且各自字段齐全。
//!
//! 加密原语为 libsodium `crypto_aead_xchacha20poly1305_ietf`：nonce 24 字节、密钥 32 字节、
//! 密文尾部带 16 字节 Poly1305 认证标签。本模块只负责解析与切分，不做 KDF / AEAD 运算
//! （属于 `crate::crypto` 职责）。
//!
//! ## 关联数据（Additional Data，供 crypto 层绑定，与 Dart 端逐字一致）
//!
//! - 包装密钥（wrappedKey）AD：
//!   `PINEVAULT|1|<vaultId>|<algorithm>|<salt_b64>|<operations>|<memory>`
//! - 业务 payload AD：`PINEVAULT-PAYLOAD|<vaultId>|1`
//!
//! ## 解密后明文 JSON（`Vault`）
//!
//! 明文是 UTF-8 JSON 对象，业务字段以 `serde_json::Value` 原样保留，保证向后兼容：
//! 未来新增的扩展字段（例如 roadmap 规划的 Passkey 附加元数据）不会被丢弃或拒绝。
//! 解析层只做与 Dart 模型一致的最小必要校验：必填字段存在且类型正确、枚举取值合法、
//! TOTP / Passkey 子结构合法；缺省可选字段按 Dart 模型的默认语义容忍。
//!
//! 已知模型字段（含兼容别名）：
//!
//! - Vault：`id`、`schemaVersion`（缺省 / 小于 4 由上层归一化为 4）、`createdAt`、
//!   `updatedAt`、`items[]`、`groups[]`（可缺省）、`tombstones[]`、`groupTombstones[]`
//!   （可缺省）、`groupOrderUpdatedAt`（可缺省）、`webDav`（可缺省）。
//! - Item：`id`、`groupId`（缺省 `default`）、`type`（`login` | `secureNote`）、`title`、
//!   `username`、`password`、`urls[]`、`notes`、`tags[]`（可缺省）、`totp`（可缺省）、
//!   `passkeys[]`（可缺省）、`favorite`、`createdAt`、`updatedAt`、`revision`。
//! - TOTP：`secret`、`algorithm`（`sha1`/`sha256`/`sha512`，缺省 `sha1`）、
//!   `digits`（6 或 8，缺省 6）、`period`（>0，缺省 30）、`issuer`、`account`。
//! - Passkey：camelCase 为主，同时兼容 snake_case 别名：
//!   `credentialId`/`credential_id`、`rpId`/`rp_id`、`userHandle`/`user_handle`、
//!   `username`、`privateKeyCoseOrPkcs8`/`private_key_cose_or_pkcs8`、
//!   `publicKeyCose`/`public_key_cose`、`signCount`/`sign_count`（缺省 0）、
//!   `transports[]`（可缺省）、`createdAt`/`created_at`。

use base64::engine::general_purpose::STANDARD;
use base64::Engine;
use serde_json::{Map, Value};

/// 解析层结果别名，与 `CONTRACT.md` §4 对齐。
pub type Result<T> = core::result::Result<T, FormatError>;

/// Envelope 识别常量，与 Dart `VaultEnvelope.expectedMagic` / `currentVersion` 对齐。
pub const ENVELOPE_MAGIC: &str = "PINEVAULT";
pub const ENVELOPE_VERSION: i64 = 1;
pub const KDF_ALGORITHM_ARGON2ID13: &str = "argon2id13";

/// 解析层错误。`Display` 文案可直接映射到 FFI 响应里的人类可读 `error` 字段。
///
/// - `Parse`：JSON 结构 / 字段类型 / 取值不合法等可解析性问题；
/// - `Unsupported`：magic / 版本 / KDF 算法与 PineVault 当前格式不符。
#[derive(Debug, thiserror::Error)]
pub enum FormatError {
    #[error("parse: {0}")]
    Parse(String),
    #[error("unsupported: {0}")]
    Unsupported(String),
}

fn parse_err(msg: impl Into<String>) -> FormatError {
    FormatError::Parse(msg.into())
}

fn unsupported_err(msg: impl Into<String>) -> FormatError {
    FormatError::Unsupported(msg.into())
}

/// KDF 参数（由 envelope 的 `kdf` 对象提取）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct KdfParams {
    /// 算法标识，当前恒为 `argon2id13`。
    pub algorithm: String,
    /// 解码后的原始盐值（16 字节，libsodium pwhash saltBytes）。
    pub salt: Vec<u8>,
    /// Argon2id 时间成本（opsLimit）。
    pub operations: u32,
    /// Argon2id 内存成本（memLimit，字节）。
    pub memory: u32,
}

/// 一段 AEAD 密文块（nonce + 密文），字节均已从 Base64 解码。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CipherPayload {
    /// 解码后的 nonce（XChaCha20-Poly1305 IETF 为 24 字节）。
    pub nonce: Vec<u8>,
    /// 解码后的密文（含尾部 16 字节认证标签）。
    pub ciphertext: Vec<u8>,
}

/// 解析后的 envelope：KDF 参数、包装密钥块与 payload 块均已切分完成，可供 crypto 层直接使用。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Envelope {
    /// 密码库标识（同时绑定到两段 AEAD 的关联数据）。
    pub vault_id: String,
    /// KDF 参数。
    pub kdf: KdfParams,
    /// 包装主密钥（用主密码派生密钥加密的 32 字节 vault key）。
    pub wrapped_key: CipherPayload,
    /// 业务 payload（vault JSON 明文加密后的密文）。
    pub payload: CipherPayload,
}

/// 任务侧别名：与契约名 [`Envelope`] 等价。
pub type ParsedEnvelope = Envelope;

/// 包装密钥 AEAD 的关联数据，与 Dart `_associatedData(vaultId, parameters)` 逐字一致：
/// `PINEVAULT|1|<vaultId>|<algorithm>|<salt_b64>|<operations>|<memory>`。
pub fn wrapped_key_aad(env: &Envelope) -> String {
    format!(
        "{magic}|{version}|{vault_id}|{algorithm}|{salt}|{operations}|{memory}",
        magic = ENVELOPE_MAGIC,
        version = ENVELOPE_VERSION,
        vault_id = env.vault_id,
        algorithm = env.kdf.algorithm,
        salt = STANDARD.encode(&env.kdf.salt),
        operations = env.kdf.operations,
        memory = env.kdf.memory,
    )
}

/// 业务 payload AEAD 的关联数据，与 Dart `_payloadAssociatedData(vaultId)` 逐字一致：
/// `PINEVAULT-PAYLOAD|<vaultId>|1`。
pub fn payload_aad(vault_id: &str) -> String {
    format!("PINEVAULT-PAYLOAD|{vault_id}|1", vault_id = vault_id)
}

/// 解析 `vault.pvlt` 文件字节：识别 JSON envelope、校验格式标识、提取 KDF 参数并切分
/// nonce / 密文（Base64 解码为原始字节）。
///
/// 本函数不做主密码派生与 AEAD 解密；那是 crypto 层在拿到本结果之后的工作。
pub fn parse_envelope(bytes: &[u8]) -> Result<Envelope> {
    let text = std::str::from_utf8(bytes).map_err(|e| parse_err(format!("不是合法 UTF-8：{e}")))?;
    let value: Value =
        serde_json::from_str(text).map_err(|e| parse_err(format!("JSON 解析失败：{e}")))?;
    let obj = value.as_object().ok_or_else(|| parse_err("顶层不是 JSON 对象"))?;

    let magic = get_str(obj, "magic")?;
    if magic != ENVELOPE_MAGIC {
        return Err(unsupported_err(format!("magic `{magic}` 不受支持")));
    }

    let version = obj
        .get("version")
        .and_then(Value::as_i64)
        .ok_or_else(|| parse_err("缺少字段 `version`"))?;
    if version != ENVELOPE_VERSION {
        return Err(unsupported_err(format!("格式版本 `{version}` 不受支持")));
    }

    let vault_id = get_str(obj, "vaultId")?.to_string();

    let kdf_obj = obj
        .get("kdf")
        .and_then(Value::as_object)
        .ok_or_else(|| parse_err("缺少字段 `kdf`"))?;
    let algorithm = get_str(kdf_obj, "algorithm")?.to_string();
    if algorithm != KDF_ALGORITHM_ARGON2ID13 {
        return Err(unsupported_err(format!("KDF 算法 `{algorithm}` 不受支持")));
    }
    let salt = decode_b64(get_str(kdf_obj, "salt")?)?;
    let operations = get_u32(kdf_obj, "operations")?;
    let memory = get_u32(kdf_obj, "memory")?;

    let wrapped_key = parse_cipher_payload(obj, "wrappedKey")?;
    let payload = parse_cipher_payload(obj, "payload")?;

    Ok(Envelope {
        vault_id,
        kdf: KdfParams {
            algorithm,
            salt,
            operations,
            memory,
        },
        wrapped_key,
        payload,
    })
}

/// 解密后的 vault 明文 JSON 解析：要求为 JSON 对象，并做与 Dart 模型一致的最小兼容校验；
/// 其余字段（含未来扩展字段，如 Passkey 附加元数据）原样保留在返回的 `Value` 中。
pub fn decode_plaintext(plain: &[u8]) -> Result<serde_json::Value> {
    let text = std::str::from_utf8(plain).map_err(|e| parse_err(format!("不是合法 UTF-8：{e}")))?;
    let value: Value =
        serde_json::from_str(text).map_err(|e| parse_err(format!("JSON 解析失败：{e}")))?;
    let obj = value.as_object().ok_or_else(|| parse_err("顶层不是 JSON 对象"))?;
    check_vault_object(obj)?;
    Ok(value)
}

// ---------------------------------------------------------------------------
// 内部辅助
// ---------------------------------------------------------------------------

fn decode_b64(input: &str) -> Result<Vec<u8>> {
    STANDARD
        .decode(input.trim_end())
        .map_err(|e| parse_err(format!("Base64 解码失败：{e}")))
}

fn get_str<'a>(obj: &'a Map<String, Value>, key: &str) -> Result<&'a str> {
    obj.get(key)
        .and_then(Value::as_str)
        .ok_or_else(|| parse_err(format!("缺少字段 `{key}` 或类型非法")))
}

fn get_u32(obj: &Map<String, Value>, key: &str) -> Result<u32> {
    let raw = obj
        .get(key)
        .ok_or_else(|| parse_err(format!("缺少字段 `{key}`")))?;
    let n = raw
        .as_i64()
        .ok_or_else(|| parse_err(format!("字段 `{key}` 应为非负整数")))?;
    u32::try_from(n).map_err(|_| parse_err(format!("字段 `{key}` 超出 u32 范围")))
}

fn parse_cipher_payload(obj: &Map<String, Value>, field: &str) -> Result<CipherPayload> {
    let block = obj
        .get(field)
        .and_then(Value::as_object)
        .ok_or_else(|| parse_err(format!("缺少字段 `{field}`")))?;
    let nonce_b64 = get_str(block, "nonce")?;
    let ciphertext_b64 = get_str(block, "ciphertext")?;
    let nonce = decode_b64(nonce_b64)?;
    let ciphertext = decode_b64(ciphertext_b64)?;
    if nonce.is_empty() {
        return Err(parse_err(format!("字段 `{field}.nonce` 为空")));
    }
    if ciphertext.is_empty() {
        return Err(parse_err(format!("字段 `{field}.ciphertext` 为空")));
    }
    Ok(CipherPayload { nonce, ciphertext })
}

// ---------------------------------------------------------------------------
// 明文 Vault 兼容校验
// ---------------------------------------------------------------------------

fn check_vault_object(obj: &Map<String, Value>) -> Result<()> {
    get_str(obj, "id")?;
    get_str(obj, "createdAt")?;
    get_str(obj, "updatedAt")?;

    let items = obj
        .get("items")
        .and_then(Value::as_array)
        .ok_or_else(|| parse_err("缺少字段 `items`"))?;
    let tombstones = obj
        .get("tombstones")
        .and_then(Value::as_array)
        .ok_or_else(|| parse_err("缺少字段 `tombstones`"))?;
    for t in tombstones {
        t.as_str().ok_or_else(|| parse_err("`tombstones` 元素应为字符串"))?;
    }

    if let Some(group_tombstones) = obj.get("groupTombstones").and_then(Value::as_array) {
        for t in group_tombstones {
            t.as_str().ok_or_else(|| parse_err("`groupTombstones` 元素应为字符串"))?;
        }
    }

    if let Some(web_dav) = obj.get("webDav").and_then(Value::as_object) {
        get_str(web_dav, "serverUrl")?;
        get_str(web_dav, "username")?;
        get_str(web_dav, "password")?;
    }

    for item in items {
        let item_obj = item
            .as_object()
            .ok_or_else(|| parse_err("`items` 元素应为对象"))?;
        check_item(item_obj)?;
    }
    Ok(())
}

fn check_item(obj: &Map<String, Value>) -> Result<()> {
    get_str(obj, "id")?;
    let item_type = get_str(obj, "type")?;
    if item_type != "login" && item_type != "secureNote" {
        return Err(parse_err(format!("未知条目类型 `{item_type}`")));
    }
    get_str(obj, "title")?;
    get_str(obj, "username")?;
    get_str(obj, "password")?;
    get_str(obj, "notes")?;
    get_str(obj, "createdAt")?;
    get_str(obj, "updatedAt")?;

    let urls = obj
        .get("urls")
        .and_then(Value::as_array)
        .ok_or_else(|| parse_err("缺少字段 `urls`"))?;
    for u in urls {
        u.as_str().ok_or_else(|| parse_err("`urls` 元素应为字符串"))?;
    }

    if let Some(tags) = obj.get("tags").and_then(Value::as_array) {
        for t in tags {
            t.as_str().ok_or_else(|| parse_err("`tags` 元素应为字符串"))?;
        }
    }

    let _ = obj
        .get("favorite")
        .and_then(Value::as_bool)
        .ok_or_else(|| parse_err("字段 `favorite` 应为布尔值"))?;

    let _ = obj
        .get("revision")
        .and_then(Value::as_i64)
        .ok_or_else(|| parse_err("字段 `revision` 应为整数"))?;

    if let Some(totp) = obj.get("totp").and_then(Value::as_object) {
        check_totp(totp)?;
    }

    if let Some(passkeys) = obj.get("passkeys").and_then(Value::as_array) {
        for entry in passkeys {
            let entry_obj = entry
                .as_object()
                .ok_or_else(|| parse_err("`passkeys` 元素应为对象"))?;
            check_passkey(entry_obj)?;
        }
    }

    Ok(())
}

fn check_totp(obj: &Map<String, Value>) -> Result<()> {
    get_str(obj, "secret").map_err(|_| parse_err("TOTP 缺少 `secret`"))?;

    if let Some(algorithm) = obj.get("algorithm").and_then(Value::as_str) {
        if !matches!(algorithm, "sha1" | "sha256" | "sha512") {
            return Err(parse_err(format!("TOTP 未知算法 `{algorithm}`")));
        }
    }

    if let Some(digits) = obj.get("digits").and_then(Value::as_i64) {
        if digits != 6 && digits != 8 {
            return Err(parse_err(format!("TOTP 位数 `{digits}` 必须为 6 或 8")));
        }
    }

    if let Some(period) = obj.get("period").and_then(Value::as_i64) {
        if period <= 0 {
            return Err(parse_err("TOTP 周期必须大于 0"));
        }
    }

    Ok(())
}

fn check_passkey(obj: &Map<String, Value>) -> Result<()> {
    let required: [(&str, &str); 6] = [
        ("credentialId", "credential_id"),
        ("rpId", "rp_id"),
        ("userHandle", "user_handle"),
        ("username", "username"),
        (
            "privateKeyCoseOrPkcs8",
            "private_key_cose_or_pkcs8",
        ),
        ("publicKeyCose", "public_key_cose"),
    ];
    for (camel, snake) in required {
        alias_str(obj, camel, snake).ok_or_else(|| {
            parse_err(format!("Passkey 缺少字段 `{camel}`（或别名 `{snake}`）"))
        })?;
    }
    alias_str(obj, "createdAt", "created_at")
        .ok_or_else(|| parse_err("Passkey 缺少 `createdAt`（或别名 `created_at`）"))?;

    if let Some(transports) = obj.get("transports").and_then(Value::as_array) {
        for t in transports {
            t.as_str()
                .ok_or_else(|| parse_err("`transports` 元素应为字符串"))?;
        }
    }

    Ok(())
}

fn alias_str<'a>(obj: &'a Map<String, Value>, camel: &str, snake: &str) -> Option<&'a str> {
    obj.get(camel)
        .and_then(Value::as_str)
        .or_else(|| obj.get(snake).and_then(Value::as_str))
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn b64(data: &[u8]) -> String {
        STANDARD.encode(data)
    }

    /// 构造一个合法 envelope 的字节（密文块均为占位零字节，仅用于解析层测试）。
    fn envelope_bytes(vault_id: &str) -> Vec<u8> {
        let salt = vec![0u8; 16];
        let nonce = vec![0u8; 24];
        let wrapped_ct = vec![0u8; 48];
        let payload_ct = vec![0u8; 32];
        let env = json!({
            "magic": ENVELOPE_MAGIC,
            "version": ENVELOPE_VERSION,
            "vaultId": vault_id,
            "kdf": {
                "algorithm": KDF_ALGORITHM_ARGON2ID13,
                "salt": b64(&salt),
                "operations": 3,
                "memory": 67_108_864,
            },
            "wrappedKey": {
                "nonce": b64(&nonce),
                "ciphertext": b64(&wrapped_ct),
            },
            "payload": {
                "nonce": b64(&nonce),
                "ciphertext": b64(&payload_ct),
            },
        });
        serde_json::to_vec(&env).unwrap()
    }

    #[test]
    fn parses_valid_envelope_and_splits_blocks() {
        let parsed = parse_envelope(&envelope_bytes("vault-1")).unwrap();

        assert_eq!(parsed.vault_id, "vault-1");
        assert_eq!(parsed.kdf.algorithm, "argon2id13");
        assert_eq!(parsed.kdf.salt.len(), 16);
        assert_eq!(parsed.kdf.operations, 3);
        assert_eq!(parsed.kdf.memory, 67_108_864);

        assert_eq!(parsed.wrapped_key.nonce.len(), 24);
        assert_eq!(parsed.wrapped_key.ciphertext.len(), 48);
        assert_eq!(parsed.payload.nonce.len(), 24);
        assert_eq!(parsed.payload.ciphertext.len(), 32);
    }

    #[test]
    fn builds_associated_data_matching_dart() {
        let parsed = parse_envelope(&envelope_bytes("vault-1")).unwrap();
        assert_eq!(
            wrapped_key_aad(&parsed),
            format!(
                "PINEVAULT|1|vault-1|argon2id13|{}|3|67108864",
                STANDARD.encode(&parsed.kdf.salt)
            )
        );
        assert_eq!(
            payload_aad(&parsed.vault_id),
            "PINEVAULT-PAYLOAD|vault-1|1"
        );
    }

    #[test]
    fn rejects_non_json_envelope() {
        let err = parse_envelope(b"this is not json").unwrap_err();
        assert!(matches!(err, FormatError::Parse(_)));
    }

    #[test]
    fn rejects_non_object_envelope() {
        let err =
            parse_envelope(&serde_json::to_vec(&json!([1, 2, 3])).unwrap()).unwrap_err();
        assert!(matches!(err, FormatError::Parse(_)));
    }

    #[test]
    fn rejects_wrong_magic() {
        let env = json!({"magic": "OTHER", "version": 1, "vaultId": "v",
            "kdf": {"algorithm": "argon2id13", "salt": "AAAA", "operations": 3, "memory": 67108864},
            "wrappedKey": {"nonce": "AAAA", "ciphertext": "AAAA"},
            "payload": {"nonce": "AAAA", "ciphertext": "AAAA"}});
        let err = parse_envelope(&serde_json::to_vec(&env).unwrap()).unwrap_err();
        assert!(matches!(err, FormatError::Unsupported(_)));
    }

    #[test]
    fn rejects_unsupported_version() {
        let mut raw = serde_json::from_slice::<Value>(&envelope_bytes("v")).unwrap();
        raw["version"] = json!(2);
        let err = parse_envelope(&serde_json::to_vec(&raw).unwrap()).unwrap_err();
        assert!(matches!(err, FormatError::Unsupported(_)));
    }

    #[test]
    fn rejects_unsupported_kdf_algorithm() {
        let mut raw = serde_json::from_slice::<Value>(&envelope_bytes("v")).unwrap();
        raw["kdf"]["algorithm"] = json!("pbkdf2");
        let err = parse_envelope(&serde_json::to_vec(&raw).unwrap()).unwrap_err();
        assert!(matches!(err, FormatError::Unsupported(_)));
    }

    #[test]
    fn rejects_missing_payload_block() {
        let mut raw = serde_json::from_slice::<Value>(&envelope_bytes("v")).unwrap();
        raw.as_object_mut().unwrap().remove("payload");
        let err = parse_envelope(&serde_json::to_vec(&raw).unwrap()).unwrap_err();
        assert!(matches!(err, FormatError::Parse(_)));
    }

    #[test]
    fn rejects_bad_base64_field() {
        let mut raw = serde_json::from_slice::<Value>(&envelope_bytes("v")).unwrap();
        raw["kdf"]["salt"] = json!("not@@base64!!");
        let err = parse_envelope(&serde_json::to_vec(&raw).unwrap()).unwrap_err();
        assert!(matches!(err, FormatError::Parse(_)));
    }

    #[test]
    fn rejects_empty_nonce() {
        let mut raw = serde_json::from_slice::<Value>(&envelope_bytes("v")).unwrap();
        raw["payload"]["nonce"] = json!("");
        let err = parse_envelope(&serde_json::to_vec(&raw).unwrap()).unwrap_err();
        assert!(matches!(err, FormatError::Parse(_)));
    }

    // ---- 明文 Vault 兼容解析 ----

    fn legacy_vault_json() -> Value {
        json!({
            "id": "vault-legacy",
            "schemaVersion": 1,
            "createdAt": "2026-09-07T03:00:00.000Z",
            "updatedAt": "2026-09-07T03:00:00.000Z",
            "items": [
                // 旧版条目：缺 groupId / tags / totp / passkeys，应被容忍。
                {
                    "id": "item-old",
                    "type": "secureNote",
                    "title": "旧便签",
                    "username": "",
                    "password": "",
                    "urls": [],
                    "notes": "legacy",
                    "favorite": false,
                    "createdAt": "2026-09-07T03:00:00.000Z",
                    "updatedAt": "2026-09-07T03:00:00.000Z",
                    "revision": 0,
                },
                {
                    "id": "item-login",
                    "groupId": "default",
                    "type": "login",
                    "title": "Example",
                    "username": "alice@example.com",
                    "password": "secret",
                    "urls": ["https://example.com"],
                    "notes": "note",
                    "tags": ["work"],
                    "totp": {
                        "secret": "JBSWY3DPEHPK3PXP",
                        "algorithm": "sha256",
                        "digits": 8,
                        "period": 60,
                        "issuer": "Example",
                        "account": "alice",
                    },
                    "passkeys": [
                        // snake_case 别名 + 缺省 signCount / transports。
                        {
                            "credential_id": "cid-1",
                            "rp_id": "example.com",
                            "user_handle": "handle-1",
                            "username": "alice@example.com",
                            "private_key_cose_or_pkcs8": "priv",
                            "public_key_cose": "pub",
                            "created_at": "2026-09-07T03:00:00.000Z",
                        }
                    ],
                    "favorite": true,
                    "createdAt": "2026-09-07T03:00:00.000Z",
                    "updatedAt": "2026-09-07T03:00:00.000Z",
                    "revision": 1,
                }
            ],
            "tombstones": [],
            "groupTombstones": [],
            "futureExt": {"beta": true},
        })
    }

    #[test]
    fn decodes_plaintext_vault_with_legacy_items_totp_and_passkey() {
        let bytes = serde_json::to_vec(&legacy_vault_json()).unwrap();
        let value = decode_plaintext(&bytes).unwrap();

        let obj = value.as_object().unwrap();
        assert_eq!(obj["id"], "vault-legacy");
        assert_eq!(obj["items"].as_array().unwrap().len(), 2);

        let login = &obj["items"].as_array().unwrap()[1];
        assert_eq!(login["totp"]["digits"], 8);
        assert_eq!(login["passkeys"].as_array().unwrap().len(), 1);
    }

    #[test]
    fn preserves_unknown_extension_fields() {
        let bytes = serde_json::to_vec(&legacy_vault_json()).unwrap();
        let value = decode_plaintext(&bytes).unwrap();
        // 未来扩展字段（如 Passkey 附加元数据）必须原样保留，不得被丢弃。
        assert_eq!(value["futureExt"]["beta"], json!(true));
    }

    #[test]
    fn rejects_plaintext_non_object() {
        let err = decode_plaintext(br#"["not", "object"]"#).unwrap_err();
        assert!(matches!(err, FormatError::Parse(_)));
    }

    #[test]
    fn rejects_missing_items() {
        let v = json!({"id": "v", "createdAt": "2026-09-07T03:00:00.000Z",
            "updatedAt": "2026-09-07T03:00:00.000Z", "tombstones": []});
        let err = decode_plaintext(&serde_json::to_vec(&v).unwrap()).unwrap_err();
        assert!(matches!(err, FormatError::Parse(_)));
    }

    #[test]
    fn rejects_invalid_totp_digits() {
        let mut v = legacy_vault_json();
        v["items"][1]["totp"]["digits"] = json!(7);
        let err = decode_plaintext(&serde_json::to_vec(&v).unwrap()).unwrap_err();
        assert!(matches!(err, FormatError::Parse(_)));
    }

    #[test]
    fn rejects_invalid_totp_period() {
        let mut v = legacy_vault_json();
        v["items"][1]["totp"]["period"] = json!(0);
        let err = decode_plaintext(&serde_json::to_vec(&v).unwrap()).unwrap_err();
        assert!(matches!(err, FormatError::Parse(_)));
    }

    #[test]
    fn rejects_unknown_totp_algorithm() {
        let mut v = legacy_vault_json();
        v["items"][1]["totp"]["algorithm"] = json!("md5");
        let err = decode_plaintext(&serde_json::to_vec(&v).unwrap()).unwrap_err();
        assert!(matches!(err, FormatError::Parse(_)));
    }

    #[test]
    fn rejects_passkey_missing_credential_id() {
        let mut v = legacy_vault_json();
        v["items"][1]["passkeys"][0] = json!({
            "rpId": "example.com", "userHandle": "h", "username": "u",
            "privateKeyCoseOrPkcs8": "p", "publicKeyCose": "q",
            "createdAt": "2026-09-07T03:00:00.000Z"
        });
        let err = decode_plaintext(&serde_json::to_vec(&v).unwrap()).unwrap_err();
        assert!(matches!(err, FormatError::Parse(_)));
    }

    #[test]
    fn rejects_unknown_item_type() {
        let mut v = legacy_vault_json();
        v["items"][0]["type"] = json!("card");
        let err = decode_plaintext(&serde_json::to_vec(&v).unwrap()).unwrap_err();
        assert!(matches!(err, FormatError::Parse(_)));
    }
}
