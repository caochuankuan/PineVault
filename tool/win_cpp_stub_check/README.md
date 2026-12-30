# Win C++ Stub Check

离线（macOS/Linux，无 MSVC / Windows SDK）对 PineVault Windows runner 中
从未被编译器检查过的 C++ 模块做严格语法/类型编译检查，并运行纯逻辑单元测试。

## 运行

```bash
./tool/win_cpp_stub_check/run_checks.sh
```

退出码 0 表示全部通过；脚本内部用 `clang++ -std=c++17 -Wall -Wextra -Werror`。

## 检查范围

| 源文件 | 说明 |
| --- | --- |
| `windows/runner/auto_type/auto_type.cpp` | Win32 热键注册 / SendInput / 剪贴板 |
| `windows/runner/auto_type/auto_type_template.cpp` | 模板解析 / JSON 序列化（纯 C++17） |
| `windows/runner/pipe_ipc/pipe_frame.cpp` | 分帧编解码（纯 C++17） |
| `windows/runner/pipe_ipc/pipe_ipc_server.cpp` | Named Pipe 服务端 / ACL / 重叠 I/O |
| `windows/runner/flutter_window.cpp` | MethodChannel 桥接编排层 |

每个模块都做两套编译：

- **Win32 分支**：`-D_WIN32` + `include/` 下的最小 Win32 / Flutter 嵌入层
  mock 头，真正类型检查 `#ifdef _WIN32` 里的代码路径；
- **非 Windows 桩分支**：不带 `-D_WIN32`，确认宿主构建桩仍然编译干净。

## 目录结构

```
tool/win_cpp_stub_check/
  run_checks.sh                  # 可重复运行的检查入口
  include/
    prefix_win32_check.h         # -include 前缀：补 MSVCRT ctype 掩码宏
    windows.h                    # Win32 类型/常量/函数最小 mock
    flutter/                     # 嵌入层最小 mock（EncodableValue / MethodChannel ...）
  stubs/mock_win32.cpp           # 桩函数实现（仅链接测试时需要）
  tests/bridge_parser_test.cpp   # 纯解析头单元测试
```

mock 头只通过 `-I tool/win_cpp_stub_check/include` 显式引入，不写入系统
路径，不污染正式工程。

## 发现并修复的真实 C++ 问题

下列问题在 MSVC + Windows SDK 下同样会编译失败或构成资源/生命周期缺陷：

### 1. `std::promise` 方法名错误（编译错误，auto_type.cpp）

`Start()`  worker 线程里调用了 `promise.set_result(...)`；`std::promise`
没有 `set_result` 方法，正确名称是 `set_value`。已改为 `set_value`（共 3 处
返回路径）。

### 2. lambda 未捕获局部变量（编译错误，auto_type.cpp）

worker 线程 lambda 捕获列表为 `[this, promise = std::move(ready_promise)]`，
但函数体内直接引用了值传递参数 `config`。按 C++ 规则局部变量必须显式捕获，
MSVC/Clang 都会报 “variable ‘config’ cannot be implicitly captured”。已改为
`[this, config, promise = std::move(ready_promise)]`。

### 3. 嵌套类型 `Connection` 未限定名（编译错误，pipe_ipc_server.cpp）

`PipeIpcServer::Stop()` 与 `DeliverResponse()` 属于 `PipeIpcServer` 而不是
`Impl`，函数体内直接写 `std::shared_ptr<Connection>` 时 `Connection` 不在
作用域，编译器无法解析。已全部限定为 `Impl::Connection`（3 处）。

### 4. 安全描述符构建失败路径资源泄漏（逻辑缺陷，pipe_ipc_server.cpp）

`BuildSecurityDescriptor()` 早先在多个早返回路径上直接 `return false`，
已分配的 `userSid`（`LocalAlloc`）、`sidString`（`ConvertSidToStringSidW`
输出）、`secDesc` 未释放。已重构为：先分配到局部指针，每一步成功后才提交
到成员；任一失败路径就地 `LocalFree` 已取得的资源。

## Mock 与真实 SDK 的差异（非源码缺陷）

- Win32 结构体按用到的字段裁剪：`WNDCLASSEXW`、`INPUT`/`KEYBDINPUT`、
  `OVERLAPPED`、`SECURITY_ATTRIBUTES`、`TOKEN_USER` 等只保留本工程访问到的
  字段；其余字段在真实代码里由 `{}` 零初始化，不影响类型检查。
- 以下 Win32 / CRT 符号由 mock 提供（真实 Windows CRT/SDK 自带，主机 macOS
  没有）：`GetCurrentProcess`、`_wgetenv`、`UINT_PTR`、`LPCVOID` 以及本模块
  用到的令牌/SID/管道/剪贴板/输入 API。桩函数体返回 0/null/`FALSE`，不做
  任何真实 OS 交互。
- Flutter 嵌入层 mock 的 `EncodableValue` 公开继承 `std::variant`（与真实
  client-wrapper 一致），变体列表只包含本工程用到的类型；`MethodChannel`、
  `MethodCall`、`MethodResult`、`StandardMethodCodec`、`FlutterViewController`
  等只声明调用到的成员，行为为空实现。
- `_WIN32` 会让 Xcode libc++ 进入 MSVCRT-like 分支并期望 `_SPACE` 等 ctype
  掩码宏；`prefix_win32_check.h` 提供标准取值，仅用于离线编译。

## 已加固的并发/安全项（本次评审补齐）

- **回写与连接回收的句柄竞争（已修复）**：句柄关闭统一走该连接的
  `writeMutex`（`CloseConnectionHandle()`）；所有写路径在锁内检查
  `pipe != INVALID_HANDLE_VALUE` 再 `WriteFile`，`Stop()` 收尾也在同一把锁
  下关句柄。锁顺序固定为 `registryMutex` → 取 `shared_ptr` 后释放
  `registryMutex` → `conn->writeMutex`；持 `writeMutex` 时不回调上层、不再
  获取 `registryMutex`，避免死锁。
- **请求-响应严格配对（已补齐）**：每个连接维护受 `writeMutex` 保护的
  `pendingTags` 集合；派发请求时登记 C++ 自增 `requestTag`，`DeliverResponse`
  仅在标签仍在待响应集合中时回写并消费该标签，未知 / 重复 / 已消费标签
  直接拒绝（返回 `false`，不写管道）。`requestTag` 是 C++ 侧传输层关联句柄；
  帧体里的字符串请求 `id` 仍由 Dart 协议层处理，C++ 不解析 JSON。
- **DPAPI 持久化 VaultKey（已接入 Win32 分支）**：`storeDeviceProtectedVaultKey`
  在 Windows 下经 `CryptProtectData` 把 base64 值的 UTF-8 字节加密为 blob，
  覆盖写到 `%APPDATA%\PineVault\vault_key.dpapi`；`clearNativeVaultKey` 删除该
  文件；启动时 `Load()` 恢复到内存缓存，文件缺失/不可读/解密失败一律回空
  （安全默认值，不伪造成功）。解密明文与临时密文 vector 均 `SecureZeroMemory`
  清零。非 Windows 桩分支保持纯内存行为不变。

## 遗留观察（非编译错误，供后续评审）

- **InvokeMethod 结果回调捕获 `this`**：两个回调解构依赖 `OnDestroy()` 先
  `Stop()` 管道/热键、再重置 channel 与 controller 的顺序；回调内已用
  `if (!pipe_server_)` / `if (!auto_type_)` 做空值守卫。该顺序与 Flutter
  标准模板一致，若后续调整析构顺序需重新核对悬挂引用风险。
- **宽/窄字符串转换缓冲**：`WideToUtf8` / `Utf8ToWide` 按首次探测返回的
  长度构造缓冲；极端编码边界下尾部可能保留嵌入 NUL，当前不影响自动填写
  主路径。

## 单元测试

- `auto_type/test/template_test.cpp`：模板解析/转义/空字段/DELAY 边界/序列化
  脱敏（既有测试，回归通过）。
- `pipe_ipc/test/pipe_frame_test.cpp`：分帧半包/粘包/超长帧/截断/空帧策略/
  UTF-8 往返（既有测试，回归通过）。
- `tests/bridge_parser_test.cpp`：新增。覆盖 `GetString` / `GetInt64` /
  `GetUint8List` 的命中、缺失、类型不匹配回退，以及 `ExtractTemplateFields`
  全量/空 map 提取。参数解析逻辑从 `flutter_window.cpp` 抽到
  `auto_type/autofill_bridge_parser.h`（inline 纯 C++17，无新增 CMake 源文件）。
- `pipe_ipc/test/pipe_ipc_concurrency_test.cpp`：新增。覆盖严格配对（正确
  标签回写、重复/未知标签与未知连接拒绝、空帧拒绝）、关闭句柄后写拒绝，以及
  6 线程并发 `DeliverResponse` 与连接关闭/Stop 竞争；编译链接启用
  `-fsanitize=thread`，不依赖真实管道内核对象（写路径走内存 `writeSink` 桩）。
- `tests/device_key_store_test.cpp`：新增。覆盖 DPAPI 包装层 UTF-8 / ASCII
  round-trip、密文与明文不同、空输入失败关闭；对端使用 stub DPAPI 的可逆 XOR
  桩（非真实加密）。

## CMakeLists 说明

`windows/runner/CMakeLists.txt` 的 runner 目标链接项在原有 `user32` /
`advapi32` 基础上补链 `crypt32`（DPAPI `CryptProtectData` /
`CryptUnprotectData`）与 `shell32`（`SHGetFolderPathW` 路径解析）。新增的
`device_key_store.h`、`autofill_bridge_parser.h` 均为 header-only inline 头，
不产生新的编译单元；未改动 webauthn 插件目标。
