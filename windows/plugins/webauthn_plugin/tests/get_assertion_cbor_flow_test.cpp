/*
 * PineVault WebAuthn plugin — getAssertion CBOR flow end-to-end test.
 *
 * Exercises the neutral raw-CTAP2-CBOR getAssertion ceremony:
 *   decodeCbor -> parseGetAssertionRequest -> validate -> credential lookup
 *   -> UV delegation -> host signing bridge -> encodeGetAssertionResponse.
 *
 * The crypto bridge is a MOCK: it returns a fixed ~70-byte placeholder DER
 * signature. This test verifies transport, field passthrough and CBOR layout
 * only; it does NOT verify ECDSA cryptography.
 *
 * Build example (macOS/Linux):
 *   clang++ -std=c++17 -Wall -Wextra -Wpedantic -Iinclude -Isrc \
 *       tests/get_assertion_cbor_flow_test.cpp \
 *       src/core/cbor.cpp src/core/sha256_pure.cpp src/core/base64url.cpp \
 *       src/core/webauthn_core.cpp src/credential_store.cpp \
 *       src/uv_bridge.cpp src/authenticator.cpp src/plugin_exports.cpp \
 *       -o /tmp/pvwebauthn_assertion_flow_test
 *
 * References:
 *   - CTAP 2.1 getAssertion request/response maps:
 *     https://fidoalliance.org/specs/fido-v2.1-ps-20221005/fido-client-to-authenticator-protocol-v2.1-ps-20221005.html
 *   - W3C WebAuthn authenticator data:
 *     https://www.w3.org/TR/webauthn-3/#sctn-authenticator-data
 *   - RFC 8949 CBOR: https://datatracker.ietf.org/doc/html/rfc8949
 */
#include <cstring>
#include <iostream>
#include <memory>
#include <string>
#include <vector>

#include "authenticator.h"
#include "core/cbor.h"
#include "core/sha256_pure.h"
#include "credential_store.h"
#include "uv_bridge.h"
#include "webauthn_plugin_shim.h"

namespace {

using pvwebauthn::cbor::CborType;
using pvwebauthn::cbor::CborValue;

int g_failures = 0;
int g_checks = 0;

#define CHECK(cond)                                                     \
    do {                                                                \
        ++g_checks;                                                     \
        if (!(cond)) {                                                 \
            ++g_failures;                                              \
            std::cerr << "FAIL " << __FILE__ << ":" << __LINE__ << ": " \
                      << #cond << "\n";                                \
        }                                                              \
    } while (0)

// ---- Known-vector fixtures ---------------------------------------------------

constexpr char kRpId[] = "example.com";
const std::vector<uint8_t> kCredentialId{
    0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08,
    0x09, 0x0a, 0x0b, 0x0c, 0x0d, 0x0e, 0x0f, 0x10};
// 32-byte user handle (P-256-sized placeholder handle).
const std::vector<uint8_t> kUserId(32, 0xAA);
const std::vector<uint8_t> kClientDataHash(32, 0xAB);
// Fixed ~70-byte placeholder signature (mock; not a real ECDSA signature).
const std::vector<uint8_t> kFixedSignature(70, 0x55);

bool BytesEqual(const std::vector<uint8_t>& a, const std::vector<uint8_t>& b) {
    return a.size() == b.size() &&
           std::memcmp(a.data(), b.data(), a.size()) == 0;
}

pvwebauthn::MetadataRecord MakeRecord() {
    pvwebauthn::MetadataRecord r;
    r.credentialId = kCredentialId;
    r.userId = kUserId;
    r.rpId = kRpId;
    r.rpName = "Example RP";
    r.userName = "alice";
    r.displayName = "Alice";
    r.hostKeyHandle = "vault-handle-1";
    return r;
}

// ---- Mock bridges ------------------------------------------------------------

class MockUv : public pvwebauthn::IUvBridge {
public:
    bool called = false;
    pvwebauthn::UvResult result = pvwebauthn::UvResult::Ok;

    pvwebauthn::UvResult PerformUserVerification(
        void*, const uint8_t[16], const std::string&, const std::string&,
        const std::vector<uint8_t>&) override {
        called = true;
        return result;
    }
};

class MockCrypto : public pvwebauthn::ICryptoBridge {
public:
    bool called = false;
    bool failSign = false;
    pvwebauthn::AssertionSignRequest lastRequest;
    std::vector<uint8_t> fixedSignature = kFixedSignature;

    int SignAssertion(const pvwebauthn::AssertionSignRequest& request,
                      pvwebauthn::AssertionSignResponse* response) override {
        called = true;
        lastRequest = request;
        if (failSign) return -1;
        response->signature = fixedSignature;
        response->credentialId = request.credentialId;
        return 0;
    }
};

// ---- CTAP2 request builders --------------------------------------------------

// Build a getAssertion request CBOR per FIDO CTAP 2.1 §6.2:
//   1: rpId (text), 2: clientDataHash (32B bstr), 3: allowList array of
//   {"id": credentialId, "type": "public-key"}, 5: options {"uv": bool} (optional).
std::vector<uint8_t> BuildGetAssertionRequest(
    const std::string& rpId, const std::vector<uint8_t>& clientDataHash,
    const std::vector<std::vector<uint8_t>>& allowList,
    const std::string& uvOption) {
    pvwebauthn::cbor::CborWriter w;
    const bool hasUv = !uvOption.empty();
    w.writeMap(hasUv ? 4 : 3);

    w.writeUint(1);
    w.writeString(rpId);
    w.writeUint(2);
    w.writeBytes(clientDataHash);
    w.writeUint(3);
    w.writeArray(allowList.size());
    for (const auto& id : allowList) {
        w.writeMap(2);
        w.writeString("id");
        w.writeBytes(id);
        w.writeString("type");
        w.writeString("public-key");
    }
    if (hasUv) {
        w.writeUint(5);
        w.writeMap(1);
        w.writeString("uv");
        w.writeBool(uvOption == "required");
    }
    return w.takeData();
}

// ---- Response CBOR verification -----------------------------------------------

void VerifyResponse(const std::vector<uint8_t>& encoded,
                    const std::vector<uint8_t>& credentialId,
                    const std::vector<uint8_t>& userId,
                    const std::vector<uint8_t>& signature,
                    const std::string& rpId) {
    CborValue root;
    std::string err;
    CHECK(pvwebauthn::cbor::decodeCbor(encoded, root, &err));
    CHECK(root.type == CborType::Map);
    CHECK(root.size() == 4);

    // 1: credential descriptor { 1: "public-key", 2: credentialId }
    const CborValue* cred = root.findIntKey(1);
    CHECK(cred != nullptr && cred->type == CborType::Map);
    CHECK(cred->findStringKey("type") != nullptr);
    CHECK(cred->findStringKey("type")->text == "public-key");
    CHECK(BytesEqual(cred->findStringKey("id")->bytes, credentialId));

    // 2: authenticatorData = rpIdHash(32) || flags(1) || signCount(4, BE)
    const CborValue* authDataNode = root.findIntKey(2);
    CHECK(authDataNode != nullptr && authDataNode->type == CborType::Bytes);
    const std::vector<uint8_t>& authData = authDataNode->bytes;
    CHECK(authData.size() == 37);

    std::vector<uint8_t> rpIdHash(32);
    pvwebauthn::sha256(reinterpret_cast<const uint8_t*>(rpId.data()), rpId.size(),
                       rpIdHash.data());
    CHECK(BytesEqual(std::vector<uint8_t>(authData.begin(), authData.begin() + 32),
                     rpIdHash));
    // Flags UP|UV|BE|BS = 0x1d.
    CHECK(authData[32] == 0x1d);
    // signCount big-endian 32-bit, zero in this build.
    CHECK(authData[33] == 0 && authData[34] == 0 && authData[35] == 0 &&
          authData[36] == 0);

    // 3: signature bytes passthrough.
    const CborValue* sigNode = root.findIntKey(3);
    CHECK(sigNode != nullptr && sigNode->type == CborType::Bytes);
    CHECK(BytesEqual(sigNode->bytes, signature));

    // 4: user { 1: userHandle }
    const CborValue* user = root.findIntKey(4);
    CHECK(user != nullptr && user->type == CborType::Map);
    CHECK(BytesEqual(user->findStringKey("id")->bytes, userId));
}

// ---- Tests -------------------------------------------------------------------

void TestHappyPath() {
    pvwebauthn::CredentialStore store;
    store.upsert(MakeRecord());
    store.setLocked(false);

    auto uv = std::make_unique<MockUv>();
    auto crypto = std::make_unique<MockCrypto>();
    auto* uvPtr = uv.get();
    auto* cryptoPtr = crypto.get();

    pvwebauthn::PluginAuthenticator auth(store, std::move(uv), std::move(crypto));

    const auto request =
        BuildGetAssertionRequest(kRpId, kClientDataHash, {kCredentialId}, "preferred");

    pvwebauthn::GetAssertionFlowInput input;
    input.requestBytes = request.data();
    input.requestLen = request.size();

    pvwebauthn::GetAssertionFlowOutput output;
    std::string err;
    const pvwebauthn::FlowStatus status =
        auth.RunGetAssertionRaw(input, &output, &err);

    CHECK(status == pvwebauthn::FlowStatus::Ok);
    CHECK(uvPtr->called);
    CHECK(cryptoPtr->called);
    CHECK(BytesEqual(cryptoPtr->lastRequest.credentialId, kCredentialId));
    CHECK(cryptoPtr->lastRequest.authenticatorData.size() == 37);
    CHECK(BytesEqual(cryptoPtr->lastRequest.clientDataHash, kClientDataHash));
    CHECK(cryptoPtr->lastRequest.hostKeyHandle == "vault-handle-1");

    VerifyResponse(output.encodedResponse, kCredentialId, kUserId,
                   cryptoPtr->fixedSignature, kRpId);
}

void TestUnknownRpIdRejected() {
    pvwebauthn::CredentialStore store;
    store.upsert(MakeRecord());
    store.setLocked(false);

    auto uv = std::make_unique<MockUv>();
    auto crypto = std::make_unique<MockCrypto>();
    pvwebauthn::PluginAuthenticator auth(store, std::move(uv), std::move(crypto));

    const auto request = BuildGetAssertionRequest(
        "other.com", kClientDataHash, {kCredentialId}, "preferred");

    pvwebauthn::GetAssertionFlowInput input;
    input.requestBytes = request.data();
    input.requestLen = request.size();
    pvwebauthn::GetAssertionFlowOutput output;
    std::string err;
    const auto status = auth.RunGetAssertionRaw(input, &output, &err);

    CHECK(status == pvwebauthn::FlowStatus::NotFound);
    CHECK(output.encodedResponse.empty());
}

void TestAllowListMismatchRejected() {
    pvwebauthn::CredentialStore store;
    store.upsert(MakeRecord());
    store.setLocked(false);

    auto uv = std::make_unique<MockUv>();
    auto crypto = std::make_unique<MockCrypto>();
    pvwebauthn::PluginAuthenticator auth(store, std::move(uv), std::move(crypto));

    const std::vector<uint8_t> otherId{0x99, 0x88, 0x77};
    const auto request =
        BuildGetAssertionRequest(kRpId, kClientDataHash, {otherId}, "preferred");

    pvwebauthn::GetAssertionFlowInput input;
    input.requestBytes = request.data();
    input.requestLen = request.size();
    pvwebauthn::GetAssertionFlowOutput output;
    std::string err;
    const auto status = auth.RunGetAssertionRaw(input, &output, &err);

    CHECK(status == pvwebauthn::FlowStatus::NotFound);
    CHECK(output.encodedResponse.empty());
}

void TestBadChallengeLengthRejected() {
    pvwebauthn::CredentialStore store;
    store.upsert(MakeRecord());
    store.setLocked(false);

    auto uv = std::make_unique<MockUv>();
    auto crypto = std::make_unique<MockCrypto>();
    pvwebauthn::PluginAuthenticator auth(store, std::move(uv), std::move(crypto));

    const std::vector<uint8_t> shortHash(31, 0xAB);
    const auto request =
        BuildGetAssertionRequest(kRpId, shortHash, {kCredentialId}, "preferred");

    pvwebauthn::GetAssertionFlowInput input;
    input.requestBytes = request.data();
    input.requestLen = request.size();
    pvwebauthn::GetAssertionFlowOutput output;
    std::string err;
    const auto status = auth.RunGetAssertionRaw(input, &output, &err);

    CHECK(status == pvwebauthn::FlowStatus::InvalidArgument);
    CHECK(output.encodedResponse.empty());
}

void TestTruncatedCborRejectedNoCrash() {
    pvwebauthn::CredentialStore store;
    store.upsert(MakeRecord());
    store.setLocked(false);

    auto uv = std::make_unique<MockUv>();
    auto crypto = std::make_unique<MockCrypto>();
    pvwebauthn::PluginAuthenticator auth(store, std::move(uv), std::move(crypto));

    const auto request =
        BuildGetAssertionRequest(kRpId, kClientDataHash, {kCredentialId}, "preferred");
    // Chop the last byte: incomplete CBOR document.
    const auto truncated = std::vector<uint8_t>(request.begin(), request.end() - 1);

    pvwebauthn::GetAssertionFlowInput input;
    input.requestBytes = truncated.data();
    input.requestLen = truncated.size();
    pvwebauthn::GetAssertionFlowOutput output;
    std::string err;
    const auto status = auth.RunGetAssertionRaw(input, &output, &err);

    CHECK(status == pvwebauthn::FlowStatus::InvalidArgument);
    CHECK(output.encodedResponse.empty());

    // Empty input is also rejected without crashing.
    pvwebauthn::GetAssertionFlowInput emptyInput;
    emptyInput.requestBytes = nullptr;
    emptyInput.requestLen = 0;
    pvwebauthn::GetAssertionFlowOutput emptyOutput;
    CHECK(auth.RunGetAssertionRaw(emptyInput, &emptyOutput, &err) ==
          pvwebauthn::FlowStatus::InvalidArgument);
}

void TestLockedVaultRejected() {
    pvwebauthn::CredentialStore store;
    store.upsert(MakeRecord());
    store.setLocked(true);  // locked: private key inaccessible.

    auto uv = std::make_unique<MockUv>();
    auto crypto = std::make_unique<MockCrypto>();
    pvwebauthn::PluginAuthenticator auth(store, std::move(uv), std::move(crypto));

    const auto request =
        BuildGetAssertionRequest(kRpId, kClientDataHash, {kCredentialId}, "preferred");

    pvwebauthn::GetAssertionFlowInput input;
    input.requestBytes = request.data();
    input.requestLen = request.size();
    pvwebauthn::GetAssertionFlowOutput output;
    std::string err;
    const auto lockedStatus = auth.RunGetAssertionRaw(input, &output, &err);
    CHECK(lockedStatus == pvwebauthn::FlowStatus::Locked);
    CHECK(output.encodedResponse.empty());

    // Unlock and the same request succeeds.
    store.setLocked(false);
    pvwebauthn::GetAssertionFlowOutput unlockedOutput;
    const auto unlockedStatus = auth.RunGetAssertionRaw(input, &unlockedOutput, &err);
    CHECK(unlockedStatus == pvwebauthn::FlowStatus::Ok);
    CHECK(!unlockedOutput.encodedResponse.empty());
}

void TestUvCancelledRejected() {
    pvwebauthn::CredentialStore store;
    store.upsert(MakeRecord());
    store.setLocked(false);

    auto uv = std::make_unique<MockUv>();
    uv->result = pvwebauthn::UvResult::Cancelled;
    auto crypto = std::make_unique<MockCrypto>();
    pvwebauthn::PluginAuthenticator auth(store, std::move(uv), std::move(crypto));

    const auto request =
        BuildGetAssertionRequest(kRpId, kClientDataHash, {kCredentialId}, "preferred");

    pvwebauthn::GetAssertionFlowInput input;
    input.requestBytes = request.data();
    input.requestLen = request.size();
    pvwebauthn::GetAssertionFlowOutput output;
    std::string err;
    const auto status = auth.RunGetAssertionRaw(input, &output, &err);

    CHECK(status == pvwebauthn::FlowStatus::Cancelled);
    CHECK(output.encodedResponse.empty());
}

void TestSignFailureRejected() {
    pvwebauthn::CredentialStore store;
    store.upsert(MakeRecord());
    store.setLocked(false);

    auto uv = std::make_unique<MockUv>();
    auto crypto = std::make_unique<MockCrypto>();
    crypto->failSign = true;
    pvwebauthn::PluginAuthenticator auth(store, std::move(uv), std::move(crypto));

    const auto request =
        BuildGetAssertionRequest(kRpId, kClientDataHash, {kCredentialId}, "preferred");

    pvwebauthn::GetAssertionFlowInput input;
    input.requestBytes = request.data();
    input.requestLen = request.size();
    pvwebauthn::GetAssertionFlowOutput output;
    std::string err;
    const auto status = auth.RunGetAssertionRaw(input, &output, &err);

    CHECK(status == pvwebauthn::FlowStatus::SignFailed);
    CHECK(output.encodedResponse.empty());
}

// C-level wrapper: run the flow through the extern "C" entry point against the
// process-wide store and installed test bridges, then release the buffer with
// the paired free function.
void TestCWrapperRoundTrip() {
    auto& store = pvwebauthn::internal_store();
    store.clear();
    store.upsert(MakeRecord());
    store.setLocked(false);

    auto uv = std::make_unique<MockUv>();
    auto crypto = std::make_unique<MockCrypto>();
    pvwebauthn::test::InstallTestBridges(std::move(uv), std::move(crypto));

    const auto request =
        BuildGetAssertionRequest(kRpId, kClientDataHash, {kCredentialId}, "preferred");

    uint8_t* out = nullptr;
    size_t outLen = 0;
    const int rc = pv_webauthn_test_run_get_assertion_cb(
        request.data(), request.size(), &out, &outLen);

    CHECK(rc == 0);
    CHECK(out != nullptr);
    CHECK(outLen > 0);

    const std::vector<uint8_t> encoded(out, out + outLen);
    VerifyResponse(encoded, kCredentialId, kUserId, kFixedSignature, kRpId);

    // Release with the paired free function.
    pv_webauthn_test_free_buffer(out);
    out = nullptr;

    // Failure path through the C wrapper: unknown rpId, no response buffer.
    const auto badRequest = BuildGetAssertionRequest(
        "nope.com", kClientDataHash, {kCredentialId}, "preferred");
    uint8_t* badOut = nullptr;
    size_t badLen = 0;
    const int badRc = pv_webauthn_test_run_get_assertion_cb(
        badRequest.data(), badRequest.size(), &badOut, &badLen);
    CHECK(badRc != 0);
    CHECK(badOut == nullptr);
    CHECK(badLen == 0);

    pvwebauthn::test::ClearTestBridges();
    store.clear();
}

}  // namespace

int main() {
    TestHappyPath();
    TestUnknownRpIdRejected();
    TestAllowListMismatchRejected();
    TestBadChallengeLengthRejected();
    TestTruncatedCborRejectedNoCrash();
    TestLockedVaultRejected();
    TestUvCancelledRejected();
    TestSignFailureRejected();
    TestCWrapperRoundTrip();

    std::cout << "getAssertion flow tests: " << g_checks << " check(s), "
              << g_failures << " failure(s).\n";
    if (g_failures == 0) {
        std::cout << "All getAssertion CBOR flow tests passed.\n";
        return 0;
    }
    return 1;
}
