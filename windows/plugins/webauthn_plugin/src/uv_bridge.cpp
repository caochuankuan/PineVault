/*
 * PineVault WebAuthn plugin — UV and crypto bridge implementation.
 * See uv_bridge.h for references.
 *
 * Windows notes:
 *  - The sample Microsoft Passkey Manager delay-loads the plugin APIs from
 *    `webauthn.dll` (system32). The Learn Requirements table also references
 *    `WebAuthnPlugin.Lib` / `WebAuthnPlugin.dll`; we resolve exports from
 *    `webauthn.dll` at runtime so the plugin links without an import library
 *    and works on SDKs where the plugin import lib is not packaged.
 *  - Verified signatures (Microsoft Learn):
 *      HRESULT WebAuthNPluginPerformUserVerification(
 *          PCWEBAUTHN_PLUGIN_USER_VERIFICATION_REQUEST,
 *          DWORD*, PBYTE*);
 *      void    WebAuthNPluginFreeUserVerificationResponse(PBYTE);
 */
#include "uv_bridge.h"

#include <cstring>

#ifdef _WIN32
#include <windows.h>

// Use the official SDK types when the headers are available; otherwise fall
// back to the mirrored declarations in webauthn_compat.h.
#if (defined(PV_HAS_SYSTEM_WEBAUTHNPLUGIN_H) && PV_HAS_SYSTEM_WEBAUTHNPLUGIN_H) || \
    (defined(__has_include) && __has_include(<webauthnplugin.h>) && \
     __has_include(<pluginauthenticator.h>))
#  include <webauthn.h>
#  include <webauthnplugin.h>
#  include <pluginauthenticator.h>
#else
#include "webauthn_compat.h"
#endif

namespace pvwebauthn {
namespace {

using PFN_PerformUv = HRESULT(WINAPI*)(
    const WEBAUTHN_PLUGIN_USER_VERIFICATION_REQUEST*, DWORD*, PBYTE*);
using PFN_FreeUvResponse = void(WINAPI*)(PBYTE);

HRESULT LoadWebAuthnDll(HMODULE& mod) {
    if (mod) return S_OK;
    mod = LoadLibraryExW(L"webauthn.dll", nullptr,
                         LOAD_LIBRARY_SEARCH_SYSTEM32);
    return mod ? S_OK : HRESULT_FROM_WIN32(GetLastError());
}

UvResult MapHresult(HRESULT hr) {
    if (SUCCEEDED(hr)) return UvResult::Ok;
    if (hr == NTE_USER_CANCELLED) return UvResult::Cancelled;
    if (hr == NTE_NOT_SUPPORTED) return UvResult::NotSupported;
    // DeviceBusy / RetriesExhausted surface as generic failure here; the
    // platform-specific UserConsentVerifier result codes are mapped by the
    // WinRT fallback when that path is wired up.
    return UvResult::Failed;
}

class WindowsUvBridge : public IUvBridge {
public:
    UvResult PerformUserVerification(
        void* hwnd, const uint8_t transactionId[16],
        const std::string& userName, const std::string& displayHint,
        const std::vector<uint8_t>& /*requestBuffer*/) override {
        HMODULE mod = nullptr;
        HRESULT hr = LoadWebAuthnDll(mod);
        if (FAILED(hr)) return UvResult::NotSupported;

        auto pfnPerform = reinterpret_cast<PFN_PerformUv>(
            GetProcAddress(mod, "WebAuthNPluginPerformUserVerification"));
        auto pfnFree = reinterpret_cast<PFN_FreeUvResponse>(
            GetProcAddress(mod, "WebAuthNPluginFreeUserVerificationResponse"));
        if (!pfnPerform) return UvResult::NotSupported;

        // transactionId bytes -> GUID (same 16-byte layout).
        GUID txnId;
        std::memcpy(&txnId, transactionId, sizeof(txnId));

        // Keep wide strings alive for the duration of the call.
        const std::wstring wUser(userName.begin(), userName.end());
        const std::wstring wHint(displayHint.begin(), displayHint.end());

        WEBAUTHN_PLUGIN_USER_VERIFICATION_REQUEST req{nullptr, txnId, nullptr, nullptr};
        req.hwnd = static_cast<HWND>(hwnd);
        req.pwszUsername = wUser.c_str();
        req.pwszDisplayHint = wHint.c_str();

        DWORD cbResponse = 0;
        PBYTE pbResponse = nullptr;
        hr = pfnPerform(&req, &cbResponse, &pbResponse);
        if (pfnFree) pfnFree(pbResponse);  // free even on failure path

        return MapHresult(hr);
    }
};

}  // namespace

std::unique_ptr<IUvBridge> CreateUvBridge() {
    return std::unique_ptr<IUvBridge>(new WindowsUvBridge());
}

}  // namespace pvwebauthn

#else  // !_WIN32 — test stubs

namespace pvwebauthn {
namespace {

class StubUvBridge : public IUvBridge {
public:
    UvResult PerformUserVerification(
        void*, const uint8_t[16], const std::string&, const std::string&,
        const std::vector<uint8_t>&) override {
        // Non-Windows test stub: reports success. Test code can substitute a
        // custom bridge to exercise cancelled/failed paths.
        return UvResult::Ok;
    }
};

}  // namespace

std::unique_ptr<IUvBridge> CreateUvBridge() {
    return std::unique_ptr<IUvBridge>(new StubUvBridge());
}

}  // namespace pvwebauthn
#endif  // _WIN32

// ---- Crypto bridge: host-app signing (shared across platforms) -------------
namespace pvwebauthn {
namespace {

// E_NOTIMPL as an HRESULT-style negative code.
constexpr int kENotImpl = static_cast<int>(0x80004001u);

class StubCryptoBridge : public ICryptoBridge {
public:
    int SignAssertion(const AssertionSignRequest&,
                      AssertionSignResponse*) override {
        // TODO(host integration): connect to the unlocked PineVault app over
        // the existing named-pipe IPC (see windows/runner/pipe_ipc). Wire
        // contract (JSON frames, length-prefixed, matching pipe_frame.h):
        //   request:
        //     {"op":"sign_assertion","keyHandle":"<hostKeyHandle>",
        //      "authenticatorDataB64":"<b64url>",
        //      "clientDataHashB64":"<b64url>","credentialIdB64":"<b64url>"}
        //   response:
        //     {"ok":true,"signatureB64":"<DER/raw ECDSA>",
        //      "credentialIdB64":"<b64url>"}
        // The Rust PasskeyCrypto side holds the plaintext private key and
        // performs ECDSA over SHA-256(authenticatorData || clientDataHash).
        return kENotImpl;
    }
};

}  // namespace

std::unique_ptr<ICryptoBridge> CreateCryptoBridge() {
    return std::unique_ptr<ICryptoBridge>(new StubCryptoBridge());
}

}  // namespace pvwebauthn
