# PineVault Core — 跨模块契约（CONTRACT）

本文档是 `pinevault_core` crate 内部分工的唯一契约：`handle.rs` / `ffi.rs`（独占维护）
通过这里定义的接口调用 `format` / `crypto` / `index` / `passkey` / `keystore` 五个
子模块。子模块实现时必须遵循本文件；如需改签名，先改本文件再改调用方。

## 1. 总体约定

- FFI 边界在 `src/ffi.rs`，头文件 `include/pinevault_core.h`，二者逐函数对齐。
- 所有 `char*` 返回值都是 Rust 分配的 NUL 结尾 UTF-8 JSON，必须用 `pv_free_string` 释放。
- 响应包络：
  - 成功：`{"ok": true, ...域字段...}`
  - 失败：`{"ok": false, "error": "人类可读原因"}`
- Rust panic 不会越过 FFI 边界：`ffi.rs` 用 `catch_unwind` 兜底，转成失败包络。
- 错误类型在子模块内用 `thiserror`（或 `Display + Error`）定义；`handle.rs` 统一映射为
  `CoreError`，再到 FFI 字符串。
- 编码：信封与负载明文都是 UTF-8 JSON；Base64 为标准字母表、允许 `=` 填充。

### 模块状态

| 模块     | 状态 | 职责 |
|----------|------|------|
| `format` | 已落地 | 解析/校验 `.pvlt` JSON 信封与明文 vault JSON。 |
| `index`  | 已落地 | 关键词检索、摘要条目、域名/包名自动填充匹配；不泄露任何秘密字段。 |
| `keystore` | 已落地 | 32 字节 VaultKey 的 KEK 包装/解包与口令派生 KEK（纯算法，不调系统钥匙串）。 |
| `crypto`  | 待落地 | 信封级 Argon2id 派生与 XChaCha20-Poly1305 开闭。 |
| `passkey` | 已落地 | 按凭证 JSON 生成 P-256 ECDSA 断言。 |

## 2. `.pvlt` 信封格式（与 Dart 侧对齐）

文件内容 = UTF-8 JSON 信封（对应 `VaultEnvelope`），结构：

```json
{
  "magic": "PINEVAULT",
  "version": 1,
  "vaultId": "vault-xxx",
  "kdf": {
    "algorithm": "argon2id13",
    "salt": "<base64，16 字节>",
    "operations": 3,
    "memory": 67108864
  },
  "wrappedKey": {
    "nonce": "<base64，24 字节>",
    "ciphertext": "<base64，32 字节密钥 + 16 字节 Poly1305 标签>"
  },
  "payload": {
    "nonce": "<base64，24 字节>",
    "ciphertext": "<base64，负载明文 + 16 字节标签>"
  }
}
```

密码学参数（对应 Dart `crypto_service.dart`，libsodium `crypto_aead_xchacha20poly1305_ietf`）：

- KDF：Argon2id，版本 0x13；`t = operations`，并行度 `p = 1`；
  `memory` 以**字节**存储（libsodium memlimit，默认 67108864 = 64 MiB），派生时换算成 KiB；
  输出 32 字节包装密钥。
- AEAD：XChaCha20-Poly1305 IETF；nonce 24 字节；密文 = 明文 ‖ 16 字节标签。
- 包装密钥 AAD（UTF-8）：
  ```
  PINEVAULT|1|<vaultId>|<algorithm>|<salt_b64>|<operations>|<memory>
  ```
- 负载 AAD（UTF-8）：
  ```
  PINEVAULT-PAYLOAD|<vaultId>|1
  ```
- 校验：解密后负载 JSON 的 `id` 必须等于信封 `vaultId`，否则报 `CoreError::IdMismatch`。

### 负载明文 JSON（解密后的 Vault 文档）

```json
{
  "id": "vault-xxx",
  "schemaVersion": 4,
  "createdAt": "2026-09-07T03:00:00.000Z",
  "updatedAt": "2026-09-07T03:00:00.000Z",
  "items": [ { /* 见下 */ } ],
  "groups": [ { "id": "default", "name": "未分组", "createdAt": "...", "updatedAt": "..." } ],
  "tombstones": [],
  "groupTombstones": [],
  "groupOrderUpdatedAt": null,
  "webDav": { "serverUrl": "...", "username": "...", "password": "..." }
}
```

条目（item）字段：

```json
{
  "id": "item-xxx",
  "groupId": "default",
  "type": "login",
  "title": "Example Login",
  "username": "alice@example.com",
  "password": "secret",
  "urls": ["https://example.com", "com.example.app"],
  "notes": "",
  "tags": ["work"],
  "totp": { "secret": "...", "algorithm": "sha1", "digits": 6, "period": 30, "issuer": "", "account": "" },
  "passkeys": [ { /* 见 §6 */ } ],
  "favorite": true,
  "createdAt": "...",
  "updatedAt": "...",
  "revision": 1
}
```

- `type`：`login` | `secureNote`；`totp`、`passkeys` 可缺省。

## 3. `format` 模块（已落地）

文件：`src/format.rs`。

```rust
pub struct KdfParams {
    pub algorithm: String,
    pub salt: Vec<u8>,
    pub salt_b64: String,
    pub operations: u32,
    pub memory: u32,
}

pub struct CipherBlock {
    pub nonce: Vec<u8>,
    pub nonce_b64: String,
    pub ciphertext: Vec<u8>,
    pub ciphertext_b64: String,
}

pub struct ParsedEnvelope {
    pub version: i32,
    pub vault_id: String,
    pub kdf: KdfParams,
    pub wrapped_key: CipherBlock,
    pub payload: CipherBlock,
}

/// 解析并校验信封；magic/version/algorithm 不符时返回 `FormatError`。
pub fn parse_envelope(bytes: &[u8]) -> Result<ParsedEnvelope, FormatError>;

/// 包装密钥 AAD 字符串（见 §2 公式）。
pub fn wrapped_key_aad(env: &ParsedEnvelope) -> String;

/// 负载 AAD 字符串（见 §2 公式）。
pub fn payload_aad(vault_id: &str) -> String;

/// 校验并解析解密后的 vault 明文 JSON；其余字段原样保留。
pub fn decode_plaintext(plain: &[u8]) -> Result<serde_json::Value, FormatError>;
```

## 4. `index` 模块（已落地）

文件：`src/index.rs`。

```rust
#[derive(Serialize, Deserialize, Clone, Debug, PartialEq, Eq)]
pub struct MinimalIndexEntry {
    pub id: String,
    pub title: String,
    pub username: String,
    pub domains: Vec<String>,
    pub urls: Vec<String>,
    pub package_names: Vec<String>,
    pub has_totp: bool,
    pub has_passkey: bool,
}

#[derive(Serialize, Deserialize, Clone, Debug, PartialEq, Eq)]
pub struct MatchCandidate {
    pub id: String,
    pub title: String,
    pub username: String,
    pub match_type: String,
    pub matched_domain: Option<String>,
    pub matched_package: Option<String>,
    pub domains: Vec<String>,
    pub urls: Vec<String>,
    pub package_names: Vec<String>,
    pub has_totp: bool,
    pub has_passkey: bool,
}

/// 从 vault JSON（或裸条目数组）构建最小索引；坏条目跳过，不 panic。
pub fn build_minimal_index(vault: &Value) -> Vec<MinimalIndexEntry>;

/// 关键词检索（title/username，大小写不敏感，按匹配强度排序）；空查询返回全部。
/// 接受 vault JSON 或预构建的索引数组。
pub fn search_entries(index_or_vault: &Value, query: &str) -> Vec<MinimalIndexEntry>;

/// 自动填充目标解析：Web 域名（精确/子域/eTLD+1）或 Android 包名。
pub fn match_target(vault: &Value, domain_or_package: &str) -> Vec<MatchCandidate>;
```

`handle.rs` 不直接按 id 取条目（该模块未提供）；`get_item` / 凭证匹配在 `handle.rs`
适配层本地扫描 `items` / `passkeys`。

## 5. `keystore` 模块（已落地）

文件：`src/keystore.rs`。纯算法，不含系统钥匙串调用。

```rust
pub const KEY_LEN: usize = 32;

pub struct KdfParams {
    pub memory_cost_kib: u32,
    pub iterations: u32,
    pub parallelism: u32,
}
impl Default for KdfParams { /* 64 MiB, 3 passes, 1 lane */ }

pub struct WrappedVaultKeyEnvelope { /* version, kdf_salt, nonce, wrapped_key, aad */ }
pub struct SecretKey32 { /* expose() -> &[u8; KEY_LEN] */ }

/// 口令派生 32 字节 KEK（Argon2id v13）。
pub fn derive_kek_from_passphrase(
    passphrase: &[u8],
    salt: &[u8],
    params: &KdfParams,
) -> Result<[u8; KEY_LEN], KeystoreError>;

/// 用 32 字节 KEK 包装 32 字节 VaultKey（XChaCha20-Poly1305）。
pub fn wrap_vault_key(
    kek: &[u8; KEY_LEN],
    vault_key: &[u8; KEY_LEN],
    aad: &[u8],
) -> Result<WrappedVaultKeyEnvelope, KeystoreError>;

/// 解包 VaultKey；KEK/AAD 不符或密文被篡改时返回 `DecryptionFailed`。
pub fn unwrap_vault_key(
    kek: &[u8; KEY_LEN],
    envelope: &WrappedVaultKeyEnvelope,
) -> Result<SecretKey32, KeystoreError>;
```

自检（`pv_crypto_self_test`）在 `handle.rs` 内完成：固定口令/盐派生 KEK → 包装固定
VaultKey → 解包比对 → 校验 KDF 同输入确定性。

## 6. `passkey` 模块（已落地）

条目上的凭证位于 `passkeys[]` 数组（新契约，对齐 Dart `PasskeyCredential`）；
旧版布局下条目也可能挂单数 `passkey` 对象，解析层两者都兼容。字段 camelCase /
snake_case 别名互通；`username` 等价于旧契约 `userName`。

```json
{
  "credentialId": "<base64 或 id>",
  "rpId": "example.com",
  "userHandle": "<base64，可缺省>",
  "username": "alice@example.com",
  "privateKeyCoseOrPkcs8": "<base64，COSE CBOR 或 PKCS#8/SEC1 DER>",
  "publicKeyCose": "<base64，COSE 公钥>",
  "signCount": 0,
  "createdAt": "2026-09-07T03:00:00.000Z",
  "transports": ["internal", "hybrid"]
}
```

私钥格式由 `privateKeyCoseOrPkcs8` 解码后首字节自动识别：`0x30`（DER SEQUENCE）
走 PKCS#8 / SEC1 导入，`0xA0..=0xBF`（CBOR map）走 COSE EC2 导入；编码同时接受
标准 Base64 与 Base64URL（带/不带填充）。旧契约字段 `privateKeyCose` /
`privateKeyPkcs8` / `privateKey` 仍兼容读取。

```rust
#[derive(Debug, thiserror::Error)]
pub enum PasskeyError {
    #[error("credential: {0}")] Credential(String),
    #[error("signing: {0}")] Signing(String),
    /* 其余变体由模块内部补充，Display 文案可直接进入 FFI 错误字段 */
}

#[derive(Debug, Clone, serde::Serialize)]
#[serde(rename_all = "camelCase")]
pub struct PasskeyAssertion {
    pub credential_id: String,
    pub authenticator_data: String,   // base64url-no-pad
    pub signature: String,            // base64url-no-pad，ECDSA ASN.1 DER（P-256）
    pub user_handle: Option<String>,
    pub client_data_hash: String,      // base64url-no-pad
    pub client_data_json: Option<String>,
}

pub type Assertion = PasskeyAssertion;

/// `item` 可以是完整条目，也可以是凭证对象本身；`client_data_hash` 为原始
/// 32 字节 SHA-256 客户端数据哈希；`origin` 为依赖方来源。
/// 签名输入 = authenticator_data ‖ client_data_hash。
pub fn sign_assertion(
    item: &serde_json::Value,
    client_data_hash: &[u8],
    origin: &str,
) -> Result<Assertion, PasskeyError>;

/// 解析凭证（条目或裸凭证对象）；`credential_id` 可覆盖 JSON 同名字段。
pub fn credential_from_item(
    item: &serde_json::Value,
    credential_id: Option<&str>,
) -> Result<PasskeyCredential, PasskeyError>;

/// 已解析凭证上直接构造 assertion；`client_data_hash_b64` 为 base64url-no-pad。
pub fn build_assertion(
    credential: &PasskeyCredential,
    origin: &str,
    client_data_hash_b64: &str,
) -> Result<PasskeyAssertion, PasskeyError>;
```

## 7. `crypto` 模块（待落地）

文件：`src/crypto.rs`。信封级 KDF 与 AEAD 原语。

```rust
pub type Result<T> = core::result::Result<T, CryptoError>;

#[derive(Debug, thiserror::Error)]
pub enum CryptoError {
    #[error("argon2: {0}")] Argon2(String),
    #[error("aead: {0}")] Aead(String),
    #[error("bad key length")] KeyLength,
}

/// Argon2id v0x13 派生 32 字节包装密钥。
/// `memory_bytes` 为信封里存储的 memlimit（字节），内部换算为 KiB。
pub fn derive_key(
    password: &[u8],
    salt: &[u8],
    ops: u32,
    memory_bytes: u32,
    out: &mut [u8; 32],
) -> Result<()>;

/// XChaCha20-Poly1305 解密；`ciphertext` 含尾部 16 字节标签。
pub fn open_xchacha(
    key: &[u8; 32],
    nonce: &[u8],
    aad: &[u8],
    ciphertext: &[u8],
) -> Result<Vec<u8>>;

/// XChaCha20-Poly1305 加密，返回 明文 ‖ 16 字节标签。
pub fn seal_xchacha(
    key: &[u8; 32],
    nonce: &[u8],
    aad: &[u8],
    plaintext: &[u8],
) -> Result<Vec<u8>>;
```

## 8. FFI 响应字段对照

| C 函数 | 成功响应（除 `ok:true` 外） | 失败情形 |
|---|---|---|
| `pv_vault_unlock` | `{"handle": "...", "vaultId": "..."}` | 信封无效 / 密码错误 / ID 不匹配 |
| `pv_vault_unlock_with_key` | `{"handle": "...", "vaultId": "..."}` | 信封无效 / 密钥非法 / ID 不匹配 |
| `pv_vault_list_entries` | `{"entries": [MinimalIndexEntry, ...]}` | handle 未知 |
| `pv_vault_get_item` | `{"item": {完整条目}}` | handle 未知 / 条目不存在 |
| `pv_vault_passkey_assertion` | `{"assertion": Assertion}` | handle 未知 / 无此凭证 / 签名失败 |
| `pv_crypto_self_test` | `{"report": {...}}` | 自检向量不一致 |
| `pv_free_string` | 无返回值 | — |
| `pv_close_handle` | 无返回值 | — |

## 9. `handle` 模块（已落盘，不再变动）

```rust
pub struct UnlockedVault {
    pub vault_json: serde_json::Value,
    pub vault_key: [u8; 32],
}

pub fn register(vault: UnlockedVault) -> String;
pub fn lookup<F, R>(handle: &str, f: F) -> Option<R> where F: FnOnce(&UnlockedVault) -> R;
pub fn close(handle: &str) -> bool;
pub fn unlock_with_password(bytes: &[u8], password: &str) -> Result<UnlockedVault, CoreError>;
pub fn unlock_with_key(bytes: &[u8], vault_key_b64: &str) -> Result<UnlockedVault, CoreError>;
pub fn list_entries(handle: &str, query: Option<&str>) -> Result<Vec<Value>, CoreError>;
pub fn get_item(handle: &str, id: &str) -> Result<Value, CoreError>;
pub fn passkey_assertion(handle: &str, credential_id: &str, hash: &[u8], origin: &str) -> Result<passkey::Assertion, CoreError>;
pub fn self_test(request: Option<&Value>) -> Result<Value, CoreError>;
```

注册表为进程内全局 `Mutex<HashMap<String, UnlockedVault>>`；handle id 为 16 随机字节的
十六进制串。关闭 handle 时连同 `vault_key` 一起释放。
