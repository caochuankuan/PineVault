/*
 * PineVault WebAuthn plugin — authenticator orchestration (neutral core).
 *
 * This class holds the ceremony flow that is independent of the Windows COM /
 * SDK types: credential lookup in the metadata cache, UV delegation,
 * authenticatorData construction, and assertion signing through the crypto
 * bridge. The COM entry points (IPluginAuthenticator on Windows) delegate to
 * these methods; the CTAP CBOR decode/encode steps are SDK-dependent and live
 * in the Windows export layer.
 *
 * References:
 *   - IPluginAuthenticator:
 *     https://learn.microsoft.com/en-us/windows/win32/api/pluginauthenticator/nn-pluginauthenticator-ipluginauthenticator
 *   - MakeCredential:
 *     https://learn.microsoft.com/en-us/windows/win32/api/pluginauthenticator/nf-pluginauthenticator-ipluginauthenticator-makecredential
 *   - GetAssertion:
 *     https://learn.microsoft.com/en-us/windows/win32/api/pluginauthenticator/nf-pluginauthenticator-ipluginauthenticator-getassertion
 *   - CancelOperation:
 *     https://learn.microsoft.com/en-us/windows/win32/api/pluginauthenticator/nf-pluginauthenticator-ipluginauthenticator-canceloperation
 *   - GetLockStatus:
 *     https://learn.microsoft.com/en-us/windows/win32/api/pluginauthenticator/nf-pluginauthenticator-ipluginauthenticator-getlockstatus
 */
#ifndef PINEVAULT_WEBAUTHN_AUTHENTICATOR_H_
#define PINEVAULT_WEBAUTHN_AUTHENTICATOR_H_

#include <cstddef>
#include <cstdint>
#include <memory>
#include <string>
#include <vector>

#include "credential_store.h"
#include "uv_bridge.h"

namespace pvwebauthn {

/// Neutral outcome of the raw-CBOR getAssertion ceremony. Integer values are
/// platform-independent (no HRESULT / winerror.h inclusion in neutral code);
/// the Windows COM layer maps these to HRESULTs at the export boundary.
enum class FlowStatus : int {
    Ok = 0,
    InvalidArgument = -1,  // malformed CBOR / missing field / bad hash length
    NotFound = -2,        // no cached credential matches rpId / allow-list
    Locked = -3,          // vault locked; private key inaccessible
    Cancelled = -4,       // user dismissed / cancelled UV
    UvFailed = -5,        // user verification rejected / busy
    SignFailed = -6,      // host vault signing bridge failed
    NotSupported = -7,   // UV platform unavailable
    NotImpl = -8,        // requested ceremony not wired yet
    CredentialExists = -9, // excludeList matches an existing rpId credential
};

/// Raw CTAP2 getAssertion request bytes plus platform-side context.
struct GetAssertionFlowInput {
    const uint8_t* requestBytes = nullptr;  // raw CTAP2 CBOR payload
    size_t requestLen = 0;
    std::string rpIdOverride;  // optional; empty => take rpId from the parsed CBOR
    void* hwnd = nullptr;
    std::vector<uint8_t> transactionId;  // 16-byte GUID; zero-filled when empty
};

/// Neutral getAssertion result. `encodedResponse` is the ready-to-transmit
/// CTAP2 getAssertion response CBOR; the remaining fields feed observability /
/// tests and mirror the encoded bytes.
struct GetAssertionFlowOutput {
    std::vector<uint8_t> encodedResponse;
    std::vector<uint8_t> authenticatorData;
    std::vector<uint8_t> signature;
    std::vector<uint8_t> credentialId;
    std::vector<uint8_t> userHandle;
};

/// Neutral getAssertion ceremony over raw CTAP2 CBOR bytes:
/// decodeCbor -> parseGetAssertionRequest -> validate -> credential lookup ->
/// UV delegation -> host signing -> encodeGetAssertionResponse.
/// `store`, `uv` and `crypto` are borrowed and must outlive the call.
/// Returns FlowStatus::Ok on success; otherwise a mapped failure code.
FlowStatus RunGetAssertionFlow(CredentialStore& store, IUvBridge& uv,
                               ICryptoBridge& crypto,
                               const GetAssertionFlowInput& input,
                               GetAssertionFlowOutput* output,
                               std::string* err = nullptr);

// ---- makeCredential key-generation bridge ----------------------------------

/// Request handed to the host vault when a new credential key pair is generated.
/// The plugin never holds a plaintext private key: the host returns only an
/// opaque private-key handle/reference plus the public COSE key.
struct MakeCredentialKeyRequest {
    std::string rpId;
    std::string rpName;
    std::vector<uint8_t> userId;        // user.id bytes (the future userHandle)
    std::string userName;
    std::string userDisplayName;
    std::vector<uint8_t> clientDataHash; // 32 bytes
};

/// Key material returned by the host vault for a new credential.
struct MakeCredentialKeyResult {
    std::vector<uint8_t> credentialId;
    std::vector<uint8_t> publicKeyCose;  // COSE_Key CBOR (EC2 P-256 ES256)
    /// Opaque reference to the encrypted private key in the host vault. The
    /// plugin never exports or stores a plaintext private key; this handle is
    /// later handed back to the signing bridge over the IPC channel.
    std::vector<uint8_t> privateKeyHandleOrRef;
    std::vector<uint8_t> aaguid;        // 16 bytes; zero-filled when unset
};

/// Extension bridge for makeCredential key generation. The neutral crypto
/// bridge (`ICryptoBridge`) predates this ceremony and does not expose the
/// generator method; the flow dynamic-casts to this interface. The default
/// implementation returns false (NotImpl), matching the stub crypto bridge
/// until the host vault wires the real generator over the pipe IPC. No key
/// material may be fabricated when the bridge reports it is unavailable.
class IMakeCredentialGenerator {
public:
    virtual ~IMakeCredentialGenerator() = default;

    /// Generate a new P-256 ES256 credential. Returns true on success; false
    /// when the host generator is not wired (the flow then reports NotImpl
    /// rather than emitting a placeholder key pair).
    virtual bool GenerateCredential(const MakeCredentialKeyRequest& request,
                                    MakeCredentialKeyResult* result) = 0;
};

/// Raw CTAP2 makeCredential request bytes plus platform-side context.
struct MakeCredentialFlowInput {
    const uint8_t* requestBytes = nullptr;  // raw CTAP2 CBOR payload
    size_t requestLen = 0;
    std::string rpIdOverride;  // optional; empty => take rpId from the parsed CBOR
    void* hwnd = nullptr;
    std::vector<uint8_t> transactionId;  // 16-byte GUID; zero-filled when empty
};

/// Neutral makeCredential result. `encodedResponse` is the ready-to-transmit
/// CTAP2 makeCredential response CBOR; the remaining fields mirror the encoded
/// bytes for observability / tests.
struct MakeCredentialFlowOutput {
    std::vector<uint8_t> encodedResponse;
    std::vector<uint8_t> authenticatorData;
    std::vector<uint8_t> credentialId;
    std::vector<uint8_t> publicKeyCose;
    std::vector<uint8_t> userHandle;
};

/// Neutral makeCredential ceremony over raw CTAP2 CBOR bytes:
/// decodeCbor -> parseMakeCredentialRequest -> validate -> excludeList check ->
/// UV delegation -> host key generation -> COSE public-key validation ->
/// authenticatorData assembly -> encode the none-attestation response.
/// `store`, `uv` and `crypto` are borrowed and must outlive the call.
/// Returns FlowStatus::Ok on success; otherwise a mapped failure code.
FlowStatus RunMakeCredentialFlow(CredentialStore& store, IUvBridge& uv,
                                 ICryptoBridge& crypto,
                                 const MakeCredentialFlowInput& input,
                                 MakeCredentialFlowOutput* output,
                                 std::string* err = nullptr);

/// Neutral operation request. Fields that come from decoding the CTAP CBOR
/// payload are filled by the Windows SDK decode step; tests may populate them
/// directly.
struct NeutralOperationRequest {
    std::vector<uint8_t> transactionId;       // 16-byte GUID
    void* hwnd = nullptr;
    std::vector<uint8_t> encodedRequest;       // raw CTAP2 CBOR payload
    std::vector<uint8_t> requestSignature;     // platform request signature

    std::string rpId;
    std::string rpName;
    std::string userName;
    std::string displayName;
    std::vector<uint8_t> userId;
    std::vector<uint8_t> clientDataHash;       // 32 bytes
    std::vector<std::vector<uint8_t>> allowList;
    bool isGetAssertion = true;
};

/// Neutral operation response. `encodedResponse` is populated by the SDK CBOR
/// encoder on Windows; the neutral fields below feed that encoder.
struct NeutralOperationResponse {
    std::vector<uint8_t> encodedResponse;
    std::vector<uint8_t> authenticatorData;
    std::vector<uint8_t> signature;
    std::vector<uint8_t> credentialId;
    std::vector<uint8_t> userId;
};

class PluginAuthenticator {
public:
    PluginAuthenticator(CredentialStore& store,
                        std::unique_ptr<IUvBridge> uvBridge,
                        std::unique_ptr<ICryptoBridge> cryptoBridge);

    /// makeCredential ceremony (neutral). Returns 0 on success, negative
    /// HRESULT-style code otherwise.
    int MakeCredential(const NeutralOperationRequest& request,
                       NeutralOperationResponse* response);

    /// getAssertion ceremony (neutral). Returns 0 on success, negative
    /// HRESULT-style code otherwise.
    int GetAssertion(const NeutralOperationRequest& request,
                     NeutralOperationResponse* response);

    /// getAssertion ceremony over raw CTAP2 CBOR bytes (see RunGetAssertionFlow).
    FlowStatus RunGetAssertionRaw(const GetAssertionFlowInput& input,
                                  GetAssertionFlowOutput* output,
                                  std::string* err = nullptr);

    /// makeCredential ceremony over raw CTAP2 CBOR bytes (see RunMakeCredentialFlow).
    FlowStatus RunMakeCredentialRaw(const MakeCredentialFlowInput& input,
                                    MakeCredentialFlowOutput* output,
                                    std::string* err = nullptr);

    /// Cancel the in-flight operation matching `transactionId`.
    void CancelOperation(const std::vector<uint8_t>& transactionId);

    /// Current vault lock status (mirrors GetLockStatus).
    bool IsLocked() const;

private:
    CredentialStore& store_;
    std::unique_ptr<IUvBridge> uv_;
    std::unique_ptr<ICryptoBridge> crypto_;
    std::vector<uint8_t> cancelledTransactionId_;
};

/// Test-only bridge registry: the C test wrapper below uses these installed
/// bridges when present, falling back to CreateUvBridge()/CreateCryptoBridge()
/// stubs. Not part of the stable host ABI.
namespace test {
void InstallTestBridges(std::unique_ptr<IUvBridge> uv,
                        std::unique_ptr<ICryptoBridge> crypto);
void ClearTestBridges();
}  // namespace test

}  // namespace pvwebauthn

// ---- Test-only C-level wrapper (non-stable ABI) ------------------------------
//
// Exposed for C-level test harnesses: runs the neutral getAssertion CBOR flow
// against the process-wide store and the registered test bridges (or default
// stubs). On success `*out` receives a malloc'd CBOR response buffer owned by
// the caller, which must release it with pv_webauthn_test_free_buffer.
#ifdef __cplusplus
extern "C" {
#endif

int pv_webauthn_test_run_get_assertion_cb(const uint8_t* in, size_t in_len,
                                          uint8_t** out, size_t* out_len);
int pv_webauthn_test_run_make_credential_cb(const uint8_t* in, size_t in_len,
                                             uint8_t** out, size_t* out_len);
void pv_webauthn_test_free_buffer(uint8_t* buffer);

#ifdef __cplusplus
}
#endif

#endif  // PINEVAULT_WEBAUTHN_AUTHENTICATOR_H_
