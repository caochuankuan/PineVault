/*
 * PineVault WebAuthn plugin — makeCredential CBOR flow end-to-end test.
 *
 * Exercises the neutral raw-CTAP2-CBOR makeCredential ceremony:
 *   decodeCbor -> parseMakeCredentialRequest -> validate -> excludeList check
 *   -> UV delegation -> host key generation -> COSE public-key validation ->
 *   authenticatorData assembly -> encode the none-attestation response.
 *
 * The crypto bridge is a MOCK: it returns a fixed ES256 P-256 COSE public key
 * and credentialId. This test verifies transport, field passthrough, CBOR
 * layout and validation rejection paths only; it does NOT perform real ECDSA
 * key generation or attestation cryptography.
 *
 * Build example (macOS/Linux):
 *   clang++ -std=c++17 -Wall -Wextra -Wpedantic -Iinclude -Isrc \
 *       tests/make_credential_cbor_flow_test.cpp \
 *       src/core/cbor.cpp src/core/sha256_pure.cpp src/core/base64url.cpp \
 *       src/core/webauthn_core.cpp src/credential_store.cpp \
 *       src/uv_bridge.cpp src/authenticator.cpp src/plugin_exports.cpp \
 *       -o /tmp/pvwebauthn_makecredential_flow_test
 *
 * References:
 *   - CTAP 2.1 makeCredential request/response maps:
 *     https://fidoalliance.org/specs/fido-v2.1-ps-20221005/fido-client-to-authenticator-protocol-v2.1-ps-20221005.html
 *   - W3C WebAuthn authenticator data:
 *     https://www.w3.org/TR/webauthn-3/#sctn-authenticator-data
 *   - COSE_Key EC2 P-256 ES256 (RFC 9052 / RFC 8812):
 *     https://datatracker.ietf.org/doc/html/rfc9052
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
constexpr char kRpName[] = "Example RP";
constexpr char kUserName[] = "alice";
constexpr char kDisplayName[] = "Alice";

const std::vector<uint8_t> kClientDataHash(32, 0xCD);
const std::vector<uint8_t> kUserId{0xAA, 0xBB, 0xCC};
const std::vector<uint8_t> kCredentialId{
    0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08,
    0x09, 0x0a, 0x0b, 0x0c, 0x0d, 0x0e, 0x0f, 0x10};

// P-256 x/y coordinates (32B each) used to build the ES256 COSE public key.
const std::vector<uint8_t> kCoseX(32, 0x11);
const std::vector<uint8_t> kCoseY(32, 0x22);

bool BytesEqual(const std::vector<uint8_t>& a, const std::vector<uint8_t>& b) {
    return a.size() == b.size() &&
           std::memcmp(a.data(), b.data(), a.size()) == 0;
}

pvwebauthn::MetadataRecord MakeRecord(const std::vector<uint8_t>& credentialId,
                                      const std::vector<uint8_t>& userId,
                                      const std::string& rpId) {
    pvwebauthn::MetadataRecord r;
    r.credentialId = credentialId;
    r.userId = userId;
    r.rpId = rpId;
    r.rpName = kRpName;
    r.userName = kUserName;
    r.displayName = kDisplayName;
    r.hostKeyHandle = "vault-handle-1";
    return r;
}

// ---- Mock bridges -------------------------------------------------------------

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

// Mock crypto bridge: implements the makeCredential generator extension. The
// assertion-signing pure virtual is stubbed out (unused on this path).
class MockCrypto : public pvwebauthn::ICryptoBridge,
                   public pvwebauthn::IMakeCredentialGenerator {
public:
    bool generateCalled = false;
    bool failGenerate = false;
    std::vector<uint8_t> credentialId = kCredentialId;
    std::vector<uint8_t> publicKeyCose =
        pvwebauthn::cbor::encodeCoseEs256PublicKey(kCoseX, kCoseY);
    pvwebauthn::MakeCredentialKeyRequest lastRequest;

    int SignAssertion(const pvwebauthn::AssertionSignRequest&,
                      pvwebauthn::AssertionSignResponse*) override {
        return -1;
    }

    bool GenerateCredential(const pvwebauthn::MakeCredentialKeyRequest& req,
                            pvwebauthn::MakeCredentialKeyResult* result) override {
        generateCalled = true;
        lastRequest = req;
        if (failGenerate) return false;
        result->credentialId = credentialId;
        result->publicKeyCose = publicKeyCose;
        result->privateKeyHandleOrRef = std::vector<uint8_t>{0x01, 0x02, 0x03};
        result->aaguid = std::vector<uint8_t>(16, 0);
        return true;
    }
};

// ---- CTAP2 makeCredential request builder -------------------------------------
//
// Keys follow FIDO CTAP 2.1 §6.1 message encoding:
//   top-level command map integer keys:
//   1: clientDataHash (32B bstr)
//   2: rp map {"id": rpId, "name": rpName}
//   3: user map {"id": userId, "name": userName, "displayName": displayName}
//   4: pubKeyCredParams array [{"type": "public-key", "alg": alg}]
//   5: excludeList array [{"id": credentialId, "type": "public-key"}]

std::vector<uint8_t> BuildMakeCredentialRequest(
    const std::vector<uint8_t>& clientDataHash,
    const std::string& rpId,
    const std::string& rpName,
    const std::vector<uint8_t>& userId,
    const std::string& userName,
    const std::string& displayName,
    const std::vector<int64_t>& algs,
    const std::vector<std::vector<uint8_t>>& excludeIds) {
    pvwebauthn::cbor::CborWriter w;
    const size_t mapCount = 4 + (excludeIds.empty() ? 0 : 1);
    w.writeMap(mapCount);

    w.writeUint(1);
    w.writeBytes(clientDataHash);

    w.writeUint(2);
    w.writeMap(2);
    w.writeString("id");
    w.writeString(rpId);
    w.writeString("name");
    w.writeString(rpName);

    w.writeUint(3);
    w.writeMap(3);
    w.writeString("id");
    w.writeBytes(userId);
    w.writeString("name");
    w.writeString(userName);
    w.writeString("displayName");
    w.writeString(displayName);

    w.writeUint(4);
    w.writeArray(algs.size());
    for (int64_t alg : algs) {
        w.writeMap(2);
        w.writeString("type");
        w.writeString("public-key");
        w.writeString("alg");
        w.writeNint(alg);
    }

    if (!excludeIds.empty()) {
        w.writeUint(5);
        w.writeArray(excludeIds.size());
        for (const auto& id : excludeIds) {
            w.writeMap(2);
            w.writeString("id");
            w.writeBytes(id);
            w.writeString("type");
            w.writeString("public-key");
        }
    }

    return w.takeData();
}

// ---- Response CBOR verification ----------------------------------------------

void VerifyEs256CosePublicKey(const CborValue& cose,
                              const std::vector<uint8_t>& x,
                              const std::vector<uint8_t>& y) {
    CHECK(cose.type == CborType::Map);
    const CborValue* kty = cose.findIntKey(1);
    CHECK(kty != nullptr && kty->type == CborType::Uint && kty->uintValue == 2);
    const CborValue* alg = cose.findIntKey(3);
    CHECK(alg != nullptr && alg->toInt() == -7);
    const CborValue* crv = cose.findIntKey(-1);
    CHECK(crv != nullptr && crv->type == CborType::Uint && crv->uintValue == 1);
    const CborValue* cx = cose.findIntKey(-2);
    CHECK(cx != nullptr && cx->type == CborType::Bytes && cx->bytes.size() == 32);
    const CborValue* cy = cose.findIntKey(-3);
    CHECK(cy != nullptr && cy->type == CborType::Bytes && cy->bytes.size() == 32);
    CHECK(BytesEqual(cx->bytes, x));
    CHECK(BytesEqual(cy->bytes, y));
}

void VerifyMakeCredentialResponse(const std::vector<uint8_t>& encoded,
                                  const std::string& rpId,
                                  const std::vector<uint8_t>& credentialId,
                                  const std::vector<uint8_t>& publicKeyCose,
                                  const std::vector<uint8_t>& coseX,
                                  const std::vector<uint8_t>& coseY) {
    CborValue root;
    std::string err;
    CHECK(pvwebauthn::cbor::decodeCbor(encoded, root, &err));
    CHECK(root.type == CborType::Map);
    CHECK(root.size() == 3);

    // 1: fmt = "none"
    const CborValue* fmt = root.findIntKey(1);
    CHECK(fmt != nullptr && fmt->type == CborType::String);
    CHECK(fmt->text == "none");

    // 2: authData = full authenticatorData bytes (attested credential data)
    const CborValue* authDataNode = root.findIntKey(2);
    CHECK(authDataNode != nullptr && authDataNode->type == CborType::Bytes);
    const std::vector<uint8_t>& authData = authDataNode->bytes;

    // 3: attStmt = {} empty map
    const CborValue* attStmt = root.findIntKey(3);
    CHECK(attStmt != nullptr && attStmt->type == CborType::Map);
    CHECK(attStmt->size() == 0);

    // authenticatorData layout: rpIdHash(32) || flags(1) || signCount(4, BE)
    // || attested credential data (AAGUID(16) || idLen(BE16) || credentialId
    // || COSE public key).
    CHECK(authData.size() >= 37);
    std::vector<uint8_t> rpIdHash(32);
    pvwebauthn::sha256(reinterpret_cast<const uint8_t*>(rpId.data()), rpId.size(),
                       rpIdHash.data());
    CHECK(BytesEqual(std::vector<uint8_t>(authData.begin(), authData.begin() + 32),
                     rpIdHash));

    // Flags: UP(0x01) | UV(0x04) | AT(0x40) = 0x45.
    const uint8_t flags = authData[32];
    CHECK((flags & 0x01) != 0);  // UP
    CHECK((flags & 0x04) != 0);  // UV
    CHECK((flags & 0x40) != 0);  // AT (attested credential data included)

    // signCount big-endian 32-bit, zero in this build.
    CHECK(authData[33] == 0 && authData[34] == 0 && authData[35] == 0 &&
          authData[36] == 0);

    // Attested credential data starts at offset 37.
    size_t off = 37;
    CHECK(authData.size() >= off + 16);
    std::vector<uint8_t> aaguid(authData.begin() + off, authData.begin() + off + 16);
    CHECK(std::all_of(aaguid.begin(), aaguid.end(),
                      [](uint8_t b) { return b == 0; }));
    off += 16;

    const uint16_t idLen = static_cast<uint16_t>(
        (static_cast<uint16_t>(authData[off]) << 8) | authData[off + 1]);
    off += 2;
    CHECK(idLen == credentialId.size());
    CHECK(BytesEqual(std::vector<uint8_t>(authData.begin() + off,
                                          authData.begin() + off + idLen),
                     credentialId));
    off += idLen;

    const std::vector<uint8_t> embeddedCose(authData.begin() + off, authData.end());
    CHECK(BytesEqual(embeddedCose, publicKeyCose));

    CborValue cose;
    CHECK(pvwebauthn::cbor::decodeCbor(publicKeyCose, cose, &err));
    VerifyEs256CosePublicKey(cose, coseX, coseY);

    // userHandle mirrors user.id bytes on the flow output; the CTAP2
    // makeCredential response map carries no separate userHandle field.
}

// ---- Tests --------------------------------------------------------------------

void TestHappyPath() {
    pvwebauthn::CredentialStore store;
    store.setLocked(false);

    auto uv = std::make_unique<MockUv>();
    auto crypto = std::make_unique<MockCrypto>();
    auto* uvPtr = uv.get();
    auto* cryptoPtr = crypto.get();

    pvwebauthn::PluginAuthenticator auth(store, std::move(uv), std::move(crypto));

    const auto request = BuildMakeCredentialRequest(
        kClientDataHash, kRpId, kRpName, kUserId, kUserName, kDisplayName,
        {-7}, {});

    pvwebauthn::MakeCredentialFlowInput input;
    input.requestBytes = request.data();
    input.requestLen = request.size();

    pvwebauthn::MakeCredentialFlowOutput output;
    std::string err;
    const pvwebauthn::FlowStatus status = auth.RunMakeCredentialRaw(input, &output, &err);

    CHECK(status == pvwebauthn::FlowStatus::Ok);
    CHECK(uvPtr->called);
    CHECK(cryptoPtr->generateCalled);
    CHECK(BytesEqual(cryptoPtr->lastRequest.userId, kUserId));
    CHECK(cryptoPtr->lastRequest.rpId == kRpId);
    CHECK(BytesEqual(output.credentialId, kCredentialId));
    CHECK(BytesEqual(output.publicKeyCose, cryptoPtr->publicKeyCose));
    CHECK(BytesEqual(output.userHandle, kUserId));

    VerifyMakeCredentialResponse(output.encodedResponse, kRpId, kCredentialId,
                                 cryptoPtr->publicKeyCose, kCoseX, kCoseY);
}

void TestBadClientDataHashRejected() {
    pvwebauthn::CredentialStore store;
    store.setLocked(false);

    auto uv = std::make_unique<MockUv>();
    auto crypto = std::make_unique<MockCrypto>();
    auto* cryptoPtr = crypto.get();

    pvwebauthn::PluginAuthenticator auth(store, std::move(uv), std::move(crypto));

    const std::vector<uint8_t> shortHash(31, 0xCD);
    const auto request = BuildMakeCredentialRequest(
        shortHash, kRpId, kRpName, kUserId, kUserName, kDisplayName, {-7}, {});

    pvwebauthn::MakeCredentialFlowInput input;
    input.requestBytes = request.data();
    input.requestLen = request.size();
    pvwebauthn::MakeCredentialFlowOutput output;
    std::string err;
    const auto status = auth.RunMakeCredentialRaw(input, &output, &err);

    CHECK(status == pvwebauthn::FlowStatus::InvalidArgument);
    CHECK(output.encodedResponse.empty());
    CHECK(!cryptoPtr->generateCalled);
}

void TestEmptyRpIdRejected() {
    pvwebauthn::CredentialStore store;
    store.setLocked(false);

    auto uv = std::make_unique<MockUv>();
    auto crypto = std::make_unique<MockCrypto>();
    auto* cryptoPtr = crypto.get();

    pvwebauthn::PluginAuthenticator auth(store, std::move(uv), std::move(crypto));

    const auto request = BuildMakeCredentialRequest(
        kClientDataHash, "", kRpName, kUserId, kUserName, kDisplayName, {-7}, {});

    pvwebauthn::MakeCredentialFlowInput input;
    input.requestBytes = request.data();
    input.requestLen = request.size();
    pvwebauthn::MakeCredentialFlowOutput output;
    std::string err;
    const auto status = auth.RunMakeCredentialRaw(input, &output, &err);

    CHECK(status == pvwebauthn::FlowStatus::InvalidArgument);
    CHECK(output.encodedResponse.empty());
    CHECK(!cryptoPtr->generateCalled);
}

void TestEmptyUserIdRejected() {
    pvwebauthn::CredentialStore store;
    store.setLocked(false);

    auto uv = std::make_unique<MockUv>();
    auto crypto = std::make_unique<MockCrypto>();
    auto* cryptoPtr = crypto.get();

    pvwebauthn::PluginAuthenticator auth(store, std::move(uv), std::move(crypto));

    const std::vector<uint8_t> emptyUser;
    const auto request = BuildMakeCredentialRequest(
        kClientDataHash, kRpId, kRpName, emptyUser, kUserName, kDisplayName, {-7}, {});

    pvwebauthn::MakeCredentialFlowInput input;
    input.requestBytes = request.data();
    input.requestLen = request.size();
    pvwebauthn::MakeCredentialFlowOutput output;
    std::string err;
    const auto status = auth.RunMakeCredentialRaw(input, &output, &err);

    CHECK(status == pvwebauthn::FlowStatus::InvalidArgument);
    CHECK(output.encodedResponse.empty());
    CHECK(!cryptoPtr->generateCalled);
}

void TestUserIdTooLongRejected() {
    pvwebauthn::CredentialStore store;
    store.setLocked(false);

    auto uv = std::make_unique<MockUv>();
    auto crypto = std::make_unique<MockCrypto>();
    auto* cryptoPtr = crypto.get();

    pvwebauthn::PluginAuthenticator auth(store, std::move(uv), std::move(crypto));

    const std::vector<uint8_t> longUser(65, 0xAB);
    const auto request = BuildMakeCredentialRequest(
        kClientDataHash, kRpId, kRpName, longUser, kUserName, kDisplayName, {-7}, {});

    pvwebauthn::MakeCredentialFlowInput input;
    input.requestBytes = request.data();
    input.requestLen = request.size();
    pvwebauthn::MakeCredentialFlowOutput output;
    std::string err;
    const auto status = auth.RunMakeCredentialRaw(input, &output, &err);

    CHECK(status == pvwebauthn::FlowStatus::InvalidArgument);
    CHECK(output.encodedResponse.empty());
    CHECK(!cryptoPtr->generateCalled);
}

void TestUnsupportedAlgorithmRejected() {
    pvwebauthn::CredentialStore store;
    store.setLocked(false);

    auto uv = std::make_unique<MockUv>();
    auto crypto = std::make_unique<MockCrypto>();
    auto* cryptoPtr = crypto.get();

    pvwebauthn::PluginAuthenticator auth(store, std::move(uv), std::move(crypto));

    // RSA RS256 (-257) only: ES256 (-7) not advertised.
    const auto request = BuildMakeCredentialRequest(
        kClientDataHash, kRpId, kRpName, kUserId, kUserName, kDisplayName,
        {-257}, {});

    pvwebauthn::MakeCredentialFlowInput input;
    input.requestBytes = request.data();
    input.requestLen = request.size();
    pvwebauthn::MakeCredentialFlowOutput output;
    std::string err;
    const auto status = auth.RunMakeCredentialRaw(input, &output, &err);

    CHECK(status == pvwebauthn::FlowStatus::NotSupported);
    CHECK(output.encodedResponse.empty());
    CHECK(!cryptoPtr->generateCalled);
}

void TestExcludeListHitRejected() {
    pvwebauthn::CredentialStore store;
    store.setLocked(false);
    store.upsert(MakeRecord(kCredentialId, kUserId, kRpId));

    auto uv = std::make_unique<MockUv>();
    auto crypto = std::make_unique<MockCrypto>();
    auto* cryptoPtr = crypto.get();

    pvwebauthn::PluginAuthenticator auth(store, std::move(uv), std::move(crypto));

    const auto request = BuildMakeCredentialRequest(
        kClientDataHash, kRpId, kRpName, kUserId, kUserName, kDisplayName,
        {-7}, {kCredentialId});

    pvwebauthn::MakeCredentialFlowInput input;
    input.requestBytes = request.data();
    input.requestLen = request.size();
    pvwebauthn::MakeCredentialFlowOutput output;
    std::string err;
    const auto status = auth.RunMakeCredentialRaw(input, &output, &err);

    CHECK(status == pvwebauthn::FlowStatus::CredentialExists);
    CHECK(output.encodedResponse.empty());
    // No new key may be generated when an excludeList match rejects provisioning.
    CHECK(!cryptoPtr->generateCalled);
}

void TestLockedVaultRejected() {
    pvwebauthn::CredentialStore store;
    store.upsert(MakeRecord(kCredentialId, kUserId, kRpId));
    store.setLocked(true);  // locked: private key inaccessible.

    auto uv = std::make_unique<MockUv>();
    auto crypto = std::make_unique<MockCrypto>();
    auto* cryptoPtr = crypto.get();

    pvwebauthn::PluginAuthenticator auth(store, std::move(uv), std::move(crypto));

    const auto request = BuildMakeCredentialRequest(
        kClientDataHash, kRpId, kRpName, kUserId, kUserName, kDisplayName, {-7}, {});

    pvwebauthn::MakeCredentialFlowInput input;
    input.requestBytes = request.data();
    input.requestLen = request.size();
    pvwebauthn::MakeCredentialFlowOutput output;
    std::string err;
    const auto status = auth.RunMakeCredentialRaw(input, &output, &err);

    CHECK(status == pvwebauthn::FlowStatus::Locked);
    CHECK(output.encodedResponse.empty());
    CHECK(!cryptoPtr->generateCalled);

    // Unlock and the same request proceeds past the lock check.
    store.setLocked(false);
    pvwebauthn::MakeCredentialFlowOutput unlockedOutput;
    const auto unlockedStatus = auth.RunMakeCredentialRaw(input, &unlockedOutput, &err);
    CHECK(unlockedStatus == pvwebauthn::FlowStatus::Ok);
    CHECK(!unlockedOutput.encodedResponse.empty());
}

void TestUvCancelledRejected() {
    pvwebauthn::CredentialStore store;
    store.setLocked(false);

    auto uv = std::make_unique<MockUv>();
    uv->result = pvwebauthn::UvResult::Cancelled;
    auto crypto = std::make_unique<MockCrypto>();
    auto* cryptoPtr = crypto.get();

    pvwebauthn::PluginAuthenticator auth(store, std::move(uv), std::move(crypto));

    const auto request = BuildMakeCredentialRequest(
        kClientDataHash, kRpId, kRpName, kUserId, kUserName, kDisplayName, {-7}, {});

    pvwebauthn::MakeCredentialFlowInput input;
    input.requestBytes = request.data();
    input.requestLen = request.size();
    pvwebauthn::MakeCredentialFlowOutput output;
    std::string err;
    const auto status = auth.RunMakeCredentialRaw(input, &output, &err);

    CHECK(status == pvwebauthn::FlowStatus::Cancelled);
    CHECK(output.encodedResponse.empty());
    CHECK(!cryptoPtr->generateCalled);
}

void TestStubBridgeNotImplHonest() {
    // Default stub crypto bridge has no generator extension: the flow must
    // report NotImpl honestly and must not produce response bytes or fabricate
    // a credentialId / key pair.
    pvwebauthn::CredentialStore store;
    store.setLocked(false);

    pvwebauthn::PluginAuthenticator auth(store, pvwebauthn::CreateUvBridge(),
                                         pvwebauthn::CreateCryptoBridge());

    const auto request = BuildMakeCredentialRequest(
        kClientDataHash, kRpId, kRpName, kUserId, kUserName, kDisplayName, {-7}, {});

    pvwebauthn::MakeCredentialFlowInput input;
    input.requestBytes = request.data();
    input.requestLen = request.size();
    pvwebauthn::MakeCredentialFlowOutput output;
    std::string err;
    const auto status = auth.RunMakeCredentialRaw(input, &output, &err);

    CHECK(status == pvwebauthn::FlowStatus::NotImpl);
    CHECK(output.encodedResponse.empty());
    CHECK(output.credentialId.empty());
    CHECK(output.publicKeyCose.empty());
}

void TestMalformedCosePublicKeyRejected() {
    pvwebauthn::CredentialStore store;
    store.setLocked(false);

    auto uv = std::make_unique<MockUv>();
    auto crypto = std::make_unique<MockCrypto>();

    // RSA-style COSE map: kty=3 (RSA), alg=-257; not an EC2 P-256 key.
    crypto->publicKeyCose = [&] {
        pvwebauthn::cbor::CborWriter w;
        w.writeMap(3);
        w.writeUint(1); w.writeUint(3);    // kty RSA
        w.writeUint(3); w.writeNint(-257); // alg RS256
        w.writeNint(-1); w.writeBytes(std::vector<uint8_t>(256, 0x77)); // n
        return w.takeData();
    }();

    pvwebauthn::PluginAuthenticator auth(store, std::move(uv), std::move(crypto));

    const auto request = BuildMakeCredentialRequest(
        kClientDataHash, kRpId, kRpName, kUserId, kUserName, kDisplayName, {-7}, {});

    pvwebauthn::MakeCredentialFlowInput input;
    input.requestBytes = request.data();
    input.requestLen = request.size();
    pvwebauthn::MakeCredentialFlowOutput output;
    std::string err;
    const auto status = auth.RunMakeCredentialRaw(input, &output, &err);

    CHECK(status == pvwebauthn::FlowStatus::SignFailed);
    CHECK(output.encodedResponse.empty());
}

void TestNonP256CurveRejected() {
    pvwebauthn::CredentialStore store;
    store.setLocked(false);

    auto uv = std::make_unique<MockUv>();
    auto crypto = std::make_unique<MockCrypto>();

    // EC2 key but crv=2 (RSA-encoded / non-P-256 curve marker) instead of 1.
    crypto->publicKeyCose = [&] {
        pvwebauthn::cbor::CborWriter w;
        w.writeMap(5);
        w.writeUint(1); w.writeUint(2);    // kty EC2
        w.writeUint(3); w.writeNint(-7);   // alg ES256
        w.writeNint(-1); w.writeUint(2);   // crv != P-256(1)
        w.writeNint(-2); w.writeBytes(kCoseX);
        w.writeNint(-3); w.writeBytes(kCoseY);
        return w.takeData();
    }();

    pvwebauthn::PluginAuthenticator auth(store, std::move(uv), std::move(crypto));

    const auto request = BuildMakeCredentialRequest(
        kClientDataHash, kRpId, kRpName, kUserId, kUserName, kDisplayName, {-7}, {});

    pvwebauthn::MakeCredentialFlowInput input;
    input.requestBytes = request.data();
    input.requestLen = request.size();
    pvwebauthn::MakeCredentialFlowOutput output;
    std::string err;
    const auto status = auth.RunMakeCredentialRaw(input, &output, &err);

    CHECK(status == pvwebauthn::FlowStatus::SignFailed);
    CHECK(output.encodedResponse.empty());
}

void TestTruncatedAndEmptyCborRejectedNoCrash() {
    pvwebauthn::CredentialStore store;
    store.setLocked(false);

    auto uv = std::make_unique<MockUv>();
    auto crypto = std::make_unique<MockCrypto>();
    pvwebauthn::PluginAuthenticator auth(store, std::move(uv), std::move(crypto));

    const auto request = BuildMakeCredentialRequest(
        kClientDataHash, kRpId, kRpName, kUserId, kUserName, kDisplayName, {-7}, {});
    const auto truncated = std::vector<uint8_t>(request.begin(), request.end() - 1);

    pvwebauthn::MakeCredentialFlowInput input;
    input.requestBytes = truncated.data();
    input.requestLen = truncated.size();
    pvwebauthn::MakeCredentialFlowOutput output;
    std::string err;
    CHECK(auth.RunMakeCredentialRaw(input, &output, &err) ==
          pvwebauthn::FlowStatus::InvalidArgument);
    CHECK(output.encodedResponse.empty());

    // Empty / null input is rejected without crashing.
    pvwebauthn::MakeCredentialFlowInput emptyInput;
    emptyInput.requestBytes = nullptr;
    emptyInput.requestLen = 0;
    pvwebauthn::MakeCredentialFlowOutput emptyOutput;
    CHECK(auth.RunMakeCredentialRaw(emptyInput, &emptyOutput, &err) ==
          pvwebauthn::FlowStatus::InvalidArgument);
    CHECK(emptyOutput.encodedResponse.empty());
}

// C-level wrapper: run the flow through the extern "C" entry point against the
// process-wide store and installed test bridges, then release the buffer with
// the paired free function.
void TestCWrapperRoundTrip() {
    auto& store = pvwebauthn::internal_store();
    store.clear();
    store.upsert(MakeRecord(kCredentialId, kUserId, kRpId));
    store.setLocked(false);

    auto uv = std::make_unique<MockUv>();
    auto crypto = std::make_unique<MockCrypto>();
    pvwebauthn::test::InstallTestBridges(std::move(uv), std::move(crypto));

    const auto request = BuildMakeCredentialRequest(
        kClientDataHash, kRpId, kRpName, kUserId, kUserName, kDisplayName, {-7}, {});

    uint8_t* out = nullptr;
    size_t outLen = 0;
    const int rc = pv_webauthn_test_run_make_credential_cb(
        request.data(), request.size(), &out, &outLen);

    CHECK(rc == 0);
    CHECK(out != nullptr);
    CHECK(outLen > 0);

    const std::vector<uint8_t> encoded(out, out + outLen);
    VerifyMakeCredentialResponse(encoded, kRpId, kCredentialId,
                                 pvwebauthn::cbor::encodeCoseEs256PublicKey(kCoseX, kCoseY),
                                 kCoseX, kCoseY);

    // Release with the paired free function.
    pv_webauthn_test_free_buffer(out);
    out = nullptr;

    // Failure path through the C wrapper: locked store, no response buffer.
    store.setLocked(true);
    const auto badRequest = BuildMakeCredentialRequest(
        kClientDataHash, kRpId, kRpName, kUserId, kUserName, kDisplayName, {-7}, {});
    uint8_t* badOut = nullptr;
    size_t badLen = 0;
    const int badRc = pv_webauthn_test_run_make_credential_cb(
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
    TestBadClientDataHashRejected();
    TestEmptyRpIdRejected();
    TestEmptyUserIdRejected();
    TestUserIdTooLongRejected();
    TestUnsupportedAlgorithmRejected();
    TestExcludeListHitRejected();
    TestLockedVaultRejected();
    TestUvCancelledRejected();
    TestStubBridgeNotImplHonest();
    TestMalformedCosePublicKeyRejected();
    TestNonP256CurveRejected();
    TestTruncatedAndEmptyCborRejectedNoCrash();
    TestCWrapperRoundTrip();

    std::cout << "makeCredential flow tests: " << g_checks << " check(s), "
              << g_failures << " failure(s).\n";
    if (g_failures == 0) {
        std::cout << "All makeCredential CBOR flow tests passed.\n";
        return 0;
    }
    return 1;
}
