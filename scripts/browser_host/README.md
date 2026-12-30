# PineVault Native Messaging Host 安装 / 卸载脚本

本目录负责把 PineVault 浏览器扩展对应的 **Native Messaging Host** 注册到本机浏览器，
并在卸载时只清理本 Host 对应的文件与注册表项。

- Host 固定名称：`app.pinevault.bridge`
- 通信类型：`stdio`（浏览器通过 stdin/stdout 收发 4 字节小端长度头 + JSON 帧）
- 覆盖浏览器：Google Chrome、Microsoft Edge、Chromium、Brave、Firefox
- 跨平台实现：`install_native_host.py`（Python 3.9+ 标准库，Windows 注册表走标准库 `winreg`）；
  macOS / Windows 各提供薄封装脚本。

## 目录文件

| 文件 | 作用 |
| --- | --- |
| `install_native_host.py` | 跨平台安装 / 卸载主实现（`--uninstall` 进入卸载模式）。 |
| `install_macos.sh` | macOS 安装入口，转发参数给 Python 安装器。 |
| `uninstall_macos.sh` | macOS 卸载入口。 |
| `install_windows.ps1` | Windows 安装脚本（HKCU 注册表 + manifest JSON + `.cmd` wrapper）。 |
| `uninstall_windows.ps1` | Windows 卸载脚本。 |
| `../../native/browser_host/manifest/app.pinevault.bridge.json.template` | Chromium manifest 模板（占位符见下）。 |

## 浏览器注册位置

### macOS（默认根目录 `~/Library/Application Support/`，`--user-base` 可重定向）

| 浏览器 | manifest 目录 |
| --- | --- |
| Chrome | `Google/Chrome/NativeMessagingHosts/` |
| Chrome Beta | `Google/Chrome Beta/NativeMessagingHosts/`（默认不写，`--browser chrome_beta`） |
| Chrome Canary | `Google/Chrome Canary/NativeMessagingHosts/`（默认不写，`--browser chrome_canary`） |
| Edge | `Microsoft Edge/NativeMessagingHosts/` |
| Chromium | `Chromium/NativeMessagingHosts/` |
| Brave | `BraveSoftware/Brave-Browser/NativeMessagingHosts/` |
| Firefox | `Mozilla/NativeMessagingHosts/` |

每个目录下写 `<HostName>.json`，即 `app.pinevault.bridge.json`。

### Windows

- manifest JSON 集中放在 `%LOCALAPPDATA%\PineVault\NativeMessagingHosts\app.pinevault.bridge.json`。
- HKCU 注册表项 `(Default)` 值指向该 manifest：

| 浏览器 | 注册表路径（`HKCU`） |
| --- | --- |
| Chrome | `Software\Google\Chrome\NativeMessagingHosts\app.pinevault.bridge` |
| Edge | `Software\Microsoft\Edge\NativeMessagingHosts\app.pinevault.bridge` |
| Chromium | `Software\Chromium\NativeMessagingHosts\app.pinevault.bridge` |
| Brave | `Software\BraveSoftware\Brave-Browser\NativeMessagingHosts\app.pinevault.bridge` |
| Firefox | `Software\Mozilla\NativeMessagingHosts\app.pinevault.bridge` |

> 全部写 HKCU，不写 HKLM，不需要管理员权限。卸载只删除上面的 Host 子键，
> 不删浏览器厂商父键。

### Linux（尽力支持，`--user-base` 重定向到 `~/.local/share`）

Chrome `google-chrome/NativeMessagingHosts`、Edge `microsoft-edge/...`、
Chromium `chromium/...`、Brave `BraveSoftware/Brave-Browser/...`、
Firefox `~/.mozilla/native-messaging-hosts/`。

## 扩展 ID 解析

### Chromium 家族（`allowed_origins`）

manifest 白名单必须是精确的 `chrome-extension://<32 字符 ID>/`，**不允许通配符 `*`**。
ID 解析顺序：

1. `--extension-id <ID>`（可重复传多个）；
2. `browser-extension/manifest.json` 顶层 `id`（32 字符）；或其 `key` 字段
   （base64 DER 公钥 → SHA-256 前 16 字节 → `0-9a-p`）推导；
3. `--dev-default`：使用 32 个 `a` 的开发占位 ID（仅调试用）；
4. 都无法得到合法 ID 时，安装器报错并提示用 `--extension-id` 指定。

### Firefox（`allowed_extensions`）

Firefox manifest 不用 `allowed_origins`，而用：

```json
"allowed_extensions": ["pinevault@extension.local"]
```

gecko id 从 `browser-extension/manifest.firefox.json` 的
`browser_specific_settings.gecko.id` 读取，缺失时回退到 `pinevault@extension.local`。

## IPC 端点 / token 与 wrapper

安装时会把真实二进制复制到用户数据目录 `bin/`，并生成一层 wrapper 启动脚本，
wrapper 用 `exec`（macOS/Linux）或子进程（Windows `.cmd`）把 stdin/stdout
管道原样交给真实二进制，同时通过环境变量暴露主 App IPC 位置。

数据目录（与主 App 约定一致）：

| 平台 | 数据目录 |
| --- | --- |
| macOS | `~/Library/Application Support/PineVault/` |
| Windows | `%LOCALAPPDATA%\PineVault\` |
| Linux | `~/.local/share/PineVault/` |

wrapper 与二进制 `main.rs` 的真实契约对齐：

- token 文件：`<data>/bridge_token`（macOS/Linux 由 wrapper 以 `--token-file=`
  传入；Windows 经 `PINEVAULT_BRIDGE_TOKEN_FILE` 环境变量传入）。
- 端点不在 wrapper 里覆盖，使用二进制内置 `default_endpoint()`：
  - Unix：`unix://$XDG_RUNTIME_DIR/pinevault_bridge.sock`（回退 `/tmp/pinevault_bridge.sock`）；
  - Windows：`pipe://\\.\pipe\pinevault_bridge`。
- 二进制支持的 CLI / 环境变量（见 `native/browser_host/src/origin_check.rs`、
  `protocol.rs`）：
  - CLI：`--endpoint=<scheme://...>`、`--token-file=<path>`、`--allowed-origins=<csv>`；
    位置参数为浏览器传入的扩展 origin。
  - 环境变量：`PINEVAULT_BRIDGE_TOKEN_FILE`、`PINEVAULT_ALLOWED_ORIGINS`。
  - 端点 scheme 与 `transport.rs` 对齐：`unix:///abs/path.sock`、
    `tcp://127.0.0.1:PORT`、`pipe://\\.\pipe\…`。

## 命令行参数

`install_native_host.py` 通用：

| 参数 | 说明 |
| --- | --- |
| `--uninstall` | 卸载模式：只删本 Host 的 manifest、wrapper、二进制与注册表值。 |
| `--platform {macos,windows,linux,auto}` | 目标平台，默认按当前系统探测。 |
| `--user-base <dir>` | 安装根目录重定向（测试用，避免污染真实浏览器目录）。 |
| `--dry-run` | 只打印动作，不写文件 / 注册表。 |
| `--binary <path>` | 真实二进制路径；默认 `native/browser_host/target/release/pinevault-native-host[.exe]`。 |
| `--extension-id <ID>` | Chromium 扩展 ID，可重复。 |
| `--dev-default` | 未提供 ID 时使用 32 个 `a` 的占位 ID。 |
| `--browser <name>` | 只写指定浏览器，可重复；默认 `chrome edge chromium brave firefox`。 |
| `--extension-manifest-dir <dir>` | 扩展 manifest 目录，默认 repo 内 `browser-extension/`。 |
| `--no-launchd` | 预留：当前不安装 launchd 自启动项。 |

## 使用示例

### macOS

```sh
# 真实安装（先编译好 native/browser_host/target/release/pinevault-native-host）
./scripts/browser_host/install_macos.sh --extension-id <32字符ID>

# 临时目录测试
./scripts/browser_host/install_macos.sh --user-base "$(mktemp -d)" \
    --binary /usr/bin/true --extension-id aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa

# 卸载
./scripts/browser_host/uninstall_macos.sh
```

### Windows

```powershell
# 安装
.\scripts\browser_host\install_windows.ps1 -ExtensionId aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa

# 临时目录 + dry-run
.\scripts\browser_host\install_windows.ps1 -UserBase $env:TEMP\pv-test `
    -Binary C:\true.exe -DryRun

# 卸载
.\scripts\browser_host\uninstall_windows.ps1
```

## 校验

- 生成的每个 manifest 都能被 `json.load` / `ConvertFrom-Json` 解析；
- Chromium manifest 的 `allowed_origins` 与传入 ID 一一对应，无通配符；
- wrapper 有可执行权限，macOS/Linux wrapper 通过 `bash -n` 语法检查；
- 卸载后临时根目录下本 Host 相关文件全部删除，且根目录外无新增文件。

## manifest 模板

`native/browser_host/manifest/app.pinevault.bridge.json.template` 为 Chromium 形态，
占位符：

- `{{HOST_PATH}}`：wrapper（macOS/Linux）或 `.cmd` wrapper（Windows）绝对路径；
- `{{EXTENSION_ID}}`：32 字符 Chromium 扩展 ID。

Firefox 形态把 `allowed_origins` 字段整体替换为 `allowed_extensions`（见上）。
