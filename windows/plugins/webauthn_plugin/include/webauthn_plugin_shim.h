/*
 * PineVault Passkey WebAuthn plugin — public C ABI (Runner-facing).
 *
 * This header is the only contract the Flutter Runner / host app needs to link
 * against the plugin. It exposes:
 *   - registration / unregistration of the plugin authenticator with Windows,
 *   - vault lock-state push from the unlocked host app,
 *   - credential metadata cache update and platform (autofill) sync.
 *
 * Official API surface these wrap (Windows 11 24H2+, SDK 10.0.26100.7175+):
 *   - WebAuthNPluginAddAuthenticator:
 *     https://learn.microsoft.com/en-us/windows/win32/api/webauthnplugin/nf-webauthnplugin-webauthnpluginaddauthenticator
 *   - WebAuthNPluginRemoveAuthenticator:
 *     https://learn.microsoft.com/en-us/windows/win32/api/webauthnplugin/nf-webauthnplugin-webauthnpluginremoveauthenticator
 *   - WebAuthNPluginAuthenticatorAddCredentials:
 *     https://learn.microsoft.com/en-us/windows/win32/api/webauthnplugin/nf-webauthnplugin-webauthnpluginauthenticatoraddcredentials
 *   - WebAuthNPluginAuthenticatorRemoveAllCredentials:
 *     https://learn.microsoft.com/en-us/windows/win32/api/webauthnplugin/nf-webauthnplugin-webauthnpluginauthenticatorremoveallcredentials
 *   - WebAuthNPluginPerformUserVerification:
 *     https://learn.microsoft.com/en-us/windows/win32/api/webauthnplugin/nf-webauthnplugin-webauthnpluginperformuserverification
 *   - IPluginAuthenticator COM contract:
 *     https://learn.microsoft.com/en-us/windows/win32/api/pluginauthenticator/nn-pluginauthenticator-ipluginauthenticator
 *   - Sample (Microsoft Passkey Manager):
 *     https://github.com/microsoft/windows-classic-samples/tree/main/Samples/PasskeyManager
 *
 * Build notes:
 *   - On Windows this prefers the SDK headers <webauthnplugin.h> and
 *     <pluginauthenticator.h> when present (__has_include, or the CMake
 *     PV_HAS_SYSTEM_WEBAUTHNPLUGIN_H check). If the SDK is older, the mirrored
 *     declarations in src/webauthn_compat.h are used instead.
 *   - On non-Windows builds this header exposes only the neutral C ABI; the
 *     Windows COM/export layer compiles out, and the pure core logic remains
 *     available for cross-platform unit testing.
 *
 * Suggested source file list (the build system may glob recursive src/ C++ sources):
 *   include/webauthn_plugin_shim.h          — this public C ABI
 *   src/webauthn_compat.h                    — fallback SDK-type mirror (Windows only)
 *   src/plugin_exports.cpp                   — C ABI exports, COM factory, Dll* entry points
 *   src/authenticator.h / .cpp               — neutral ceremony orchestration
 *   src/credential_store.h / .cpp            — metadata cache (dedup, RP-id filter, lock)
 *   src/uv_bridge.h / .cpp                   — Windows Hello UV bridge + host crypto bridge
 *   src/core/webauthn_core.h / .cpp          — clientDataJSON, authenticatorData, matching
 *   src/core/base64url.h / .cpp              — unpadded base64url codec
 *   src/core/sha256_pure.h / .cpp            — portable SHA-256 (test oracle / non-BCrypt path)
 *   tests/core_test.cpp                      — cross-platform pure-logic self-test
 *
 * EXE-server host contract (Windows only, see host/host_main.cpp):
 *   - const GUID* pv_webauthn_plugin_get_clsid(void);
 *   - HRESULT pv_webauthn_plugin_create_class_factory(REFIID, void**);
 *   These are exported by src/plugin_exports.cpp for the packaged out-of-process
 *   COM server; the Runner C ABI below does not call them directly.
 */
#ifndef PINEVAULT_WEBAUTHN_PLUGIN_SHIM_H_
#define PINEVAULT_WEBAUTHN_PLUGIN_SHIM_H_

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Plugin ABI version. Bump on any ABI-breaking change to the declarations below.
#define PV_WEBAUTHN_PLUGIN_ABI_VERSION 1

/// Neutral credential metadata record passed from the host app to the plugin.
/// Ownership of all referenced buffers stays with the caller for the duration
/// of the call. The plugin copies what it needs. No plaintext private key is
/// carried here: `hostKeyHandle` is an opaque reference to the encrypted key
/// material held by the unlocked PineVault vault.
typedef struct PvWebAuthnCredentialRecord {
    const uint8_t* credentialId;
    size_t credentialIdLen;
    const uint8_t* userId;
    size_t userIdLen;
    const char* rpId;             // NUL-terminated UTF-8 / ASCII
    const char* rpName;           // NUL-terminated UTF-8, may be NULL
    const char* userName;        // NUL-terminated UTF-8, may be NULL
    const char* displayName;      // NUL-terminated UTF-8, may be NULL
    const char* hostKeyHandle;    // opaque UTF-8 handle, may be NULL
} PvWebAuthnCredentialRecord;

/// Returns the plugin display name (wide string is internal; the UTF-8 name
/// is "PineVault Passkey").
const char* pv_webauthn_plugin_name(void);

/// Returns the ABI version as an integer (PV_WEBAUTHN_PLUGIN_ABI_VERSION).
int pv_webauthn_plugin_abi_version(void);

/// Register the plugin authenticator with Windows via WebAuthNPluginAddAuthenticator.
/// `rpIdUtf8` may be NULL (optional nested RP id). Returns 0 on success, a
/// negative HRESULT-style code otherwise. No-op (returns 0) on non-Windows.
int pv_webauthn_register(const char* rpIdUtf8);

/// Unregister via WebAuthNPluginRemoveAuthenticator. No-op on non-Windows.
int pv_webauthn_unregister(void);

/// Push the vault lock state from the host app. `locked` non-zero means the
/// vault is locked and the plugin reports PluginLocked through GetLockStatus.
int pv_webauthn_set_vault_locked(int locked);

/// Replace the in-memory metadata cache with the supplied records (upsert,
/// de-duplicated by credentialId). Called by the host app after unlock.
int pv_webauthn_update_credentials(const PvWebAuthnCredentialRecord* records,
                                    size_t count);

/// Push the current metadata cache to the Windows platform credential store so
/// it can appear in browser autofill (WebAuthNPluginAuthenticatorAddCredentials).
int pv_webauthn_sync_credentials_to_platform(void);

/// Remove all plugin credential metadata from the platform store (keeps the
/// local cache; use pv_webauthn_update_credentials to clear that).
int pv_webauthn_clear_platform_credentials(void);

#ifdef __cplusplus
}  // extern "C"
#endif

// ---- Internal C++ accessors (not part of the stable C ABI) -----------------
#ifdef __cplusplus
namespace pvwebauthn {
class CredentialStore;
/// Access the process-wide metadata cache singleton. Internal to the plugin.
CredentialStore& internal_store();
}  // namespace pvwebauthn
#endif

#endif  // PINEVAULT_WEBAUTHN_PLUGIN_SHIM_H_
