/*
 * PineVault Passkey WebAuthn plugin — exported C ABI and Windows COM surface.
 *
 * This file is the build glue between:
 *   - the process-wide credential cache / authenticator orchestrator, and
 *   - the Windows platform WebAuthn plugin APIs and the COM activation model.
 *
 * Official registration model (verified against the Microsoft sample and the
 * published SDK headers):
 *   The Microsoft Passkey Manager sample ships a packaged WinUI app that
 *   registers its COM class through an ExeServer entry in Package.appxmanifest
 *   and calls CoRegisterClassObject(CLSCTX_LOCAL_SERVER, REGCLS_MULTIPLEUSE) at
 *   startup; WebAuthNPluginAddAuthenticator then associates the CLSID with the
 *   plugin. The OS activates the out-of-process COM object to dispatch
 *   makeCredential / getAssertion / cancel / lock-status calls.
 *     - Sample manifest (com:ExeServer):
 *       https://github.com/microsoft/windows-classic-samples/blob/main/Samples/PasskeyManager/cpp/Package.appxmanifest
 *     - Sample class registration (CoRegisterClassObject):
 *       https://github.com/microsoft/windows-classic-samples/blob/main/Samples/PasskeyManager/cpp/App.xaml.cpp
 *
 *   Official SDK headers (published in microsoft/webauthn):
 *     - pluginauthenticator.idl  (IID + vtable method order)
 *       https://github.com/microsoft/webauthn/blob/master/pluginauthenticator.idl
 *     - pluginauthenticator.h
 *       https://github.com/microsoft/webauthn/blob/master/pluginauthenticator.h
 *     - webauthnplugin.h
 *       https://github.com/microsoft/webauthn/blob/master/webauthnplugin.h
 *   IID_IPluginAuthenticator = d26bcf6f-b54c-43ff-9f06-d5bf148625f7.
 *   Interface vtable order (after IUnknown): MakeCredential, GetAssertion,
 *   CancelOperation, GetLockStatus.
 *
 *   For compatibility with an InProcServer32 DLL registration this file also
 *   provides the standard DllCanUnloadNow / DllGetClassObject exports. When the
 *   plugin is hosted inside the Runner EXE (the PineVault deployment), the
 *   Runner registers its class object directly; these DLL exports are the
 *   fallback path.
 *
 * Official API references:
 *   - WebAuthNPluginAddAuthenticator:
 *     https://learn.microsoft.com/en-us/windows/win32/api/webauthnplugin/nf-webauthnplugin-webauthnpluginaddauthenticator
 *   - WebAuthNPluginRemoveAuthenticator:
 *     https://learn.microsoft.com/en-us/windows/win32/api/webauthnplugin/nf-webauthnplugin-webauthnpluginremoveauthenticator
 *   - WebAuthNPluginAuthenticatorAddCredentials:
 *     https://learn.microsoft.com/en-us/windows/win32/api/webauthnplugin/nf-webauthnplugin-webauthnpluginauthenticatoraddcredentials
 *   - WebAuthNPluginAuthenticatorRemoveAllCredentials:
 *     https://learn.microsoft.com/en-us/windows/win32/api/webauthnplugin/nf-webauthnplugin-webauthnpluginauthenticatorremoveallcredentials
 *   - IPluginAuthenticator:
 *     https://learn.microsoft.com/en-us/windows/win32/api/pluginauthenticator/nn-pluginauthenticator-ipluginauthenticator
 *
 * Build / SDK notes:
 *   - OS requirement: Windows 11 24H2 build 26100 UBR >= 6725 (or 25H2 build
 *     26200 UBR >= 6725). Windows SDK 10.0.26100.7175+ provides
 *     <webauthnplugin.h> and <pluginauthenticator.h>. Older SDKs fall back to
 *     the mirrored declarations in webauthn_compat.h; the raw COM vtable and
 *     CTAP CBOR encode/decode paths must be verified on the 24H2 SDK build.
 *   - The plugin APIs are resolved at runtime from `webauthn.dll` (system32),
 *     matching the sample delay-load pattern; no import library is required.
 */
#include "webauthn_plugin_shim.h"

#include <cstring>
#include <new>
#include <string>
#include <vector>

#include "authenticator.h"
#include "core/webauthn_core.h"
#include "credential_store.h"
#include "uv_bridge.h"

namespace pvwebauthn {

namespace {

CredentialStore& GlobalStore() {
    static CredentialStore store;
    return store;
}

}  // namespace

CredentialStore& internal_store() { return GlobalStore(); }

}  // namespace pvwebauthn

// ============================================================================
// Windows-only platform layer
// ============================================================================
#ifdef _WIN32
#include <windows.h>
#include <objbase.h>

// Detect whether the modern SDK plugin headers are available. Honour the CMake
// check_include_file result (PV_HAS_SYSTEM_WEBAUTHNPLUGIN_H) as well as
// __has_include.
#if (defined(PV_HAS_SYSTEM_WEBAUTHNPLUGIN_H) && PV_HAS_SYSTEM_WEBAUTHNPLUGIN_H) || \
    (defined(__has_include) && __has_include(<webauthnplugin.h>) && \
     __has_include(<pluginauthenticator.h>))
#  define PV_SDK_PLUGIN_HEADERS_AVAILABLE 1
#  include <webauthn.h>
#  include <webauthnplugin.h>
#  include <pluginauthenticator.h>
#endif

#ifndef PV_SDK_PLUGIN_HEADERS_AVAILABLE
#include "webauthn_compat.h"
#endif

namespace pvwebauthn {
namespace {

// Placeholder vendor CLSID. MUST be replaced by a GUID generated with
// guidgen.exe / uuidgen for the shipped product; this value is not a
// Microsoft-assigned identifier and must match the com:Class Id in
// Package.appxmanifest and the rclsid passed to WebAuthNPluginAddAuthenticator.
// (Mirrored by PV_PLUGIN_CLSID_PLACEHOLDER in webauthn_compat.h for fallback
// builds; kept inline here so the SDK-header build does not depend on compat.)
const GUID kPluginClsid = {
    0xb5a1a000, 0x00a1, 0x40a1, {0x9a, 0x50, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01}};

constexpr wchar_t kPluginName[] = L"PineVault Passkey";

// ---- Runtime resolver for the webauthn.dll plugin exports ------------------

HMODULE LoadWebAuthnDll() {
    static HMODULE mod = LoadLibraryExW(L"webauthn.dll", nullptr,
                                        LOAD_LIBRARY_SEARCH_SYSTEM32);
    return mod;
}

typedef HRESULT(WINAPI* PFN_AddAuthenticator)(
    const WEBAUTHN_PLUGIN_ADD_AUTHENTICATOR_OPTIONS*,
    WEBAUTHN_PLUGIN_ADD_AUTHENTICATOR_RESPONSE**);
typedef void(WINAPI* PFN_FreeAddResponse)(
    WEBAUTHN_PLUGIN_ADD_AUTHENTICATOR_RESPONSE*);
typedef HRESULT(WINAPI* PFN_RemoveAuthenticator)(REFCLSID);
typedef HRESULT(WINAPI* PFN_AddCredentials)(
    REFCLSID, DWORD, const WEBAUTHN_PLUGIN_CREDENTIAL_DETAILS*);
typedef HRESULT(WINAPI* PFN_RemoveAllCredentials)(REFCLSID);

PFN_AddAuthenticator ResolveAddAuthenticator() {
    HMODULE mod = LoadWebAuthnDll();
    return mod ? reinterpret_cast<PFN_AddAuthenticator>(
                     GetProcAddress(mod, "WebAuthNPluginAddAuthenticator"))
               : nullptr;
}

PluginAuthenticator& GlobalAuthenticator() {
    static PluginAuthenticator authenticator(
        GlobalStore(), CreateUvBridge(), CreateCryptoBridge());
    return authenticator;
}

// Cached operation-signing public key returned by AddAuthenticator (used to
// verify platform request signatures in the authenticator flow).
std::vector<uint8_t> g_opSignPubKey;

std::wstring Utf8ToWide(const char* utf8) {
    if (!utf8 || !*utf8) return {};
    int len = MultiByteToWideChar(CP_UTF8, 0, utf8, -1, nullptr, 0);
    std::wstring out(static_cast<size_t>(len), L'\0');
    MultiByteToWideChar(CP_UTF8, 0, utf8, -1, out.data(), len);
    if (!out.empty() && out.back() == L'\0') out.pop_back();
    return out;
}

}  // namespace
}  // namespace pvwebauthn

// ---- Exported C ABI (Windows implementation) ------------------------------

extern "C" {

const char* pv_webauthn_plugin_name(void) { return "PineVault Passkey"; }

int pv_webauthn_plugin_abi_version(void) { return PV_WEBAUTHN_PLUGIN_ABI_VERSION; }

int pv_webauthn_register(const char* rpIdUtf8) {
    auto pfnAdd = pvwebauthn::ResolveAddAuthenticator();
    if (!pfnAdd) return static_cast<int>(E_NOTIMPL);

    auto pfnFree = reinterpret_cast<pvwebauthn::PFN_FreeAddResponse>(
        GetProcAddress(pvwebauthn::LoadWebAuthnDll(),
                       "WebAuthNPluginFreeAddAuthenticatorResponse"));

    const std::wstring rpId = pvwebauthn::Utf8ToWide(rpIdUtf8);

    // authenticatorInfo: CTAP CBOR authenticatorGetInfo payload (AAGUID,
    // supported transports / algorithms / options). The Microsoft sample
    // builds this from a CBOR hex template; a real AAGUID must be registered
    // with the FIDO Metadata Service. Left empty here until the host supplies
    // the product AAGUID; the platform treats an empty payload as minimal info.
    WEBAUTHN_PLUGIN_ADD_AUTHENTICATOR_OPTIONS options{
        nullptr, pvwebauthn::kPluginClsid, nullptr, nullptr, nullptr, 0, nullptr, 0, nullptr};
    options.pwszAuthenticatorName = pvwebauthn::kPluginName;
    options.pwszPluginRpId = rpId.empty() ? nullptr : rpId.c_str();
    options.pwszLightThemeLogoSvg = nullptr;
    options.pwszDarkThemeLogoSvg = nullptr;
    options.cbAuthenticatorInfo = 0;
    options.pbAuthenticatorInfo = nullptr;
    options.cSupportedRpIds = 0;
    options.ppwszSupportedRpIds = nullptr;

    WEBAUTHN_PLUGIN_ADD_AUTHENTICATOR_RESPONSE* pResponse = nullptr;
    HRESULT hr = pfnAdd(&options, &pResponse);
    if (SUCCEEDED(hr) && pResponse) {
        pvwebauthn::g_opSignPubKey.assign(
            pResponse->pbOpSignPubKey,
            pResponse->pbOpSignPubKey + pResponse->cbOpSignPubKey);
        if (pfnFree) pfnFree(pResponse);
    }
    return SUCCEEDED(hr) ? 0 : static_cast<int>(hr);
}

int pv_webauthn_unregister(void) {
    HMODULE mod = pvwebauthn::LoadWebAuthnDll();
    auto pfnRemove = mod ? reinterpret_cast<pvwebauthn::PFN_RemoveAuthenticator>(
        GetProcAddress(mod, "WebAuthNPluginRemoveAuthenticator"))
                         : nullptr;
    if (!pfnRemove) return static_cast<int>(E_NOTIMPL);
    HRESULT hr = pfnRemove(pvwebauthn::kPluginClsid);
    return SUCCEEDED(hr) ? 0 : static_cast<int>(hr);
}

int pv_webauthn_set_vault_locked(int locked) {
    pvwebauthn::GlobalStore().setLocked(locked != 0);
    return 0;
}

int pv_webauthn_update_credentials(
    const PvWebAuthnCredentialRecord* records, size_t count) {
    auto& store = pvwebauthn::GlobalStore();
    for (size_t i = 0; i < count; ++i) {
        const auto& in = records[i];
        pvwebauthn::MetadataRecord rec;
        rec.credentialId.assign(in.credentialId,
                                in.credentialId + in.credentialIdLen);
        rec.userId.assign(in.userId, in.userId + in.userIdLen);
        rec.rpId = in.rpId ? in.rpId : "";
        rec.rpName = in.rpName ? in.rpName : "";
        rec.userName = in.userName ? in.userName : "";
        rec.displayName = in.displayName ? in.displayName : "";
        rec.hostKeyHandle = in.hostKeyHandle ? in.hostKeyHandle : "";
        store.upsert(rec);
    }
    return 0;
}

int pv_webauthn_sync_credentials_to_platform(void) {
    HMODULE mod = pvwebauthn::LoadWebAuthnDll();
    auto pfnAdd = mod ? reinterpret_cast<pvwebauthn::PFN_AddCredentials>(
        GetProcAddress(mod, "WebAuthNPluginAuthenticatorAddCredentials"))
                      : nullptr;
    if (!pfnAdd) return static_cast<int>(E_NOTIMPL);

    const auto records = pvwebauthn::GlobalStore().all();
    if (records.empty()) return 0;

    // Map neutral records to the platform credential details array. Strings
    // are kept alive in parallel vectors for the call duration.
    std::vector<WEBAUTHN_PLUGIN_CREDENTIAL_DETAILS> details;
    std::vector<std::wstring> wideStrings;
    wideStrings.resize(records.size() * 4);
    details.reserve(records.size());

    for (size_t i = 0; i < records.size(); ++i) {
        const auto& r = records[i];
        wideStrings[i * 4 + 0] = pvwebauthn::Utf8ToWide(r.rpId.c_str());
        wideStrings[i * 4 + 1] = pvwebauthn::Utf8ToWide(r.rpName.c_str());
        wideStrings[i * 4 + 2] = pvwebauthn::Utf8ToWide(r.userName.c_str());
        wideStrings[i * 4 + 3] = pvwebauthn::Utf8ToWide(r.displayName.c_str());

        WEBAUTHN_PLUGIN_CREDENTIAL_DETAILS d{};
        d.cbCredentialId = static_cast<DWORD>(r.credentialId.size());
        d.pbCredentialId = r.credentialId.data();
        d.pwszRpId = wideStrings[i * 4 + 0].c_str();
        d.pwszRpName = wideStrings[i * 4 + 1].c_str();
        d.cbUserId = static_cast<DWORD>(r.userId.size());
        d.pbUserId = r.userId.data();
        d.pwszUserName = wideStrings[i * 4 + 2].c_str();
        d.pwszUserDisplayName = wideStrings[i * 4 + 3].c_str();
        details.push_back(d);
    }

    HRESULT hr = pfnAdd(pvwebauthn::kPluginClsid,
                        static_cast<DWORD>(details.size()), details.data());
    return SUCCEEDED(hr) ? 0 : static_cast<int>(hr);
}

int pv_webauthn_clear_platform_credentials(void) {
    HMODULE mod = pvwebauthn::LoadWebAuthnDll();
    auto pfnRemoveAll = mod
        ? reinterpret_cast<pvwebauthn::PFN_RemoveAllCredentials>(
              GetProcAddress(mod, "WebAuthNPluginAuthenticatorRemoveAllCredentials"))
        : nullptr;
    if (!pfnRemoveAll) return static_cast<int>(E_NOTIMPL);
    HRESULT hr = pfnRemoveAll(pvwebauthn::kPluginClsid);
    return SUCCEEDED(hr) ? 0 : static_cast<int>(hr);
}

}  // extern "C"

// ---- COM class factory / authenticator forwarder ---------------------------
//
// The COM class implements IPluginAuthenticator and forwards each ceremony to
// the neutral PluginAuthenticator. The getAssertion CTAP CBOR decode/encode
// path runs through the neutral pure-C++ cbor module (decodeCbor /
// parseGetAssertionRequest / encodeGetAssertionResponse); the SDK
// WebAuthNDecode*/WebAuthNEncode* helpers are not relied on, since their memory
// allocation contract has not been verified against the 24H2 SDK build.
// makeCredential runs the neutral raw-CBOR flow (decodeCbor /
// parseMakeCredentialRequest / validate / UV / host key generation / none
// attestation encoding). When the host generator bridge is not wired (default
// stub crypto bridge), the flow reports NotImpl and the COM layer returns
// E_NOTIMPL rather than fabricating a key pair or placeholder attestation.
//
// NOTE: IPluginAuthenticator's IID and vtable order are defined in the SDK
// header pluginauthenticator.h (not published on the Learn reference pages).
// The COM forwarder below is compiled only when those headers are available;
// on an older SDK the InProc exports return E_NOTIMPL until the build is
// retargeted to SDK 10.0.26100.7175+.

#ifdef PV_SDK_PLUGIN_HEADERS_AVAILABLE

namespace pvwebauthn {

class PvPluginAuthenticatorCom : public IPluginAuthenticator {
public:
    explicit PvPluginAuthenticatorCom(PluginAuthenticator& core)
        : core_(core), refCount_(1) {}

    // IUnknown
    HRESULT STDMETHODCALLTYPE QueryInterface(REFIID riid, void** object) override {
        if (!object) return E_INVALIDARG;
        *object = nullptr;
        if (IsEqualIID(riid, IID_IUnknown) ||
            IsEqualIID(riid, __uuidof(IPluginAuthenticator))) {
            *object = static_cast<IPluginAuthenticator*>(this);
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

    // IPluginAuthenticator methods.
    HRESULT STDMETHODCALLTYPE MakeCredential(
        PCWEBAUTHN_PLUGIN_OPERATION_REQUEST request,
        PWEBAUTHN_PLUGIN_OPERATION_RESPONSE response) override {
        if (!request || !response) return E_INVALIDARG;
        *response = {};
        // Windows WebAuthn plugin framework sends CTAP2 CBOR payloads
        // (WEBAUTHN_PLUGIN_REQUEST_TYPE_CTAP2_CBOR == 0x1) only; reject any
        // other declared encoding up front rather than decoding garbage.
        if (request->requestType != WEBAUTHN_PLUGIN_REQUEST_TYPE_CTAP2_CBOR) {
            return NTE_NOT_SUPPORTED;
        }
        if (!request->pbEncodedRequest || request->cbEncodedRequest == 0) {
            return E_INVALIDARG;
        }

        // Map the platform operation request onto the neutral raw-CBOR flow.
        // Field names follow WEBAUTHN_PLUGIN_OPERATION_REQUEST in
        // webauthn_compat.h (mirrored from the SDK pluginauthenticator.h):
        //   hWnd, transactionId, cbRequestSignature, pbRequestSignature,
        //   requestType, cbEncodedRequest, pbEncodedRequest.
        pvwebauthn::MakeCredentialFlowInput input;
        input.requestBytes = request->pbEncodedRequest;
        input.requestLen = request->cbEncodedRequest;
        input.hwnd = request->hWnd;

        std::vector<uint8_t> txn(sizeof(GUID));
        std::memcpy(txn.data(), &request->transactionId, sizeof(GUID));
        input.transactionId = std::move(txn);
        // rpIdOverride left empty: rpId is taken from the decoded CTAP request.

        pvwebauthn::MakeCredentialFlowOutput output;
        std::string err;
        const pvwebauthn::FlowStatus status =
            core_.RunMakeCredentialRaw(input, &output, &err);

        // Map neutral flow statuses onto HRESULTs.
        switch (status) {
            case pvwebauthn::FlowStatus::Ok:
                break;
            case pvwebauthn::FlowStatus::InvalidArgument:
                return E_INVALIDARG;
            case pvwebauthn::FlowStatus::NotFound:
                return NTE_NOT_FOUND;
            case pvwebauthn::FlowStatus::Locked:
                // Vault locked: lock state is exposed separately through
                // GetLockStatus; surface a generic failure here.
                return E_FAIL;
            case pvwebauthn::FlowStatus::Cancelled:
                return NTE_USER_CANCELLED;
            case pvwebauthn::FlowStatus::NotSupported:
                return NTE_NOT_SUPPORTED;
            case pvwebauthn::FlowStatus::NotImpl:
                return E_NOTIMPL;
            case pvwebauthn::FlowStatus::CredentialExists:
                return NTE_EXISTS;
            case pvwebauthn::FlowStatus::UvFailed:
            case pvwebauthn::FlowStatus::SignFailed:
            default:
                return E_FAIL;
        }

        if (output.encodedResponse.empty()) return E_FAIL;

        // Out-buffer contract: the response CBOR buffer is allocated with
        // CoTaskMemAlloc; ownership transfers to the platform, which frees it
        // with CoTaskMemFree once the ceremony returns.
        response->cbEncodedResponse =
            static_cast<DWORD>(output.encodedResponse.size());
        response->pbEncodedResponse = static_cast<BYTE*>(
            CoTaskMemAlloc(output.encodedResponse.size()));
        if (!response->pbEncodedResponse) {
            response->cbEncodedResponse = 0;
            return E_OUTOFMEMORY;
        }
        std::memcpy(response->pbEncodedResponse, output.encodedResponse.data(),
                     output.encodedResponse.size());
        return S_OK;
    }

    HRESULT STDMETHODCALLTYPE GetAssertion(
        PCWEBAUTHN_PLUGIN_OPERATION_REQUEST request,
        PWEBAUTHN_PLUGIN_OPERATION_RESPONSE response) override {
        if (!request || !response) return E_INVALIDARG;
        *response = {};
        // Windows WebAuthn plugin framework sends CTAP2 CBOR payloads
        // (WEBAUTHN_PLUGIN_REQUEST_TYPE_CTAP2_CBOR == 0x1) only; reject any
        // other declared encoding up front rather than decoding garbage.
        if (request->requestType != WEBAUTHN_PLUGIN_REQUEST_TYPE_CTAP2_CBOR) {
            return NTE_NOT_SUPPORTED;
        }
        if (!request->pbEncodedRequest || request->cbEncodedRequest == 0) {
            return E_INVALIDARG;
        }

        // Map the platform operation request onto the neutral raw-CBOR flow.
        // Field names follow WEBAUTHN_PLUGIN_OPERATION_REQUEST in
        // webauthn_compat.h (mirrored from the SDK pluginauthenticator.h):
        //   hWnd, transactionId, cbRequestSignature, pbRequestSignature,
        //   requestType, cbEncodedRequest, pbEncodedRequest.
        pvwebauthn::GetAssertionFlowInput input;
        input.requestBytes = request->pbEncodedRequest;
        input.requestLen = request->cbEncodedRequest;
        input.hwnd = request->hWnd;

        std::vector<uint8_t> txn(sizeof(GUID));
        std::memcpy(txn.data(), &request->transactionId, sizeof(GUID));
        input.transactionId = std::move(txn);
        // rpIdOverride left empty: rpId is taken from the decoded CTAP request.

        pvwebauthn::GetAssertionFlowOutput output;
        std::string err;
        const pvwebauthn::FlowStatus status =
            core_.RunGetAssertionRaw(input, &output, &err);

        // Map neutral flow statuses onto HRESULTs.
        switch (status) {
            case pvwebauthn::FlowStatus::Ok:
                break;
            case pvwebauthn::FlowStatus::InvalidArgument:
                return E_INVALIDARG;
            case pvwebauthn::FlowStatus::NotFound:
                return NTE_NOT_FOUND;
            case pvwebauthn::FlowStatus::Cancelled:
                return NTE_USER_CANCELLED;
            case pvwebauthn::FlowStatus::Locked:
                // Vault locked: lock state is exposed separately through
                // GetLockStatus; surface a generic failure here.
                return E_FAIL;
            case pvwebauthn::FlowStatus::NotSupported:
                return NTE_NOT_SUPPORTED;
            case pvwebauthn::FlowStatus::NotImpl:
                return E_NOTIMPL;
            case pvwebauthn::FlowStatus::UvFailed:
            case pvwebauthn::FlowStatus::SignFailed:
            default:
                return E_FAIL;
        }

        if (output.encodedResponse.empty()) return E_FAIL;

        // Out-buffer contract: the response CBOR buffer is allocated with
        // CoTaskMemAlloc; ownership transfers to the platform, which frees it
        // with CoTaskMemFree once the ceremony returns.
        response->cbEncodedResponse =
            static_cast<DWORD>(output.encodedResponse.size());
        response->pbEncodedResponse = static_cast<BYTE*>(
            CoTaskMemAlloc(output.encodedResponse.size()));
        if (!response->pbEncodedResponse) {
            response->cbEncodedResponse = 0;
            return E_OUTOFMEMORY;
        }
        std::memcpy(response->pbEncodedResponse, output.encodedResponse.data(),
                     output.encodedResponse.size());
        return S_OK;
    }

    HRESULT STDMETHODCALLTYPE CancelOperation(
        PCWEBAUTHN_PLUGIN_CANCEL_OPERATION_REQUEST request) override {
        if (!request) return E_INVALIDARG;
        std::vector<uint8_t> txn(sizeof(GUID));
        std::memcpy(txn.data(), &request->transactionId, sizeof(GUID));
        core_.CancelOperation(txn);
        return S_OK;
    }

    HRESULT STDMETHODCALLTYPE GetLockStatus(
        PLUGIN_LOCK_STATUS* lockStatus) override {
        if (!lockStatus) return E_INVALIDARG;
        *lockStatus = core_.IsLocked() ? PluginLocked : PluginUnlocked;
        return S_OK;
    }

private:
    PluginAuthenticator& core_;
    ULONG refCount_;
};

class PvPluginFactory : public IClassFactory {
public:
    explicit PvPluginFactory(PluginAuthenticator& core)
        : core_(core), refCount_(1) {}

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

    HRESULT STDMETHODCALLTYPE CreateInstance(IUnknown* outer, REFIID riid,
                                             void** object) override {
        if (outer) return CLASS_E_NOAGGREGATION;
        auto* p = new (std::nothrow) PvPluginAuthenticatorCom(core_);
        if (!p) return E_OUTOFMEMORY;
        HRESULT hr = p->QueryInterface(riid, object);
        if (FAILED(hr)) delete p;
        return hr;
    }

    HRESULT STDMETHODCALLTYPE LockServer(BOOL) override { return S_OK; }

private:
    PluginAuthenticator& core_;
    ULONG refCount_;
};

HRESULT CreatePluginFactory(REFIID riid, void** object) {
    if (!object) return E_INVALIDARG;
    *object = nullptr;
    auto* factory = new (std::nothrow) PvPluginFactory(GlobalAuthenticator());
    if (!factory) return E_OUTOFMEMORY;
    HRESULT hr = factory->QueryInterface(riid, object);
    if (FAILED(hr)) delete factory;
    return hr;
}

}  // namespace pvwebauthn

// ---- Standard InProcServer32 exports ----------------------------------------

STDAPI DllGetClassObject(REFCLSID clsid, REFIID riid, void** object) {
    if (!IsEqualIID(clsid, pvwebauthn::kPluginClsid)) {
        return CLASS_E_CLASSNOTAVAILABLE;
    }
    return pvwebauthn::CreatePluginFactory(riid, object);
}

#else  // !PV_SDK_PLUGIN_HEADERS_AVAILABLE

// SDK plugin headers unavailable: COM activation cannot be verified against
// the official interface yet. The C ABI still works; InProc activation stubs
// return E_NOTIMPL until the build is retargeted to SDK 10.0.26100.7175+.
namespace pvwebauthn {
HRESULT CreatePluginFactory(REFIID, void** object) {
    if (object) *object = nullptr;
    return E_NOTIMPL;
}
}  // namespace pvwebauthn

STDAPI DllGetClassObject(REFCLSID, REFIID, void** object) {
    if (object) *object = nullptr;
    return E_NOTIMPL;
}

#endif  // PV_SDK_PLUGIN_HEADERS_AVAILABLE

// ---- EXE-server host factory contract (shared with host/host_main.cpp) ---------
//
// The packaged MSIX EXE server (the official registration model) registers the
// COM class through CoRegisterClassObject at process startup. These exports let
// that host process reuse the plugin factory instead of reimplementing it:
//   - pv_webauthn_plugin_get_clsid: the plugin CLSID (must match the
//     com:Class Id in Package.appxmanifest and the rclsid passed to
//     WebAuthNPluginAddAuthenticator).
//   - pv_webauthn_plugin_create_class_factory: equivalent to DllGetClassObject,
//     returning an IClassFactory for the requested interface.
extern "C" {

const GUID* pv_webauthn_plugin_get_clsid(void) {
    return &pvwebauthn::kPluginClsid;
}

HRESULT pv_webauthn_plugin_create_class_factory(REFIID riid, void** object) {
    return pvwebauthn::CreatePluginFactory(riid, object);
}

// Standard InProc self-registration entry points referenced by the generated
// .def. The actual COM registration for the official model is performed by the
// MSIX manifest / CoRegisterClassObject (and WebAuthNPluginAddAuthenticator);
// these stubs exist only to satisfy the classic COM entry-point contract.
STDAPI DllRegisterServer(void) { return S_OK; }
STDAPI DllUnregisterServer(void) { return S_OK; }

}  // extern "C"

STDAPI DllCanUnloadNow(void) { return S_OK; }

BOOL APIENTRY DllMain(HINSTANCE, DWORD reason, LPVOID) {
    switch (reason) {
        case DLL_PROCESS_ATTACH:
            DisableThreadLibraryCalls(nullptr);
            break;
        case DLL_PROCESS_DETACH:
            break;
    }
    return TRUE;
}

#else  // !_WIN32 — non-Windows stubs (pure core remains testable)
// ============================================================================

extern "C" {

const char* pv_webauthn_plugin_name(void) { return "PineVault Passkey"; }
int pv_webauthn_plugin_abi_version(void) { return PV_WEBAUTHN_PLUGIN_ABI_VERSION; }
int pv_webauthn_register(const char*) { return 0; }
int pv_webauthn_unregister(void) { return 0; }

int pv_webauthn_set_vault_locked(int locked) {
    pvwebauthn::GlobalStore().setLocked(locked != 0);
    return 0;
}

int pv_webauthn_update_credentials(
    const PvWebAuthnCredentialRecord* records, size_t count) {
    auto& store = pvwebauthn::GlobalStore();
    for (size_t i = 0; i < count; ++i) {
        const auto& in = records[i];
        pvwebauthn::MetadataRecord rec;
        rec.credentialId.assign(in.credentialId,
                                in.credentialId + in.credentialIdLen);
        rec.userId.assign(in.userId, in.userId + in.userIdLen);
        rec.rpId = in.rpId ? in.rpId : "";
        rec.rpName = in.rpName ? in.rpName : "";
        rec.userName = in.userName ? in.userName : "";
        rec.displayName = in.displayName ? in.displayName : "";
        rec.hostKeyHandle = in.hostKeyHandle ? in.hostKeyHandle : "";
        store.upsert(rec);
    }
    return 0;
}

int pv_webauthn_sync_credentials_to_platform(void) { return 0; }
int pv_webauthn_clear_platform_credentials(void) { return 0; }

}  // extern "C"

#endif  // _WIN32
