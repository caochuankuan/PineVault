# PineVault ExtensionBridge（Apple ↔ Rust C ABI 桥接）

本目录是 PineVault 在 Apple 平台（macOS / iOS）上接入 Rust 核心库 `native/pinevault_core`
的桥接层：Swift 侧封装、C 头文件副本、Clang modulemap 与静态库构建脚本。

> 边界约定：本目录**只新增桥接文件**；不修改 `native/pinevault_core` 源码，
> 不改动 Xcode project / `pbxproj`。Rust 侧 ABI 以 `native/pinevault_core/include/pinevault_core.h`
> 与 `src/ffi.rs` 为准；`include/pinevault_core.h` 为其逐字副本。

## 目录结构

```
apple/ExtensionBridge/
├── RustVaultCryptoBridge.swift   # Swift 桥接类（C 调用包装 + Codable 解析 + SharedCore 协议适配）
├── include/
│   ├── pinevault_core.h          # Rust C ABI 头文件（与 crate 内真实头文件同步）
│   └── module.modulemap          # Clang module：PineVaultCoreC → pinevault_core.h
├── build_rust_staticlib.sh        # 构建 Rust 静态库并整理头文件 / modulemap 产物
└── README.md
```

## C ABI 一览（与 `src/ffi.rs` 对齐）

所有返回 `char*` 的函数均返回 Rust 分配、NUL 结尾的 UTF-8 JSON 字符串，调用方必须用
`pv_free_string` 释放；响应包络固定为：

- 成功：`{"ok": true, ...域字段...}`
- 失败：`{"ok": false, "error": "人类可读原因"}`

| 函数 | 签名 | 响应领域字段 |
|------|------|--------------|
| `pv_vault_unlock` | `(const uint8_t* bytes, size_t len, const char* password_utf8) -> char*` | `handle`, `vaultId` |
| `pv_vault_unlock_with_key` | `(const uint8_t* bytes, size_t len, const char* vault_key_b64) -> char*` | `handle`, `vaultId` |
| `pv_vault_list_entries` | `(const char* handle, const char* query_utf8) -> char*`（query 可 NULL） | `entries`（摘要数组） |
| `pv_vault_get_item` | `(const char* handle, const char* id_utf8) -> char*` | `item`（完整条目） |
| `pv_vault_passkey_assertion` | `(const char* handle, const char* credential_id_utf8, const char* client_data_hash_b64, const char* origin_utf8) -> char*` | `assertion` |
| `pv_crypto_self_test` | `(const char* request_json) -> char*`（request 可 NULL） | `report` |
| `pv_free_string` | `(char* ptr)`（NULL 安全） | — |
| `pv_close_handle` | `(const char* handle)`（NULL / 未知句柄安全） | — |

## Swift 桥接接口

### 入口：`RustVaultCryptoBridge`

`Sendable final class`，FFI 调用统一在私有串行 `DispatchQueue`（`.userInitiated`）上执行，
避免阻塞主线程；同时提供同步方法与 `…Async` 续体变体。

| 方法 | 说明 |
|------|------|
| `unlock(password:vaultData:) -> PVUnlockResult` | 主密码解锁信封 |
| `unlockWithKey(vaultKey:vaultData:) -> PVUnlockResult` | 32 字节 VaultKey 直接解锁（不跑 KDF） |
| `listEntries(handle:query:) -> [PVEntrySummary]` | 条目摘要列表；query 空 / nil 返回全部 |
| `itemJSON(byID:handle:) -> Data` | 按 ID 取完整条目原始 JSON，供上层解码 |
| `passkeyAssertion(handle:credentialID:clientDataHash:origin:) -> PVPasskeyAssertion` | ES256 断言；`clientDataHash` 为 32 字节 SHA-256 |
| `cryptoSelfTest(requestJSON:) -> PVSelfTestReport` | 核心自检；nil / 空串用内置往返向量 |
| `close(handle:)` | 关闭句柄，释放注册表内密钥与仓库 JSON；幂等安全 |
| `unlockAsync(...)` / `…Async` | 上述方法的异步派发版本 |

### Codable 模型

- `PVUnlockResult { handle: String, vaultId: String }`
- `PVEntrySummary { id, title, username, groupId, type, favorite, urls }`（仅非机密字段）
- `PVPasskeyAssertion { credentialId, authenticatorData, signature, userHandle?, clientDataHash, clientDataJson? }`（base64url-no-pad）
- `PVSelfTestReport { argon2Deterministic?, xchachaRoundTrip?, vectors? }`
- `PVJSONValue`：任意 JSON 值，用于保留尚未强类型化的 `item` 字段

### 错误：`PVBridgeError`

`coreUnavailable` / `invalidUTF8` / `invalidEnvelope(String)` / `ffiFailure(String)`，
均实现 `LocalizedError`。

### SharedCore 协议适配（条件编译）

当可引入 `SharedCore` 时（`#if canImport(SharedCore)`），`RustVaultCryptoBridge`
条件实现 `VaultCryptoBackend`：

- 错误经 `mapError(_:)` 映射为 `VaultUnlockError`（密码 / 密钥失败 → `.invalidPassword`，
  格式损坏 → `.invalidFormat`，句柄失效 → `.locked`，其余 → `.ffiFailure`）；
- `fullItem(byID:handle:)` 把 `item` JSON 解码为 `VaultItemModel`；
- `signPasskey(handle:request:)` 计算 `SHA256(clientDataJSON)`（无 clientDataJSON 时用
  `challenge`），解码 base64url 断言字节，从 `authenticatorData` 解析 `signCount`；
- 协议层仅给 `rpId`，桥接按 `https://<rpId>` 拼出 FFI 需要的 `origin`。

> 已知契约差异：当前 FFI 解锁响应只回传 `handle` / `vaultId`，不下发完整明文文档；
> 适配层以 `vaultId` 构造空 `VaultFilePayload` 占位，完整条目由 `fullItem` 按需从
> Rust 注册表读取，不在解锁时整体驻留内存。

### 内存与编码约定（实现内已遵守）

- 每个 C 返回 `char*` 都在 `defer` 中 `pv_free_string`，不跨作用域持有；
- 出参先经 `String(validatingUTF8:)` 做 UTF-8 校验，非法字节不进入解析；
- 入参按 UTF-8 `CString` 作用域传递，指针仅在调用闭包内有效；
- `pv_free_string(NULL)` / `pv_close_handle(NULL)` 为安全空操作。

## 构建静态库

```bash
# macOS（默认仅 arm64；--x86_64 追加 x86_64 slice 并 lipo）
bash apple/ExtensionBridge/build_rust_staticlib.sh --platform macos --out build/rust-apple/macos

# iOS 真机（iphoneos, arm64）
bash apple/ExtensionBridge/build_rust_staticlib.sh --platform ios --out build/rust-apple/ios

# iOS 模拟器（arm64，与真机分目录，避免 lipo 同名 slice 冲突）
bash apple/ExtensionBridge/build_rust_staticlib.sh --platform ios-sim --out build/rust-apple/ios-sim
```

参数：

| 参数 | 说明 |
|------|------|
| `--platform macos\|ios\|ios-sim` | 目标平台（必填） |
| `--out <dir>` | 产物目录（必填） |
| `--debug` | 构建 debug profile（默认 release） |
| `--x86_64` | macOS 额外构建 x86_64 slice 并 lipo |

脚本行为：

- 自动把 `~/.cargo/bin` 加入 `PATH`；目标三元组缺失时尝试 `rustup target add`；
- 逐 target 构建 `cargo build --release --target <triple>`，归档到临时目录；
- 多 slice 用 `lipo -create` 合并，单 slice 直接拷贝；
- 整理产物：

```
<out>/
├── libpinevault_core.a
├── module.modulemap
└── Headers/
    ├── pinevault_core.h      # 来自 crate 内真实头文件
    └── module.modulemap
```

## 在 Xcode / SPM 中接入

1. 先按上文构建对应平台的 `libpinevault_core.a`；
2. 把产物目录加入 **Header Search Paths**（含 `Headers/`，使 `import PineVaultCoreC` 可见）；
3. 把 archive 所在目录加入 **Library Search Paths**，并在 **Link Binary With Libraries**
   链接 `libpinevault_core.a`；
4. 将 `RustVaultCryptoBridge.swift` 加入 App / Extension target 编译源；
5. 链接系统库：Rust panic unwind 需要系统 unwinder；C++ ABI 视链接器提示补 `-lc++`。

## 链接与自测说明

- 本仓库 `native/pinevault_core` 的 crate-type 含 `staticlib`；静态归档本身不含
  Rust std/core，最终可执行文件链接时由链接器解析标准库符号（本机实测 swiftc 可直接
  解析，无需手工追加 rlib；若在干净工具链下报 `___rust_alloc` 等未定义符号，按顺序
  追加 sysroot 内 `libstd / libcore / liballoc / libcompiler_builtins / libpanic_unwind`
  的 `.rlib`）。
- 实测方式：最小 Swift 程序 `import PineVaultCoreC` 后调用 `pv_crypto_self_test(nil)`，
  校验 `ok: true` 包络；再调用 `pv_free_string(nil)` / `pv_close_handle(nil)` 验证空指针安全。

## 排障

| 现象 | 处理 |
|------|------|
| `import PineVaultCoreC` 找不到模块 | 确认 Header Search Paths 指向产物 `Headers/`，`module.modulemap` 与头文件同目录 |
| 链接报 `undefined symbol: _pv_*` | 确认 archive 已链接、Library Search Paths 正确；`nm -g <archive>` 检查导出符号 |
| 链接报 `___rust_alloc` / `panic_fmt` 等 | 补 Rust std rlib（见上） |
| FFI 返回 `ok:false, "unknown handle"` | 句柄已关闭 / 失效，需重新解锁 |
| 兄弟 Rust 模块编译失败 | 错误以 cargo 原始输出为准；桥接脚本不改动他人模块，待模块落地后重跑脚本 |
