/*
 * PineVault WebAuthn plugin — UV (user verification) and crypto bridges.
 *
 * Two bridges sit between the plugin authenticator and the rest of the system:
 *
 *  1. UvBridge: performs Windows Hello user verification. The primary path on
 *     Windows 11 24H2+ is the official `WebAuthNPluginPerformUserVerification`
 *     API, which lets the OS mediate the Hello gesture (PIN/biometric) on the
 *     plugin's behalf. A UserConsentVerifier interop fallback exists for older
 *     SDKs. On non-Windows this is a test stub.
 *
 *  2. CryptoBridge: hands assertion signing to the unlocked host app's Rust
 *     PasskeyCrypto over the existing named-pipe IPC. The plugin never holds the
 *     plaintext private key. The stub implementation returns E_NOTIMPL until the
 *     host-side pipe handler is wired up.
 *
 * Official references:
 *   - WebAuthNPluginPerformUserVerification:
 *     https://learn.microsoft.com/en-us/windows/win32/api/webauthnplugin/nf-webauthnplugin-webauthnpluginperformuserverification
 *   - WEBAUTHN_PLUGIN_USER_VERIFICATION_REQUEST:
 *     https://learn.microsoft.com/en-us/windows/win32/api/webauthnplugin/ns-webauthnplugin-webauthn_plugin_user_verification_request
 *   - UserConsentVerifier (WinRT):
 *     https://learn.microsoft.com/en-us/uwp/api/windows.security.credentials.ui.userconsentverifier
 *   - Sample usage (PerformUserVerification in ContosoPlugin):
 *     https://github.com/microsoft/windows-classic-samples/blob/main/Samples/PasskeyManager/cpp/PluginAuthenticator/PluginAuthenticatorImpl.cpp
 */
#ifndef PINEVAULT_WEBAUTHN_UV_BRIDGE_H_
#define PINEVAULT_WEBAUTHN_UV_BRIDGE_H_

#include <cstdint>
#include <memory>
#include <string>
#include <vector>

namespace pvwebauthn {

/// Outcome of a user-verification attempt.
enum class UvResult {
    Ok,             // verification succeeded
    Cancelled,     // user dismissed / cancelled (maps to NTE_USER_CANCELLED)
    NotSupported,   // UV platform unavailable / not supported
    Failed,         // verification rejected or failed
    Busy,           // device busy / retries exhausted
};

class IUvBridge {
public:
    virtual ~IUvBridge() = default;

    /// Perform Windows Hello verification for one ceremony.
    /// `hwnd` is the foreground window handle (may be NULL for a headless
    /// plugin); `transactionId` is the 16-byte GUID from the operation request;
    /// `userName`/`displayHint` are shown on the Hello prompt; `requestBuffer`
    /// is the raw encoded request, used to bind the UV response signature.
    virtual UvResult PerformUserVerification(
        void* hwnd, const uint8_t transactionId[16],
        const std::string& userName, const std::string& displayHint,
        const std::vector<uint8_t>& requestBuffer) = 0;
};

/// Create the platform UV bridge. On Windows: official
/// WebAuthNPluginPerformUserVerification path; otherwise a test stub.
std::unique_ptr<IUvBridge> CreateUvBridge();

// ---- Crypto bridge: assertion signing delegated to the host app -----------

struct AssertionSignRequest {
    std::string hostKeyHandle;              // opaque handle to encrypted vault key
    std::vector<uint8_t> authenticatorData;  // authenticatorData bytes
    std::vector<uint8_t> clientDataHash;     // 32-byte clientDataHash
    std::vector<uint8_t> credentialId;
};

struct AssertionSignResponse {
    std::vector<uint8_t> signature;      // ECDSA signature (DER or raw, per RP)
    std::vector<uint8_t> credentialId;
};

class ICryptoBridge {
public:
    virtual ~ICryptoBridge() = default;

    /// Sign the assertion. Returns 0 on success; a negative HRESULT-style code
    /// otherwise (E_NOTIMPL when the host pipe is not connected).
    virtual int SignAssertion(const AssertionSignRequest& request,
                              AssertionSignResponse* response) = 0;
};

/// Create the crypto bridge. The default implementation is a stub that returns
/// E_NOTIMPL; the real client connects to the host app's named pipe.
std::unique_ptr<ICryptoBridge> CreateCryptoBridge();

}  // namespace pvwebauthn

#endif  // PINEVAULT_WEBAUTHN_UV_BRIDGE_H_
