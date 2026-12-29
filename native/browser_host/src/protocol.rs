//! Native Host <-> 主 App 本地 IPC 协议层。
//!
//! 线格式与 Dart 侧 `lib/domain/services/ipc_protocol.dart` 的 `IpcFrameCodec`
//! 完全对齐：
//!
//! ```text
//! +------------------+---------------------------+
//! | 4 字节小端 u32   | UTF-8 JSON 负载（无 BOM） |
//! | payloadLength    | payload                   |
//! +------------------+---------------------------+
//! ```
//!
//! 单帧 JSON 负载上限 1 MiB（长度头不计入）。
//!
//! 认证与 Dart `LocalIpcService` 一致：
//! - 本机共享 token：受限权限文件，HMAC 密钥取其 UTF-8 字节；
//! - 握手：`hello` 换取一次性 challenge；
//! - 业务请求携带 `challenge` + `nonce` + `hmac`；
//! - HMAC-SHA256，规范化报文：`id\ntype\nchallenge\nnonce\nbodyJson`，
//!   输出小写 hex；`bodyJson` 为 body 对象的紧凑 JSON 序列化。

use std::collections::hash_map::DefaultHasher;
use std::hash::Hasher;
use std::io::{self, Read};
use std::path::PathBuf;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{SystemTime, UNIX_EPOCH};

use hmac::{Hmac, Mac};
use serde_json::{json, Value};
use sha2::Sha256;

/// 单帧 JSON 负载最大字节数，1 MiB（与 Dart `ipcMaxFrameBytes` 对齐）。
pub const MAX_FRAME_BYTES: usize = 1 << 20;
/// 长度头字节数：4 字节小端 u32（与 Dart `ipcHeaderBytes` 对齐）。
pub const HEADER_BYTES: usize = 4;

/// 与 Dart `IpcErrorCode` 对齐的协议错误码。
///
/// 宿主自身只产出帧 / 协议类错误码；`locked` / `notFound` / `saveFailed` 等
/// 业务错误码由主 App 响应透传，这里保留词汇表以便映射与测试对齐。
#[allow(dead_code)]
pub mod error_code {
    pub const BAD_FRAME: &str = "badFrame";
    pub const MALFORMED_JSON: &str = "malformedJson";
    pub const UNKNOWN_TYPE: &str = "unknownType";
    pub const BAD_REQUEST: &str = "badRequest";
    pub const UNAUTHORIZED: &str = "unauthorized";
    pub const CHALLENGE_INVALID: &str = "challengeInvalid";
    pub const LOCKED: &str = "locked";
    pub const NOT_FOUND: &str = "notFound";
    pub const SAVE_FAILED: &str = "saveFailed";
    pub const FRAME_TOO_LARGE: &str = "frameTooLarge";
    pub const INTERNAL_ERROR: &str = "internalError";
}

/// 传输层抽象：输入输出均为完整 `4 字节 LE + JSON` 帧。
///
/// 与 `transport.rs` 中 `BridgeTransport` 为同一契约；`main.rs` 负责把
/// `Box<dyn BridgeTransport>` 适配为该 trait。
pub trait TransportLike {
    /// 把一整帧发给主 App，返回主 App 回写的一整帧。
    fn exchange(&mut self, framed_request: &[u8]) -> io::Result<Vec<u8>>;
}

impl<M: TransportLike + ?Sized> TransportLike for &mut M {
    fn exchange(&mut self, framed_request: &[u8]) -> io::Result<Vec<u8>> {
        (**self).exchange(framed_request)
    }
}

// ---------------------------------------------------------------------------
// 帧编解码
// ---------------------------------------------------------------------------

/// 帧解码 / 解析错误。
#[derive(Debug)]
pub enum FrameError {
    /// 头部或 body 半包（读取中途 EOF）。
    Truncated,
    /// 声明负载长度超过 1 MiB（不分配超大缓冲）。
    FrameTooLarge(u32),
    /// body 不是合法 UTF-8。
    MalformedUtf8,
    /// body 不是合法 JSON。
    MalformedJson,
    /// JSON 顶层不是对象。
    NotAnObject,
    Io(io::Error),
}

impl FrameError {
    /// 映射到 Dart `IpcErrorCode` 错误码。
    pub fn code(&self) -> &'static str {
        match self {
            FrameError::Truncated => error_code::BAD_FRAME,
            FrameError::FrameTooLarge(_) => error_code::FRAME_TOO_LARGE,
            FrameError::MalformedUtf8 | FrameError::MalformedJson | FrameError::NotAnObject => {
                error_code::MALFORMED_JSON
            }
            FrameError::Io(_) => error_code::INTERNAL_ERROR,
        }
    }
}

impl std::fmt::Display for FrameError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            FrameError::Truncated => write!(f, "truncated frame"),
            FrameError::FrameTooLarge(len) => {
                write!(f, "frame body {len} bytes exceeds {} cap", MAX_FRAME_BYTES)
            }
            FrameError::MalformedUtf8 => write!(f, "body is not valid UTF-8"),
            FrameError::MalformedJson => write!(f, "body is not valid JSON"),
            FrameError::NotAnObject => write!(f, "JSON top level is not an object"),
            FrameError::Io(e) => write!(f, "io error: {e}"),
        }
    }
}

impl From<io::Error> for FrameError {
    fn from(err: io::Error) -> Self {
        match err.kind() {
            io::ErrorKind::UnexpectedEof => FrameError::Truncated,
            _ => FrameError::Io(err),
        }
    }
}

/// 将 JSON 负载编码为完整帧（4 字节小端长度头 + UTF-8 JSON）。
///
/// 负载超过 [`MAX_FRAME_BYTES`] 时返回 `FrameTooLarge`。
pub fn encode_frame(payload: &[u8]) -> Result<Vec<u8>, FrameError> {
    if payload.len() > MAX_FRAME_BYTES {
        return Err(FrameError::FrameTooLarge(payload.len() as u32));
    }
    let mut frame = Vec::with_capacity(HEADER_BYTES + payload.len());
    frame.extend_from_slice(&(payload.len() as u32).to_le_bytes());
    frame.extend_from_slice(payload);
    Ok(frame)
}

/// 从读取器解码一整帧；EOF（0 字节）返回 `Ok(None)`，半包返回 `Truncated`。
pub fn decode_frame<R: Read>(reader: &mut R) -> Result<Option<Vec<u8>>, FrameError> {
    let mut first = [0u8; 1];
    match reader.read(&mut first) {
        Ok(0) => return Ok(None),
        Ok(_) => {}
        Err(err) => return Err(FrameError::Io(err)),
    }
    let mut header = [first[0], 0, 0, 0];
    match reader.read_exact(&mut header[1..]) {
        Ok(()) => {}
        Err(err) if err.kind() == io::ErrorKind::UnexpectedEof => {
            return Err(FrameError::Truncated);
        }
        Err(err) => return Err(FrameError::Io(err)),
    }

    let payload_len = u32::from_le_bytes(header);
    if payload_len as usize > MAX_FRAME_BYTES {
        return Err(FrameError::FrameTooLarge(payload_len));
    }

    let mut body = vec![0u8; payload_len as usize];
    match reader.read_exact(&mut body) {
        Ok(()) => {}
        Err(err) if err.kind() == io::ErrorKind::UnexpectedEof => {
            return Err(FrameError::Truncated);
        }
        Err(err) => return Err(FrameError::Io(err)),
    }

    if std::str::from_utf8(&body).is_err() {
        return Err(FrameError::MalformedUtf8);
    }
    match serde_json::from_slice::<Value>(&body) {
        Ok(Value::Object(_)) => Ok(Some(body)),
        Ok(_) => Err(FrameError::NotAnObject),
        Err(_) => Err(FrameError::MalformedJson),
    }
}

// ---------------------------------------------------------------------------
// 认证：HMAC-SHA256（与 Dart `IpcAuth` 对齐）
// ---------------------------------------------------------------------------

type HmacSha256 = Hmac<Sha256>;

/// 以 token 为密钥对规范化报文计算 HMAC-SHA256，返回小写 hex。
pub fn hmac_sha256_hex(key: &[u8], message: &str) -> String {
    let mut mac = HmacSha256::new_from_slice(key)
        .expect("HMAC-SHA256 接受任意长度密钥");
    mac.update(message.as_bytes());
    hex_encode(&mac.finalize().into_bytes())
}

/// Dart `IpcAuth.canonicalMessage`：`id\ntype\nchallenge\nnonce\nbodyJson`。
pub fn canonical_message(
    id: &str,
    request_type: &str,
    challenge: &str,
    nonce: &str,
    body_json: &str,
) -> String {
    format!("{id}\n{request_type}\n{challenge}\n{nonce}\n{body_json}")
}

/// 常量时间比较两个小写 hex HMAC 是否一致（与 Dart `_constantTimeEquals` 对齐）。
#[allow(dead_code)]
pub fn hmac_constant_time_equals(expected: &str, provided: &str) -> bool {
    if expected.len() != provided.len() {
        return false;
    }
    let mut diff = 0u8;
    for (a, b) in expected.bytes().zip(provided.bytes()) {
        diff |= a ^ b;
    }
    diff == 0
}

fn hex_encode(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

// ---------------------------------------------------------------------------
// 请求类型 / 消息映射
// ---------------------------------------------------------------------------

/// 与 Dart `IpcRequestType` 对齐的请求类型。
pub const REQUEST_TYPES: &[&str] = &[
    "hello",
    "health",
    "ping",
    "unlockStatus",
    "unlock",
    "search",
    "getCredential",
    "saveCredential",
];

/// 不需要 HMAC 认证的握手 / 存活探测类型。
pub fn is_unauthenticated_type(request_type: &str) -> bool {
    matches!(request_type, "hello" | "health")
}

/// 协议级处理错误（携带 Dart 错误码 + 人类可读消息）。
#[derive(Debug)]
pub struct ProtocolError {
    pub code: String,
    pub message: String,
}

impl ProtocolError {
    pub fn new(code: impl Into<String>, message: impl Into<String>) -> Self {
        Self {
            code: code.into(),
            message: message.into(),
        }
    }
}

impl std::fmt::Display for ProtocolError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "{}: {}", self.code, self.message)
    }
}

impl std::error::Error for ProtocolError {}

/// 解析后的扩展侧消息（兼容旧扩展信封 `{id,type,origin,params,auth}` 与
/// Dart IPC 信封 `{id,type,body,nonce,challenge,hmac}`）。
#[derive(Debug, Clone)]
pub struct ExtensionMessage {
    pub id: String,
    pub request_type: String,
    pub body: Value,
}

fn as_object(value: &Value) -> Option<&serde_json::Map<String, Value>> {
    value.as_object()
}

/// 解析扩展侧 JSON 对象为结构化消息。
pub fn parse_extension_message(json: Value) -> Result<ExtensionMessage, ProtocolError> {
    let obj = match json.as_object() {
        Some(obj) => obj,
        None => {
            return Err(ProtocolError::new(
                error_code::BAD_REQUEST,
                "message must be a JSON object",
            ))
        }
    };

    let id = match obj.get("id").and_then(Value::as_str) {
        Some(id) if !id.is_empty() => id.to_string(),
        _ => {
            return Err(ProtocolError::new(
                error_code::BAD_REQUEST,
                "request id must be a non-empty string",
            ))
        }
    };

    let request_type = match obj.get("type").and_then(Value::as_str) {
        Some(t) if REQUEST_TYPES.contains(&t) => t.to_string(),
        Some(other) => {
            return Err(ProtocolError::new(
                error_code::UNKNOWN_TYPE,
                format!("unsupported request type: {other}"),
            ))
        }
        None => {
            return Err(ProtocolError::new(
                error_code::UNKNOWN_TYPE,
                "missing request type",
            ))
        }
    };

    // 旧扩展信封用 `params`；Dart IPC 信封用 `body`。
    let raw_body = obj
        .get("body")
        .filter(|v| !v.is_null())
        .or_else(|| obj.get("params"))
        .cloned()
        .unwrap_or(json!({}));
    let body = match as_object(&raw_body) {
        Some(_) => raw_body,
        None => {
            return Err(ProtocolError::new(
                error_code::BAD_REQUEST,
                "request body must be a JSON object",
            ))
        }
    };

    Ok(ExtensionMessage {
        id,
        request_type,
        body,
    })
}

// ---------------------------------------------------------------------------
// Token 文件路径解析（不引外部 dirs 依赖）
// ---------------------------------------------------------------------------

#[cfg(not(windows))]
fn home_dir() -> Option<PathBuf> {
    std::env::var("HOME").ok().map(PathBuf::from)
}

/// 平台默认 token 文件目录。
fn default_token_dir() -> PathBuf {
    #[cfg(target_os = "macos")]
    {
        let mut dir = home_dir().unwrap_or_else(|| PathBuf::from("~"));
        dir.push("Library/Application Support/PineVault");
        dir
    }
    #[cfg(windows)]
    {
        let base = std::env::var("APPDATA")
            .or_else(|_| std::env::var("LOCALAPPDATA"))
            .unwrap_or_default();
        let mut dir = PathBuf::from(base);
        dir.push("PineVault");
        dir
    }
    #[cfg(all(unix, not(target_os = "macos")))]
    {
        let base = std::env::var("XDG_CONFIG_HOME")
            .ok()
            .map(PathBuf::from)
            .or_else(|| home_dir().map(|h| h.join(".config")))
            .unwrap_or_else(|| PathBuf::from("/etc/xdg"));
        let mut dir = base;
        dir.push("PineVault");
        dir
    }
}

/// 解析 token 文件路径：CLI 覆盖 > 环境变量 > 平台默认。
///
/// 默认候选（macOS）：`~/Library/Application Support/PineVault/bridge_token`，
/// 若不存在则兼容同目录 `bridge_token.json`。
pub fn resolve_token_path(
    cli_override: Option<&PathBuf>,
    env_override: Option<&str>,
) -> PathBuf {
    if let Some(path) = cli_override {
        return path.clone();
    }
    if let Some(env_path) = env_override {
        if !env_path.is_empty() {
            return PathBuf::from(env_path);
        }
    }
    let dir = default_token_dir();
    let plain = dir.join("bridge_token");
    if plain.exists() {
        return plain;
    }
    let json_alt = dir.join("bridge_token.json");
    if json_alt.exists() {
        return json_alt;
    }
    plain
}

/// 读取 token 文件：去首尾空白；兼容 `{"token": "..."}` / `{"bridgeToken": "..."}`
/// JSON 包装。HMAC 密钥取 token 文本的 UTF-8 字节（与 Dart `FileIpcTokenStore` 对齐）。
pub fn read_token_file(path: &PathBuf) -> io::Result<Vec<u8>> {
    let text = std::fs::read_to_string(path)?;
    let trimmed = text.trim().to_string();
    if trimmed.starts_with('{') {
        if let Ok(Value::Object(obj)) = serde_json::from_str::<Value>(&trimmed) {
            for key in ["token", "bridgeToken"] {
                if let Some(Value::String(t)) = obj.get(key) {
                    return Ok(t.trim().as_bytes().to_vec());
                }
            }
        }
    }
    Ok(trimmed.into_bytes())
}

// ---------------------------------------------------------------------------
// 会话
// ---------------------------------------------------------------------------

static NONCE_COUNTER: AtomicU64 = AtomicU64::new(0);

/// 生成 base64url（无填充）nonce：时间戳 + 单调计数 + 进程哈希，避免重复。
pub fn generate_nonce() -> String {
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_nanos() as u64)
        .unwrap_or(0);
    let counter = NONCE_COUNTER.fetch_add(1, Ordering::Relaxed);

    let mut hasher = DefaultHasher::new();
    hasher.write_u64(nanos);
    hasher.write_u64(counter);
    let mixed = hasher.finish();

    let bytes = [
        nanos.to_le_bytes(),
        counter.to_le_bytes(),
        mixed.to_le_bytes(),
    ]
    .concat();
    use base64::engine::general_purpose::URL_SAFE_NO_PAD;
    use base64::Engine;
    URL_SAFE_NO_PAD.encode(bytes)
}

/// 一次会话状态：持有当前一次性 challenge、token 与传输通道。
pub struct HostSession<T: TransportLike> {
    transport: T,
    token: Vec<u8>,
    challenge: Option<String>,
}

impl<T: TransportLike> HostSession<T> {
    pub fn new(transport: T, token: Vec<u8>) -> Self {
        Self {
            transport,
            token,
            challenge: None,
        }
    }

    /// 与主 App 完成 `hello` 握手，登记一次性 challenge。
    pub fn handshake(&mut self) -> Result<(), ProtocolError> {
        let hello_id = format!("host-hello-{}", generate_nonce());
        let payload = json!({ "id": hello_id, "type": "hello", "body": {} });
        let frame = encode_frame(
            serde_json::to_vec(&payload)
                .map_err(|e| ProtocolError::new(error_code::INTERNAL_ERROR, e.to_string()))?
                .as_slice(),
        )
        .map_err(|e| ProtocolError::new(e.code(), "hello frame encode failed"))?;

        let response = self
            .transport
            .exchange(&frame)
            .map_err(|e| ProtocolError::new(error_code::INTERNAL_ERROR, e.to_string()))?;
        let app_response = parse_app_response_body(&response)?;
        // Dart `_hello` 把一次性 challenge 放在响应的 `body.challenge` 字段内
        // （业务成功响应才把下一次性 challenge 放在顶层 `challenge`），故握手
        // 必须先取内层 body 再读 challenge。
        let inner_body = app_response
            .get("body")
            .and_then(Value::as_object)
            .ok_or_else(|| {
                ProtocolError::new(
                    error_code::CHALLENGE_INVALID,
                    "app hello response did not include a body",
                )
            })?;
        let challenge = inner_body
            .get("challenge")
            .and_then(Value::as_str)
            .ok_or_else(|| {
                ProtocolError::new(
                    error_code::CHALLENGE_INVALID,
                    "app hello response did not return a challenge",
                )
            })?
            .to_string();
        self.challenge = Some(challenge);
        Ok(())
    }

    /// 处理一帧扩展侧消息，返回写回扩展侧的一整帧。
    ///
    /// `verified_origin` 为 argv 校验通过、白名单放行的归一化 origin，会注入
    /// 转发给主 App 的 body，便于主 App 做来源审计与域名策略。
    pub fn process_extension_frame(
        &mut self,
        raw: &[u8],
        verified_origin: &str,
    ) -> Result<Vec<u8>, ProtocolError> {
        let body_bytes = match decode_frame(&mut std::io::Cursor::new(raw)) {
            Ok(Some(b)) => b,
            Ok(None) => {
                return Err(ProtocolError::new(
                    error_code::BAD_FRAME,
                    "empty frame",
                ))
            }
            Err(e) => return Err(ProtocolError::new(e.code(), "invalid frame")),
        };

        let json: Value = serde_json::from_slice(&body_bytes)
            .map_err(|e| ProtocolError::new(error_code::MALFORMED_JSON, e.to_string()))?;
        let message = parse_extension_message(json)?;

        let app_request = self.build_app_request(&message, verified_origin)?;
        let app_payload = serde_json::to_vec(&app_request)
            .map_err(|e| ProtocolError::new(error_code::INTERNAL_ERROR, e.to_string()))?;
        let app_frame = encode_frame(&app_payload)
            .map_err(|e| ProtocolError::new(e.code(), "app frame encode failed"))?;

        let app_response = self
            .transport
            .exchange(&app_frame)
            .map_err(|e| ProtocolError::new(error_code::INTERNAL_ERROR, e.to_string()))?;

        let response_body = parse_app_response_body(&app_response)?;
        // 主 App 在业务响应里下发下一次性 challenge（Dart `issueChallenge`）。
        if let Some(next) = response_body.get("challenge").and_then(Value::as_str) {
            if !next.is_empty() {
                self.challenge = Some(next.to_string());
            }
        }

        let extension_payload = translate_app_response(&message.id, &message.request_type, &response_body);
        let payload_bytes = serde_json::to_vec(&extension_payload)
            .map_err(|e| ProtocolError::new(error_code::INTERNAL_ERROR, e.to_string()))?;
        encode_frame(&payload_bytes)
            .map_err(|e| ProtocolError::new(e.code(), "response frame encode failed"))
    }

    /// 构造发往主 App 的 Dart 兼容请求帧。
    fn build_app_request(
        &mut self,
        message: &ExtensionMessage,
        verified_origin: &str,
    ) -> Result<Value, ProtocolError> {
        let mut body = message.body.clone();
        if let Some(obj) = body.as_object_mut() {
            obj.insert("origin".to_string(), json!(verified_origin));
        }

        if is_unauthenticated_type(&message.request_type) {
            return Ok(json!({
                "id": message.id,
                "type": message.request_type,
                "body": body,
            }));
        }

        let challenge = self.challenge.clone().ok_or_else(|| {
            ProtocolError::new(
                error_code::UNAUTHORIZED,
                "session handshake challenge is missing",
            )
        })?;
        let nonce = generate_nonce();
        let body_json = serde_json::to_string(&body)
            .map_err(|e| ProtocolError::new(error_code::INTERNAL_ERROR, e.to_string()))?;
        let message_text = canonical_message(
            &message.id,
            &message.request_type,
            &challenge,
            &nonce,
            &body_json,
        );
        let hmac = hmac_sha256_hex(&self.token, &message_text);

        Ok(json!({
            "id": message.id,
            "type": message.request_type,
            "nonce": nonce,
            "challenge": challenge,
            "hmac": hmac,
            "body": body,
        }))
    }
}

/// 解析主 App 响应帧（容忍半包 / 非法 JSON / 非对象），返回响应对象。
fn parse_app_response_body(frame: &[u8]) -> Result<Value, ProtocolError> {
    let mut cursor = std::io::Cursor::new(frame);
    let body_bytes = match decode_frame(&mut cursor) {
        Ok(Some(b)) => b,
        _ => {
            return Err(ProtocolError::new(
                error_code::INTERNAL_ERROR,
                "malformed app response frame",
            ))
        }
    };
    serde_json::from_slice::<Value>(&body_bytes)
        .map_err(|e| ProtocolError::new(error_code::MALFORMED_JSON, e.to_string()))
}

/// 把主 App 响应翻译回扩展侧信封：`{id,type,ok,body?,error?}`。
fn translate_app_response(id: &str, request_type: &str, response: &Value) -> Value {
    let ok = response.get("ok").and_then(Value::as_bool).unwrap_or(false);
    let mut out = serde_json::Map::new();
    out.insert("id".to_string(), json!(id));
    out.insert("type".to_string(), json!(request_type));
    out.insert("ok".to_string(), json!(ok));

    if let Some(body) = response.get("body") {
        out.insert("body".to_string(), body.clone());
    }
    if let Some(err) = response.get("error") {
        out.insert("error".to_string(), err.clone());
    } else if !ok {
        out.insert(
            "error".to_string(),
            json!({
                "code": error_code::INTERNAL_ERROR,
                "message": "app reported failure without error details",
            }),
        );
    }
    Value::Object(out)
}

/// 构造一帧本地错误响应（与 Dart `_errorFrame` 对齐）。
pub fn build_error_frame(
    id: &str,
    request_type: &str,
    code: &str,
    message: &str,
) -> Result<Vec<u8>, ProtocolError> {
    let payload = json!({
        "id": id,
        "type": request_type,
        "ok": false,
        "error": { "code": code, "message": message },
    });
    let bytes = serde_json::to_vec(&payload)
        .map_err(|e| ProtocolError::new(error_code::INTERNAL_ERROR, e.to_string()))?;
    encode_frame(&bytes).map_err(|e| ProtocolError::new(e.code(), "error frame encode failed"))
}

/// 平台默认传输端点。
pub fn default_endpoint() -> String {
    #[cfg(unix)]
    {
        let runtime = std::env::var("XDG_RUNTIME_DIR")
            .map(|d| PathBuf::from(d).join("pinevault_bridge.sock"))
            .unwrap_or_else(|_| PathBuf::from("/tmp/pinevault_bridge.sock"));
        format!("unix://{}", runtime.display())
    }
    #[cfg(windows)]
    {
        "pipe://\\\\.\\pipe\\pinevault_bridge".to_string()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Cursor;

    // ---- 帧编解码 ----

    #[test]
    fn encode_then_decode_roundtrip() {
        let payload = br#"{"id":"r1","type":"ping"}"#;
        let frame = encode_frame(payload).unwrap();
        let decoded = decode_frame(&mut Cursor::new(frame)).unwrap().unwrap();
        assert_eq!(decoded, payload);
    }

    #[test]
    fn truncated_header_is_rejected() {
        let frame = encode_frame(br#"{"id":"r1"}"#).unwrap();
        let partial = &frame[..2]; // 只给 2 字节头
        let err = decode_frame(&mut Cursor::new(partial)).unwrap_err();
        assert!(matches!(err, FrameError::Truncated));
    }

    #[test]
    fn truncated_body_is_rejected() {
        let frame = encode_frame(br#"{"id":"r1","type":"ping"}"#).unwrap();
        let partial = &frame[..frame.len() - 3]; // body 缺 3 字节
        let err = decode_frame(&mut Cursor::new(partial)).unwrap_err();
        assert!(matches!(err, FrameError::Truncated));
    }

    #[test]
    fn oversized_frame_rejected_without_allocating() {
        let big = (MAX_FRAME_BYTES as u32 + 1).to_le_bytes();
        let mut frame = Vec::new();
        frame.extend_from_slice(&big);
        frame.extend_from_slice(&[0u8; 16]);
        let err = decode_frame(&mut Cursor::new(frame)).unwrap_err();
        match err {
            FrameError::FrameTooLarge(n) => assert_eq!(n, MAX_FRAME_BYTES as u32 + 1),
            other => panic!("unexpected error: {other:?}"),
        }
    }

    #[test]
    fn invalid_utf8_body_rejected() {
        let mut frame = encode_frame(b"{}").unwrap();
        frame.truncate(HEADER_BYTES);
        frame.extend_from_slice(&[0xff, 0xfe, 0x00]);
        let err = decode_frame(&mut Cursor::new(frame)).unwrap_err();
        assert!(matches!(err, FrameError::MalformedUtf8));
    }

    #[test]
    fn invalid_json_body_rejected() {
        let frame = encode_frame(b"{not json").unwrap();
        let err = decode_frame(&mut Cursor::new(frame)).unwrap_err();
        assert!(matches!(err, FrameError::MalformedJson));
    }

    #[test]
    fn non_object_json_rejected() {
        let frame = encode_frame(b"[1,2,3]").unwrap();
        let err = decode_frame(&mut Cursor::new(frame)).unwrap_err();
        assert!(matches!(err, FrameError::NotAnObject));
    }

    // ---- HMAC 向量 ----

    #[test]
    fn hmac_matches_rfc4288_vector() {
        // RFC 4288 HMAC-SHA256 测试向量：key="Jefe"，data="what do ya want for nothing?"
        let got = hmac_sha256_hex(b"Jefe", "what do ya want for nothing?");
        assert_eq!(
            got,
            "5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843"
        );
    }

    #[test]
    fn hmac_matches_dart_canonical_message() {
        // 与 Dart `IpcAuth.verify` 等价的规范化报文：
        // id\ntype\nchallenge\nnonce\nbodyJson
        let token = b"test-token-0123456789";
        let body_json = r#"{"query":"github","limit":10}"#;
        let msg = canonical_message("r-1", "search", "challenge-abc", "nonce-xyz", body_json);
        let got = hmac_sha256_hex(token, &msg);
        assert_eq!(
            got,
            "1e3f1fd81e446daa03d4b09e7d20fe763996adc595d71283dd598bbb97a0a01b"
        );
        assert!(hmac_constant_time_equals(&got, &got));
        assert!(!hmac_constant_time_equals(&got, &"0".repeat(64)));
    }

    // ---- 消息映射 ----

    #[test]
    fn parse_legacy_envelope_params() {
        let json: Value = serde_json::from_str(
            r#"{"id":"r1","type":"search","origin":"https://example.com","params":{"query":"github"}}"#,
        )
        .unwrap();
        let msg = parse_extension_message(json).unwrap();
        assert_eq!(msg.id, "r1");
        assert_eq!(msg.request_type, "search");
        assert_eq!(msg.body["query"], json!("github"));
    }

    #[test]
    fn unknown_type_rejected() {
        let json: Value = serde_json::from_str(r#"{"id":"r1","type":"explode"}"#).unwrap();
        let err = parse_extension_message(json).unwrap_err();
        assert_eq!(err.code, error_code::UNKNOWN_TYPE);
    }

    #[test]
    fn empty_id_rejected() {
        let json: Value = serde_json::from_str(r#"{"id":"","type":"ping"}"#).unwrap();
        let err = parse_extension_message(json).unwrap_err();
        assert_eq!(err.code, error_code::BAD_REQUEST);
    }

    // ---- 端到端：mock transport ----

    struct MockTransport {
        app_responses: Vec<Vec<u8>>,
        recorded_requests: Vec<Vec<u8>>,
    }

    impl TransportLike for MockTransport {
        fn exchange(&mut self, framed_request: &[u8]) -> io::Result<Vec<u8>> {
            self.recorded_requests.push(framed_request.to_vec());
            Ok(self.app_responses.remove(0))
        }
    }

    fn app_reply(id: &str, request_type: &str, body: Value, challenge: Option<&str>) -> Vec<u8> {
        let mut payload = json!({ "id": id, "type": request_type, "ok": true, "body": body });
        if let Some(c) = challenge {
            payload["challenge"] = json!(c);
        }
        encode_frame(&serde_json::to_vec(&payload).unwrap()).unwrap()
    }

    #[test]
    fn end_to_end_three_frames_no_extra_bytes() {
        // 第一个响应是 hello 握手；其后每个业务响应带新 challenge。
        let responses = vec![
            app_reply("host-hello", "hello", json!({"challenge": "c1", "expiresInMs": 30000, "maxFrameBytes": MAX_FRAME_BYTES}), Some("c1")),
            app_reply("r1", "ping", json!({"pong": true}), Some("c2")),
            app_reply("r2", "search", json!({"items": []}), Some("c3")),
            app_reply("r3", "unlockStatus", json!({"unlocked": true}), Some("c4")),
        ];
        let mut mock = MockTransport {
            app_responses: responses,
            recorded_requests: Vec::new(),
        };
        let token = b"test-token-0123456789".to_vec();
        let mut session = HostSession::new(&mut mock, token);
        session.handshake().unwrap();

        let origin = "chrome-extension://abcdefghijklmnopabcdefghijklmnop/";

        let requests = [
            (r#"{"id":"r1","type":"ping","params":{}}"#),
            (r#"{"id":"r2","type":"search","params":{"query":"github","limit":10}}"#),
            (r#"{"id":"r3","type":"unlockStatus","body":{}}"#),
        ];
        let mut stdout_bytes = Vec::new();
        for req in requests {
            let frame = encode_frame(req.as_bytes()).unwrap();
            let resp = session.process_extension_frame(&frame, origin).unwrap();
            stdout_bytes.extend_from_slice(&resp);
        }

        // 3 个业务请求 + 1 个握手 = 4 帧 recorded。
        assert_eq!(mock.recorded_requests.len(), 4);

        // 每个业务请求都带 nonce / challenge / hmac，且 body 注入 origin。
        for recorded in &mock.recorded_requests[1..] {
            let body = decode_frame(&mut Cursor::new(recorded)).unwrap().unwrap();
            let req: Value = serde_json::from_slice(&body).unwrap();
            assert!(req["nonce"].as_str().is_some());
            assert!(req["challenge"].as_str().is_some());
            let hmac = req["hmac"].as_str().unwrap();
            assert_eq!(hmac.len(), 64);
            assert_eq!(req["body"]["origin"], json!(origin));
        }

        // 写回扩展侧恰好 3 帧，帧边界之外无多余字节。
        let mut cursor = Cursor::new(&stdout_bytes);
        let mut count = 0;
        while let Some(frame) = decode_frame(&mut cursor).unwrap() {
            count += 1;
            let v: Value = serde_json::from_slice(&frame).unwrap();
            assert!(v["ok"].as_bool().unwrap());
        }
        assert_eq!(count, 3);
        assert_eq!(cursor.position() as usize, stdout_bytes.len());
    }

    #[test]
    fn authenticated_request_without_challenge_is_unauthorized() {
        let responses = vec![app_reply(
            "host-hello",
            "hello",
            json!({"challenge": "c1"}),
            Some("c1"),
        )];
        let mut mock = MockTransport {
            app_responses: responses,
            recorded_requests: Vec::new(),
        };
        let mut session = HostSession::new(&mut mock, b"token".to_vec());
        session.handshake().unwrap();
        // 清空 challenge，模拟握手态丢失。
        session.challenge = None;
        let frame = encode_frame(br#"{"id":"r1","type":"ping"}"#).unwrap();
        let err = session
            .process_extension_frame(&frame, "chrome-extension://abcdefghijklmnopabcdefghijklmnop/")
            .unwrap_err();
        assert_eq!(err.code, error_code::UNAUTHORIZED);
    }
}
