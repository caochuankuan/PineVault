# Windows Named Pipe IPC（`windows/runner/pipe_ipc/`）

松匣主 App 内的本地 Named Pipe 服务端，对接 Rust Native Host（`native/browser_host`）。
线格式与 Dart 侧 `lib/domain/services/ipc_protocol.dart`、Rust 侧
`native/browser_host/src/transport.rs` 保持一致：

```
+------------------+---------------------------+
| 4 字节小端 uint32 | UTF-8 JSON 负载（无 BOM）  |
| payloadLength    | payload                   |
+------------------+---------------------------+
```

- 单帧 JSON 负载上限 **1 MiB**（长度头不计入上限）。
- 完整帧经 MethodChannel 转发给 Dart `LocalIpcService.handleFrameBytes(Uint8List)`；
  Dart 返回的完整响应帧再由 C++ 写回发起请求的管道实例。

## 文件清单

| 文件 | 说明 |
| --- | --- |
| `pipe_frame.h` / `pipe_frame.cpp` | 纯 C++17 标准库分帧编解码；**不 include `<windows.h>`**。 |
| `pipe_ipc_server.h` / `pipe_ipc_server.cpp` | `PipeIpcServer` 类；Windows 实现包在 `#ifdef _WIN32`，非 Windows 提供同名编译通过的桩。 |
| `test/pipe_frame_test.cpp` | `FrameCodec` 纯 C++ 单元测试（macOS/Linux 可编译运行）。 |
| `test/pipe_ipc_concurrency_test.cpp` | 严格配对 / 句柄关闭 / 并发竞争测试（TSan，内存写桩）。 |

源码接入与 MethodChannel 注册在 `flutter_window.*` 完成；runner 目标的 CMake
链接项见 `windows/runner/CMakeLists.txt`。

## 公开接口

```cpp
namespace pinevault {

// connId：管道实例 id；requestTag：C++ 自增分配的请求标签，响应时原样带回。
using FrameFromClientCallback = std::function<void(
    uint64_t connId,
    const std::vector<uint8_t>& frame,   // 完整线格式帧（4 字节头 + body）
    uint64_t requestTag)>;

class PipeIpcServer {
 public:
  explicit PipeIpcServer(
      const std::wstring& pipeName = L"\\\\.\\pipe\\pinevault_bridge");

  bool Start(FrameFromClientCallback onFrame);  // Windows 启动成功返回 true；非 Windows 桩返回 false
  void Stop();
  // 仅当 requestTag 仍是该连接待响应标签时原样写回 Dart 返回的完整帧并消费
  // 标签；返回 true 表示已交给管道，false 表示连接未知/已回收、标签未知或已
  // 消费、句柄已关闭。
  bool DeliverResponse(uint64_t connId, uint64_t requestTag,
                      const std::vector<uint8_t>& responseFrame);
};

}  // namespace pinevault
```

### 帧编解码（`FrameCodec`）

- `static bool Encode(const std::vector<uint8_t>& payload,
                     std::vector<uint8_t>& out)`：负载加 4 字节小端头；超 1 MiB 返回 `false`。
- `FrameFeedResult Feed(const uint8_t* data, size_t size)`：增量喂入，支持半包 / 粘包；
  返回当前可解析出的全部完整帧。出错（`kInvalidLength` / `kFrameTooLarge`）后内部缓冲自动 `Reset()`。
- `void Reset()`：丢弃半包状态。
- 错误码：`FrameError::kInvalidLength`（零长度策略拒绝）、`FrameError::kFrameTooLarge`（超 1 MiB）。
- 内部用单块 `vector<uint8_t>` + 已消费偏移，追加前做一次 compact 平移；**禁止逐字节 `front()` erase**。

## Windows 行为要点

- **管道路径**：默认 `\\.\pipe\pinevault_bridge`，构造参数可改。
- **`CreateNamedPipeW` 参数**：
  - `dwOpenMode`：`PIPE_ACCESS_DUPLEX | FILE_FLAG_OVERLAPPED`
  - `dwPipeMode`：`PIPE_TYPE_MESSAGE | PIPE_READMODE_MESSAGE | PIPE_WAIT | PIPE_REJECT_REMOTE_CLIENTS`
    - `PIPE_REJECT_REMOTE_CLIENTS` 必须设置：**禁止远程网络机器连接本管道**。
  - 实例上限 8；入站 / 出站缓冲各 64 KB；连接 / I/O 超时默认 20 s。
- **安全描述符（SDDL）**：
  - `OpenProcessToken` / `GetTokenInformation(TokenUser)` 取当前进程用户 SID；
  - `ConvertSidToStringSidW` 转字符串，构造 SDDL：
    `D:P(A;;GA;;;<UserSID>)(A;;GA;;;SY)`
    - `D:P` 保护 DACL，不被子进程默认继承修改；
    - 仅允许当前登录用户 SID 与 LocalSystem（`SY`）完全访问，本机其它普通用户连不上；
  - `ConvertStringSecurityDescriptorToSecurityDescriptorW` 生成 `SECURITY_ATTRIBUTES` 传入
    `CreateNamedPipeW`；用完 `LocalFree` 释放 SID / SDDL 串 / 安全描述符。
- **每实例工作线程**：`OVERLAPPED` + `ReadFile` / `WriteFile`；`ERROR_IO_PENDING` 时
  `WaitForSingleObject(overlapped.hEvent, timeout)` 后 `GetOverlappedResult`；
  出错 / 断开 `CancelIoEx` + `CloseHandle` 清理并从注册表摘除实例。
- **请求 / 响应配对**：C++ 为每个收到的帧分配自增 `requestTag`，`connId` 标识管道实例；
  每个连接维护受 `writeMutex` 保护的 `pendingTags` 集合，`DeliverResponse` 仅在标签仍
  待响应时回写并消费该标签，重复 / 未知标签被拒绝，避免同一连接多请求在途时串响应。
  `requestTag` 是 C++ 传输层关联句柄；帧体字符串请求 `id` 仍由 Dart 协议层处理。
- **句柄生命周期 / 写竞争**：句柄关闭（回收或 `Stop`）统一在该连接 `writeMutex` 内完成，
  写路径先在锁内检查 `pipe != INVALID_HANDLE_VALUE` 再 `WriteFile`；锁顺序为
  `registryMutex` → 取 `shared_ptr` 释放注册表锁 → `conn->writeMutex`，持写锁时不回调上层、
  不再取注册表锁。消息模式（`PIPE_TYPE_MESSAGE` / `PIPE_READMODE_MESSAGE`）由管道自动保留消息边界。

## Windows 构建依赖

后续在 `windows/runner/CMakeLists.txt` 接入时（本次未改动）：

1. 把 `pipe_ipc/pipe_frame.cpp`、`pipe_ipc/pipe_ipc_server.cpp` 加入可执行目标源文件，
   并把 `pipe_ipc/` 加入 `target_include_directories`。
2. 链接 **`advapi32.lib`**：`OpenProcessToken`、`GetTokenInformation`、
   `ConvertSidToStringSidW`、`ConvertStringSecurityDescriptorToSecurityDescriptorW` 均在 Advapi32 中。
   ```cmake
   target_link_libraries(${BINARY_NAME} PRIVATE advapi32.lib)
   ```
3. MethodChannel 对接（集成代理在 `flutter_window` 侧完成）：
   - 通道名：`app.pinevault.client/pipe_ipc`（或复用现有 binary messenger 转发）。
   - 向 Dart 传原始字节：`flutter::EncodableValue(std::vector<uint8_t>)`，
     StandardMessageCodec 直接映射为 Dart `Uint8List`，**无需 base64**；
     回调内把完整帧投递到该通道，收到 Dart `handleFrameBytes` 的回复字节后调用
     `DeliverResponse(connId, requestTag, responseFrame)`。

## 威胁模型与认证边界

- **管道 ACL 只是纵深防御，不能替代应用层认证。**
- `PIPE_REJECT_REMOTE_CLIENTS` 阻挡远程网络连接；SDDL 把其它本机用户拒之门外。
- **同一登录用户下的恶意进程仍可创建同名管道连接本管道**（同用户 SID 在 DACL 内）。
  因此认证必须由 Dart `LocalIpcService` 完成：握手 `hello` 换一次性 challenge，
  其后每个请求带 `challenge + nonce + HMAC-SHA256`（本机共享 token）校验；
  管道 ACL **不能**替代这套应用层 HMAC 认证。
- UIPI（用户界面权限隔离）约束的是窗口消息投递，并不等同于管道连接限制；
  低完整性进程能否连管道仍以上述 DACL 与应用层认证为准。
- 密钥库未解锁、认证失败、协议畸形等情况均由 Dart 侧返回结构化错误帧，C++ 不解析 JSON。

## 非 Windows 平台

`pipe_ipc_server.cpp` 在 `!_WIN32` 下提供同名类的桩实现：`Start()` 返回 `false`，
`Stop()` / `DeliverResponse()` 为空操作，保证 macOS / Linux 编译链接通过。
`pipe_frame.*` 不依赖任何平台头文件，各平台行为一致。

## 测试与验证声明

- 本机为 macOS，已实际执行：

  ```bash
  cd windows/runner/pipe_ipc
  clang++ -std=c++17 -Wall -Wextra -I. \
      pipe_frame.cpp pipe_ipc_server.cpp test/pipe_frame_test.cpp \
      -o /tmp/pipe_frame_test
  /tmp/pipe_frame_test
  ```

  覆盖用例：1 字节切片半包、一次粘两帧、超大长度 `0x7FFFFFFF` 拒绝、截断帧等待与
  `Reset` 残留缓冲清理、空帧策略（拒绝 / 接受）、UTF-8 中文 body 跨多字节边界 round-trip；
  测试通过后已删除临时二进制。

- **Windows 实机运行尚未在本 macOS 机器上验证**：Named Pipe 创建、SDDL 构造、
  重叠 I/O、连接拒绝与回写链路均需在 Windows 真机 / 虚拟机上回归确认；本目录内
  不包含任何 Windows 实机运行结果或截图。
