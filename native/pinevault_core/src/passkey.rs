//! Passkey / WebAuthn assertion generation for PineVault.
//!
//! 本模块只负责**凭证数据模型**与 **ES256 assertion 响应构造**；rpId / origin /
//! challenge 的一致性校验、clientDataJSON 的上层组装由调用方（handle / FFI 层）完成。
//!
//! # 条目 JSON 约定（向后兼容，对齐 Dart `PasskeyCredential`）
//!
//! 凭证材料存放在条目（item）的 `passkeys[]` 数组里（旧版也可能是条目下
//! 单数 `passkey` 对象）；字段同时接受 camelCase 与 snake_case 别名。私钥统一
//! 放在 `privateKeyCoseOrPkcs8` 字段：值是 COSE_Key CBOR 或 PKCS#8 / SEC1 DER 的
//! Base64（Base64URL 无填充或标准 Base64 均可）。解码后按首字节自动识别格式：
//! `0x30`（DER SEQUENCE）走 PKCS#8 / SEC1 导入，`0xA0..=0xBF`（CBOR map）走
//! COSE EC2 导入。旧契约字段 `privateKeyCose` / `privateKeyPkcs8` / `privateKey`
//! 仍兼容读取。
//!
//! ```json
//! {
//!   "credentialId":  "<base64url, 凭证 id>",
//!   "rpId":           "< relying party id，域名>",
//!   "userHandle":     "<base64url, 可缺省>",
//!   "username":       "<用户名，等价于 userName>",
//!   "privateKeyCoseOrPkcs8": "<base64url, COSE CBOR 或 PKCS#8/SEC1 DER>",
//!   "publicKeyCose":  "<base64url, COSE_Key 公钥>",
//!   "signCount":     0,
//!   "transports":     ["internal"]
//! }
//! ```
//!
//! # Assertion 构造流程
//!
//! 1. `authenticatorData = rpIdHash(SHA-256(rpId)) ‖ flags(UP|UV) ‖ signCount(BE u32) ‖ extensions`；
//! 2. 签名输入 = `authenticatorData ‖ clientDataHash`；
//! 3. 用 P-256 私钥做 ECDSA / SHA-256（ES256），签名归一化到低 S，按 WebAuthn
//!    规范输出 ASN.1 DER 编码；
//! 4. 响应包含 `credentialId` / `authenticatorData` / `signature` / `userHandle`。
//!
//! # 依赖（由外层 Cargo.toml 提供）
//!
//! `p256`、`ecdsa`（经 p256 重导出）、`sha2`、`ciborium`、`base64`、`serde`、`serde_json`。

use ciborium::value::{Integer, Value as CborValue};
use p256::ecdsa::{SigningKey, Signature};
use serde::Serialize;
use serde_json::Value;
use sha2::{Digest, Sha256};

use base64::engine::general_purpose::URL_SAFE_NO_PAD;
use base64::Engine as _;

/// User Presented 标志位（0x01）。
pub const FLAG_UP: u8 = 0x01;
/// User Verified 标志位（0x04）。
pub const FLAG_UV: u8 = 0x04;

/// COSE_Key 标签：kty（EC2）。
const COSE_KTY: i128 = 1;
/// COSE_Key 标签：alg（ES256 = -7）。
const COSE_ALG: i128 = 3;
/// COSE_Key 标签：crv（P-256 = 1）。
const COSE_CRV: i128 = -1;
/// COSE_Key 标签：x 坐标。
const COSE_X: i128 = -2;
/// COSE_Key 标签：y 坐标。
const COSE_Y: i128 = -3;
/// COSE_Key 标签：d 私钥标量。
const COSE_D: i128 = -4;

// ---------------------------------------------------------------------------
// Errors
// ---------------------------------------------------------------------------

/// Passkey 模块错误。
#[derive(Debug, thiserror::Error)]
pub enum PasskeyError {
    /// 凭证材料缺失或形态非法。
    #[error("credential: {0}")]
    Credential(String),
    /// ECDSA 签名失败。
    #[error("signing: {0}")]
    Signing(String),
    /// 密钥解析 / 导出失败。
    #[error("key: {0}")]
    Key(String),
    /// CBOR(COSE) 编解码失败。
    #[error("cbor: {0}")]
    Cbor(String),
    /// base64 解码失败。
    #[error("base64: {0}")]
    Base64(String),
    /// clientDataHash 形态非法（必须是 32 字节 SHA-256）。
    #[error("hash: {0}")]
    Hash(String),
    /// JSON 解析失败。
    #[error("parse: {0}")]
    Parse(String),
}

/// 模块级 Result 别名（错误类型默认为 [`PasskeyError`]）。
pub type Result<T, E = PasskeyError> = core::result::Result<T, E>;

// ---------------------------------------------------------------------------
// 私钥材料形态
// ---------------------------------------------------------------------------

/// 私钥在条目 JSON 中的原始存储形态（回写时尽量保持原样）。
#[derive(Debug, Clone)]
enum PrivateKeySource {
    /// COSE_Key CBOR（原始字节）。
    Cose(Vec<u8>),
    /// PKCS#8 DER（原始字节）。
    Pkcs8(Vec<u8>),
    /// RFC5915 SEC1 EC private key DER（旧契约 `privateKey` 字段）。
    Sec1(Vec<u8>),
}

// ---------------------------------------------------------------------------
// 凭证数据模型
// ---------------------------------------------------------------------------

/// 一条可用于生成 assertion 的 Passkey 凭证。
///
/// 非公开字段（私钥、公钥坐标）不序列化进条目 JSON；持久化形态见
/// [`PasskeyCredential::to_item_json`]。
#[derive(Debug, Clone)]
pub struct PasskeyCredential {
    /// 凭证 id（base64url-no-pad）。
    pub credential_id: String,
    /// Relying party id（域名，不含 scheme）。
    pub rp_id: String,
    /// 用户句柄（base64url-no-pad），可缺省。
    pub user_handle: String,
    /// 用户显示名。
    pub user_name: String,
    /// 签名计数器（随每次 assertion 递增；持久化由上层完成）。
    pub sign_count: u32,
    /// 可用传输方式，如 `internal` / `hybrid` / `usb` / `nfc`。
    pub transports: Vec<String>,
    /// 原始私钥材料形态（用于回写条目 JSON）。
    key_source: PrivateKeySource,
    /// P-256 签名密钥。
    signing_key: SigningKey,
    /// 公钥 x 坐标（32 字节）。
    public_x: Vec<u8>,
    /// 公钥 y 坐标（32 字节）。
    public_y: Vec<u8>,
}

impl PasskeyCredential {
    /// 签名密钥引用（仅供同模块 / 测试使用）。
    pub fn signing_key(&self) -> &SigningKey {
        &self.signing_key
    }

    /// 公钥 x 坐标（32 字节）。
    pub fn public_x(&self) -> &[u8] {
        &self.public_x
    }

    /// 公钥 y 坐标（32 字节）。
    pub fn public_y(&self) -> &[u8] {
        &self.public_y
    }

    /// 公钥的 COSE_Key（不含私钥 d）CBOR 字节。
    pub fn public_key_cose(&self) -> Vec<u8> {
        encode_cose_public(&self.public_x, &self.public_y)
    }

    /// 把凭证还原为条目 JSON 约定形态（私钥按原始形态回写）。
    pub fn to_item_json(&self) -> Value {
        let mut obj = serde_json::json!({
            "credentialId": self.credential_id,
            "rpId": self.rp_id,
            "userHandle": self.user_handle,
            "username": self.user_name,
            "signCount": self.sign_count,
            "transports": self.transports,
        });
        match &self.key_source {
            PrivateKeySource::Cose(bytes) => {
                obj["privateKeyCoseOrPkcs8"] = Value::String(b64u_encode(bytes));
            }
            PrivateKeySource::Pkcs8(bytes) => {
                obj["privateKeyCoseOrPkcs8"] = Value::String(b64u_encode(bytes));
            }
            PrivateKeySource::Sec1(bytes) => {
                obj["privateKey"] = Value::String(b64u_encode(bytes));
            }
        }
        obj
    }
}

/// 从条目 JSON 解析凭证。
///
/// `item` 可以是完整条目（凭证材料位于 `passkeys[]` 数组、旧版单数 `passkey`
/// 对象，或 `webauthn` / `credential` / `assertion` 嵌套对象内），也可以直接是
/// 凭证对象本身。`credential_id` 为 `Some` 时按 id 匹配数组内条目；否则取第一个。
pub fn credential_from_item(
    item: &Value,
    credential_id: Option<&str>,
) -> Result<PasskeyCredential, PasskeyError> {
    let root = nested_credential_object(item, credential_id);
    let obj = root
        .as_object()
        .ok_or_else(|| PasskeyError::Credential("凭证条目不是 JSON 对象".into()))?;

    let credential_id = match credential_id {
        Some(id) => id.to_owned(),
        None => get_str(obj, &["credentialId", "credential_id", "id"])?,
    };
    let rp_id = get_str(obj, &["rpId", "rp_id", "relyingPartyId"])?;
    let user_handle = get_str_or_default(obj, &["userHandle", "user_handle"], "");
    // Dart `PasskeyCredential` 字段名为 `username`；兼容旧契约 `userName` 别名。
    let user_name = get_str_or_default(obj, &["username", "userName", "user_name", "displayName"], "");
    let sign_count = get_u32_or_default(obj, &["signCount", "sign_count", "signatureCounter", "counter"], 0);
    let transports = get_transports(obj);

    // Dart 新契约：私钥统一放 `privateKeyCoseOrPkcs8`；旧契约字段仍兼容。
    let unified_b64 = get_str_opt(obj, &["privateKeyCoseOrPkcs8", "private_key_cose_or_pkcs8"]);
    let cose_b64 = get_str_opt(obj, &["privateKeyCose", "private_key_cose", "coseKey", "privateCose"]);
    let pkcs8_b64 = get_str_opt(obj, &["privateKeyPkcs8", "private_key_pkcs8", "pkcs8"]);
    let sec1_b64 = get_str_opt(obj, &["privateKey", "private_key_sec1", "sec1"]);

    let (signing_key, public_x, public_y, key_source) = match (unified_b64, cose_b64, pkcs8_b64, sec1_b64) {
        (Some(unified), _, _, _) => {
            let raw = b64_decode_flexible(&unified)?;
            let (sk, x, y) = import_private_key(&raw)?;
            let source = match raw.first() {
                Some(0x30) => PrivateKeySource::Pkcs8(raw),
                _ => PrivateKeySource::Cose(raw),
            };
            (sk, x, y, source)
        }
        (None, Some(cose), _, _) => {
            let bytes = b64u_decode(&cose)?;
            let (sk, x, y) = cose_to_key(&bytes)?;
            (sk, x, y, PrivateKeySource::Cose(bytes))
        }
        (None, None, Some(pkcs8), _) => {
            let der = b64u_decode(&pkcs8)?;
            let (sk, x, y) = pkcs8_to_key(&der)?;
            (sk, x, y, PrivateKeySource::Pkcs8(der))
        }
        (None, None, None, Some(sec1)) => {
            let der = b64u_decode(&sec1)?;
            let (sk, x, y) = sec1_to_key(&der)?;
            (sk, x, y, PrivateKeySource::Sec1(der))
        }
        (None, None, None, None) => {
            return Err(PasskeyError::Credential(
                "缺少私钥材料（privateKeyCoseOrPkcs8 / privateKeyCose / privateKeyPkcs8 / privateKey）".into(),
            ));
        }
    };

    Ok(PasskeyCredential {
        credential_id,
        rp_id,
        user_handle,
        user_name,
        sign_count,
        transports,
        key_source,
        signing_key,
        public_x,
        public_y,
    })
}

// ---------------------------------------------------------------------------
// clientDataJSON 解析（rpId / origin / challenge 校验由上层完成）
// ---------------------------------------------------------------------------

/// 解析后的 clientDataJSON 关键字段。
#[derive(Debug, Clone, Serialize)]
pub struct ClientData {
    /// 动作类型，如 `webauthn.get`。
    #[serde(rename = "type")]
    pub ty: String,
    /// 挑战（base64url，原始值，不在此校验）。
    pub challenge: String,
    /// 来源 origin（不在此与 rpId 做一致性校验）。
    pub origin: String,
    /// 是否跨源（可缺省）。
    #[serde(skip_serializing_if = "Option::is_none")]
    pub cross_origin: Option<bool>,
}

/// 解析 clientDataJSON 字符串，提取 type / challenge / origin。
///
/// 本函数只做结构解析；origin 与 rpId、challenge 的一致性校验由上层组装逻辑完成。
pub fn parse_client_data_json(json: &str) -> Result<ClientData, PasskeyError> {
    let value: Value =
        serde_json::from_str(json).map_err(|e| PasskeyError::Parse(e.to_string()))?;
    let obj = value
        .as_object()
        .ok_or_else(|| PasskeyError::Parse("clientDataJSON 不是 JSON 对象".into()))?;
    Ok(ClientData {
        ty: get_str(obj, &["type"])?,
        challenge: get_str(obj, &["challenge"])?,
        origin: get_str(obj, &["origin"])?,
        cross_origin: obj.get("crossOrigin").and_then(|v| v.as_bool()),
    })
}

/// 计算 clientDataJSON 的 SHA-256，返回 base64url-no-pad 编码。
pub fn client_data_hash(client_data_json: &str) -> String {
    b64u_encode(&Sha256::digest(client_data_json.as_bytes()))
}

// ---------------------------------------------------------------------------
// authenticatorData 与 assertion
// ---------------------------------------------------------------------------

/// 构造 authenticatorData：`rpIdHash ‖ flags ‖ signCount(BE u32) ‖ extensions`。
pub fn build_authenticator_data(rp_id: &str, sign_count: u32, extensions: &[u8]) -> Vec<u8> {
    let rp_id_hash = Sha256::digest(rp_id.as_bytes());
    let flags = FLAG_UP | FLAG_UV;
    let mut ad = Vec::with_capacity(32 + 1 + 4 + extensions.len());
    ad.extend_from_slice(&rp_id_hash);
    ad.push(flags);
    ad.extend_from_slice(&sign_count.to_be_bytes());
    ad.extend_from_slice(extensions);
    ad
}

/// WebAuthn assertion 响应。
#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct PasskeyAssertion {
    /// 凭证 id（base64url-no-pad）。
    pub credential_id: String,
    /// authenticatorData（base64url-no-pad）。
    pub authenticator_data: String,
    /// ECDSA P-256 签名，ASN.1 DER（base64url-no-pad）。
    pub signature: String,
    /// 用户句柄（base64url-no-pad），可缺省。
    pub user_handle: Option<String>,
    /// 参与签名的 clientDataHash（base64url-no-pad，兼容旧契约字段）。
    pub client_data_hash: String,
    /// 原始 clientDataJSON（仅在调用方提供时回填；可缺省）。
    #[serde(skip_serializing_if = "Option::is_none")]
    pub client_data_json: Option<String>,
}

/// 为凭证构造 ES256 assertion 响应。
///
/// `origin` 仅记录透传，**不在此**校验其与 rpId / challenge 的一致性（上层职责）。
/// `client_data_hash_b64` 为外部给定的 clientDataHash（base64url-no-pad，32 字节
/// SHA-256）；若调用方手上是 clientDataJSON 原文，先用 [`client_data_hash`] 换算。
pub fn build_assertion(
    credential: &PasskeyCredential,
    origin: &str,
    client_data_hash_b64: &str,
) -> Result<PasskeyAssertion, PasskeyError> {
    let _ = origin; // origin / rpId / challenge 校验由上层组装逻辑完成。

    let client_data_hash = b64u_decode(client_data_hash_b64)?;
    if client_data_hash.len() != 32 {
        return Err(PasskeyError::Hash(
            "client_data_hash 必须是 32 字节 SHA-256".into(),
        ));
    }

    let authenticator_data = build_authenticator_data(&credential.rp_id, credential.sign_count, &[]);

    let mut to_be_signed = Vec::with_capacity(authenticator_data.len() + client_data_hash.len());
    to_be_signed.extend_from_slice(&authenticator_data);
    to_be_signed.extend_from_slice(&client_data_hash);

    let digest = Sha256::digest(&to_be_signed);
    use p256::ecdsa::signature::hazmat::PrehashSigner;
    let signature: Signature = credential
        .signing_key
        .sign_prehash(&digest)
        .map_err(|e| PasskeyError::Signing(e.to_string()))?;
    // 归一化到低 S（避免签名延展性），随后按 WebAuthn 规范输出 DER。
    let signature = signature.normalize_s().unwrap_or(signature);
    let der = signature_to_der(&signature);

    Ok(PasskeyAssertion {
        credential_id: credential.credential_id.clone(),
        authenticator_data: b64u_encode(&authenticator_data),
        signature: b64u_encode(&der),
        user_handle: (!credential.user_handle.is_empty()).then(|| credential.user_handle.clone()),
        client_data_hash: b64u_encode(&client_data_hash),
        client_data_json: None,
    })
}

// ---------------------------------------------------------------------------
// 旧契约兼容别名 / 入口（CONTRACT §6）
// ---------------------------------------------------------------------------

/// 旧契约类型别名：[`PasskeyAssertion`]。
pub type Assertion = PasskeyAssertion;

/// 旧契约入口：从条目 JSON 直接生成 assertion。
///
/// 等价于先 [`credential_from_item`] 解析，再 [`build_assertion`] 签名。
pub fn sign_assertion(
    item: &Value,
    client_data_hash: &[u8],
    origin: &str,
) -> Result<Assertion, PasskeyError> {
    let credential = credential_from_item(item, None)?;
    let hash_b64 = b64u_encode(client_data_hash);
    build_assertion(&credential, origin, &hash_b64)
}

// ---------------------------------------------------------------------------
// 私钥解析 / 编码内部实现
// ---------------------------------------------------------------------------

/// COSE CBOR -> P-256 签名密钥 + 公钥坐标。
fn cose_to_key(bytes: &[u8]) -> Result<(SigningKey, Vec<u8>, Vec<u8>), PasskeyError> {
    let value: CborValue = ciborium::from_reader(bytes)
        .map_err(|e| PasskeyError::Cbor(e.to_string()))?;
    let map = match value {
        CborValue::Map(map) => map,
        _ => return Err(PasskeyError::Cbor("COSE 私钥不是 CBOR map".into())),
    };

    let d = cose_bytes(&map, COSE_D)
        .ok_or_else(|| PasskeyError::Cbor("COSE 私钥缺少 d(-4) 标量".into()))?;
    let signing = SigningKey::from_slice(&d).map_err(|e| PasskeyError::Key(e.to_string()))?;

    let x = cose_bytes(&map, COSE_X);
    let y = cose_bytes(&map, COSE_Y);
    let (x, y) = match (x, y) {
        (Some(x), Some(y)) => (x, y),
        _ => public_xy(&signing)?,
    };
    Ok((signing, x, y))
}

/// PKCS#8 DER -> P-256 签名密钥 + 公钥坐标。
fn pkcs8_to_key(der: &[u8]) -> Result<(SigningKey, Vec<u8>, Vec<u8>), PasskeyError> {
    use p256::pkcs8::DecodePrivateKey;
    let secret = p256::SecretKey::from_pkcs8_der(der).map_err(|e| PasskeyError::Key(e.to_string()))?;
    let scalar = secret.to_bytes();
    let signing = SigningKey::from_slice(&scalar).map_err(|e| PasskeyError::Key(e.to_string()))?;
    let (x, y) = public_xy(&signing)?;
    Ok((signing, x, y))
}

/// RFC5915 SEC1 DER -> P-256 签名密钥 + 公钥坐标（旧契约兼容）。
fn sec1_to_key(der: &[u8]) -> Result<(SigningKey, Vec<u8>, Vec<u8>), PasskeyError> {
    let secret = p256::SecretKey::from_sec1_der(der).map_err(|e| PasskeyError::Key(e.to_string()))?;
    let scalar = secret.to_bytes();
    let signing = SigningKey::from_slice(&scalar).map_err(|e| PasskeyError::Key(e.to_string()))?;
    let (x, y) = public_xy(&signing)?;
    Ok((signing, x, y))
}

/// 按解码后首字节自动识别私钥编码：
/// - `0x30`：DER SEQUENCE（PKCS#8 优先，失败回退 SEC1）；
/// - `0xA0..=0xBF`：CBOR map（COSE EC2 私钥）。
fn import_private_key(raw: &[u8]) -> Result<(SigningKey, Vec<u8>, Vec<u8>), PasskeyError> {
    match raw.first().copied() {
        Some(0x30) => match pkcs8_to_key(raw) {
            Ok(v) => Ok(v),
            Err(_) => sec1_to_key(raw),
        },
        Some(b) if (0xA0..=0xBF).contains(&b) => cose_to_key(raw),
        Some(_) => Err(PasskeyError::Key(
            "私钥材料首字节无法识别（应为 DER 0x30 或 CBOR map 0xA0–0xBF）".into(),
        )),
        None => Err(PasskeyError::Key("私钥材料为空".into())),
    }
}

/// 从签名密钥导出未压缩 SEC1 公钥并切出 x / y 坐标（各 32 字节）。
fn public_xy(signing: &SigningKey) -> Result<(Vec<u8>, Vec<u8>), PasskeyError> {
    let sec1 = signing.verifying_key().to_sec1_bytes();
    if sec1.len() != 65 || sec1[0] != 0x04 {
        return Err(PasskeyError::Key("无法导出 P-256 未压缩公钥坐标".into()));
    }
    Ok((sec1[1..33].to_vec(), sec1[33..65].to_vec()))
}

/// 编码 COSE 公钥（不含 d）。
fn encode_cose_public(x: &[u8], y: &[u8]) -> Vec<u8> {
    let map = vec![
        (cose_key(COSE_KTY), CborValue::Integer(2.into())), // kty = EC2
        (cose_key(COSE_ALG), cose_key(-7)),                 // alg = ES256
        (cose_key(COSE_CRV), cose_key(1)),                  // crv = P-256
        (cose_key(COSE_X), CborValue::Bytes(x.to_vec())),
        (cose_key(COSE_Y), CborValue::Bytes(y.to_vec())),
    ];
    let mut out = Vec::new();
    // COSE 公钥结构是固定合法的，序列化不会失败；忽略写错误。
    let _ = ciborium::into_writer(&CborValue::Map(map), &mut out);
    out
}

/// 编码 COSE 私钥（含 d）。仅自测构造凭证时使用。
#[cfg(test)]
fn encode_cose_private(
    signing: &SigningKey,
    x: &[u8],
    y: &[u8],
) -> Result<Vec<u8>, PasskeyError> {
    let d = signing.to_bytes();
    let map = vec![
        (cose_key(COSE_KTY), CborValue::Integer(2.into())),
        (cose_key(COSE_ALG), cose_key(-7)),
        (cose_key(COSE_CRV), cose_key(1)),
        (cose_key(COSE_X), CborValue::Bytes(x.to_vec())),
        (cose_key(COSE_Y), CborValue::Bytes(y.to_vec())),
        (cose_key(COSE_D), CborValue::Bytes(d.to_vec())),
    ];
    let mut out = Vec::new();
    ciborium::into_writer(&CborValue::Map(map), &mut out)
        .map_err(|e| PasskeyError::Cbor(e.to_string()))?;
    Ok(out)
}

/// 读取 COSE map 中某标签的字节值。
fn cose_bytes(map: &[(CborValue, CborValue)], label: i128) -> Option<Vec<u8>> {
    for (k, v) in map {
        if let (CborValue::Integer(i), CborValue::Bytes(b)) = (k, v) {
            if i128::from(*i) == label {
                return Some(b.clone());
            }
        }
    }
    None
}

/// i128 -> COSE Integer（COSE 标签均落在 i64 范围内）。
fn cose_int(n: i128) -> Integer {
    Integer::try_from(n).unwrap_or(Integer::from(0u8))
}

/// i128 -> COSE map 键值（`CborValue::Integer`）。
fn cose_key(n: i128) -> CborValue {
    CborValue::Integer(cose_int(n))
}

// ---------------------------------------------------------------------------
// DER 编码（ECDSA 签名，ASN.1 SEQUENCE { INTEGER r, INTEGER s }）
// ---------------------------------------------------------------------------

/// ECDSA 签名转 ASN.1 DER（WebAuthn 规范要求的编码形态）。
fn signature_to_der(sig: &Signature) -> Vec<u8> {
    let (r, s) = sig.split_bytes();
    let r_der = der_integer(&r);
    let s_der = der_integer(&s);
    let mut content = Vec::with_capacity(r_der.len() + s_der.len());
    content.extend_from_slice(&r_der);
    content.extend_from_slice(&s_der);
    der_tlv(0x30, &content)
}

/// 编码一个 DER INTEGER（去除前导零，最高位为 1 时补前导 0x00）。
fn der_integer(raw: &[u8]) -> Vec<u8> {
    let mut start = 0;
    while start < raw.len() - 1 && raw[start] == 0 {
        start += 1;
    }
    let body = &raw[start..];
    let mut bytes = Vec::with_capacity(body.len() + 1);
    if body[0] & 0x80 != 0 {
        bytes.push(0x00);
    }
    bytes.extend_from_slice(body);
    der_tlv(0x02, &bytes)
}

/// 编码 DER TLV（tag ‖ length ‖ value）。
fn der_tlv(tag: u8, content: &[u8]) -> Vec<u8> {
    let mut out = Vec::with_capacity(2 + content.len());
    out.push(tag);
    let len = content.len();
    if len < 0x80 {
        out.push(len as u8);
    } else {
        let be = len.to_be_bytes();
        let leading = be.iter().position(|b| *b != 0).unwrap_or(be.len() - 1);
        let significant = &be[leading..];
        out.push(0x80 | significant.len() as u8);
        out.extend_from_slice(significant);
    }
    out.extend_from_slice(content);
    out
}

// ---------------------------------------------------------------------------
// credentialId 编码归一化匹配
// ---------------------------------------------------------------------------

/// 凭证 id 允许的最大字符长度（防异常输入；WebAuthn credential id 通常 16–64 字节）。
const CREDENTIAL_ID_MAX_CHARS: usize = 256;

/// 若字符串是合法 hex（偶数长度且 ≥ 8、全 hex 字符，大小写不限），解码为原始字节。
fn decode_hex_if_valid(s: &str) -> Option<Vec<u8>> {
    let bytes = s.as_bytes();
    if bytes.len() < 8 || bytes.len() % 2 != 0 {
        return None;
    }
    if !bytes.iter().all(|b| b.is_ascii_hexdigit()) {
        return None;
    }
    let mut out = Vec::with_capacity(bytes.len() / 2);
    for chunk in bytes.chunks(2) {
        let hi = (chunk[0] as char).to_digit(16)?;
        let lo = (chunk[1] as char).to_digit(16)?;
        out.push((hi * 16 + lo) as u8);
    }
    Some(out)
}

/// 把单个凭证 id 字符串解析成候选原始字节序列：先试标准 / URL-safe Base64
/// （带或不带 `=` 填充），再以合法 hex 兜底。返回空 Vec 表示无法解码。
fn credential_id_candidates(s: &str) -> Vec<Vec<u8>> {
    use base64::engine::general_purpose::{STANDARD, STANDARD_NO_PAD, URL_SAFE};
    let trimmed = s.trim();
    let stripped = trimmed.trim_end_matches('=');
    let mut out: Vec<Vec<u8>> = Vec::new();

    for engine in [&URL_SAFE_NO_PAD, &STANDARD_NO_PAD] {
        if let Ok(v) = engine.decode(stripped) {
            if !v.is_empty() && !out.contains(&v) {
                out.push(v);
            }
        }
    }
    for engine in [&STANDARD, &URL_SAFE] {
        if let Ok(v) = engine.decode(trimmed) {
            if !v.is_empty() && !out.contains(&v) {
                out.push(v);
            }
        }
    }
    if let Some(hex) = decode_hex_if_valid(trimmed) {
        if !out.contains(&hex) {
            out.push(hex);
        }
    }
    out
}

/// 判断存储的凭证 id 与传入的凭证 id 是否指向同一凭证。
///
/// 主路径为字符串精确相等（零解码开销）；不相等时再把两侧分别按 Base64
/// （标准 / URL-safe，带或不带填充）与合法 hex 解码为原始字节，任一对候选
/// 字节完全相等即判匹配。
///
/// **仅做编码表示归一化**：rpId / RP hash 等安全校验不在此放松；签名始终用
/// 匹配条目的真实私钥生成，不会跨凭证伪造。
pub fn credential_id_matches(stored: &str, input: &str) -> bool {
    let stored = stored.trim();
    let input = input.trim();
    if stored.is_empty()
        || input.is_empty()
        || stored.chars().count() > CREDENTIAL_ID_MAX_CHARS
        || input.chars().count() > CREDENTIAL_ID_MAX_CHARS
    {
        return false;
    }
    if stored == input {
        return true;
    }
    let stored_candidates = credential_id_candidates(stored);
    if stored_candidates.is_empty() {
        return false;
    }
    let input_candidates = credential_id_candidates(input);
    input_candidates
        .iter()
        .any(|b| stored_candidates.iter().any(|c| c == b))
}

// ---------------------------------------------------------------------------
// JSON 字段查找辅助
// ---------------------------------------------------------------------------

/// 解析凭证材料所在的 JSON 子对象。
///
/// 支持三种布局：
/// - 新契约：条目对象下的 `passkeys[]` 数组，按 `credential_id` 匹配，缺省取第一个；
/// - 旧契约：条目下单数 `passkey` / `webauthn` / `credential` / `assertion` 对象；
/// - 直接传入凭证对象本身。
fn nested_credential_object<'a>(item: &'a Value, credential_id: Option<&str>) -> &'a Value {
    let Some(obj) = item.as_object() else { return item };

    if let Some(keys) = obj.get("passkeys").and_then(Value::as_array) {
        let matched = match credential_id {
            Some(wanted) => keys.iter().find(|k| {
                k.as_object()
                    .and_then(|m| field_str(m, &["credentialId", "credential_id", "id"]))
                    .map(|stored| credential_id_matches(stored, wanted))
                    .unwrap_or(false)
            }),
            None => None,
        };
        if let Some(matched) = matched {
            return matched;
        }
        if let Some(first) = keys.first() {
            return first;
        }
    }

    for key in ["passkey", "webauthn", "credential", "assertion"] {
        if let Some(nested) = obj.get(key) {
            if nested.is_object() {
                return nested;
            }
        }
    }
    item
}

fn field_str<'a>(obj: &'a serde_json::Map<String, Value>, keys: &[&str]) -> Option<&'a str> {
    for k in keys {
        if let Some(v) = obj.get(*k).and_then(Value::as_str) {
            return Some(v);
        }
    }
    None
}

fn get_str(obj: &serde_json::Map<String, Value>, keys: &[&str]) -> Result<String, PasskeyError> {
    for k in keys {
        if let Some(v) = obj.get(*k).and_then(Value::as_str) {
            return Ok(v.to_owned());
        }
    }
    Err(PasskeyError::Credential(format!("缺少字段 `{}`", keys[0])))
}

fn get_str_opt(obj: &serde_json::Map<String, Value>, keys: &[&str]) -> Option<String> {
    for k in keys {
        if let Some(v) = obj.get(*k).and_then(Value::as_str) {
            return Some(v.to_owned());
        }
    }
    None
}

fn get_str_or_default(
    obj: &serde_json::Map<String, Value>,
    keys: &[&str],
    default: &str,
) -> String {
    get_str_opt(obj, keys).unwrap_or_else(|| default.to_owned())
}

fn get_u32_or_default(
    obj: &serde_json::Map<String, Value>,
    keys: &[&str],
    default: u32,
) -> u32 {
    for k in keys {
        if let Some(v) = obj.get(*k) {
            if let Some(n) = v.as_u64() {
                return n as u32;
            }
            if let Some(s) = v.as_str() {
                if let Ok(n) = s.parse::<u32>() {
                    return n;
                }
            }
        }
    }
    default
}

fn get_transports(obj: &serde_json::Map<String, Value>) -> Vec<String> {
    for key in ["transports", "transport"] {
        let Some(v) = obj.get(key) else { continue };
        if let Some(arr) = v.as_array() {
            return arr
                .iter()
                .filter_map(|x| x.as_str().map(str::to_owned))
                .collect();
        }
        if let Some(s) = v.as_str() {
            return s
                .split(',')
                .map(str::trim)
                .filter(|x| !x.is_empty())
                .map(str::to_owned)
                .collect();
        }
    }
    vec!["internal".to_owned()]
}

// ---------------------------------------------------------------------------
// base64url（URL_SAFE_NO_PAD）
// ---------------------------------------------------------------------------

fn b64u_encode(data: &[u8]) -> String {
    URL_SAFE_NO_PAD.encode(data)
}

fn b64u_decode(s: &str) -> Result<Vec<u8>, PasskeyError> {
    let trimmed = s.trim().trim_end_matches('=');
    URL_SAFE_NO_PAD
        .decode(trimmed)
        .map_err(|e| PasskeyError::Base64(e.to_string()))
}

/// 同时接受标准 Base64（`+` `/` `=` 填充）与 Base64URL（`-` `_`，可无填充）。
fn b64_decode_flexible(s: &str) -> Result<Vec<u8>, PasskeyError> {
    use base64::engine::general_purpose::{STANDARD, STANDARD_NO_PAD, URL_SAFE};
    let trimmed = s.trim();
    let stripped = trimmed.trim_end_matches('=');
    for engine in [&URL_SAFE_NO_PAD, &STANDARD_NO_PAD] {
        if let Ok(v) = engine.decode(stripped) {
            return Ok(v);
        }
    }
    for engine in [&STANDARD, &URL_SAFE] {
        if let Ok(v) = engine.decode(trimmed) {
            return Ok(v);
        }
    }
    Err(PasskeyError::Base64(
        "无法解析 Base64（标准 / URL-safe 均失败）".into(),
    ))
}

// ---------------------------------------------------------------------------
// 自测
// ---------------------------------------------------------------------------

#[cfg(test)]
mod tests {
    use super::*;
    use base64::engine::general_purpose::STANDARD;

    /// 由固定摘要派生确定性 P-256 签名密钥（测试向量，不引入 rand 依赖）。
    fn test_signing_key(label: &str) -> SigningKey {
        let seed = Sha256::digest(label.as_bytes());
        SigningKey::from_slice(&seed).expect("测试私钥标钥合法")
    }

    fn make_credential(signing: &SigningKey) -> PasskeyCredential {
        let (x, y) = public_xy(signing).expect("导出公钥坐标");
        let cose = encode_cose_private(signing, &x, &y).expect("编码 COSE 私钥");
        PasskeyCredential {
            credential_id: "cred-0001".to_owned(),
            rp_id: "example.com".to_owned(),
            user_handle: b64u_encode(b"user-handle-1"),
            user_name: "alice".to_owned(),
            sign_count: 7,
            transports: vec!["internal".to_owned()],
            key_source: PrivateKeySource::Cose(cose),
            signing_key: signing.clone(),
            public_x: x,
            public_y: y,
        }
    }

    /// 从 DER 签名解出 r‖s（各 32 字节），用于回构 `Signature` 验签。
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
        let value = &bytes[header..header + len];
        (value, &bytes[header + len..])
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
        // DER INTEGER 可能因最高位为 1 而补了前导 0x00；截回末 32 字节标量。
        let start = raw.len().saturating_sub(32);
        out.copy_from_slice(&raw[start..]);
        out
    }

    #[test]
    fn cose_round_trip_and_signature_verifies() {
        let signing = test_signing_key("pinevault-passkey-test-seed");
        let cred = make_credential(&signing);

        // 序列化为条目 JSON，再回解析（COSE 路径）。
        let item_json = cred.to_item_json();
        let parsed = credential_from_item(&item_json, None).expect("回解析凭证");
        assert_eq!(parsed.credential_id, "cred-0001");
        assert_eq!(parsed.rp_id, "example.com");
        assert_eq!(parsed.user_handle, cred.user_handle);
        assert_eq!(parsed.user_name, "alice");
        assert_eq!(parsed.sign_count, 7);
        assert_eq!(parsed.transports, vec!["internal".to_owned()]);

        // 模拟上层组装的 clientDataJSON 与其 hash。
        let client_data_json =
            r#"{"type":"webauthn.get","challenge":"challenge-xyz","origin":"https://example.com"}"#;
        let hash_b64 = client_data_hash(client_data_json);

        let assertion = build_assertion(&parsed, "https://example.com", &hash_b64)
            .expect("构造 assertion");

        // authenticatorData 结构校验。
        let ad = b64u_decode(&assertion.authenticator_data).expect("解码 authenticatorData");
        assert_eq!(ad.len(), 32 + 1 + 4, "rpIdHash ‖ flags ‖ signCount");
        let rp_id_hash = Sha256::digest(b"example.com");
        assert!(ad[0..32] == rp_id_hash[..]);
        assert_eq!(ad[32], FLAG_UP | FLAG_UV, "flags = UP|UV");
        assert_eq!(&ad[33..37], &7u32.to_be_bytes(), "signCount 大端");

        // 响应字段。
        assert_eq!(assertion.credential_id, "cred-0001");
        assert_eq!(assertion.user_handle, Some(cred.user_handle.clone()));
        assert_eq!(assertion.client_data_hash, hash_b64);

        // 用公钥验签：签名输入 = authenticatorData ‖ clientDataHash。
        let client_data_hash = b64u_decode(&hash_b64).expect("解码 hash");
        let mut to_be_signed = ad.clone();
        to_be_signed.extend_from_slice(&client_data_hash);
        let digest = Sha256::digest(&to_be_signed);

        use p256::ecdsa::signature::hazmat::PrehashVerifier;
        let verifying = signing.verifying_key();
        let der = b64u_decode(&assertion.signature).expect("解码 DER 签名");
        let fixed = der_to_fixed(&der);
        let sig = Signature::from_slice(&fixed).expect("回构 ECDSA 签名");
        verifying
            .verify_prehash(&digest, &sig)
            .expect("公钥验签通过");
    }

    #[test]
    fn pkcs8_stored_credential_parses_and_signs() {
        use p256::pkcs8::EncodePrivateKey;
        let signing = test_signing_key("pinevault-passkey-pkcs8-seed");
        let secret = p256::SecretKey::from_slice(&signing.to_bytes())
            .expect("由标量构造 SecretKey");
        let pkcs8_der = secret
            .to_pkcs8_der()
            .expect("导出 PKCS#8 DER")
            .as_bytes()
            .to_vec();

        // 旧契约风格：条目内嵌套 `passkey` 对象，私钥走 PKCS#8。
        let item = serde_json::json!({
            "id": "item-9",
            "type": "login",
            "passkey": {
                "credentialId": "cred-pkcs8",
                "rpId": "auth.example.org",
                "userHandle": b64u_encode(b"u-2"),
                "userName": "bob",
                "privateKeyPkcs8": b64u_encode(&pkcs8_der),
                "signCount": 3,
                "transports": ["hybrid", "internal"]
            }
        });

        let cred = credential_from_item(&item, None).expect("解析 PKCS#8 凭证");
        assert_eq!(cred.credential_id, "cred-pkcs8");
        assert_eq!(cred.rp_id, "auth.example.org");
        assert_eq!(cred.sign_count, 3);
        assert_eq!(
            cred.transports,
            vec!["hybrid".to_owned(), "internal".to_owned()]
        );

        let hash_b64 = client_data_hash(
            r#"{"type":"webauthn.get","challenge":"c2","origin":"https://auth.example.org"}"#,
        );
        let assertion = build_assertion(&cred, "https://auth.example.org", &hash_b64)
            .expect("构造 PKCS#8 assertion");

        let ad = b64u_decode(&assertion.authenticator_data).unwrap();
        let client_data_hash = b64u_decode(&hash_b64).unwrap();
        let mut to_be_signed = ad.clone();
        to_be_signed.extend_from_slice(&client_data_hash);
        let digest = Sha256::digest(&to_be_signed);

        use p256::ecdsa::signature::hazmat::PrehashVerifier;
        let verifying = signing.verifying_key();
        let der = b64u_decode(&assertion.signature).unwrap();
        let sig = Signature::from_slice(&der_to_fixed(&der)).unwrap();
        verifying.verify_prehash(&digest, &sig).expect("PKCS#8 凭证验签通过");
    }

    #[test]
    fn sec1_legacy_private_key_is_accepted() {
        let signing = test_signing_key("pinevault-passkey-sec1-seed");
        let secret = p256::SecretKey::from_slice(&signing.to_bytes())
            .expect("由标量构造 SecretKey");
        let sec1_der = secret.to_sec1_der().expect("导出 SEC1 DER").to_vec();

        let item = serde_json::json!({
            "credentialId": "cred-sec1",
            "rpId": "example.com",
            "privateKey": b64u_encode(&sec1_der)
        });
        let cred = credential_from_item(&item, Some("cred-sec1")).expect("解析 SEC1 凭证");
        assert_eq!(cred.rp_id, "example.com");

        let hash_b64 = client_data_hash(r#"{"type":"webauthn.get","challenge":"c3","origin":"https://example.com"}"#);
        let assertion = build_assertion(&cred, "https://example.com", &hash_b64).expect("assertion");
        assert!(!assertion.signature.is_empty());
    }

    #[test]
    fn client_data_json_parse_extracts_fields() {
        let cdp = parse_client_data_json(
            r#"{"type":"webauthn.get","challenge":"abc","origin":"https://example.com","crossOrigin":false}"#,
        )
        .expect("解析 clientDataJSON");
        assert_eq!(cdp.ty, "webauthn.get");
        assert_eq!(cdp.challenge, "abc");
        assert_eq!(cdp.origin, "https://example.com");
        assert_eq!(cdp.cross_origin, Some(false));
    }

    #[test]
    fn missing_private_key_reports_error() {
        let item = serde_json::json!({
            "credentialId": "cred-x",
            "rpId": "example.com"
        });
        let err = credential_from_item(&item, None).expect_err("应缺少私钥");
        assert!(matches!(err, PasskeyError::Credential(_)));
    }

    #[test]
    fn non_32_byte_hash_rejected() {
        let signing = test_signing_key("pinevault-passkey-badhash");
        let cred = make_credential(&signing);
        let err = build_assertion(&cred, "https://example.com", "YWJjZA")
            .expect_err("短 hash 应被拒绝");
        assert!(matches!(err, PasskeyError::Hash(_)));
    }

    #[test]
    fn pkcs8_in_unified_field_inside_passkeys_array_parses_and_signs() {
        use p256::pkcs8::EncodePrivateKey;
        let signing = test_signing_key("pinevault-passkey-unified-pkcs8");
        let secret = p256::SecretKey::from_slice(&signing.to_bytes())
            .expect("由标量构造 SecretKey");
        let pkcs8_der = secret
            .to_pkcs8_der()
            .expect("导出 PKCS#8 DER")
            .as_bytes()
            .to_vec();

        // 模拟 Dart 新模型：条目下 `passkeys[]` 数组，私钥放 `privateKeyCoseOrPkcs8`。
        let item = serde_json::json!({
            "id": "item-pkcs8",
            "type": "login",
            "passkeys": [
                {
                    "credentialId": "cred-unified-pkcs8",
                    "rpId": "auth.example.org",
                    "userHandle": b64u_encode(b"u-2"),
                    "username": "bob@example.org",
                    "privateKeyCoseOrPkcs8": b64u_encode(&pkcs8_der),
                    "publicKeyCose": "pub",
                    "signCount": 3,
                    "transports": ["hybrid", "internal"]
                }
            ]
        });

        let cred = credential_from_item(&item, Some("cred-unified-pkcs8"))
            .expect("解析 unified PKCS#8 凭证");
        assert_eq!(cred.credential_id, "cred-unified-pkcs8");
        assert_eq!(cred.rp_id, "auth.example.org");
        assert_eq!(cred.user_name, "bob@example.org");
        assert_eq!(cred.sign_count, 3);
        assert_eq!(
            cred.transports,
            vec!["hybrid".to_owned(), "internal".to_owned()]
        );

        let hash_b64 = client_data_hash(
            r#"{"type":"webauthn.get","challenge":"c2","origin":"https://auth.example.org"}"#,
        );
        let assertion = build_assertion(&cred, "https://auth.example.org", &hash_b64)
            .expect("构造 PKCS#8 assertion");

        let ad = b64u_decode(&assertion.authenticator_data).unwrap();
        let client_data_hash = b64u_decode(&hash_b64).unwrap();
        let mut to_be_signed = ad.clone();
        to_be_signed.extend_from_slice(&client_data_hash);
        let digest = Sha256::digest(&to_be_signed);

        use p256::ecdsa::signature::hazmat::PrehashVerifier;
        let verifying = signing.verifying_key();
        let der = b64u_decode(&assertion.signature).unwrap();
        let sig = Signature::from_slice(&der_to_fixed(&der)).unwrap();
        verifying.verify_prehash(&digest, &sig).expect("PKCS#8 凭证验签通过");
    }

    #[test]
    fn cose_in_unified_field_standard_base64_and_username_alias() {
        let signing = test_signing_key("pinevault-passkey-unified-cose");
        let (x, y) = public_xy(&signing).expect("导出公钥坐标");
        let cose = encode_cose_private(&signing, &x, &y).expect("编码 COSE 私钥");

        // 标准 Base64（带填充）编码 COSE CBOR；`userName` 作为 `username` 别名。
        let cose_b64_std = STANDARD.encode(&cose);
        let item = serde_json::json!({
            "credentialId": "cred-unified-cose",
            "rpId": "example.com",
            "userHandle": b64u_encode(b"u-cose"),
            "userName": "carol",
            "privateKeyCoseOrPkcs8": cose_b64_std,
            "publicKeyCose": "pub",
            "signCount": 1,
        });

        let cred = credential_from_item(&item, None).expect("解析 unified COSE 凭证");
        assert_eq!(cred.rp_id, "example.com");
        assert_eq!(cred.user_name, "carol");

        let hash_b64 = client_data_hash(
            r#"{"type":"webauthn.get","challenge":"c3","origin":"https://example.com"}"#,
        );
        let assertion = build_assertion(&cred, "https://example.com", &hash_b64)
            .expect("构造 COSE assertion");
        assert!(!assertion.signature.is_empty());

        let ad = b64u_decode(&assertion.authenticator_data).unwrap();
        let client_data_hash = b64u_decode(&hash_b64).unwrap();
        let mut to_be_signed = ad.clone();
        to_be_signed.extend_from_slice(&client_data_hash);
        let digest = Sha256::digest(&to_be_signed);

        use p256::ecdsa::signature::hazmat::PrehashVerifier;
        let verifying = signing.verifying_key();
        let der = b64u_decode(&assertion.signature).unwrap();
        let sig = Signature::from_slice(&der_to_fixed(&der)).unwrap();
        verifying.verify_prehash(&digest, &sig).expect("COSE 凭证验签通过");
    }

    #[test]
    fn unified_field_legacy_singular_passkey_object_still_accepted() {
        let signing = test_signing_key("pinevault-passkey-legacy-singular");
        let secret = p256::SecretKey::from_slice(&signing.to_bytes()).unwrap();
        let sec1_der = secret.to_sec1_der().expect("导出 SEC1 DER").to_vec();

        // 旧契约：条目下单数 `passkey` 对象，私钥走旧 `privateKey` 字段。
        let item = serde_json::json!({
            "credentialId": "cred-legacy-singular",
            "rpId": "example.com",
            "privateKey": b64u_encode(&sec1_der)
        });
        let cred = credential_from_item(&item, Some("cred-legacy-singular"))
            .expect("解析旧版单数对象凭证");
        assert_eq!(cred.rp_id, "example.com");

        let hash_b64 = client_data_hash(
            r#"{"type":"webauthn.get","challenge":"c4","origin":"https://example.com"}"#,
        );
        let assertion = build_assertion(&cred, "https://example.com", &hash_b64)
            .expect("assertion");
        assert!(!assertion.signature.is_empty());
    }
}
