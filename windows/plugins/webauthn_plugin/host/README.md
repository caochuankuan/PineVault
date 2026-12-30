# `host/` — EXE server 宿主与启动器辅助层

本目录与 `src/`（核心 COM/C++ 实现）分开维护，只承载官方 MSIX COM 进程外服务器
（EXE server）的进程入口与宿主注册命令。对应官方样例：

- 样例仓库：https://github.com/microsoft/Windows-classic-samples/tree/main/Samples/PasskeyManager
- EXE server 启动 / 类工厂注册：`cpp/App.xaml.cpp`（`wWinMain`、`App::RegisterPluginClassFactory`）
- 平台注册：`cpp/PluginManagement/PluginRegistrationManager.cpp`（`RegisterPlugin` / `UnregisterPlugin`）

## 文件

| 文件 | 作用 |
|---|---|
| `host_main.cpp` | 同一二进制按命令行参数分两种用途：COM EXE server 模式；`--register` / `--unregister` 宿主注册命令 |

## 命令行接口

| 调用 | 行为 | 对照样例 |
|---|---|---|
| `-Embedding` 或 `-PluginActivated` | COM 进程外服务器：`CoInitializeEx(STA)` → `CoInitializeSecurity(...)` → `CoRegisterClassObject(CLSCTX_LOCAL_SERVER, REGCLS_MULTIPLEUSE)` → 消息循环 | `App.xaml.cpp::OnLaunched` 后台分支 / `RegisterPluginClassFactory` |
| `--register [clsid]` | 运行时解析 `webauthn.dll`（回退 `WebAuthnPlugin.dll`），调用 `WebAuthNPluginAddAuthenticator`，填充名称、CLSID、CBOR `authenticatorInfo`、RP id 列表；成功后用 `WebAuthNPluginFreeAddAuthenticatorResponse` 释放响应 | `PluginRegistrationManager.cpp::RegisterPlugin` |
| `--unregister [clsid]` | 调用 `WebAuthNPluginRemoveAuthenticator(REFCLSID)` | `PluginRegistrationManager.cpp::UnregisterPlugin` |

未显式传 CLSID 时使用 `host_main.cpp` 内的占位 CLSID；发布前该值必须与
`src/` 实现的 `kPluginClsid`、`Package.appxmanifest` 的 `com:Class Id`、
AddAuthenticator 选项的 `rclsid` 四处同步替换为正式 GUID。

## 核心工厂对接

`src/plugin_exports.cpp` 已导出供 EXE server 复用的两个 `extern "C"` 工厂契约。
`host_main.cpp` 用编译宏 `PV_CORE_FACTORY_AVAILABLE` 选择对接方式，该宏由 CMake
选项 `PV_PLUGIN_CORE_FACTORY` 控制（**默认 ON**）：

- **默认（`PV_PLUGIN_CORE_FACTORY=ON`）**：调用 `src/` 提供的工厂函数创建真实
  COM 类工厂；SDK 头文件不可用的降级构建里工厂返回 `E_NOTIMPL`。
- **`PV_PLUGIN_CORE_FACTORY=OFF`**：回退到本文件内置的 `HostFallbackFactory`
  骨架，`CreateInstance` 返回 `CLASS_E_CLASSNOTAVAILABLE`，仅把进程与 COM
  注册骨架跑起来。

`src/` 侧导出的两个 `extern "C"` 函数：

  ```c
  // 返回插件 CLSID（与 manifest Class Id、AddAuthenticator rclsid 一致）。
  const GUID* pv_webauthn_plugin_get_clsid(void);

  // 等价于 DllGetClassObject：按 riid 返回 IClassFactory。
  HRESULT pv_webauthn_plugin_create_class_factory(REFIID riid, void** out);
  ```

## `authenticatorInfo` CBOR

`--register` 填充的 `pbAuthenticatorInfo` 是 CTAP2 `authenticatorGetInfo` 的 CBOR
字节流，模板取自官方样例 `PluginRegistrationManager.cpp`，解码为：

```text
{1: ["FIDO_2_0", "FIDO_2_1"],
 2: ["prf", "hmac-secret"],
 3: h'<AAGUID 16 字节>',
 4: {"rk": true, "up": true, "uv": true},
 9: ["internal"],
 10: [{"alg": -7, "type": "public-key"}]}
```

AAGUID（key 3）当前为 16 个 `0x00` 占位，正式发布前替换为已登记的 AAGUID。

## 未实测声明

本机为 macOS，无 Windows SDK / MSVC / `pwsh` / `cmake`：本文件仅做了非 Windows
桩的语法编译与静态检查，**未在 Windows 上编译、链接或运行**；COM 激活、
AddAuthenticator / RemoveAuthenticator 的实际行为以 Win11 24H2（build
26100.6725+）/ 25H2（26200.6725+）实机验证为准。
