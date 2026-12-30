/*
 * PineVault WebAuthn plugin — cross-platform pure-logic tests.
 *
 * Builds and runs on macOS/Linux (and Windows) without the WebAuthn SDK.
 * Covers:
 *   - SHA-256 known vectors (FIPS 180-4),
 *   - base64url encode/decode round-trip and alphabet,
 *   - clientDataJSON construction and clientDataHash,
 *   - authenticatorData byte layout (getAssertion / makeCredential),
 *   - credential metadata cache: upsert dedup, RP-id filter, allow-list filter,
 *     lock state,
 *   - neutral getAssertion orchestration with stub UV / crypto bridges.
 *
 * Build example (macOS/Linux):
 *   clang++ -std=c++17 -Wall -Wextra -Iinclude -Isrc \
 *       tests/core_test.cpp \
 *       src/core/base64url.cpp src/core/sha256_pure.cpp \
 *       src/core/webauthn_core.cpp src/credential_store.cpp \
 *       src/uv_bridge.cpp src/authenticator.cpp src/plugin_exports.cpp \
 *       -o /tmp/pvwebauthn_core_test
 *
 * References:
 *   - FIPS 180-4 SHA-256: https://doi.org/10.6028/NIST.FIPS.180-4
 *   - RFC 4648 §5 base64url: https://datatracker.ietf.org/doc/html/rfc4648#section-5
 *   - W3C WebAuthn authenticator data: https://www.w3.org/TR/webauthn-3/#sctn-authenticator-data
 *   - W3C WebAuthn CollectedClientData: https://www.w3.org/TR/webauthn-3/#dictdef-collectedclientdata
 */
#include <cassert>
#include <cstdio>
#include <cstring>
#include <iostream>
#include <string>
#include <vector>

#include "core/base64url.h"
#include "core/sha256_pure.h"
#include "core/webauthn_core.h"
#include "credential_store.h"
#include "authenticator.h"
#include "uv_bridge.h"
#include "webauthn_plugin_shim.h"

namespace {

int g_failures = 0;

#define CHECK(cond)                                                    \
    do {                                                               \
        if (!(cond)) {                                                 \
            ++g_failures;                                              \
            std::cerr << "FAIL " << __FILE__ << ":" << __LINE__ << ": " \
                      << #cond << "\n";                                \
        }                                                              \
    } while (0)

std::string Hex(const std::vector<uint8_t>& bytes) {
    static const char* kHex = "0123456789abcdef";
    std::string out;
    out.reserve(bytes.size() * 2);
    for (uint8_t b : bytes) {
        out.push_back(kHex[b >> 4]);
        out.push_back(kHex[b & 0x0F]);
    }
    return out;
}

// ---- Test bridges -----------------------------------------------------------

class StubUvBridge : public pvwebauthn::IUvBridge {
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

class RecordingCryptoBridge : public pvwebauthn::ICryptoBridge {
public:
    bool called = false;
    pvwebauthn::AssertionSignRequest lastRequest;
    std::vector<uint8_t> fixedSignature = {0x11, 0x22, 0x33};

    int SignAssertion(const pvwebauthn::AssertionSignRequest& request,
                      pvwebauthn::AssertionSignResponse* response) override {
        called = true;
        lastRequest = request;
        response->signature = fixedSignature;
        response->credentialId = request.credentialId;
        return 0;
    }
};

// ---- SHA-256 ----------------------------------------------------------------

void TestSha256() {
    // FIPS 180-4 / NIST CAVP known vectors.
    uint8_t digest[32];
    pvwebauthn::sha256(reinterpret_cast<const uint8_t*>("abc"), 3, digest);
    std::vector<uint8_t> d(digest, digest + 32);
    CHECK(Hex(d) ==
          "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad");

    pvwebauthn::sha256(nullptr, 0, digest);
    d.assign(digest, digest + 32);
    CHECK(Hex(d) ==
          "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855");
}

// ---- base64url --------------------------------------------------------------

void TestBase64Url() {
    // Known vector: "hello" -> aGVsbG8 (no padding).
    const std::string hello = "hello";
    const auto enc = pvwebauthn::base64urlEncode(
        reinterpret_cast<const uint8_t*>(hello.data()), hello.size());
    CHECK(enc == "aGVsbG8");
    CHECK(enc.find('=') == std::string::npos);
    CHECK(enc.find('+') == std::string::npos);
    CHECK(enc.find('/') == std::string::npos);

    std::vector<uint8_t> decoded;
    CHECK(pvwebauthn::base64urlDecode(enc, decoded));
    CHECK(decoded.size() == 5);
    CHECK(std::memcmp(decoded.data(), hello.data(), 5) == 0);

    // Round-trip every byte value 0..255.
    std::vector<uint8_t> bytes(256);
    for (int i = 0; i < 256; ++i) bytes[i] = static_cast<uint8_t>(i);
    const auto round = pvwebauthn::base64urlEncode(bytes);
    std::vector<uint8_t> back;
    CHECK(pvwebauthn::base64urlDecode(round, back));
    CHECK(back == bytes);

    // Empty input.
    CHECK(pvwebauthn::base64urlEncode({}).empty());
    std::vector<uint8_t> empty;
    CHECK(pvwebauthn::base64urlDecode("", empty));
    CHECK(empty.empty());
}

// ---- clientDataJSON ---------------------------------------------------------

void TestClientData() {
    pvwebauthn::ClientData cd;
    cd.type = pvwebauthn::ClientDataType::Get;
    cd.challenge = std::vector<uint8_t>{0x01, 0x02, 0x03, 0x04};
    cd.origin = "https://example.com";
    cd.crossOrigin = false;

    const auto json = cd.toJson();
    const std::string jsonStr(json.begin(), json.end());

    CHECK(jsonStr.find("\"type\":\"webauthn.get\"") != std::string::npos);
    CHECK(jsonStr.find("\"origin\":\"https://example.com\"") != std::string::npos);
    CHECK(jsonStr.find("\"crossOrigin\":false") != std::string::npos);
    const std::string challengeB64 =
        pvwebauthn::base64urlEncode(cd.challenge);
    CHECK(jsonStr.find("\"challenge\":\"" + challengeB64 + "\"") !=
          std::string::npos);

    // clientDataHash = SHA-256(clientDataJSON).
    const auto hash = cd.clientDataHash();
    CHECK(hash.size() == 32);
    std::vector<uint8_t> expected(32);
    pvwebauthn::sha256(json.data(), json.size(), expected.data());
    CHECK(hash == expected);

    // create variant.
    pvwebauthn::ClientData create;
    create.type = pvwebauthn::ClientDataType::Create;
    create.challenge = {0x09};
    create.origin = "https://rp.example";
    const auto createJson = create.toJson();
    const std::string createStr(createJson.begin(), createJson.end());
    CHECK(createStr.find("\"type\":\"webauthn.create\"") != std::string::npos);
}

// ---- authenticatorData ------------------------------------------------------

void TestAuthenticatorData() {
    const std::string rpId = "example.com";

    const auto getAd = pvwebauthn::buildAuthenticatorDataGetAssertion(
        rpId, /*up=*/true, /*uv=*/true, /*be=*/true, /*bs=*/true,
        /*signCount=*/7);

    // Layout: rpIdHash(32) || flags(1) || signCount(4) = 37 bytes.
    CHECK(getAd.size() == 37);
    const auto rpIdHash = pvwebauthn::hashRpId(rpId);
    CHECK(std::memcmp(getAd.data(), rpIdHash.data(), 32) == 0);

    // Flags: UP|UV|BE|BS = 0x1d (matches the Microsoft sample authenticator
    // data flag layout).
    CHECK(getAd[32] == 0x1d);
    // signCount big-endian.
    CHECK(getAd[33] == 0x00);
    CHECK(getAd[34] == 0x00);
    CHECK(getAd[35] == 0x00);
    CHECK(getAd[36] == 0x07);

    // makeCredential: AT flag set + attested credential data appended.
    pvwebauthn::AttestedCredentialData attested;
    attested.aaguid.assign(16, 0xAA);
    attested.credentialId = {0xDE, 0xAD, 0xBE, 0xEF};
    attested.cosePublicKey = {0xA1, 0x02, 0x03};

    const auto makeAd = pvwebauthn::buildAuthenticatorDataMakeCredential(
        rpId, /*up=*/true, /*uv=*/true, /*be=*/true, /*bs=*/true,
        /*signCount=*/0, attested);

    CHECK(makeAd.size() ==
          32 + 1 + 4 + 16 + 2 + attested.credentialId.size() +
              attested.cosePublicKey.size());
    // Flags: 0x1d | AT (0x40) = 0x5d.
    CHECK(makeAd[32] == 0x5d);

    size_t off = 32 + 1 + 4;
    CHECK(std::memcmp(makeAd.data() + off, attested.aaguid.data(), 16) == 0);
    off += 16;
    // credentialId length BE16.
    CHECK(makeAd[off] == 0x00);
    CHECK(makeAd[off + 1] == 0x04);
    off += 2;
    CHECK(std::memcmp(makeAd.data() + off, attested.credentialId.data(), 4) == 0);
    off += 4;
    CHECK(std::memcmp(makeAd.data() + off, attested.cosePublicKey.data(), 3) ==
          0);
}

// ---- credential store -------------------------------------------------------

pvwebauthn::MetadataRecord MakeRecord(const std::vector<uint8_t>& credId,
                                      const std::string& rpId,
                                      const std::string& userName) {
    pvwebauthn::MetadataRecord r;
    r.credentialId = credId;
    r.userId = {0x01, 0x02};
    r.rpId = rpId;
    r.rpName = "Example";
    r.userName = userName;
    r.displayName = "Alice";
    r.hostKeyHandle = "vault-handle-1";
    return r;
}

void TestCredentialStore() {
    pvwebauthn::CredentialStore store;

    const auto idA = std::vector<uint8_t>{0xA0, 0x01};
    const auto idB = std::vector<uint8_t>{0xA0, 0x02};
    const auto idC = std::vector<uint8_t>{0xA0, 0x03};

    store.upsert(MakeRecord(idA, "example.com", "alice"));
    store.upsert(MakeRecord(idB, "example.com", "bob"));
    store.upsert(MakeRecord(idC, "other.com", "carol"));
    CHECK(store.count() == 3);

    // Dedup: same credentialId twice replaces, does not add.
    store.upsert(MakeRecord(idA, "example.com", "alice-renamed"));
    CHECK(store.count() == 3);
    const auto* a = store.find(idA);
    CHECK(a != nullptr);
    CHECK(a->userName == "alice-renamed");

    // RP-id filter.
    const auto example = store.filterByRpId("example.com", {});
    CHECK(example.size() == 2);

    // Allow-list filter.
    const auto allowed = store.filterByRpId(
        "example.com", std::vector<std::vector<uint8_t>>{idB});
    CHECK(allowed.size() == 1);
    CHECK(allowed[0].credentialId == idB);

    // Unknown RP id.
    CHECK(store.filterByRpId("nope.com", {}).empty());

    // Lock state.
    CHECK(store.isLocked());
    store.setLocked(false);
    CHECK(!store.isLocked());
    store.setLocked(true);
    CHECK(store.isLocked());

    // Remove.
    CHECK(store.remove(idC));
    CHECK(store.count() == 2);
    CHECK(!store.remove(idC));
    store.clear();
    CHECK(store.count() == 0);
}

// ---- neutral getAssertion orchestration -------------------------------------

void TestGetAssertionFlow() {
    pvwebauthn::CredentialStore store;
    const auto credId = std::vector<uint8_t>{0xCE, 0x01, 0x02};
    store.upsert(MakeRecord(credId, "example.com", "alice@example.com"));

    auto uv = std::unique_ptr<StubUvBridge>(new StubUvBridge());
    auto crypto = std::unique_ptr<RecordingCryptoBridge>(new RecordingCryptoBridge());
    auto* uvPtr = uv.get();
    auto* cryptoPtr = crypto.get();

    pvwebauthn::PluginAuthenticator authenticator(store, std::move(uv),
                                                    std::move(crypto));

    pvwebauthn::NeutralOperationRequest req;
    req.transactionId.assign(16, 0x77);
    req.rpId = "example.com";
    req.clientDataHash.assign(32, 0x00);
    req.allowList = {};
    req.isGetAssertion = true;

    pvwebauthn::NeutralOperationResponse resp;
    const int hr = authenticator.GetAssertion(req, &resp);
    CHECK(hr == 0);
    CHECK(uvPtr->called);
    CHECK(cryptoPtr->called);
    CHECK(cryptoPtr->lastRequest.hostKeyHandle == "vault-handle-1");
    CHECK(cryptoPtr->lastRequest.authenticatorData.size() == 37);
    CHECK(cryptoPtr->lastRequest.clientDataHash.size() == 32);
    CHECK(resp.signature == cryptoPtr->fixedSignature);
    CHECK(resp.credentialId == credId);
    CHECK(resp.authenticatorData.size() == 37);

    // Unknown RP id -> not found.
    pvwebauthn::NeutralOperationRequest badReq = req;
    badReq.rpId = "unknown.com";
    pvwebauthn::NeutralOperationResponse badResp;
    CHECK(authenticator.GetAssertion(badReq, &badResp) != 0);

    // Malformed clientDataHash -> invalid argument.
    pvwebauthn::NeutralOperationRequest shortHash = req;
    shortHash.clientDataHash.assign(31, 0x00);
    pvwebauthn::NeutralOperationResponse shortResp;
    CHECK(authenticator.GetAssertion(shortHash, &shortResp) != 0);

    // UV cancelled -> propagates as failure.
    uvPtr->result = pvwebauthn::UvResult::Cancelled;
    pvwebauthn::NeutralOperationResponse cancelResp;
    CHECK(authenticator.GetAssertion(req, &cancelResp) != 0);

    // makeCredential: host key-generation bridge is not wired yet; the neutral
    // layer returns a failure (E_NOTIMPL-style negative code) rather than
    // fabricating key material.
    pvwebauthn::NeutralOperationRequest mcReq = req;
    mcReq.isGetAssertion = false;
    mcReq.userName = "alice";
    mcReq.userId = {0x01};
    pvwebauthn::NeutralOperationResponse mcResp;
    CHECK(authenticator.MakeCredential(mcReq, &mcResp) < 0);
}

// ---- C ABI update path ------------------------------------------------------

void TestCabiUpdate() {
    // Fresh process-wide store through the exported C ABI.
    pvwebauthn::CredentialStore& store = pvwebauthn::internal_store();
    store.clear();

    const uint8_t credId[] = {0x12, 0x34, 0x56};
    const uint8_t userId[] = {0xAB, 0xCD};
    PvWebAuthnCredentialRecord rec{};
    rec.credentialId = credId;
    rec.credentialIdLen = sizeof(credId);
    rec.userId = userId;
    rec.userIdLen = sizeof(userId);
    rec.rpId = "abi.example.com";
    rec.rpName = "ABI Test";
    rec.userName = "abi@example.com";
    rec.displayName = "ABI User";
    rec.hostKeyHandle = "handle-abi";

    CHECK(pv_webauthn_update_credentials(&rec, 1) == 0);
    CHECK(store.count() == 1);
    const auto* found = store.find(
        std::vector<uint8_t>(credId, credId + sizeof(credId)));
    CHECK(found != nullptr);
    CHECK(found->rpId == "abi.example.com");
    CHECK(found->hostKeyHandle == "handle-abi");

    CHECK(pv_webauthn_set_vault_locked(0) == 0);
    CHECK(!store.isLocked());
    store.clear();
}

}  // namespace

int main() {
    TestSha256();
    TestBase64Url();
    TestClientData();
    TestAuthenticatorData();
    TestCredentialStore();
    TestGetAssertionFlow();
    TestCabiUpdate();

    if (g_failures == 0) {
        std::cout << "All WebAuthn plugin core tests passed.\n";
        return 0;
    }
    std::cerr << g_failures << " check(s) failed.\n";
    return 1;
}
