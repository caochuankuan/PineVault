# Auto-Type 模块（Windows runner）

松匣（PineVault）Auto-Type 原生层：把模板字符串解析成动作序列，在 Windows 上通过
全局热键 + `SendInput` 向前台窗口自动填写用户名/密码/TOTP。

## 目录与文件

| 文件 | 作用 | 平台约束 |
| --- | --- | --- |
| `auto_type_template.h/.cpp` | 序列模型、模板解析器、JSON 序列化 | 纯 C++17 标准库，**不 include `<windows.h>`**，macOS/Linux 可直接编译单测 |
| `auto_type.h/.cpp` | `AutoTypeController`：热键注册、worker 线程消息泵、前台窗口匹配、`SendInput` 发送、剪贴板条件清理 | Windows 实现置于 `#ifdef _WIN32`；非 Windows 提供空桩，返回 `kNotSupported` / `not_supported_on_this_platform` |
| `test/template_test.cpp` | 模板解析器单元断言 | 跨平台 |
| `CMakeLists_snippet.cmake` | 接入 runner 构建的 CMake 片段（源文件、`user32` 链接） | 由集成代理接入 `windows/runner/CMakeLists.txt` |

> 本模块不修改 `windows/runner/CMakeLists.txt`、`flutter_window.*`、`main.cpp`；
> 接线（MethodChannel、热键回调、窗口隐藏）由后续集成代理完成。

## 动作模型

- `kText`：UTF-8 文本（连续普通文本在解析期合并为一个动作）。
- `kKey`：逻辑键 `TAB / ENTER / SPACE / BACKSPACE / ESC`，Windows 端映射到
  `VK_TAB / VK_RETURN / VK_SPACE / VK_BACK / VK_ESCAPE`。
- `kDelay`：毫秒停顿，取值范围 `0..5000ms`（防 DoS 上限）。

## 模板语法

| 写法 | 含义 |
| --- | --- |
| `{USERNAME}` | 替换为用户名（空值产生警告，仍允许只发单字段） |
| `{PASSWORD}` | 替换为密码（标记 secret，序列化脱敏时打码） |
| `{TOTP}` | 替换为 TOTP（标记 secret）；空值行为见下 |
| `{TAB}` `{ENTER}` `{SPACE}` `{BACKSPACE}` `{ESC}` | 逻辑按键 |
| `{DELAY=<毫秒>}` | 停顿，必须为 `0..5000` 内非负整数，否则解析错误 |
| `{{` / `}}` | 字面量 `{` / `}` |

### 解析规则（明确约定）

- **未知占位符拒绝**：`{FOO}` 等未识别占位符直接返回解析错误，不会把未知文本
  盲发进密码框；裸 `{` 无闭合、裸 `}` 同样报错。
- **空字段警告**：模板引用了空 username 或空 password 时，`warn_only=true` 并写入
  `warnings`，解析仍成功（允许只填单个字段）。
- **空 TOTP**：
  - `allow_empty_totp=true`（默认）：丢弃 `{TOTP}`，并清除相邻作为字段分隔符的
    `TAB/ENTER`（前一个或紧随其后的分隔键）；
  - `allow_empty_totp=false`：TOTP 为空属于解析错误。
- **DELAY 边界**：负数、非数字、超过 5000ms 均报错；`0` 合法。
- **编码**：文本全程 UTF-8；Windows 发送前用 `MultiByteToWideChar(CP_UTF8)` 转
  UTF-16，按 UTF-16 code unit 逐个用 `KEYEVENTF_UNICODE` 发送，代理对可正确还原。

## JSON 序列化

- `SerializeActionsToJson(actions, redact=false)` / `SerializeResultToJson(...)`。
- `redact=true` 时 secret 文本（密码/TOTP）输出 `"***"`，**仅供日志**；
  明文 JSON 仅用于进程内 MethodChannel 预览，严禁写日志。
- 日志中只允许出现脱敏版本，避免密码落盘或进入崩溃报告。

## AutoTypeController 行为

### 线程模型（Windows）

- `Start()` 启动独立 worker 线程；线程内创建 message-only 窗口
  （`CreateWindowExW(HWND_MESSAGE, ...)`），`RegisterHotKey` 注册全局热键，
  `GetMessage` 循环接收 `WM_HOTKEY`，在该 worker 线程上触发回调。
- 不依赖修改 `Win32Window::WindowProc`；`SendInput` 在 worker 线程执行，避免阻塞
  Flutter UI 线程。
- `Stop()` 通过 `PostThreadMessageW(WM_QUIT)` 退出循环、反注册热键并 join 线程。

### 默认热键

`Ctrl+Alt+A`：`MOD_CONTROL|MOD_ALT`（`0x0003`），虚拟键 `0x41`（`'A'`），
可通过 `HotKeyConfig` 参数化。

### 触发与执行流程

1. 记录前台窗口 `GetForegroundWindow()`；
2. 取标题 `GetWindowTextW`（最长 1024 字符），取进程可执行文件名：
   `GetWindowThreadProcessId` → `OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION)`
   → `QueryFullProcessImageNameW`，取 basename（如 `chrome.exe`）；
3. **自窗口保护**：前台进程名与本进程一致时返回 `kSelfTarget`，不发送；
4. **匹配回调** `TargetMatcher(title, processName)`：返回 false 时返回
   `kMatcherRejected`，不盲发；
5. 隐藏本 App 窗口由调用方（回调内）完成；
6. `startup_delay_ms`（默认 200ms）后逐动作 `SendInput`，动作间
   `key_delay_ms`（默认 20ms）。
7. **Auto-Type 路径不写剪贴板。**

### 剪贴板条件清理（复制模式兜底）

- `RememberClipboardSecret(secret)`：记录调用方复制到剪贴板的秘密；
- `ClearClipboardIfSecretMatches()`：仅当剪贴板当前文本仍等于上次记录的秘密时
  才 `EmptyClipboard()`；其他内容一律保留。

## 权限与系统限制（如实说明）

- **全局热键不需要 UAC**：`RegisterHotKey` 普通用户即可注册。
- **UIPI 拦截**：若前台目标是**提升权限（管理员）窗口**，而松匣以普通权限运行，
  `SendInput` 键盘注入会被 UIPI（User Interface Privilege Isolation）拦截，
  动作发不进去；受保护的系统进程同理。此时应向用户明确提示“目标以管理员权限
  运行，需以相同权限启动松匣”，不要静默失败。
- **匹配注意点**：匹配依据窗口标题模式 + 进程可执行文件名；标题可能随页面变化，
  规则配置需覆盖常用目标。自窗口保护防止把密码打进松匣自身界面。
- 热键冲突：系统其他程序已注册同一组合时，`RegisterHotKey` 失败，
  返回 `kHotKeyRegistrationFailed`，由 Flutter 侧提示更换热键。

## MethodChannel 设计建议（供集成代理接线）

通道名建议：`pinevault/auto_type`，全部字符串以 UTF-8 传递。

| 方法 | 参数 | 返回 / 说明 |
| --- | --- | --- |
| `registerHotkey` | `modifiers`, `virtualKey`, `hotkeyId`（可选） | `ok` / 错误码；失败码 `hotkey_registration_failed` |
| `unregisterHotkey` | — | 停止 worker 线程、反注册 |
| `parseTemplate` | `template`, `username`, `password`, `totp` | 解析后的动作 JSON + `warnings`；预览用明文 |
| `runAutoType` | 动作 JSON（或模板 + 字段值） | 在前台窗口执行；结果状态见下 |
| `setMatcher` | 条目列表 `[{titlePattern, processName}]` | 原生侧保存 `TargetMatcher`，热键触发时逐条目匹配 |
| `rememberClipboardSecret` | `secret` | 记录复制模式秘密 |
| `clearClipboardIfSecretMatches` | — | 条件清空剪贴板 |

状态码映射：`kOk` → `ok`；`kNotSupported` → `not_supported_on_this_platform`；
`kAlreadyRunning` → `already_running`；`kHotKeyRegistrationFailed` →
`hotkey_registration_failed`；`kForegroundUnavailable` →
`foreground_unavailable`；`kSelfTarget` → `self_target`；`kMatcherRejected` →
`matcher_rejected`；`kExecutionFailed` → `execution_failed`。

接线时序建议：热键回调内 → （1）隐藏松匣窗口；（2）解析当前条目模板；
（3）`RunAgainstForeground(actions, matcher)`；（4）按结果向 UI 回传状态。
回调运行在 worker 线程，回传 Flutter 需走标准平台线程机制。

## 本机单测（macOS / Linux）

```sh
clang++ -std=c++17 -Wall -Wextra \
  -I windows/runner/auto_type \
  windows/runner/auto_type/auto_type_template.cpp \
  windows/runner/auto_type/auto_type.cpp \
  windows/runner/auto_type/test/template_test.cpp \
  -o /tmp/pinevault_auto_type_test \
  && /tmp/pinevault_auto_type_test \
  && rm /tmp/pinevault_auto_type_test
```

非 Windows 分支下 `auto_type.cpp` 全部为空桩，参与编译以保证跨平台构建不错；
断言只覆盖模板解析器行为。
