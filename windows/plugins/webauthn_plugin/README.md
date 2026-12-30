# PineVault（松匣）Windows WebAuthn 第三方 Authenticator 插件

本目录承载 PineVault 在 Windows 11 上的 WebAuthn 第三方 Passkey 插件实现：实现
`IPluginAuthenticator` COM 接口，把浏览器 / 原生应用发起的 WebAuthn 仪式转发到本机
松匣主应用，由本地加密库完成凭据选择与签名，再把断言返回给平台。

> **代码归属**：`src/`、`include/`、`tests/` 下的核心 COM/C++ 源码由并行代理
> `WinWebAuthnCore` 编写；本目录的 `CMakeLists.txt`、`host/`、`packaging/` 与
> `scripts/windows/` 下的打包/安装脚本及本 README 由配置侧维护。本侧不修改
> `src/`、`include/`、`tests/`。

---

## ⚠️ 两条路径：官方路径（推荐）与实验性路径（备用）

### A. 官方支持路径：MSIX COM 进程外 EXE server + `WebAuthNPluginAddAuthenticator`（推荐）

对照微软官方样例 **PasskeyManager** 与 Learn 文档核实，这是公开文档记载的形态：

- 插件是 **MSIX 打包、`runFullTrust` 的桌面应用**；
- COM 类在 `Package.appxmanifest` 的 `windows.comServer` / `com:ExeServer` 中声明，
  即**进程外本地服务器（EXE server）**；进程被 COM 以清单指定的激活参数启动后，
  调用 `CoRegisterClassObject(..., CLSCTX_LOCAL_SERVER, REGCLS_MULTIPLEUSE, ...)`；
- 对平台的注册由宿主/主应用进程运行时调用 `WebAuthNPluginAddAuthenticator`
  完成，注销对应 `WebAuthNPluginRemoveAuthenticator(REFCLSID)`；
- 打包清单模板：`packaging/Package.appxmanifest.template`；
- EXE server 入口与注册命令：`host/host_main.cpp`（见 `host/README.md`）；
- 打包 / 安装脚本：`scripts/windows/package_webauthn_plugin_msix.ps1`、
  `scripts/windows/install_dev_webauthn_plugin.ps1`。

> 样例真实流程：EXE 后台激活分支只挂起类工厂等待仪式回调；`AddAuthenticator`
> 由交互式应用的 Register 按钮触发（样例 `MainPage.xaml.cpp` →
> `PluginRegistrationManager.cpp::RegisterPlugin`）。本仓库等价命令为
> `pinevault_webauthn_server.exe --register <clsid>`。

### B. 实验性路径：裸 InProc DLL + `InprocServer32`（未被官方文档记载，仅研究备用）

`scripts/windows/register_webauthn_plugin.ps1` / `unregister_webauthn_plugin.ps1`
写入的是经典本地 COM 注册（`HKLM\SOFTWARE\Classes\CLSID\{...}\InprocServer32`）。
**公开 Learn 文档未记载**面向“裸 InProc DLL”的 WebAuthn 插件注册路径；脚本也不调用
`WebAuthNPluginAddAuthenticator`。该路径能否端到端跑通：**公开资料未确认，以实机
验证为准**，仅保留作研究参考，不要用于正式分发。

---

## 1. 架构（官方 EXE server 形态）

```
┌──────────────┐   WebAuthn/FIDO2 仪式   ┌──────────────────────────────┐
│ 浏览器 / 原生  │ ─────────────────────▶ │ Windows 平台 WebAuthn API      │
│ Relying Party │ ◀───────────────────── │ （Platform WebAuthn）         │
│ Chrome/Edge   │   注册/登录断言          └───────────────┬──────────────┘
└──────────────┘                                       │ COM 激活（MSIX ExeServer）
                                                       ▼
                                        ┌──────────────────────────────────┐
                                        │ pinevault_webauthn_server.exe    │
                                        │  EXE server：注册 IClassFactory，  │
                                        │  转发 IPluginAuthenticator 仪式： │
                                        │  MakeCredential / GetAssertion /  │
                                        │  CancelOperation / GetLockStatus │
                                        └───────────────┬──────────────────┘
                                    UV 用户验证（Windows Hello）│ 本地 IPC
                                        ┌──────────────▼──────────────────┐
                                        │ PineVault 松匣主应用（本地进程）  │
                                        │  凭据选择 / 本地加密库签名 / 解锁 │
                                        └──────────────────────────────────┘
```

- **UV（用户验证）**：可通过 `WebAuthNPluginPerformUserVerification` 走 Windows
  Hello 完成本机验证；是否解锁本地库由主应用策略决定。
- **本地 IPC**：插件不持久化主密码，凭据与签名能力都在松匣主应用侧；二者通过
  本机通道通信（具体通道以核心源码为准）。
- **断言返回**：签名完成后经平台 WebAuthn 路径返回给调用方，插件不直接联网。

### 1.1 仪式实现状态（MakeCredential / GetAssertion）

- **GetAssertion（登录断言）**：中立 CTAP2 CBOR 通路已打通并经自测覆盖
  （`tests/get_assertion_cbor_flow_test.cpp`，62 项断言）；UV 经
  `IUvBridge` 委托 Windows Hello，签名经 `ICryptoBridge::SignAssertion` 交给
  已解锁的宿主金库，插件内不持有明文私钥。
- **MakeCredential（注册凭据）**：中立 CTAP2 CBOR 通路已打通并经自测覆盖
  （`tests/make_credential_cbor_flow_test.cpp`，108 项断言）。流程完成
  请求解析 → 字段校验（clientDataHash 32B、rpId、user.id ≤64B、ES256
  `-7` 算法）→ excludeList 去重检查 → UV 委托 → 宿主密钥生成桥
  （`IMakeCredentialGenerator::GenerateCredential`）→ COSE EC2 P-256
  公钥校验 → 组装 authenticatorData（含 attested credential data）→ 编码
  `fmt="none"` 的 attestation 响应。
- **尚未在 Windows 实机接线的部分**：
  - 默认 Stub 密码学桥未接真实宿主密钥源；`GenerateCredential` 未接线时
    流程诚实返回 `NotImpl`（COM `E_NOTIMPL`），不伪造 credentialId、公钥
    或假成功。真实 P-256 密钥生成 / 私钥句柄仍需宿主金库经命名管道 IPC
    接入后在 Windows 实机验证。
  - 平台请求签名（operation request signature）的 UV 签名校验尚未接入；
    AAGUID 暂无企业分配，attested credential data 中使用全 0 16B AAGUID
    （CTAP2 none attestation 惯例），正式发布前需替换为已登记的产品
    AAGUID。
  - 上述通路当前仅在 macOS/Linux 宿主侧用桩桥与 mock 桥实测；Win11
    24H2 + SDK 10.0.26100.7175+ 的 MSVC 编译链接、COM 激活与浏览器端到端
    流程尚未实机跑通。


> **CTAP2 线上 CBOR 键规则（已按官方规范核对修正并实测）**：`authenticatorMakeCredential` / `authenticatorGetAssertion` 顶层命令参数与响应 map 使用整数键（MakeCredential 请求 1–5、7–9：`excludeList=0x05`、`options=0x07`；GetAssertion 请求 `options=0x05`；MakeCredential 响应 `1=fmt, 2=authData, 3=attStmt`；GetAssertion 响应 `1=credential, 2=authData, 3=signature, 4=user`）。而 `rp` / `user` / `pubKeyCredParams` / `PublicKeyCredentialDescriptor` / `options` 等由 WebAuthn DOM 对象经 JSON-to-CBOR 转换的内部 map **使用字符串键**（`"id"`、`"name"`、`"displayName"`、`"type"`、`"alg"`、`"uv"`），且 `options.uv` 为布尔值而非 `"required"` 字符串。COM 入口同时校验 `requestType == WEBAUTHN_PLUGIN_REQUEST_TYPE_CTAP2_CBOR`。依据：https://fidoalliance.org/specs/fido-v2.1-ps-20210615/fido-client-to-authenticator-protocol-v2.1-ps-20210615.html#authenticatorMakeCredential （§6.1/§6.2/§10.3 示例与 §11 编码规则）与 https://github.com/microsoft/Windows-classic-samples/blob/main/Samples/PasskeyManager/cpp/PluginAuthenticator/PluginAuthenticatorImpl.cpp 。
## 2. 官方要求（已核实，附来源）

### 2.1 系统与 SDK 门槛

依据官方 PasskeyManager 样例 README 与 Learn 文档：

- **操作系统**
  - Windows 11 24H2：Build 26100，Revision（UBR）>= 6725；或
  - Windows 11 25H2：Build 26200，Revision（UBR）>= 6725。
- **Windows SDK**：10.0.26100.7175 或更高。

在 PowerShell 中查看当前版本：

```powershell
[Environment]::OSVersion.Version          # Major.Minor.Build.Revision
winver                                     # 图形界面核对
Get-ChildItem 'C:\Program Files (x86)\Windows Kits\10\Include' | Select-Object Name
```

### 2.2 已核实的 API 签名与结构

- `WebAuthNPluginAddAuthenticator`（webauthnplugin.h）：

  ```c
  HRESULT WebAuthNPluginAddAuthenticator(
      PCWEBAUTHN_PLUGIN_ADD_AUTHENTICATOR_OPTIONS pOptions,
      PWEBAUTHN_PLUGIN_ADD_AUTHENTICATOR_RESPONSE* ppResponse);
  ```

  选项结构（字段名/顺序对照 Learn）：

  ```c
  typedef struct _WEBAUTHN_PLUGIN_ADD_AUTHENTICATOR_OPTIONS {
      LPCWSTR pwszAuthenticatorName;
      REFCLSID rclsid;
      LPCWSTR pwszPluginRpId;
      LPCWSTR pwszLightThemeLogoSvg;
      LPCWSTR pwszDarkThemeLogoSvg;
      DWORD   cbAuthenticatorInfo;
      const BYTE* pbAuthenticatorInfo;
      DWORD   cSupportedRpIds;
      const LPCWSTR* ppwszSupportedRpIds;
  } WEBAUTHN_PLUGIN_ADD_AUTHENTICATOR_OPTIONS;
  ```

  响应体由 `WebAuthNPluginFreeAddAuthenticatorResponse` 释放；样例读取
  `pbOpSignPubKey` / `cbOpSignPubKey`（操作签名公钥）。
- `WebAuthNPluginRemoveAuthenticator`：

  ```c
  HRESULT WebAuthNPluginRemoveAuthenticator(REFCLSID rclsid);
  ```

- 样例对平台 API 的加载方式：`LoadLibraryExW(L"webauthn.dll", ...)` 后按名
  `GetProcAddress` 延迟解析（样例 `DelayLoad.h`）；Learn Requirements 标注
  Library=`WebAuthnPlugin.Lib`、DLL=`WebAuthnPlugin.dll`。

### 2.3 签名与打包（公开资料能确认 / 不能确认的部分）

- **已确认**：官方样例以 MSIX 包形式发布；MSIX 正常分发场景需要受信任签名。
- **公开资料未确认**：浏览器 / WebAuthn 平台是否对插件二进制本身强制 Authenticode
  签名级别；未打包（裸 DLL / EXE）插件能否被平台直接激活；自签证书在本机测试
  流程中能否被接受。以上以实机验证为准，本仓库不把任何未公开的注册表键路径或
  签名要求写成官方事实。

## 3. 构建（Windows / VS 2022）

前置：Visual Studio 2022（含 C++ 桌面开发）、Windows SDK >= 10.0.26100.7175。

在 **VS 2022 Developer PowerShell** 中：

```powershell
cd windows\plugins\webauthn_plugin
cmake -B build -A x64
cmake --build build --config Release
```

产物（`build\Release\`）：

| 目标 | 产物 | 说明 |
|---|---|---|
| `pinevault_webauthn_server` | `pinevault_webauthn_server.exe` | **官方路径**：MSIX COM EXE server + 宿主注册命令 |
| `pinevault_webauthn_plugin` | `pinevault_webauthn_plugin.dll` | 实验性 InProc DLL（路径 B，研究备用） |

可选 CMake 开关：

| 开关 | 默认 | 说明 |
|---|---|---|
| `PV_BUILD_PLUGIN_TESTS` | OFF | 编译 `tests/core_test.cpp` 自测可执行文件（仅 Windows） |
| `PV_COM_DEF_EXPORT` | ON | 源码未自带 `__declspec(dllexport)` 时生成 `.def` 导出 COM 入口 |
| `PV_PLUGIN_CORE_FACTORY` | ON | EXE server 对接 `src/` 导出的 extern C 类工厂契约（见 `host/README.md`）；OFF 时回退宿主内置骨架 |

MSVC 选项：`/W4 /utf-8 /EHsc /permissive-`，C++17。链接系统库：
`webauthn ole32 oleaut32 advapi32 bcrypt crypt32 user32`；插件管理 API 在
`host_main.cpp` 中运行时按名解析，未强制链接 `WebAuthnPlugin.lib`。

## 4. 打包与安装（官方 MSIX 路径）

### 4.1 打包 MSIX

```powershell
cd scripts\windows
.\package_webauthn_plugin_msix.ps1 -SkipSigning
# 或显式指定：
.\package_webauthn_plugin_msix.ps1 `
  -BuildDir ..\..\windows\plugins\webauthn_plugin\build\Release `
  -Publisher "CN=PineVaultDev" -Version 1.0.0.0 -SkipSigning
```

脚本读取 `packaging/Package.appxmanifest.template`，替换 CLSID / Publisher /
版本 / EXE 文件名等占位符，生成 staging 目录下的 `AppxManifest.xml`，调用 SDK
`MakeAppx.exe` 打包。常用参数：

| 参数 | 说明 |
|---|---|
| `-BuildDir` | 含 `pinevault_webauthn_server.exe` 的 Release x64 目录 |
| `-OutDir` | MSIX 输出目录 |
| `-Publisher` | `CN=...`，必须与签名证书 Subject 一致，默认 `CN=PineVaultDev` |
| `-Version` | 四段式包版本，默认 `1.0.0.0` |
| `-Clsid` | 插件 COM 类 GUID（须与 src/ 工厂 CLSID、清单 `com:Class Id` 一致） |
| `-CertificateThumbprint` | 代码签名证书 SHA1 指纹；省略则不签名 |
| `-SkipSigning` | 跳过签名（仅本机测试） |

### 4.2 安装开发包

```powershell
.\install_dev_webauthn_plugin.ps1
# 或指定 MSIX：
.\install_dev_webauthn_plugin.ps1 -MsixPath .\out\PineVault.WebAuthnPlugin_1.0.0.0_x64.msix
```

脚本做 `Add-AppxPackage` 安装并用 `Get-AppxPackage` 核验包已就位。

### 4.3 平台注册与启用

样例中 `AddAuthenticator` 由应用 Register 按钮触发；本仓库等价流程：

```powershell
# 在含 pinevault_webauthn_server.exe 的目录运行：
.\pinevault_webauthn_server.exe --register <clsid>
# 注销：
.\pinevault_webauthn_server.exe --unregister <clsid>
```

首次注册后插件处于 disabled 状态，需到 **设置 > 账户 > 密码（Passkeys）> 高级选项**
中启用（样例 README：Settings > Accounts > Passkeys > Advanced Options）。

### 4.4 无正式 Authenticode 证书时的自签测试流程（仅本机，勿用于分发）

```powershell
# 1. 生成代码签名自签证书（当前用户存储）
New-SelfSignedCertificate -Type CodeSigningCert -Subject "CN=PineVaultDev" `
  -KeyUsage DigitalSignature -CertStoreLocation Cert:\CurrentUser\My

# 2. 取指纹，打包时传入：
#    .\package_webauthn_plugin_msix.ps1 -CertificateThumbprint <SHA1>

# 3. 自签证书需先导入受信任人员（管理员 PowerShell）：
#    Export-Certificate -Cert <cert> -FilePath .\pinevault-dev.cer
#    Import-Certificate -FilePath .\pinevault-dev.cer `
#      -CertStoreLocation Cert:\LocalMachine\TrustedPeople
```

无证书时也可开启**开发者模式**后直接 `Add-AppxPackage` 安装未签名包；能否被
WebAuthn 平台接受**以实机验证为准**。

## 5. 实验性 InProc DLL 路径（备用，非官方）

> 以下脚本对应路径 B；公开 Learn 文档未记载该注册形态，仅作研究参考。

```powershell
cd scripts\windows
powershell -ExecutionPolicy Bypass -File .\register_webauthn_plugin.ps1
# 注销：
powershell -ExecutionPolicy Bypass -File .\unregister_webauthn_plugin.ps1
```

脚本检查 DLL 存在、系统版本、`Get-AuthenticodeSignature` 签名状态后写入
`HKLM:\SOFTWARE\Classes\CLSID\{...}` 与 `InprocServer32`（`ThreadingModel=Both`）；
**不调用** `WebAuthNPluginAddAuthenticator`。平台级注销仍需宿主进程调用
`WebAuthNPluginRemoveAuthenticator`。

## 6. 真机 / 虚拟机测试步骤

1. **环境**：Win11 24H2（26100.6725+）或 25H2（26200.6725+），SDK 满足门槛。
2. **打包安装**：按第 4 节打包 MSIX 并安装；必要时先完成自签证书信任。
3. **主应用就位**：启动松匣主应用，确保本地 IPC 通道可用、库处于已解锁或可解锁状态。
4. **平台注册**：运行 `--register`，在设置的 Passkeys 高级选项中确认插件出现并启用。
5. **浏览器测试**：Chrome / Edge 打开 https://webauthn.io/ ，执行注册（Create a
   new passkey）与登录（Authenticate），在 Authenticator 列表中选择松匣 Passkey
   Authenticator；观察插件弹窗、Windows Hello 验证与断言返回是否成功。
6. **签名核验**：

   ```powershell
   Get-AuthenticodeSignature -FilePath <插件二进制>
   certutil -hashfile <插件二进制> SHA256
   ```

7. **日志排查**：事件查看器 **Windows 日志 → 应用程序** 按时间/来源筛选。
   **公开资料未确认** WebAuthn 插件存在专用事件日志通道，本仓库不编造专用通道名。

## 7. 未实测 / 待确认清单

- 本插件**未在 Windows MSVC 环境编译、链接与运行**；当前开发机为 macOS，无 MSVC、
  Windows SDK、`pwsh`、`cmake`。已做的静态检查：XML 模板可被解析、C++ 非 Windows
  桩可语法编译、CMake / PowerShell 括号与目标引用静态核对。
- 裸 InProc DLL 形态能否被 WebAuthn 平台激活：**公开资料未确认，待实机验证**。
- 无签名 / 自签二进制在浏览器 WebAuthn 流程中是否被接受：**公开资料未确认，待实机验证**。
- `--register` 填充的名称、AAGUID、Logo、RP id 列表与 CBOR `authenticatorInfo`
  为样例模板占位；正式发布前需替换为已登记的 AAGUID 与自有 Logo。
- 事件查看器专用日志通道名：**公开资料未确认**，未在文档中写明。

## 8. 官方来源

- WebAuthn APIs 概述（Passkey Managers 章节）：
  https://learn.microsoft.com/en-us/windows/security/identity-protection/hello-for-business/webauthn-apis
- Passkey Manager 官方样例（OS/SDK 门槛、打包与注册流程）：
  https://learn.microsoft.com/en-us/samples/microsoft/windows-classic-samples/passkeymanager/
- 样例源码仓库：
  https://github.com/microsoft/Windows-classic-samples/tree/main/Samples/PasskeyManager
- 样例清单（XML 结构 / 命名空间 / ExeServer 声明）：
  https://github.com/microsoft/Windows-classic-samples/blob/main/Samples/PasskeyManager/cpp/Package.appxmanifest
- 样例 EXE server 启动与类工厂注册：
  https://github.com/microsoft/Windows-classic-samples/blob/main/Samples/PasskeyManager/cpp/App.xaml.cpp
- 样例平台注册 / 注销（AddAuthenticator 选项填充、CBOR 模板）：
  https://github.com/microsoft/Windows-classic-samples/blob/main/Samples/PasskeyManager/cpp/PluginManagement/PluginRegistrationManager.cpp
- WebAuthn Win32 API 索引：
  https://learn.microsoft.com/en-us/windows/win32/api/_webauthn/
- `IPluginAuthenticator` 接口：
  https://learn.microsoft.com/en-us/windows/win32/api/pluginauthenticator/nn-pluginauthenticator-ipluginauthenticator
- `WEBAUTHN_PLUGIN_ADD_AUTHENTICATOR_OPTIONS`：
  https://learn.microsoft.com/en-us/windows/win32/api/webauthnplugin/ns-webauthnplugin-webauthn_plugin_add_authenticator_options
- `WebAuthNPluginAddAuthenticator`：
  https://learn.microsoft.com/en-us/windows/win32/api/webauthnplugin/nf-webauthnplugin-webauthnpluginaddauthenticator
- `WebAuthNPluginRemoveAuthenticator`：
  https://learn.microsoft.com/en-us/windows/win32/api/webauthnplugin/nf-webauthnplugin-webauthnpluginremoveauthenticator
