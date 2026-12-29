# browser_host transport 层测试报告

## 1. 交付范围

本次只新增以下三个文件，未改动 `Cargo.toml`、`main.rs`、`lib.rs`、`protocol.rs`、`origin_check.rs`：

| 文件 | 职责 |
|------|------|
| `src/transport.rs` | 公开契约 `TransportConfig` / `BridgeTransport` / `create_transport`，帧合法性校验，TCP 回环后端，单元测试 |
| `src/unix_transport.rs` | `cfg(unix)` Unix domain socket 后端，每次 `exchange` 重连 |
| `src/windows_transport.rs` | `cfg(windows)` 命名管道后端（`windows-sys` FFI + RAII 句柄） |

模块挂载：`transport.rs` 内通过 `#[cfg(unix)] mod unix_transport;` / `#[cfg(windows)] mod windows_transport;`
声明；因子模块文件位于 `src/` 根目录（与 `transport.rs` 同级），使用 `#[path = "unix_transport.rs"]` /
`#[path = "windows_transport.rs"]` 显式指定路径。非 Windows 编译单元不包含任何 Windows API 调用。

## 2. 公开契约（供 `main.rs` 调用）

```rust
#[derive(Debug, Clone)]
pub struct TransportConfig {
    pub endpoint: String,   // unix:///abs/path.sock | tcp://127.0.0.1:PORT | pipe://\\.\pipe\pinevault_bridge
    pub timeout_ms: u64,    // 调用侧默认 10000
}

pub trait BridgeTransport {
    fn exchange(&mut self, framed_request: &[u8]) -> std::io::Result<Vec<u8>>;
}

pub fn create_transport(config: &TransportConfig) -> std::io::Result<Box<dyn BridgeTransport>>;
```

## 3. 实现要点

### 帧校验（`transport.rs`）

- 请求帧进入网络前先校验：`len >= 4`；头部 `u32` 小端声明长度 == 剩余 body 字节数；body ≤ 1 MiB。
  任一不满足返回 `InvalidInput`，**不向 socket/管道写畸形帧**。
- 响应读取：`read_exact` 4 字节头 → 校验声明长度 ≤ 1 MiB（超限返回 `InvalidData`，**先拒绝分配再读 body**，
  防内存攻击）→ `read_exact` body → 重新拼成完整 `header + body` 帧返回。声明长度为 0 允许。
- 单帧 body 上限常量 `MAX_FRAME_BODY = 1024 * 1024`。

### 后端

- **Unix（`cfg(unix)`）**：`UnixStream::connect(path)`，每次 `exchange` 新建连接（无跨请求状态/粘包污染），
  设置 read/write timeout，`write_all` + `flush` 后读一帧。空路径、内含 NUL、路径长度达到 `sun_path`
  上限（保守 104 字节）均返回 `InvalidInput`；stale socket 文件（文件在但无监听）/ 文件不存在 / 权限拒绝
  在错误信息中附路径与语义说明。
- **TCP（全平台回环回退）**：只允许 `127.0.0.1`、`localhost`、`[::1]`，远程 IP 一律 `InvalidInput` 拒绝；
  `connect_timeout` + read/write timeout；`localhost` 在创建时解析为具体 `SocketAddr` 再连接。
- **Windows 命名管道（`cfg(windows)`）**：
  - `pipe://\\.\pipe\...` 或裸 `\\.\pipe\...` 归一化；UTF-16 NUL 结尾宽串。
  - `CreateFileW`（`GENERIC_READ | GENERIC_WRITE`，`OPEN_EXISTING`，阻塞模式，安全属性 NULL，无模板句柄）。
  - `ERROR_PIPE_BUSY` 时 `WaitNamedPipeW`（等待时长取 `timeout_ms`，0 表示无限等待）后重试一次。
  - 句柄用 RAII 包装（`PipeHandle` 内含 `std::fs::File` 持有的 `OwnedHandle`），drop 时由 std 关闭句柄。
  - 写完请求后 `FlushFileBuffers` 再读响应；`WriteFile`/`ReadFile` 的失败经 `io::Error::last_os_error()` 返回。

### 与 Cargo.toml features 的适配说明

`windows-sys = 0.59` 在 `Win32_Foundation / Win32_System_Pipes / Win32_Storage_FileSystem / Win32_Security`
features 下，`ReadFile` / `WriteFile` 实际被额外的 `Win32_System_IO` feature 门控（未在当前 `Cargo.toml`
启用，该文件归兄弟代理维护，本次未改动）。为在既有 features 下通过编译，管道字节读写经由 std 的
`File` / `OwnedHandle` 包装完成（std 内部仍调用同一 kernel32 `ReadFile`/`WriteFile`），`FlushFileBuffers`、
`CreateFileW`、`WaitNamedPipeW`、`CloseHandle` 路径保持直接 FFI。若后续在 `Cargo.toml` 加入 `Win32_System_IO`，
可再切回直接 `ReadFile`/`WriteFile` 调用。

## 4. 测试环境

- 主机：macOS（aarch64-apple-darwin）
- 工具链：`rustc 1.101.0 (4fe83d837 2026-12-22)`，cargo 同版本
- 已安装 target：`aarch64-apple-darwin`、`x86_64-pc-windows-msvc`、`x86_64-pc-windows-gnu` 等
- 测试命令：

```bash
cargo test --manifest-path native/browser_host/Cargo.toml transport
```

## 5. 测试结果（macOS，本机实跑）

transport 相关 10 个用例全部通过；整个 crate 共 35 个测试全部通过（25 个为协议层用例）。

| # | 用例 | 覆盖点 | 结果 |
|---|------|--------|------|
| 1 | `unix_transport_roundtrip_echoes_frame` | 临时目录 `UnixListener` 起线程模拟服务端，收一帧原样回写；`create_transport(unix://…)` 往返字节与请求完全一致 | ok |
| 2 | `unix_transport_reports_missing_socket_as_clear_error` | 不存在的 socket 路径返回带路径与语义说明的错误 | ok |
| 3 | `tcp_transport_roundtrip_echoes_frame` | `127.0.0.1` 与 `localhost` 分别绑定监听并回环往返，字节完全一致 | ok |
| 4 | `tcp_transport_rejects_non_loopback_host` | `tcp://8.8.8.8:12345` 被 `InvalidInput` 拒绝 | ok |
| 5 | `tcp_transport_rejects_malformed_endpoint` | 缺端口、非数字端口、越界端口、未闭合 IPv6 括号均 `InvalidInput` | ok |
| 6 | `rejects_malformed_request_frames_before_writing` | 短于 4 字节、声明/实际长度不符、声明 body 超 1 MiB 均被 `InvalidInput` 拒绝，且不写出 | ok |
| 7 | `rejects_oversized_response_header_without_hanging` | 服务端回写 `0x7FFFFFFF` 长度头，客户端立即 `InvalidData` 报错退出，不挂死、不分配超大 body | ok |
| 8 | `rejects_unknown_scheme` | 未知 scheme 返回 `InvalidInput` | ok |
| 9 | `rejects_pipe_scheme_on_non_windows` | 非 Windows 下 `pipe://…` 返回 `Unsupported` | ok |
| 10 | `rejects_bare_pipe_path_on_non_windows` | 非 Windows 下裸 `\\.\pipe\…` 返回 `InvalidInput` | ok |

实测输出（节选）：

```text
running 10 tests
test transport::tests::rejects_unknown_scheme ... ok
test transport::tests::rejects_bare_pipe_path_on_non_windows ... ok
test transport::tests::tcp_transport_rejects_non_loopback_host ... ok
test transport::tests::tcp_transport_rejects_malformed_endpoint ... ok
test transport::tests::rejects_malformed_request_frames_before_writing ... ok
test transport::tests::rejects_pipe_scheme_on_non_windows ... ok
test transport::tests::unix_transport_reports_missing_socket_as_clear_error ... ok
test transport::tests::unix_transport_roundtrip_echoes_frame ... ok
test transport::tests::tcp_transport_roundtrip_echoes_frame ... ok
test transport::tests::rejects_oversized_response_header_without_hanging ... ok

test result: ok. 10 passed; 0 failed; 0 ignored; 0 measured; 25 filtered out; finished in 0.21s
```

整 crate：

```text
test result: ok. 35 passed; 0 failed; 0 ignored; 0 measured; 0 filtered out; finished in 0.21s
```

## 6. Windows 路径静态审查

- 命令：`cargo check --target x86_64-pc-windows-msvc`（target 已安装，未强制下载新工具链）。
- 结果：编译通过，无 error；仅协议层既有的 dead-code 提示，transport 三个文件无新增告警。
- **声明**：当前在 macOS 主机上完成，Windows 命名管道路径**未在真实 Windows 机器上实跑**，
  仅做了跨 target 静态编译检查；`CreateFileW` / `WaitNamedPipeW` / `FlushFileBuffers` / 句柄 RAII 关闭
  的运行时行为需在 Windows 环境回归。

## 7. 备注

- 测试 socket 路径使用 `/tmp/pv_<tag>_<pid>.sock`：macOS 默认 per-user 临时目录展开为超长
  `/var/folders/...` 路径，会溢出 `sun_path`，故改用短 `/tmp` 根。
- `transport` 模块由 `main.rs` 以 `mod transport;` 声明（binary crate），单元测试在 binary 测试
  harness 中运行；`lib.rs` 未声明该模块。
- 未执行任何 git 操作。
