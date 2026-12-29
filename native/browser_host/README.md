# pinevault-native-host（PineVault 浏览器 Native Messaging Host）

独立 Rust crate（package `pinevault_browser_host`，binary `pinevault-native-host`），
在浏览器扩展与松匣主 App 之间做本地桥接：

- 浏览器扩展经 Chrome/Firefox Native Messaging 以 stdio 帧连接本二进制；
- 本二进制校验调用方 origin、读取本机共享 token，经 UDS / loopback TCP /
  Windows 命名管道与主 App 完成握手并转发业务请求；
- 帧格式、认证报文与 Dart 侧 `lib/domain/services/ipc_protocol.dart`、
  `lib/data/services/local_ipc_service.dart` 完全对齐。

## 目录与模块

| 文件 | 职责 |
| --- | --- |
| `src/main.rs` | 入口：CLI 解析、origin 校验、token 读取、传输初始化、握手、stdio 帧循环 |
| `src/protocol.rs` | 帧编解码、HMAC-SHA256 认证、会话握手、扩展信封 ↔ Dart IPC 信封映射、token 路径解析 |
| `src/origin_check.rs` | 调用方 origin 严格校验与白名单 |
| `src/transport.rs` | 传输层契约与后端选择（由并行模块交付，不在本 crate 协议层改动） |
| `src/unix_transport.rs` | Unix domain socket 后端（并行模块交付） |
| `src/windows_transport.rs` | Windows 命名管道后端（并行模块交付） |

## 线格式（与 Dart `IpcFrameCodec` 一致）

```text
+------------------+---------------------------+
| 4 字节小端 u32   | UTF-8 JSON 负载（无 BOM） |
| payloadLength    | payload                   |
+------------------+---------------------------+
```

- 单帧 JSON 负载上限 1 MiB（长度头不计入）；超限在分配缓冲前拒绝。
- stdin 读帧、stdout 写帧；诊断日志只写 stderr，stdout 绝不输出非帧文本。

## 协议消息（host ↔ 主 App，Dart 兼容）

请求字段：

| 字段 | 说明 |
| --- | --- |
| `id` | 非空字符串，请求 ID |
| `type` | `hello` / `health` / `ping` / `unlockStatus` / `search` / `getCredential` / `saveCredential` |
| `body` | JSON 对象；业务参数，host 会注入已校验的 `origin` 字段供审计 |
| `nonce` | 认证请求一次性随机串（base64url 无填充） |
| `challenge` | 握手获得的一次性 challenge，业务请求携带 |
| `hmac` | HMAC-SHA256 小写 hex，规范化报文见下 |

响应字段：`id`、`type`、`ok`、可选 `body`、可选 `challenge`（下一次性 challenge）、
可选 `error: { code, message }`。

### 握手

1. host → 主 App：`hello`，响应 `body.challenge`（附带 `expiresInMs`、`maxFrameBytes`）；
2. 其后每个业务请求携带 `challenge` + `nonce` + `hmac`；主 App 响应里的新
   `challenge` 由 host 滚动登记。

### HMAC（与 Dart `IpcAuth` 对齐）

- 密钥：token 文件内容（去首尾空白）的 UTF-8 字节；
- 规范化报文：`id\ntype\nchallenge\nnonce\nbodyJson`，`bodyJson` 为 body 对象紧凑 JSON；
- 算法：HMAC-SHA256，输出小写 hex；常量时间比较。

## 扩展侧信封（stdio 入参兼容）

兼容旧扩展信封 `{ id, type, origin, params, auth }`，`params` 映射为 `body`；
也接受 Dart IPC 信封 `{ id, type, body, nonce, challenge, hmac }`。响应翻译为
`{ id, type, ok, body?, error? }` 写回扩展。

## 调用方 origin 校验

- Chrome 调用时 `argv[1]` 形如 `chrome-extension://<32 位 a-p 小写 id>/`；
  Windows 附加的 `--parent-window=<hex>` 自动忽略。
- `chrome-extension://` 严格校验 32 个 `a-p` 字符（Chrome 扩展 ID 字母表）；
  `moz-extension://` / `mozilla-addon://` 兼容非空合法扩展 ID；
  拒绝空参数、`http(s)://` 等普通网站来源。
- 白名单：默认仅放行 argv 给出的单一 origin；可用环境变量
  `PINEVAULT_ALLOWED_ORIGINS`（逗号分隔）或 `--allowed-origins=` 二次放行。

## token 文件

| 平台 | 默认路径 |
| --- | --- |
| macOS | `~/Library/Application Support/PineVault/bridge_token`（不存在时兼容 `bridge_token.json`） |
| Windows | `%APPDATA%\PineVault\bridge_token`（回退 `%LOCALAPPDATA%\PineVault\bridge_token`） |
| Linux | `$XDG_CONFIG_HOME/PineVault/bridge_token`（回退 `~/.config/PineVault/bridge_token`） |

- 支持 `--token-file=<path>` 或环境变量 `PINEVAULT_BRIDGE_TOKEN_FILE` 覆盖；
- 兼容 `{"token": "..."}` / `{"bridgeToken": "..."}` JSON 包装；
- token 文本与 Dart `FileIpcTokenStore` 一致：base64url 文本，HMAC 密钥取 UTF-8 字节。

## 传输端点

`--endpoint=<uri>` 或环境变量 `PINEVAULT_BRIDGE_ENDPOINT`：

| Scheme | 示例 | 平台 |
| --- | --- | --- |
| `unix://` | `unix:///tmp/pinevault_bridge.sock` | Unix |
| `tcp://` | `tcp://127.0.0.1:port`（仅回环） | 全部 |
| `pipe://` | `pipe://\\.\pipe\pinevault_bridge` | Windows |

## CLI / 环境变量

| 项 | 说明 |
| --- | --- |
| `--endpoint=<uri>` | 覆盖传输端点 |
| `--token-file=<path>` | 覆盖 token 文件路径 |
| `--allowed-origins=<origin,origin>` | 追加白名单 |
| `PINEVAULT_BRIDGE_ENDPOINT` | 端点环境变量 |
| `PINEVAULT_BRIDGE_TOKEN_FILE` | token 文件环境变量 |
| `PINEVAULT_ALLOWED_ORIGINS` | 白名单环境变量（逗号分隔） |

## 构建与测试

```bash
export PATH="$HOME/.cargo/bin:$PATH"
cargo test --manifest-path native/browser_host/Cargo.toml
cargo clippy --manifest-path native/browser_host/Cargo.toml --all-targets -- -D warnings
```

产物 binary：`target/debug/pinevault-native-host`（`--release` 为 release 目录）。

## 错误码（与 Dart `IpcErrorCode` 对齐）

`badFrame` / `malformedJson` / `unknownType` / `badRequest` / `unauthorized` /
`challengeInvalid` / `locked` / `notFound` / `saveFailed` / `frameTooLarge` /
`internalError`。
