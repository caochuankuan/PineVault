/*
 * PineVault WebAuthn plugin — local compatibility declarations.
 *
 * Included ONLY on Windows when the installed Windows SDK does not provide
 * <webauthnplugin.h> / <pluginauthenticator.h> (Windows SDK < 10.0.26100.7175
 * or an older 24H2 build). Field names, order, enums and the IID below are
 * mirrored from the official headers published in the microsoft/webauthn
 * repository:
 *   - https://github.com/microsoft/webauthn/blob/master/pluginauthenticator.idl
 *   - https://github.com/microsoft/webauthn/blob/master/pluginauthenticator.h
 *   - https://github.com/microsoft/webauthn/blob/master/webauthnplugin.h
 * and cross-checked against the Microsoft Learn reference pages listed per
 * declaration. On a modern SDK build the real headers are included instead
 * (see webauthn_plugin_shim.h / plugin_exports.cpp) and these declarations are
 * skipped.
 *
 * IID source (official, not a guess):
 *   IID_IPluginAuthenticator = d26bcf6f-b54c-43ff-9f06-d5bf148625f7
 *   taken verbatim from pluginauthenticator.idl `uuid(...)` / MIDL_INTERFACE.
 *
 * CLSID note:
 *   The plugin COM class CLSID is a vendor-generated identifier (the Microsoft
 *   sample used 7fa07696-e94e-4a72-b8fd-6890c5897a35 for its own sample
 *   class). The constant below is a PLACEHOLDER: generate a new GUID with
 *   guidgen.exe / uuidgen.exe before shipping. It is not a Microsoft-assigned
 *   identifier.
 *
 * Official Learn references:
 *   - Index (functions / interfaces / structures):
 *     https://learn.microsoft.com/en-us/windows/win32/api/_webauthn/
 *   - IPluginAuthenticator:
 *     https://learn.microsoft.com/en-us/windows/win32/api/pluginauthenticator/nn-pluginauthenticator-ipluginauthenticator
 *   - WEBAUTHN_PLUGIN_OPERATION_REQUEST:
 *     https://learn.microsoft.com/en-us/windows/win32/api/pluginauthenticator/ns-pluginauthenticator-webauthn_plugin_operation_request
 *   - WEBAUTHN_PLUGIN_OPERATION_RESPONSE:
 *     https://learn.microsoft.com/en-us/windows/win32/api/pluginauthenticator/ns-pluginauthenticator-webauthn_plugin_operation_response
 *   - WEBAUTHN_PLUGIN_CANCEL_OPERATION_REQUEST:
 *     https://learn.microsoft.com/en-us/windows/win32/api/pluginauthenticator/ns-pluginauthenticator-webauthn_plugin_cancel_operation_request
 *   - WEBAUTHN_PLUGIN_CREDENTIAL_DETAILS:
 *     https://learn.microsoft.com/en-us/windows/win32/api/webauthnplugin/ns-webauthnplugin-webauthn_plugin_credential_details
 *   - WEBAUTHN_PLUGIN_ADD_AUTHENTICATOR_OPTIONS:
 *     https://learn.microsoft.com/en-us/windows/win32/api/webauthnplugin/ns-webauthnplugin-webauthn_plugin_add_authenticator_options
 *   - WEBAUTHN_PLUGIN_ADD_AUTHENTICATOR_RESPONSE:
 *     https://learn.microsoft.com/en-us/windows/win32/api/webauthnplugin/ns-webauthnplugin-webauthn_plugin_add_authenticator_response
 *   - WEBAUTHN_PLUGIN_USER_VERIFICATION_REQUEST:
 *     https://learn.microsoft.com/en-us/windows/win32/api/webauthnplugin/ns-webauthnplugin-webauthn_plugin_user_verification_request
 *   - PLUGIN_LOCK_STATUS:
 *     https://learn.microsoft.com/en-us/windows/win32/api/pluginauthenticator/ne-pluginauthenticator-plugin_lock_status
 *   - WEBAUTHN_PLUGIN_REQUEST_TYPE:
 *     https://learn.microsoft.com/en-us/windows/win32/api/pluginauthenticator/ne-pluginauthenticator-webauthn_plugin_request_type
 *   - AUTHENTICATOR_STATE:
 *     https://learn.microsoft.com/en-us/windows/win32/api/webauthnplugin/ne-webauthnplugin-authenticator_state
 */
#ifndef PINEVAULT_WEBAUTHN_COMPAT_H_
#define PINEVAULT_WEBAUTHN_COMPAT_H_

#ifdef _WIN32
#include <guiddef.h>
#include <windows.h>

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

// WEBAUTHN_PLUGIN_REQUEST_TYPE — only CTAP2 CBOR is defined publicly.
// https://learn.microsoft.com/en-us/windows/win32/api/pluginauthenticator/ne-pluginauthenticator-webauthn_plugin_request_type
typedef enum _WEBAUTHN_PLUGIN_REQUEST_TYPE {
    WEBAUTHN_PLUGIN_REQUEST_TYPE_CTAP2_CBOR = 0x1
} WEBAUTHN_PLUGIN_REQUEST_TYPE;

// PLUGIN_LOCK_STATUS — https://learn.microsoft.com/en-us/windows/win32/api/pluginauthenticator/ne-pluginauthenticator-plugin_lock_status
typedef enum _PLUGIN_LOCK_STATUS {
    PluginLocked = 0,
    PluginUnlocked = 1
} PLUGIN_LOCK_STATUS;

// AUTHENTICATOR_STATE — https://learn.microsoft.com/en-us/windows/win32/api/webauthnplugin/ne-webauthnplugin-authenticator_state
typedef enum _AUTHENTICATOR_STATE {
    AuthenticatorState_Disabled = 0,
    AuthenticatorState_Enabled = 1
} AUTHENTICATOR_STATE;

// Forward declarations for the operation request/response structs.
typedef struct _WEBAUTHN_PLUGIN_OPERATION_REQUEST
    WEBAUTHN_PLUGIN_OPERATION_REQUEST;
typedef struct _WEBAUTHN_PLUGIN_OPERATION_RESPONSE
    WEBAUTHN_PLUGIN_OPERATION_RESPONSE;
typedef struct _WEBAUTHN_PLUGIN_CANCEL_OPERATION_REQUEST
    WEBAUTHN_PLUGIN_CANCEL_OPERATION_REQUEST;
typedef struct _WEBAUTHN_PLUGIN_CREDENTIAL_DETAILS
    WEBAUTHN_PLUGIN_CREDENTIAL_DETAILS;
typedef struct _WEBAUTHN_PLUGIN_ADD_AUTHENTICATOR_OPTIONS
    WEBAUTHN_PLUGIN_ADD_AUTHENTICATOR_OPTIONS;
typedef struct _WEBAUTHN_PLUGIN_ADD_AUTHENTICATOR_RESPONSE
    WEBAUTHN_PLUGIN_ADD_AUTHENTICATOR_RESPONSE;
typedef struct _WEBAUTHN_PLUGIN_USER_VERIFICATION_REQUEST
    WEBAUTHN_PLUGIN_USER_VERIFICATION_REQUEST;

// WEBAUTHN_PLUGIN_OPERATION_REQUEST — field order per official header/IDL.
struct _WEBAUTHN_PLUGIN_OPERATION_REQUEST {
    HWND hWnd;
    GUID transactionId;
    DWORD cbRequestSignature;
    BYTE* pbRequestSignature;
    WEBAUTHN_PLUGIN_REQUEST_TYPE requestType;
    DWORD cbEncodedRequest;
    BYTE* pbEncodedRequest;
};

// WEBAUTHN_PLUGIN_OPERATION_RESPONSE.
struct _WEBAUTHN_PLUGIN_OPERATION_RESPONSE {
    DWORD cbEncodedResponse;
    BYTE* pbEncodedResponse;
};

// WEBAUTHN_PLUGIN_CANCEL_OPERATION_REQUEST.
struct _WEBAUTHN_PLUGIN_CANCEL_OPERATION_REQUEST {
    GUID transactionId;
    DWORD cbRequestSignature;
    BYTE* pbRequestSignature;
};

// WEBAUTHN_PLUGIN_CREDENTIAL_DETAILS.
struct _WEBAUTHN_PLUGIN_CREDENTIAL_DETAILS {
    DWORD cbCredentialId;
    const BYTE* pbCredentialId;
    LPCWSTR pwszRpId;
    LPCWSTR pwszRpName;
    DWORD cbUserId;
    const BYTE* pbUserId;
    LPCWSTR pwszUserName;
    LPCWSTR pwszUserDisplayName;
};

// WEBAUTHN_PLUGIN_ADD_AUTHENTICATOR_OPTIONS.
struct _WEBAUTHN_PLUGIN_ADD_AUTHENTICATOR_OPTIONS {
    LPCWSTR pwszAuthenticatorName;
    REFCLSID rclsid;
    LPCWSTR pwszPluginRpId;
    LPCWSTR pwszLightThemeLogoSvg;
    LPCWSTR pwszDarkThemeLogoSvg;
    DWORD cbAuthenticatorInfo;
    const BYTE* pbAuthenticatorInfo;
    DWORD cSupportedRpIds;
    const LPCWSTR* ppwszSupportedRpIds;
};

// WEBAUTHN_PLUGIN_ADD_AUTHENTICATOR_RESPONSE.
struct _WEBAUTHN_PLUGIN_ADD_AUTHENTICATOR_RESPONSE {
    DWORD cbOpSignPubKey;
    PBYTE pbOpSignPubKey;
};

// WEBAUTHN_PLUGIN_USER_VERIFICATION_REQUEST.
struct _WEBAUTHN_PLUGIN_USER_VERIFICATION_REQUEST {
    HWND hwnd;
    REFGUID rguidTransactionId;
    LPCWSTR pwszUsername;
    LPCWSTR pwszDisplayHint;
};

// Official IID of IPluginAuthenticator.
// Source: microsoft/webauthn pluginauthenticator.idl, uuid(d26bcf6f-b54c-43ff-9f06-d5bf148625f7).
static const IID IID_IPluginAuthenticator = {
    0xd26bcf6f, 0xb54c, 0x43ff, {0x9f, 0x06, 0xd5, 0xbf, 0x14, 0x86, 0x25, 0xf7}};

// Placeholder vendor CLSID. Replace with a guidgen/uuidgen GUID before shipping;
// not a Microsoft-assigned identifier.
static const CLSID PV_PLUGIN_CLSID_PLACEHOLDER = {
    0xb5a1a000, 0x00a1, 0x40a1, {0x9a, 0x50, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01}};

#endif  // _WIN32
#endif  // PINEVAULT_WEBAUTHN_COMPAT_H_
