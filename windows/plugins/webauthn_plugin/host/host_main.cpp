/*
 * PineVault（松匣）WebAuthn 第三方 Authenticator — EXE server 宿主 / 启动器。
 *
 * 本文件与 src/（核心 COM/C++ 实现，由并行代理 WinWebAuthnCore 维护）分开，只承担
 * 官方 MSIX COM 进程外服务器（EXE server）的进程入口与宿主注册命令，不修改 src/、
 * include/、tests/ 中的任何文件。
 *
 * 官方机制（已对照微软 PasskeyManager 官方样例核实）：
 *   - 样例：https://github.com/microsoft/Windows-classic-samples/tree/main/Samples/PasskeyManager
 *   - EXE server 启动与类工厂注册：
 *       cpp/App.xaml.cpp  wWinMain / App::RegisterPluginClassFactory()
 *       https://raw.githubusercontent.com/microsoft/Windows-classic-samples/main/Samples/PasskeyManager/cpp/App.xaml.cpp
 *     流程：wWinMain -> init_apartment(STA) -> CoInitializeSecurity(...) ->
 *       被 COM 以清单 Arguments 启动后调用
 *       CoRegisterClassObject(CLSID, factory, CLSCTX_LOCAL_SERVER,
 *                             REGCLS_MULTIPLEUSE, &cookie)。
 *   - 平台注册（AddAuthenticator）：
 *       cpp/PluginManagement/PluginRegistrationManager.cpp::RegisterPlugin()
 *       https://raw.githubusercontent.com/microsoft/Windows-classic-samples/main/Samples/PasskeyManager/cpp/PluginManagement/PluginRegistrationManager.cpp
 *     样例中这是交互式应用的 Register 按钮触发；后台 EXE 激活模式只负责
 *     挂起类工厂、等待 WebAuthn 仪式回调。
 *   - API 签名（Learn，webauthnplugin.h）：
 *       HRESULT WebAuthNPluginAddAuthenticator(
 *           PCWEBAUTHN_PLUGIN_ADD_AUTHENTICATOR_OPTIONS,
 *           PWEBAUTHN_PLUGIN_ADD_AUTHENTICATOR_RESPONSE*);
 *       HRESULT WebAuthNPluginRemoveAuthenticator(REFCLSID);
 *       https://learn.microsoft.com/en-us/windows/win32/api/webauthnplugin/nf-webauthnplugin-webauthnpluginaddauthenticator
 *       https://learn.microsoft.com/en-us/windows/win32/api/webauthnplugin/nf-webauthnplugin-webauthnpluginremoveauthenticator
 *
 * 本启动器按命令行参数分两种用途：
 *   1) COM EXE server（被 MSIX 清单激活）：
 *        -Embedding | -PluginActivated
 *      初始化 COM 安全、注册类工厂、进入消息循环等待仪式回调。
 *   2) 宿主注册 / 注销命令：
 *        --register   [clsid]   调用 WebAuthNPluginAddAuthenticator
 *        --unregister [clsid]  调用 WebAuthNPluginRemoveAuthenticator
 *      打印 HRESULT 十六进制与可读描述。
 *
 * 核心工厂对接（需 src/ 侧补充的 extern C 契约）：
 *   当前 src/ 的 COM 类工厂在 plugin_exports.cpp 的匿名命名空间内（DllGetClassObject
 *   路径），尚未导出供 EXE server 复用的 C 接口。为避免硬编不存在的符号导致链接必败，
 *   本文件通过编译宏 PV_CORE_FACTORY_AVAILABLE 选择对接方式：
 *
 *     a) 定义 PV_CORE_FACTORY_AVAILABLE（CMake 选项 PV_PLUGIN_CORE_FACTORY=ON）：
 *        期望 src/ 提供以下两个 extern "C" 函数：
 *
 *          // 返回插件 CLSID（与 Package.appxmanifest 的 com:Class Id、
 *          // AddAuthenticator 选项的 rclsid 三者一致）。
 *          const GUID* pv_webauthn_plugin_get_clsid(void);
 *
 *          // 等价于 DllGetClassObject：按 riid 返回 IClassFactory。
 *          HRESULT pv_webauthn_plugin_create_class_factory(REFIID riid, void** out);
 *
 *     b) 未定义（默认）：使用本文件内置的 HostFallbackFactory 回退实现；
 *        其 CreateInstance 返回 CLASS_E_CLASSNOTAVAILABLE，仅用于把 EXE
 *        server 进程跑起来并完成 COM 注册骨架，真正的 MakeCredential /
 *        GetAssertion 仪式必须在 src/ 提供上述工厂接口后才可达。
 */

#ifndef _WIN32
// ============================================================================
// 非 Windows 桩：纯编译占位。本机 macOS 无 Windows SDK / MSVC，仅做语法编译。
// ============================================================================
#include <cstdio>
int main(int argc, char** argv) {
    (void)argc; (void)argv;
    std::printf("pinevault_webauthn_server: WebAuthn EXE server / host registration "
                "is Windows-only; this stub compiles on non-Windows.\n");
    return 0;
}
#else  // _WIN32

#include <windows.h>
#include <objbase.h>

#include <cstdio>
#include <cstring>
#include <new>
#include <string>
#include <vector>

// ---- SDK 头探测：现代 SDK 优先使用官方头，否则使用本文件内嵌的最小镜像声明 ----
#if defined(__has_include)
#  if __has_include(<webauthnplugin.h>) && __has_include(<pluginauthenticator.h>)
#    define PV_SDK_PLUGIN_HEADERS_AVAILABLE 1
#    include <webauthn.h>
#    include <webauthnplugin.h>
#    include <pluginauthenticator.h>
#  endif
#endif

// NTE_* 常量兜底（winerror.h / ncrypt.h 未定义时）。
#ifndef NTE_NOT_FOUND
#define NTE_NOT_FOUND ((HRESULT)0x80090011L)
#endif
#ifndef NTE_NOT_SUPPORTED
#define NTE_NOT_SUPPORTED ((HRESULT)0x8009001BL)
#endif
#ifndef NTE_USER_CANCELLED
#define NTE_USER_CANCELLED ((HRESULT)0x80090036L)
#endif
#ifndef NTE_EXISTS
#define NTE_EXISTS ((HRESULT)0x8009000FL)
#endif

#ifndef PV_SDK_PLUGIN_HEADERS_AVAILABLE
// 镜像声明（字段名/顺序/语义对照 Learn）：
// https://learn.microsoft.com/en-us/windows/win32/api/webauthnplugin/ns-webauthnplugin-webauthn_plugin_add_authenticator_options
typedef struct _PV_WEBAUTHN_PLUGIN_ADD_AUTHENTICATOR_OPTIONS {
    LPCWSTR pwszAuthenticatorName;
    REFCLSID rclsid;
    LPCWSTR pwszPluginRpId;
    LPCWSTR pwszLightThemeLogoSvg;
    LPCWSTR pwszDarkThemeLogoSvg;
    DWORD cbAuthenticatorInfo;
    const BYTE* pbAuthenticatorInfo;
    DWORD cSupportedRpIds;
    const LPCWSTR* ppwszSupportedRpIds;
} PV_WEBAUTHN_PLUGIN_ADD_AUTHENTICATOR_OPTIONS;

// 响应体最小镜像；完整定义在 SDK webauthnplugin.h。样例只读取
// pbOpSignPubKey / cbOpSignPubKey（操作签名公钥，用于校验平台请求签名）。
typedef struct _PV_WEBAUTHN_PLUGIN_ADD_AUTHENTICATOR_RESPONSE {
    DWORD cbOpSignPubKey;
    const BYTE* pbOpSignPubKey;
} PV_WEBAUTHN_PLUGIN_ADD_AUTHENTICATOR_RESPONSE;
#endif  // PV_SDK_PLUGIN_HEADERS_AVAILABLE

// ---------------------------------------------------------------------------
// 占位 CLSID。必须与 src/ 实现的 kPluginClsid、Package.appxmanifest 的
// com:Class Id、以及 AddAuthenticator 的 rclsid 完全一致；发布前用
// guidgen.exe / uuidgen 生成正式 GUID 后三处同步替换。
// 该占位值与 src/webauthn_compat.h 的 PV_PLUGIN_CLSID_PLACEHOLDER 对齐。
// ---------------------------------------------------------------------------
static const GUID kPluginClsidPlaceholder = {
    0xb5a1a000, 0x00a1, 0x40a1,
    {0x9a, 0x50, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01}
};

// 显示名（品牌：松匣；英文别名 PineVault Passkey）。
// 样例对照：PluginRegistrationManager.h c_pluginName = L"Contoso Passkey Manager"。
static const wchar_t kPluginName[] = L"松匣 Passkey (PineVault Passkey)";

// ---------------------------------------------------------------------------
// 运行时解析 webauthn.dll / WebAuthnPlugin.dll 中的插件导出。
// 官方样例 DelayLoad.h 即从 webauthn.dll（system32）LoadLibraryExW 解析导出，
// 不链接导入库；Learn Requirements 标注 Library=WebAuthnPlugin.Lib /
// DLL=WebAuthnPlugin.dll。两条路径都尝试，先 webauthn.dll 后 WebAuthnPlugin.dll。
// ---------------------------------------------------------------------------
typedef HRESULT(WINAPI* PFN_AddAuthenticator)(
    const void* /*PCWEBAUTHN_PLUGIN_ADD_AUTHENTICATOR_OPTIONS*/,
    void** /*PWEBAUTHN_PLUGIN_ADD_AUTHENTICATOR_RESPONSE**/);
typedef void(WINAPI* PFN_FreeAddResponse)(void*);
typedef HRESULT(WINAPI* PFN_RemoveAuthenticator)(REFCLSID);

namespace {

HRESULT LoadPluginDll(HMODULE& mod) {
    if (mod) return S_OK;
    mod = LoadLibraryExW(L"webauthn.dll", nullptr, LOAD_LIBRARY_SEARCH_SYSTEM32);
    if (!mod) {
        mod = LoadLibraryExW(L"WebAuthnPlugin.dll", nullptr,
                             LOAD_LIBRARY_SEARCH_SYSTEM32);
    }
    return mod ? S_OK : HRESULT_FROM_WIN32(GetLastError());
}

std::vector<BYTE> HexToBytes(const std::string& hex) {
    std::vector<BYTE> out;
    out.reserve(hex.size() / 2);
    for (size_t i = 0; i + 1 < hex.size(); i += 2) {
        auto nib = [](char c) -> int {
            if (c >= '0' && c <= '9') return c - '0';
            if (c >= 'a' && c <= 'f') return c - 'a' + 10;
            if (c >= 'A' && c <= 'F') return c - 'A' + 10;
            return -1;
        };
        int hi = nib(hex[i]), lo = nib(hex[i + 1]);
        if (hi < 0 || lo < 0) continue;
        out.push_back(static_cast<BYTE>((hi << 4) | lo));
    }
    return out;
}

// ---------------------------------------------------------------------------
// authenticatorInfo（CTAP2 authenticatorGetInfo CBOR）。
// 字节模板取自官方样例 PluginRegistrationManager.cpp::RegisterPlugin()，
// 出处：
//   https://raw.githubusercontent.com/microsoft/Windows-classic-samples/main/Samples/PasskeyManager/cpp/PluginManagement/PluginRegistrationManager.cpp
// 解码后的 CBOR 映射（样例注释原文）：
//   {1: ["FIDO_2_0", "FIDO_2_1"],
//    2: ["prf", "hmac-secret"],
//    3: h'<AAGUID 16 字节>',
//    4: {"rk": true, "up": true, "uv": true},
//    9: ["internal"],
//    10: [{"alg": -7, "type": "public-key"}]}
// 字段含义见 CTAP 2.0 authenticatorGetInfo：
//   https://fidoalliance.org/specs/fido-v2.0-ps-20190130/fido-client-to-authenticator-protocol-v2.0-ps-20190130.html#authenticatorGetInfo
//
// AAGUID（key 3）占位为 16 个 0 字节；正式发布前必须换成 FIDO Metadata
// 登记的 16 字节 AAGUID（样例 c_pluginAaguidBytes 同理占位待填）。
// ---------------------------------------------------------------------------
std::vector<BYTE> BuildAuthenticatorInfo() {
    // part1: A6(map 6) 01:82("FIDO_2_0","FIDO_2_1") 02:82("prf","hmac-secret")
    //        03:50(16 字节 AAGUID 起始)
    static const char* kPart1 =
        "A60182684649444F5F325F30684649444F5F325F31"
        "0282637072666B686D61632D7365637265740350";
    // part2: 04:A3(4:{"rk":true,"up":true,"uv":true}) 09:81("internal")
    //        0A:81(A2({"alg":-7,"type":"public-key"}))
    static const char* kPart2 =
        "04A362726BF5627570F5627576F509"
        "8168696E7465726E616C0A81A263616C672664747970656A7075626C69632D6B6579";

    std::vector<BYTE> info = HexToBytes(kPart1);
    // AAGUID 占位：16 个 0x00（big-endian，样例注释: big endian）。
    info.insert(info.end(), 16, 0x00);
    std::vector<BYTE> tail = HexToBytes(kPart2);
    info.insert(info.end(), tail.begin(), tail.end());
    return info;
}

const char* DescribeHr(HRESULT hr) {
    switch (hr) {
        case S_OK:                return "S_OK";
        case E_INVALIDARG:        return "E_INVALIDARG";
        case E_FAIL:              return "E_FAIL";
        case E_NOTIMPL:           return "E_NOTIMPL";
        case E_OUTOFMEMORY:      return "E_OUTOFMEMORY";
        case E_NOINTERFACE:       return "E_NOINTERFACE";
        case CLASS_E_CLASSNOTAVAILABLE: return "CLASS_E_CLASSNOTAVAILABLE";
        case NTE_NOT_FOUND:       return "NTE_NOT_FOUND";
        case NTE_EXISTS:          return "NTE_EXISTS";
        case NTE_NOT_SUPPORTED:   return "NTE_NOT_SUPPORTED";
        case NTE_USER_CANCELLED: return "NTE_USER_CANCELLED";
        default:                  return "unknown HRESULT";
    }
}

void PrintHr(const char* label, HRESULT hr) {
    std::printf("%s: HRESULT 0x%08X (%s)\n", label,
                 static_cast<unsigned>(hr), DescribeHr(hr));
}

// 解析 {xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx} 或裸 GUID 字符串。
bool ParseClsid(const wchar_t* text, CLSID& out) {
    if (!text || !*text) return false;
    return SUCCEEDED(CLSIDFromString(const_cast<LPWSTR>(text), &out));
}

// ---------------------------------------------------------------------------
// 内置回退类工厂：src/ 尚未导出 PV_CORE_FACTORY_AVAILABLE 契约时使用。
// 仅满足 IClassFactory 骨架；CreateInstance 不产生真实 IPluginAuthenticator。
// ---------------------------------------------------------------------------
class HostFallbackFactory : public IClassFactory {
public:
    HostFallbackFactory() : refCount_(1) {}

    HRESULT STDMETHODCALLTYPE QueryInterface(REFIID riid, void** object) override {
        if (!object) return E_INVALIDARG;
        *object = nullptr;
        if (IsEqualIID(riid, IID_IUnknown) || IsEqualIID(riid, IID_IClassFactory)) {
            *object = static_cast<IClassFactory*>(this);
            AddRef();
            return S_OK;
        }
        return E_NOINTERFACE;
    }
    ULONG STDMETHODCALLTYPE AddRef() override { return ++refCount_; }
    ULONG STDMETHODCALLTYPE Release() override {
        const ULONG n = --refCount_;
        if (n == 0) delete this;
        return n;
    }
    HRESULT STDMETHODCALLTYPE CreateInstance(IUnknown*, REFIID, void** object) override {
        if (object) *object = nullptr;
        // 真实仪式对象需 src/ 提供工厂接口后创建。
        return CLASS_E_CLASSNOTAVAILABLE;
    }
    HRESULT STDMETHODCALLTYPE LockServer(BOOL) override { return S_OK; }

private:
    ULONG refCount_;
};

#ifdef PV_CORE_FACTORY_AVAILABLE
// src/ 侧待提供的 extern C 契约（见文件头注释）。
extern "C" {
const GUID* pv_webauthn_plugin_get_clsid(void);
HRESULT pv_webauthn_plugin_create_class_factory(REFIID riid, void** out);
}
#endif

// COM EXE server 模式：注册类工厂并进入消息循环。
int RunComServer(const CLSID& clsidIn) {
    CLSID clsid = clsidIn;
    HRESULT hr = CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);
    if (FAILED(hr)) {
        PrintHr("CoInitializeEx", hr);
        return static_cast<int>(hr);
    }

    // 对照样例 wWinMain 中的 CoInitializeSecurity 参数。
    hr = CoInitializeSecurity(
        nullptr, -1, nullptr, nullptr,
        RPC_C_AUTHN_LEVEL_DEFAULT, RPC_C_IMP_LEVEL_IMPERSONATE,
        nullptr, EOAC_NONE, nullptr);
    if (FAILED(hr)) {
        PrintHr("CoInitializeSecurity", hr);
        CoUninitialize();
        return static_cast<int>(hr);
    }

    IClassFactory* factory = nullptr;
#ifdef PV_CORE_FACTORY_AVAILABLE
    const GUID* pClsid = pv_webauthn_plugin_get_clsid();
    if (pClsid) {
        clsid = *pClsid;  // 以 src/ 提供的 CLSID 为准。
    }
    hr = pv_webauthn_plugin_create_class_factory(IID_IClassFactory,
                                                reinterpret_cast<void**>(&factory));
#else
    factory = new (std::nothrow) HostFallbackFactory();
    hr = factory ? S_OK : E_OUTOFMEMORY;
#endif
    if (FAILED(hr) || !factory) {
        PrintHr("create class factory", hr);
        if (factory) factory->Release();
        CoUninitialize();
        return static_cast<int>(hr);
    }

    DWORD registration = 0;
    hr = CoRegisterClassObject(clsid, factory, CLSCTX_LOCAL_SERVER,
                               REGCLS_MULTIPLEUSE, &registration);
    factory->Release();
    if (FAILED(hr)) {
        PrintHr("CoRegisterClassObject", hr);
        CoUninitialize();
        return static_cast<int>(hr);
    }
    std::printf("[pinevault_webauthn_server] EXE server registered (CLSCTX_LOCAL_SERVER, "
                "REGCLS_MULTIPLEUSE); pumping messages.\n");

    // 消息循环：派发 COM 调用与窗口消息。
    MSG msg;
    while (GetMessage(&msg, nullptr, 0, 0) > 0) {
        TranslateMessage(&msg);
        DispatchMessage(&msg);
    }

    CoRevokeClassObject(registration);
    CoUninitialize();
    return 0;
}

// --register 命令：WebAuthNPluginAddAuthenticator ----------------------------
int CommandRegister(const CLSID& clsid) {
    HMODULE mod = nullptr;
    HRESULT hr = LoadPluginDll(mod);
    if (FAILED(hr)) {
        PrintHr("LoadLibrary(webauthn.dll / WebAuthnPlugin.dll)", hr);
        return static_cast<int>(hr);
    }

    auto pfnAdd = reinterpret_cast<PFN_AddAuthenticator>(
        GetProcAddress(mod, "WebAuthNPluginAddAuthenticator"));
    auto pfnFree = reinterpret_cast<PFN_FreeAddResponse>(
        GetProcAddress(mod, "WebAuthNPluginFreeAddAuthenticatorResponse"));
    if (!pfnAdd) {
        std::printf("WebAuthNPluginAddAuthenticator export not found; SDK/OS too old "
                    "(need build 26100.6725+ / 26200.6725+, SDK 26100.7175+).\n");
        return static_cast<int>(E_NOTIMPL);
    }

    std::vector<BYTE> authenticatorInfo = BuildAuthenticatorInfo();

#ifdef PV_SDK_PLUGIN_HEADERS_AVAILABLE
    WEBAUTHN_PLUGIN_ADD_AUTHENTICATOR_OPTIONS options{
        kPluginName, clsid, nullptr, nullptr, nullptr, 0, nullptr, 0, nullptr};
#else
    PV_WEBAUTHN_PLUGIN_ADD_AUTHENTICATOR_OPTIONS options{
        kPluginName, clsid, nullptr, nullptr, nullptr, 0, nullptr, 0, nullptr};
#endif
    options.pwszPluginRpId = nullptr;          // 可选嵌套 RP id；样例传 L"contoso.com"
    options.pwszLightThemeLogoSvg = nullptr;   // 可选 base64 SVG 1.1
    options.pwszDarkThemeLogoSvg = nullptr;
    options.cbAuthenticatorInfo = static_cast<DWORD>(authenticatorInfo.size());
    options.pbAuthenticatorInfo = authenticatorInfo.data();
    options.cSupportedRpIds = 0;               // 0 = 支持所有 RP id
    options.ppwszSupportedRpIds = nullptr;

    void* addResponse = nullptr;
    hr = pfnAdd(&options, &addResponse);
    if (SUCCEEDED(hr)) {
        std::printf("WebAuthNPluginAddAuthenticator succeeded; CLSID registered with "
                    "the platform.\n");
        if (pfnFree && addResponse) pfnFree(addResponse);
    } else {
        PrintHr("WebAuthNPluginAddAuthenticator", hr);
    }
    return static_cast<int>(hr);
}

// --unregister 命令：WebAuthNPluginRemoveAuthenticator -----------------------
int CommandUnregister(const CLSID& clsid) {
    HMODULE mod = nullptr;
    HRESULT hr = LoadPluginDll(mod);
    if (FAILED(hr)) {
        PrintHr("LoadLibrary(webauthn.dll / WebAuthnPlugin.dll)", hr);
        return static_cast<int>(hr);
    }
    auto pfnRemove = reinterpret_cast<PFN_RemoveAuthenticator>(
        GetProcAddress(mod, "WebAuthNPluginRemoveAuthenticator"));
    if (!pfnRemove) {
        std::printf("WebAuthNPluginRemoveAuthenticator export not found; SDK/OS too old.\n");
        return static_cast<int>(E_NOTIMPL);
    }
    hr = pfnRemove(clsid);
    PrintHr("WebAuthNPluginRemoveAuthenticator", hr);
    return static_cast<int>(hr);
}

bool IsActivationArg(const std::wstring& a) {
    // 标准 COM 进程外服务器激活参数为 -Embedding；官方样例清单使用自定义
    // -PluginActivated（见 Package.appxmanifest.template 注释）。两者都识别。
    return a == L"-Embedding" || a == L"-embedding" ||
           a == L"-PluginActivated" || a == L"-pluginactivated";
}

}  // namespace

int wmain(int argc, wchar_t** argv) {
    CLSID clsid = kPluginClsidPlaceholder;

    if (argc >= 2) {
        std::wstring cmd = argv[1];
        if (cmd == L"--register" || cmd == L"-register") {
            if (argc >= 3 && !ParseClsid(argv[2], clsid)) {
                std::printf("Invalid CLSID: %ls\n", argv[2]);
                return static_cast<int>(E_INVALIDARG);
            }
            return CommandRegister(clsid);
        }
        if (cmd == L"--unregister" || cmd == L"-unregister") {
            if (argc >= 3 && !ParseClsid(argv[2], clsid)) {
                std::printf("Invalid CLSID: %ls\n", argv[2]);
                return static_cast<int>(E_INVALIDARG);
            }
            return CommandUnregister(clsid);
        }
        if (cmd == L"--help" || cmd == L"-h" || cmd == L"/?") {
            std::printf(
                "pinevault_webauthn_server — PineVault WebAuthn EXE server / host\n"
                "  (COM activation)   -Embedding | -PluginActivated\n"
                "  --register   [clsid]   WebAuthNPluginAddAuthenticator\n"
                "  --unregister [clsid]   WebAuthNPluginRemoveAuthenticator\n");
            return 0;
        }
        if (IsActivationArg(cmd)) {
            return RunComServer(clsid);
        }
        std::printf("Unknown argument: %ls (use --help)\n", argv[1]);
        return static_cast<int>(E_INVALIDARG);
    }

    // 无参数：交互式/调试启动等价于进入 EXE server 模式（样例的后台激活分支）。
    return RunComServer(clsid);
}

#endif  // _WIN32
