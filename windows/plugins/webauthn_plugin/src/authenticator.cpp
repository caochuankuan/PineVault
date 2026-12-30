/*
 * PineVault WebAuthn plugin — authenticator orchestration implementation.
 * See authenticator.h for references.
 */
#include "authenticator.h"

#include <cstdlib>
#include <cstring>

#include "core/cbor.h"
#include "core/webauthn_core.h"
#include "webauthn_plugin_shim.h"

namespace pvwebauthn {
namespace {

// HRESULT-style codes (mirror winerror.h when the Windows SDK is available).
constexpr int kOk = 0;
constexpr int kInvalidArg = static_cast<int>(0x80070057u);   // E_INVALIDARG
constexpr int kFail = static_cast<int>(0x80004005u);          // E_FAIL
constexpr int kNotFound = static_cast<int>(0x80090011u);      // NTE_NOT_FOUND
constexpr int kCancelled = static_cast<int>(0x80090036u);    // NTE_USER_CANCELLED
constexpr int kNotImpl = static_cast<int>(0x80004001u);      // E_NOTIMPL

int MapUvResult(UvResult r) {
    switch (r) {
        case UvResult::Ok: return kOk;
        case UvResult::Cancelled: return kCancelled;
        case UvResult::NotSupported: return kNotImpl;
        case UvResult::Busy:
        case UvResult::Failed: return kFail;
    }
    return kFail;
}

// Validate a decoded COSE_Key CBOR value as an EC2 P-256 ES256 public key:
//   kty(1)=2 (EC2), alg(3)=-7 (ES256), crv(-1)=1 (P-256),
//   x(-2)=32B, y(-3)=32B. Returns false on any mismatch so a malformed host
//   key can never be turned into a deformed attestation.
bool ValidateCoseEs256PublicKey(const cbor::CborValue& cose,
                               std::vector<uint8_t>* xOut,
                               std::vector<uint8_t>* yOut) {
    if (cose.type != cbor::CborType::Map) return false;

    const cbor::CborValue* kty = cose.findIntKey(1);
    if (!kty || kty->type != cbor::CborType::Uint || kty->uintValue != 2) return false;

    const cbor::CborValue* alg = cose.findIntKey(3);
    if (!alg || alg->toInt() != -7) return false;

    const cbor::CborValue* crv = cose.findIntKey(-1);
    if (!crv || crv->type != cbor::CborType::Uint || crv->uintValue != 1) return false;

    const cbor::CborValue* x = cose.findIntKey(-2);
    if (!x || x->type != cbor::CborType::Bytes || x->bytes.size() != 32) return false;

    const cbor::CborValue* y = cose.findIntKey(-3);
    if (!y || y->type != cbor::CborType::Bytes || y->bytes.size() != 32) return false;

    if (xOut) *xOut = x->bytes;
    if (yOut) *yOut = y->bytes;
    return true;
}

}  // namespace

// ---- Raw CBOR getAssertion flow (shared by Windows COM and tests) -----------

namespace {

// Test bridge registry used by the C-level test wrapper.
std::unique_ptr<IUvBridge> g_testUv;
std::unique_ptr<ICryptoBridge> g_testCrypto;

FlowStatus ReportFail(std::string* err, FlowStatus status, const char* message) {
    if (err) *err = message;
    return status;
}

}  // namespace

FlowStatus RunGetAssertionFlow(CredentialStore& store, IUvBridge& uv,
                               ICryptoBridge& crypto,
                               const GetAssertionFlowInput& input,
                               GetAssertionFlowOutput* output,
                               std::string* err) {
    if (!output) return ReportFail(err, FlowStatus::InvalidArgument, "null output");
    output->encodedResponse.clear();

    if (!input.requestBytes || input.requestLen == 0) {
        return ReportFail(err, FlowStatus::InvalidArgument, "empty encoded request");
    }

    // 1. Decode the CTAP2 CBOR request (defensive depth / length / truncation
    //    limits enforced by the neutral cbor decoder).
    cbor::CborValue root;
    if (!cbor::decodeCbor(input.requestBytes, input.requestLen, root, err)) {
        return FlowStatus::InvalidArgument;
    }

    // 2. Parse into the getAssertion DTO (rpId / clientDataHash / allowList /
    //    UV option).
    cbor::GetAssertionRequest req;
    if (!cbor::parseGetAssertionRequest(root, req, err)) {
        return FlowStatus::InvalidArgument;
    }
    if (req.clientDataHash.size() != 32) {
        return ReportFail(err, FlowStatus::InvalidArgument,
                          "clientDataHash is not 32 bytes");
    }

    const std::string rpId =
        input.rpIdOverride.empty() ? req.rpId : input.rpIdOverride;
    if (rpId.empty()) {
        return ReportFail(err, FlowStatus::InvalidArgument, "rpId missing");
    }

    // 3. The vault must be unlocked; the plaintext private key lives in the
    //    host vault and is never held in this cache.
    if (store.isLocked()) {
        return ReportFail(err, FlowStatus::Locked, "vault is locked");
    }

    // 4. Credential lookup: match rpId first, then honor the allow-list.
    const auto matches = store.filterByRpId(rpId, req.allowList);
    if (matches.empty()) {
        return ReportFail(err, FlowStatus::NotFound, "no matching credential");
    }
    const MetadataRecord& credential = matches.front();

    // 5. User verification through the OS-mediated Windows Hello path.
    std::vector<uint8_t> txn = input.transactionId;
    if (txn.size() != 16) txn.assign(16, 0);

    const std::vector<uint8_t> requestBuffer(
        input.requestBytes, input.requestBytes + input.requestLen);
    const UvResult uvResult = uv.PerformUserVerification(
        input.hwnd, txn.data(), credential.userName, credential.displayName,
        requestBuffer);
    switch (uvResult) {
        case UvResult::Ok:
            break;
        case UvResult::Cancelled:
            return ReportFail(err, FlowStatus::Cancelled, "user cancelled");
        case UvResult::NotSupported:
            return ReportFail(err, FlowStatus::NotSupported, "UV not supported");
        case UvResult::Busy:
        case UvResult::Failed:
            return ReportFail(err, FlowStatus::UvFailed, "UV failed");
    }

    // 6. Authenticator data (getAssertion: no attested credential data).
    //    Flags follow the Microsoft sample: UP|UV|BE|BS = 0x1d.
    const auto authenticatorData = buildAuthenticatorDataGetAssertion(
        rpId, /*up=*/true, /*uv=*/true, /*be=*/true, /*bs=*/true,
        /*signCount=*/0);

    // 7. Delegate signing to the unlocked host vault (private key never here).
    AssertionSignRequest signReq;
    signReq.hostKeyHandle = credential.hostKeyHandle;
    signReq.authenticatorData = authenticatorData;
    signReq.clientDataHash = req.clientDataHash;
    signReq.credentialId = credential.credentialId;

    AssertionSignResponse signResp;
    if (crypto.SignAssertion(signReq, &signResp) != 0) {
        return ReportFail(err, FlowStatus::SignFailed, "host signing failed");
    }

    // 8. Assemble the neutral result and encode the CTAP2 response CBOR.
    output->authenticatorData = authenticatorData;
    output->signature = std::move(signResp.signature);
    output->credentialId = credential.credentialId;
    output->userHandle = credential.userId;
    output->encodedResponse = cbor::encodeGetAssertionResponse(
        output->credentialId, authenticatorData, output->signature,
        output->userHandle);
    return FlowStatus::Ok;
}

// ---- Raw CBOR makeCredential flow (shared by Windows COM and tests) ---------

namespace {

// Map the neutral UV outcome onto the makeCredential flow statuses (same
// mapping as the getAssertion flow).
FlowStatus MapMakeCredentialUvResult(UvResult r) {
    switch (r) {
        case UvResult::Ok: return FlowStatus::Ok;
        case UvResult::Cancelled: return FlowStatus::Cancelled;
        case UvResult::NotSupported: return FlowStatus::NotSupported;
        case UvResult::Busy:
        case UvResult::Failed: return FlowStatus::UvFailed;
    }
    return FlowStatus::UvFailed;
}

}  // namespace

FlowStatus RunMakeCredentialFlow(CredentialStore& store, IUvBridge& uv,
                                 ICryptoBridge& crypto,
                                 const MakeCredentialFlowInput& input,
                                 MakeCredentialFlowOutput* output,
                                 std::string* err) {
    if (!output) return ReportFail(err, FlowStatus::InvalidArgument, "null output");
    output->encodedResponse.clear();
    output->authenticatorData.clear();
    output->credentialId.clear();
    output->publicKeyCose.clear();
    output->userHandle.clear();

    if (!input.requestBytes || input.requestLen == 0) {
        return ReportFail(err, FlowStatus::InvalidArgument, "empty encoded request");
    }

    // 1. Decode the CTAP2 CBOR request (defensive limits enforced by the
    //    neutral cbor decoder).
    cbor::CborValue root;
    if (!cbor::decodeCbor(input.requestBytes, input.requestLen, root, err)) {
        return FlowStatus::InvalidArgument;
    }

    // 2. Parse into the makeCredential DTO (clientDataHash / rp / user /
    //    pubKeyCredParams / excludeList / UV option).
    cbor::MakeCredentialRequest req;
    if (!cbor::parseMakeCredentialRequest(root, req, err)) {
        return FlowStatus::InvalidArgument;
    }

    // 3. Field validation per CTAP2 / WebAuthn:
    //    - clientDataHash must be exactly 32 bytes;
    //    - rpId must be present;
    //    - user.id must be present and at most 64 bytes;
    //    - an ES256 (-7) public-key algorithm must be advertised.
    if (req.clientDataHash.size() != 32) {
        return ReportFail(err, FlowStatus::InvalidArgument,
                          "clientDataHash is not 32 bytes");
    }

    const std::string rpId =
        input.rpIdOverride.empty() ? req.rpId : input.rpIdOverride;
    if (rpId.empty()) {
        return ReportFail(err, FlowStatus::InvalidArgument, "rpId missing");
    }

    if (req.userId.empty() || req.userId.size() > 64) {
        return ReportFail(err, FlowStatus::InvalidArgument,
                          "user.id missing or longer than 64 bytes");
    }

    if (!req.supportsEs256) {
        return ReportFail(err, FlowStatus::NotSupported,
                          "advertised public-key algorithms do not include ES256 (-7)");
    }

    // 4. The vault must be unlocked; the plaintext private key lives in the host
    //    vault and is never held in this cache.
    if (store.isLocked()) {
        return ReportFail(err, FlowStatus::Locked, "vault is locked");
    }

    // 5. excludeList: reject provisioning a new credential when an existing
    //    credential for the same rpId is already cached (CTAP2
    //    excludeCredentials semantics).
    for (const auto& excludedId : req.excludeCredentials) {
        const MetadataRecord* existing = store.find(excludedId);
        if (existing && existing->rpId == rpId) {
            return ReportFail(err, FlowStatus::CredentialExists,
                              "excludeList matches an existing credential for this rpId");
        }
    }

    // 6. User verification through the OS-mediated Windows Hello path.
    std::vector<uint8_t> txn = input.transactionId;
    if (txn.size() != 16) txn.assign(16, 0);

    const std::vector<uint8_t> requestBuffer(
        input.requestBytes, input.requestBytes + input.requestLen);
    const UvResult uvResult = uv.PerformUserVerification(
        input.hwnd, txn.data(), req.userName, req.userDisplayName, requestBuffer);
    const FlowStatus uvStatus = MapMakeCredentialUvResult(uvResult);
    if (uvStatus != FlowStatus::Ok) {
        return ReportFail(err, uvStatus, "user verification did not succeed");
    }

    // 7. Delegate P-256 key generation to the unlocked host vault through the
    //    optional generator extension bridge. The default stub crypto bridge
    //    does not implement it; in that case report NotImpl honestly rather
    //    than fabricating a credentialId or a placeholder key pair.
    auto* generator = dynamic_cast<IMakeCredentialGenerator*>(&crypto);
    if (!generator) {
        return ReportFail(err, FlowStatus::NotImpl,
                          "host key-generation bridge is not wired");
    }

    MakeCredentialKeyRequest keyReq;
    keyReq.rpId = rpId;
    keyReq.rpName = req.rpName;
    keyReq.userId = req.userId;
    keyReq.userName = req.userName;
    keyReq.userDisplayName = req.userDisplayName;
    keyReq.clientDataHash = req.clientDataHash;

    MakeCredentialKeyResult keyResult;
    if (!generator->GenerateCredential(keyReq, &keyResult)) {
        return ReportFail(err, FlowStatus::NotImpl,
                          "host vault declined key generation");
    }

    // 8. Validate the host-returned material before assembling attestation
    //    data: a non-empty credentialId and a well-formed EC2 P-256 ES256
    //    COSE public key. A malformed public key must never produce a deformed
    //    attestation.
    if (keyResult.credentialId.empty()) {
        return ReportFail(err, FlowStatus::SignFailed, "generated credentialId is empty");
    }

    cbor::CborValue cose;
    if (!cbor::decodeCbor(keyResult.publicKeyCose, cose, err)) {
        return ReportFail(err, FlowStatus::SignFailed,
                          "generated COSE public key is not valid CBOR");
    }
    std::vector<uint8_t> coseX, coseY;
    if (!ValidateCoseEs256PublicKey(cose, &coseX, &coseY)) {
        return ReportFail(err, FlowStatus::SignFailed,
                          "generated public key is not an EC2 P-256 ES256 COSE key");
    }

    // 9. AAGUID: exactly 16 bytes. Until a product AAGUID is registered, use
    //    the all-zero 16-byte AAGUID per the CTAP2 none-attestation convention.
    std::vector<uint8_t> aaguid = keyResult.aaguid;
    if (aaguid.size() != 16) aaguid.assign(16, 0);

    AttestedCredentialData attested;
    attested.aaguid = aaguid;
    attested.credentialId = keyResult.credentialId;
    attested.cosePublicKey = keyResult.publicKeyCose;

    // 10. Assemble authenticatorData. Flags carry UP|UV|AT (0x45); BE/BS are
    //     left unset on this none-attestation path. The attested credential
    //     data (AAGUID || credentialIdLen || credentialId || COSE public key)
    //     is appended by buildAuthenticatorDataMakeCredential.
    const auto authenticatorData = buildAuthenticatorDataMakeCredential(
        rpId, /*up=*/true, /*uv=*/true, /*be=*/false, /*bs=*/false,
        /*signCount=*/0, attested);

    // 11. Encode the CTAP2 makeCredential response map:
    //       1: fmt     = "none"
    //       2: authData = full authenticatorData bytes (attested credential
    //                     data included)
    //       3: attStmt  = {} empty map
    //     The WebAuthn-layer attestationObject (fmt/attStmt/authData) is
    //     reconstructed by the platform from these fields; fmt="none" carries
    //     an empty attestation statement.
    cbor::CborWriter writer;
    writer.writeMap(3);
    writer.writeUint(1);
    writer.writeString("none");
    writer.writeUint(2);
    writer.writeBytes(authenticatorData);
    writer.writeUint(3);
    writer.writeMap(0);

    output->authenticatorData = authenticatorData;
    output->credentialId = keyResult.credentialId;
    output->publicKeyCose = keyResult.publicKeyCose;
    output->userHandle = req.userId;
    output->encodedResponse = writer.takeData();
    return FlowStatus::Ok;
}

PluginAuthenticator::PluginAuthenticator(
    CredentialStore& store, std::unique_ptr<IUvBridge> uvBridge,
    std::unique_ptr<ICryptoBridge> cryptoBridge)
    : store_(store),
      uv_(std::move(uvBridge)),
      crypto_(std::move(cryptoBridge)) {}

FlowStatus PluginAuthenticator::RunGetAssertionRaw(
    const GetAssertionFlowInput& input, GetAssertionFlowOutput* output,
    std::string* err) {
    return RunGetAssertionFlow(store_, *uv_, *crypto_, input, output, err);
}

FlowStatus PluginAuthenticator::RunMakeCredentialRaw(
    const MakeCredentialFlowInput& input, MakeCredentialFlowOutput* output,
    std::string* err) {
    return RunMakeCredentialFlow(store_, *uv_, *crypto_, input, output, err);
}

int PluginAuthenticator::GetAssertion(const NeutralOperationRequest& request,
                                       NeutralOperationResponse* response) {
    if (!response) return kInvalidArg;
    if (request.rpId.empty() || request.clientDataHash.size() != 32 ||
        request.transactionId.size() != 16) {
        return kInvalidArg;
    }

    // 1. Resolve credentials for this RP id (allow-list honored when present).
    const auto matches = store_.filterByRpId(request.rpId, request.allowList);
    if (matches.empty()) return kNotFound;
    const MetadataRecord& credential = matches.front();

    // 2. User verification through the OS-mediated Windows Hello path.
    const std::string userName =
        request.userName.empty() ? credential.userName : request.userName;
    const int uvHr = MapUvResult(uv_->PerformUserVerification(
        request.hwnd, request.transactionId.data(), userName,
        request.displayName, request.encodedRequest));
    if (uvHr != kOk) return uvHr;

    // 3. Authenticator data for getAssertion (no attested credential data).
    //    Flags follow the Microsoft sample: UP|UV|BE|BS = 0x1d.
    const auto authenticatorData = buildAuthenticatorDataGetAssertion(
        request.rpId, /*up=*/true, /*uv=*/true, /*be=*/true, /*bs=*/true,
        /*signCount=*/0);

    // 4. Delegate signing to the unlocked host vault (private key never here).
    AssertionSignRequest signReq;
    signReq.hostKeyHandle = credential.hostKeyHandle;
    signReq.authenticatorData = authenticatorData;
    signReq.clientDataHash = request.clientDataHash;
    signReq.credentialId = credential.credentialId;

    AssertionSignResponse signResp;
    const int signHr = crypto_->SignAssertion(signReq, &signResp);
    if (signHr != kOk) return signHr;

    response->authenticatorData = authenticatorData;
    response->signature = std::move(signResp.signature);
    response->credentialId = credential.credentialId;
    response->userId = credential.userId;
    return kOk;
}

int MapMakeCredentialStatus(FlowStatus s) {
    switch (s) {
        case FlowStatus::Ok: return kOk;
        case FlowStatus::InvalidArgument: return kInvalidArg;
        case FlowStatus::NotFound: return kNotFound;
        case FlowStatus::Locked: return kFail;
        case FlowStatus::Cancelled: return kCancelled;
        case FlowStatus::UvFailed:
        case FlowStatus::SignFailed: return kFail;
        case FlowStatus::NotSupported: return kNotImpl;
        case FlowStatus::NotImpl: return kNotImpl;
        case FlowStatus::CredentialExists: return kFail;
    }
    return kFail;
}

int PluginAuthenticator::MakeCredential(const NeutralOperationRequest& request,
                                        NeutralOperationResponse* response) {
    if (!response) return kInvalidArg;

    // Delegate to the shared raw-CBOR makeCredential flow. The legacy neutral
    // request carries the pre-parsed fields; the raw flow re-validates the
    // encoded request and performs UV, host key generation and attestation
    // assembly. When the host generator bridge is not wired (default stub
    // crypto bridge), the flow returns NotImpl honestly instead of emitting
    // a fabricated key pair or placeholder attestation material.
    MakeCredentialFlowInput input;
    input.requestBytes = request.encodedRequest.data();
    input.requestLen = request.encodedRequest.size();
    input.rpIdOverride = request.rpId;
    input.hwnd = request.hwnd;
    input.transactionId = request.transactionId;

    MakeCredentialFlowOutput output;
    std::string err;
    const FlowStatus status =
        RunMakeCredentialFlow(store_, *uv_, *crypto_, input, &output, &err);
    if (status != FlowStatus::Ok) return MapMakeCredentialStatus(status);

    response->authenticatorData = output.authenticatorData;
    response->credentialId = output.credentialId;
    response->userId = output.userHandle;
    return kOk;
}

void PluginAuthenticator::CancelOperation(
    const std::vector<uint8_t>& transactionId) {
    cancelledTransactionId_ = transactionId;
}

bool PluginAuthenticator::IsLocked() const { return store_.isLocked(); }

// ---- Test-only bridge registry + C wrapper ----------------------------------

namespace test {

void InstallTestBridges(std::unique_ptr<IUvBridge> uv,
                        std::unique_ptr<ICryptoBridge> crypto) {
    g_testUv = std::move(uv);
    g_testCrypto = std::move(crypto);
}

void ClearTestBridges() {
    g_testUv.reset();
    g_testCrypto.reset();
}

}  // namespace test

}  // namespace pvwebauthn

extern "C" int pv_webauthn_test_run_get_assertion_cb(
    const uint8_t* in, size_t in_len, uint8_t** out, size_t* out_len) {
    if (out) *out = nullptr;
    if (out_len) *out_len = 0;
    if (!in || in_len == 0 || !out || !out_len) {
        return static_cast<int>(pvwebauthn::FlowStatus::InvalidArgument);
    }

    auto& store = pvwebauthn::internal_store();

    // Fall back to the default platform stubs when no test bridges are installed.
    std::unique_ptr<pvwebauthn::IUvBridge> defaultUv;
    std::unique_ptr<pvwebauthn::ICryptoBridge> defaultCrypto;
    pvwebauthn::IUvBridge* uv = pvwebauthn::g_testUv.get();
    pvwebauthn::ICryptoBridge* crypto = pvwebauthn::g_testCrypto.get();
    if (!uv) {
        defaultUv = pvwebauthn::CreateUvBridge();
        uv = defaultUv.get();
    }
    if (!crypto) {
        defaultCrypto = pvwebauthn::CreateCryptoBridge();
        crypto = defaultCrypto.get();
    }

    pvwebauthn::GetAssertionFlowInput input;
    input.requestBytes = in;
    input.requestLen = in_len;

    pvwebauthn::GetAssertionFlowOutput output;
    std::string err;
    const pvwebauthn::FlowStatus status =
        pvwebauthn::RunGetAssertionFlow(store, *uv, *crypto, input, &output, &err);
    if (status != pvwebauthn::FlowStatus::Ok) {
        return static_cast<int>(status);
    }

    uint8_t* buffer = static_cast<uint8_t*>(std::malloc(output.encodedResponse.size()));
    if (!buffer) return static_cast<int>(pvwebauthn::FlowStatus::SignFailed);
    std::memcpy(buffer, output.encodedResponse.data(), output.encodedResponse.size());
    *out = buffer;
    *out_len = output.encodedResponse.size();
    return 0;
}

extern "C" int pv_webauthn_test_run_make_credential_cb(
    const uint8_t* in, size_t in_len, uint8_t** out, size_t* out_len) {
    if (out) *out = nullptr;
    if (out_len) *out_len = 0;
    if (!in || in_len == 0 || !out || !out_len) {
        return static_cast<int>(pvwebauthn::FlowStatus::InvalidArgument);
    }

    auto& store = pvwebauthn::internal_store();

    // Fall back to the default platform stubs when no test bridges are installed.
    std::unique_ptr<pvwebauthn::IUvBridge> defaultUv;
    std::unique_ptr<pvwebauthn::ICryptoBridge> defaultCrypto;
    pvwebauthn::IUvBridge* uv = pvwebauthn::g_testUv.get();
    pvwebauthn::ICryptoBridge* crypto = pvwebauthn::g_testCrypto.get();
    if (!uv) {
        defaultUv = pvwebauthn::CreateUvBridge();
        uv = defaultUv.get();
    }
    if (!crypto) {
        defaultCrypto = pvwebauthn::CreateCryptoBridge();
        crypto = defaultCrypto.get();
    }

    pvwebauthn::MakeCredentialFlowInput input;
    input.requestBytes = in;
    input.requestLen = in_len;

    pvwebauthn::MakeCredentialFlowOutput output;
    std::string err;
    const pvwebauthn::FlowStatus status =
        pvwebauthn::RunMakeCredentialFlow(store, *uv, *crypto, input, &output, &err);
    if (status != pvwebauthn::FlowStatus::Ok) {
        return static_cast<int>(status);
    }

    uint8_t* buffer = static_cast<uint8_t*>(std::malloc(output.encodedResponse.size()));
    if (!buffer) return static_cast<int>(pvwebauthn::FlowStatus::SignFailed);
    std::memcpy(buffer, output.encodedResponse.data(), output.encodedResponse.size());
    *out = buffer;
    *out_len = output.encodedResponse.size();
    return 0;
}

extern "C" void pv_webauthn_test_free_buffer(uint8_t* buffer) {
    std::free(buffer);
}
