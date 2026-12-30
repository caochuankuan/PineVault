/*
 * PineVault WebAuthn plugin — CBOR / CTAP2 pure-logic tests.
 *
 * Builds and runs on macOS/Linux (and Windows) without the WebAuthn SDK.
 * Covers:
 *   - RFC 8949 Appendix A basic vectors (uint / nint / bstr / tstr / array /
 *     map / bool / null / tag),
 *   - bstr/tstr head lengths 24/25/26 encode/decode round-trip,
 *   - defensive rejection: deep nesting, truncated input, reserved info,
 *     indefinite length, floats, over-limit strings,
 *   - COSE ES256 P-256 public key map encode/decode,
 *   - full synthetic getAssertion / makeCredential request CBOR decode and
 *     WebAuthn DTO parsing,
 *   - attestationObject (fmt=none) attested credential data offset check,
 *   - getAssertion response map encode/decode.
 *
 * Build example (macOS/Linux):
 *   clang++ -std=c++17 -Wall -Wextra -Wpedantic -Iinclude -Isrc \
 *       tests/cbor_test.cpp src/core/cbor.cpp src/core/sha256_pure.cpp \
 *       src/core/base64url.cpp src/core/webauthn_core.cpp \
 *       -o /tmp/pvcbor_test
 *
 * References:
 *   - RFC 8949 Appendix A: https://datatracker.ietf.org/doc/html/rfc8949#appendix-A
 *   - RFC 9052 COSE_Key: https://datatracker.ietf.org/doc/html/rfc9052
 *   - CTAP 2.1: https://fidoalliance.org/specs/fido-v2.1-ps-20221005/fido-client-to-authenticator-protocol-v2.1-ps-20221005.html
 */
#include <cassert>
#include <cstdio>
#include <cstring>
#include <iostream>
#include <string>
#include <vector>

#include "core/cbor.h"
#include "core/sha256_pure.h"
#include "core/webauthn_core.h"

namespace {

using pvwebauthn::cbor::CborType;
using pvwebauthn::cbor::CborValue;

int g_failures = 0;

#define CHECK(cond)                                                     \
    do {                                                                \
        if (!(cond)) {                                                 \
            ++g_failures;                                              \
            std::cerr << "FAIL " << __FILE__ << ":" << __LINE__ << ": " \
                      << #cond << "\n";                                 \
        }                                                              \
    } while (0)

uint8_t HexNibble(char c) {
    if (c >= '0' && c <= '9') return static_cast<uint8_t>(c - '0');
    if (c >= 'a' && c <= 'f') return static_cast<uint8_t>(c - 'a' + 10);
    if (c >= 'A' && c <= 'F') return static_cast<uint8_t>(c - 'A' + 10);
    return 0;
}

std::vector<uint8_t> Hex(const std::string& s) {
    std::vector<uint8_t> out;
    out.reserve(s.size() / 2);
    for (size_t i = 0; i + 1 < s.size(); i += 2) {
        out.push_back(static_cast<uint8_t>((HexNibble(s[i]) << 4) |
                                           HexNibble(s[i + 1])));
    }
    return out;
}

std::string ToHex(const std::vector<uint8_t>& bytes) {
    static const char* kHex = "0123456789abcdef";
    std::string out;
    out.reserve(bytes.size() * 2);
    for (uint8_t b : bytes) {
        out.push_back(kHex[b >> 4]);
        out.push_back(kHex[b & 0x0F]);
    }
    return out;
}

bool BytesEqual(const std::vector<uint8_t>& a, const std::vector<uint8_t>& b) {
    return a.size() == b.size() &&
           std::memcmp(a.data(), b.data(), a.size()) == 0;
}

// ---- RFC 8949 Appendix A vectors ---------------------------------------------

void TestRfcVectors() {
    // Unsigned integers and head encodings.
    struct UintCase {
        uint64_t value;
        std::string hex;
    };
    const UintCase kUints[] = {
        {0, "00"}, {1, "01"}, {10, "0a"}, {23, "17"},
        {24, "1818"}, {25, "1819"}, {255, "18ff"},
        {256, "190100"}, {65535, "19ffff"}, {1000000, "1a000f4240"},
    };
    for (const auto& tc : kUints) {
        pvwebauthn::cbor::CborWriter writer;
        writer.writeUint(tc.value);
        CHECK(ToHex(writer.data()) == tc.hex);

        CborValue v;
        std::string err;
        CHECK(pvwebauthn::cbor::decodeCbor(writer.data(), v, &err));
        CHECK(v.type == CborType::Uint);
        CHECK(v.uintValue == tc.value);
    }

    // Negative integers: -1 -> 0x20, -10 -> 0x29.
    {
        pvwebauthn::cbor::CborWriter writer;
        writer.writeNint(-1);
        CHECK(ToHex(writer.data()) == "20");
        CborValue v;
        CHECK(pvwebauthn::cbor::decodeCbor(writer.data(), v));
        CHECK(v.type == CborType::Nint);
        CHECK(v.toInt() == -1);

        writer = pvwebauthn::cbor::CborWriter();
        writer.writeNint(-10);
        CHECK(ToHex(writer.data()) == "29");
        CHECK(pvwebauthn::cbor::decodeCbor(writer.data(), v));
        CHECK(v.toInt() == -10);
    }

    // Byte string h'010234'.
    {
        const auto bytes = Hex("010234");
        pvwebauthn::cbor::CborWriter writer;
        writer.writeBytes(bytes);
        CHECK(ToHex(writer.data()) == "43010234");
        CborValue v;
        CHECK(pvwebauthn::cbor::decodeCbor(writer.data(), v));
        CHECK(v.type == CborType::Bytes);
        CHECK(BytesEqual(v.bytes, bytes));
    }

    // Text strings "a" and "IETF".
    {
        pvwebauthn::cbor::CborWriter writer;
        writer.writeString("a");
        CHECK(ToHex(writer.data()) == "6161");
        CborValue v;
        CHECK(pvwebauthn::cbor::decodeCbor(writer.data(), v));
        CHECK(v.type == CborType::String);
        CHECK(v.text == "a");

        writer = pvwebauthn::cbor::CborWriter();
        writer.writeString("IETF");
        CHECK(ToHex(writer.data()) == "6449455446");
        CHECK(pvwebauthn::cbor::decodeCbor(writer.data(), v));
        CHECK(v.text == "IETF");
    }

    // Array [1, 2, 3].
    {
        pvwebauthn::cbor::CborWriter writer;
        writer.writeArray(3);
        writer.writeUint(1);
        writer.writeUint(2);
        writer.writeUint(3);
        CHECK(ToHex(writer.data()) == "83010203");
        CborValue v;
        CHECK(pvwebauthn::cbor::decodeCbor(writer.data(), v));
        CHECK(v.type == CborType::Array);
        CHECK(v.size() == 3);
        CHECK(v.at(0)->uintValue == 1);
        CHECK(v.at(1)->uintValue == 2);
        CHECK(v.at(2)->uintValue == 3);
    }

    // Map {1: 2, 3: 4}.
    {
        pvwebauthn::cbor::CborWriter writer;
        writer.writeMap(2);
        writer.writeUint(1);
        writer.writeUint(2);
        writer.writeUint(3);
        writer.writeUint(4);
        CHECK(ToHex(writer.data()) == "a201020304");
        CborValue v;
        CHECK(pvwebauthn::cbor::decodeCbor(writer.data(), v));
        CHECK(v.type == CborType::Map);
        CHECK(v.findIntKey(1)->uintValue == 2);
        CHECK(v.findIntKey(3)->uintValue == 4);
    }

    // false / true / null.
    {
        pvwebauthn::cbor::CborWriter writer;
        writer.writeBool(false);
        CHECK(ToHex(writer.data()) == "f4");
        CborValue v;
        CHECK(pvwebauthn::cbor::decodeCbor(writer.data(), v));
        CHECK(v.type == CborType::Bool);
        CHECK(v.boolValue == false);

        writer = pvwebauthn::cbor::CborWriter();
        writer.writeBool(true);
        CHECK(ToHex(writer.data()) == "f5");
        CHECK(pvwebauthn::cbor::decodeCbor(writer.data(), v));
        CHECK(v.type == CborType::Bool);
        CHECK(v.boolValue == true);

        writer = pvwebauthn::cbor::CborWriter();
        writer.writeNull();
        CHECK(ToHex(writer.data()) == "f6");
        CHECK(pvwebauthn::cbor::decodeCbor(writer.data(), v));
        CHECK(v.type == CborType::Null);
    }

    // Tag(1, 0).
    {
        pvwebauthn::cbor::CborWriter writer;
        writer.writeTag(1);
        writer.writeUint(0);
        CHECK(ToHex(writer.data()) == "c100");
        CborValue v;
        CHECK(pvwebauthn::cbor::decodeCbor(writer.data(), v));
        CHECK(v.type == CborType::Tag);
        CHECK(v.tagNumber == 1);
        CHECK(v.tagInner != nullptr);
        CHECK(v.tagInner->type == CborType::Uint);
        CHECK(v.tagInner->uintValue == 0);
    }
}

// ---- Head length 24 / 25 / 26 round-trip --------------------------------------

void TestLengthHeadRoundTrip() {
    // 255 bytes -> info 24; 1000 bytes -> info 25; 70000 bytes -> info 26.
    const size_t kCases[] = {255, 1000, 70000};
    for (size_t len : kCases) {
        std::vector<uint8_t> data(len);
        for (size_t i = 0; i < len; ++i) data[i] = static_cast<uint8_t>(i & 0xFF);

        pvwebauthn::cbor::CborWriter writer;
        writer.writeBytes(data);
        CborValue v;
        std::string err;
        CHECK(pvwebauthn::cbor::decodeCbor(writer.data(), v, &err));
        CHECK(v.type == CborType::Bytes);
        CHECK(BytesEqual(v.bytes, data));

        pvwebauthn::cbor::CborWriter textWriter;
        std::string text(len, 'x');
        textWriter.writeString(text);
        CHECK(pvwebauthn::cbor::decodeCbor(textWriter.data(), v, &err));
        CHECK(v.type == CborType::String);
        CHECK(v.text == text);
    }
}

// ---- Defensive rejection ------------------------------------------------------

CborValue MakeNestedArray(int depth) {
    CborValue v;
    v.type = CborType::Array;
    if (depth == 0) {
        v.array.push_back(CborValue{});
    } else {
        v.array.push_back(MakeNestedArray(depth - 1));
    }
    return v;
}

void TestRejection() {
    CborValue v;
    std::string err;

    // Depth 33: rejected at kMaxDepth = 32.
    CborValue deep = MakeNestedArray(33);
    auto deepBytes = pvwebauthn::cbor::encodeCbor(deep);
    CHECK(!pvwebauthn::cbor::decodeCbor(deepBytes, v, &err));

    // Truncated byte string: length 3 but only 2 payload bytes.
    const auto truncated = Hex("430102");
    CHECK(!pvwebauthn::cbor::decodeCbor(truncated, v, &err));

    // Reserved additional information 28 (0x1c).
    CHECK(!pvwebauthn::cbor::decodeCbor(Hex("1c"), v, &err));

    // Indefinite-length array (0x9f).
    CHECK(!pvwebauthn::cbor::decodeCbor(Hex("9f"), v, &err));

    // CBOR float (major 7, info 25) is rejected.
    CHECK(!pvwebauthn::cbor::decodeCbor(Hex("f90000"), v, &err));

    // Over-limit byte string: length 1 MiB + 1 declared, payload truncated.
    const auto oversize = Hex("5b0100000000000000");  // bstr, 8-byte arg 1 MiB
    CHECK(!pvwebauthn::cbor::decodeCbor(oversize, v, &err));

    // Trailing bytes after the document.
    const auto trailing = Hex("0102");
    CHECK(!pvwebauthn::cbor::decodeCbor(trailing, v, &err));

    // Empty input.
    CHECK(!pvwebauthn::cbor::decodeCbor(std::vector<uint8_t>{}, v, &err));
}

// ---- COSE ES256 public key ---------------------------------------------------

void TestCosePublicKey() {
    std::vector<uint8_t> x(32), y(32);
    for (int i = 0; i < 32; ++i) {
        x[i] = static_cast<uint8_t>(i);
        y[i] = static_cast<uint8_t>(255 - i);
    }

    const auto cose = pvwebauthn::cbor::encodeCoseEs256PublicKey(x, y);
    CHECK(!cose.empty());

    CborValue v;
    std::string err;
    CHECK(pvwebauthn::cbor::decodeCbor(cose, v, &err));
    CHECK(v.type == CborType::Map);
    CHECK(v.size() == 5);

    CHECK(v.findIntKey(1) != nullptr);
    CHECK(v.findIntKey(1)->toInt() == 2);    // kty EC2
    CHECK(v.findIntKey(3)->toInt() == -7);  // alg ES256
    CHECK(v.findIntKey(-1)->toInt() == 1); // crv P-256
    CHECK(BytesEqual(v.findIntKey(-2)->bytes, x));
    CHECK(BytesEqual(v.findIntKey(-3)->bytes, y));

    // Wrong-length coordinates must be rejected.
    CHECK(pvwebauthn::cbor::encodeCoseEs256PublicKey(std::vector<uint8_t>(31), y)
              .empty());
}

// ---- Synthetic getAssertion request ------------------------------------------

void TestGetAssertionRequest() {
    const std::string rpId = "example.com";
    const std::vector<uint8_t> hash(32, 0xAB);
    const std::vector<uint8_t> id1{0x01, 0x02, 0x03};
    const std::vector<uint8_t> id2{0x04, 0x05, 0x06, 0x07};

    pvwebauthn::cbor::CborWriter writer;
    writer.writeMap(4);
    writer.writeUint(1);
    writer.writeString(rpId);
    writer.writeUint(2);
    writer.writeBytes(hash);
    writer.writeUint(3);
    writer.writeArray(2);
    writer.writeMap(2);
    writer.writeString("id");
    writer.writeBytes(id1);
    writer.writeString("type");
    writer.writeString("public-key");
    writer.writeMap(2);
    writer.writeString("id");
    writer.writeBytes(id2);
    writer.writeString("type");
    writer.writeString("public-key");
    writer.writeUint(5);
    writer.writeMap(1);
    writer.writeString("uv");
    writer.writeBool(false);

    CborValue root;
    std::string err;
    CHECK(pvwebauthn::cbor::decodeCbor(writer.data(), root, &err));

    pvwebauthn::cbor::GetAssertionRequest req;
    CHECK(pvwebauthn::cbor::parseGetAssertionRequest(root, req, &err));
    CHECK(req.rpId == rpId);
    CHECK(BytesEqual(req.clientDataHash, hash));
    CHECK(req.allowList.size() == 2);
    CHECK(BytesEqual(req.allowList[0], id1));
    CHECK(BytesEqual(req.allowList[1], id2));
    CHECK(!req.userVerificationRequired);

    // Full request with options {"uv": true} at key 5 maps to userVerificationRequired=true.
    pvwebauthn::cbor::CborWriter uvWriter;
    uvWriter.writeMap(3);
    uvWriter.writeUint(1);
    uvWriter.writeString(rpId);
    uvWriter.writeUint(2);
    uvWriter.writeBytes(hash);
    uvWriter.writeUint(5);
    uvWriter.writeMap(1);
    uvWriter.writeString("uv");
    uvWriter.writeBool(true);
    CborValue uvRoot;
    CHECK(pvwebauthn::cbor::decodeCbor(uvWriter.data(), uvRoot));
    pvwebauthn::cbor::GetAssertionRequest uvReq;
    CHECK(pvwebauthn::cbor::parseGetAssertionRequest(uvRoot, uvReq, &err));
    CHECK(uvReq.userVerificationRequired);

    // Exact structure from official FIDO CTAP2.1 spec §10.3 sample:
    // {1: "example.com", 2: h'...32B', 3: [{"id": h'...32B', "type": "public-key"}], 5: {"up": true}}
    const std::string specSampleHex =
        "a4"
        "016b6578616d706c652e636f6d"
        "025820000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f"
        "0381a262696458203ebd89bf77ec509755ee9c2635efaaac7b2b9c5cef1736c3717da48534c8c6b6"
        "64747970656a7075626c69632d6b6579"
        "05a1627570f5";
    CborValue specRoot;
    CHECK(pvwebauthn::cbor::decodeCbor(Hex(specSampleHex), specRoot, &err));
    pvwebauthn::cbor::GetAssertionRequest specReq;
    CHECK(pvwebauthn::cbor::parseGetAssertionRequest(specRoot, specReq, &err));
    CHECK(specReq.rpId == "example.com");
    CHECK(specReq.allowList.size() == 1);
    CHECK(specReq.allowList[0].size() == 32 && specReq.allowList[0][0] == 0x3e &&
          specReq.allowList[0][31] == 0xb6);
    CHECK(!specReq.userVerificationRequired);
}

// ---- Synthetic makeCredential request -----------------------------------------

void TestMakeCredentialRequest() {
    const std::vector<uint8_t> hash(32, 0xCD);
    const std::vector<uint8_t> userHandle{0xAA, 0xBB};
    const std::vector<uint8_t> excluded{0x99, 0x88};

    pvwebauthn::cbor::CborWriter writer;
    writer.writeMap(6);
    writer.writeUint(1);
    writer.writeBytes(hash);
    writer.writeUint(2);
    writer.writeMap(2);
    writer.writeString("id");
    writer.writeString("example.com");
    writer.writeString("name");
    writer.writeString("Example RP");
    writer.writeUint(3);
    writer.writeMap(3);
    writer.writeString("id");
    writer.writeBytes(userHandle);
    writer.writeString("name");
    writer.writeString("alice");
    writer.writeString("displayName");
    writer.writeString("Alice");
    writer.writeUint(4);
    writer.writeArray(2);
    writer.writeMap(2);
    writer.writeString("type");
    writer.writeString("public-key");
    writer.writeString("alg");
    writer.writeNint(-7);  // ES256
    writer.writeMap(2);
    writer.writeString("type");
    writer.writeString("public-key");
    writer.writeString("alg");
    writer.writeNint(-257);  // some unsupported alg
    writer.writeUint(5);  // excludeList = 0x05 per CTAP2
    writer.writeArray(1);
    writer.writeMap(2);
    writer.writeString("id");
    writer.writeBytes(excluded);
    writer.writeString("type");
    writer.writeString("public-key");
    writer.writeUint(7);  // options = 0x07 per CTAP2
    writer.writeMap(1);
    writer.writeString("uv");
    writer.writeBool(true);

    CborValue root;
    std::string err;
    CHECK(pvwebauthn::cbor::decodeCbor(writer.data(), root, &err));

    pvwebauthn::cbor::MakeCredentialRequest req;
    CHECK(pvwebauthn::cbor::parseMakeCredentialRequest(root, req, &err));
    CHECK(BytesEqual(req.clientDataHash, hash));
    CHECK(req.rpId == "example.com");
    CHECK(req.rpName == "Example RP");
    CHECK(BytesEqual(req.userId, userHandle));
    CHECK(req.userName == "alice");
    CHECK(req.userDisplayName == "Alice");
    CHECK(req.supportsEs256);
    CHECK(req.excludeCredentials.size() == 1);
    CHECK(BytesEqual(req.excludeCredentials[0], excluded));
    CHECK(req.userVerificationRequired);

    // Missing clientDataHash must report an error.
    CborValue badRoot;
    CHECK(pvwebauthn::cbor::decodeCbor(Hex("a0"), badRoot));
    pvwebauthn::cbor::MakeCredentialRequest badReq;
    CHECK(!pvwebauthn::cbor::parseMakeCredentialRequest(badRoot, badReq, &err));
}

// ---- AttestationObject attested credential data offsets -----------------------

void TestAttestationObject() {
    const std::string rpId = "example.com";
    const std::vector<uint8_t> aaguid(16, 0x12);
    const std::vector<uint8_t> credentialId{0xDE, 0xAD, 0xBE, 0xEF};
    std::vector<uint8_t> x(32), y(32);
    for (int i = 0; i < 32; ++i) {
        x[i] = static_cast<uint8_t>(i * 2);
        y[i] = static_cast<uint8_t>(255 - i * 2);
    }
    const auto cose = pvwebauthn::cbor::encodeCoseEs256PublicKey(x, y);

    pvwebauthn::AttestedCredentialData attested;
    attested.aaguid = aaguid;
    attested.credentialId = credentialId;
    attested.cosePublicKey = cose;

    const auto authData = pvwebauthn::buildAuthenticatorDataMakeCredential(
        rpId, true, true, true, true, 42, attested);

    const auto attestationObject =
        pvwebauthn::cbor::encodeAttestationObjectNone(authData);

    CborValue root;
    std::string err;
    CHECK(pvwebauthn::cbor::decodeCbor(attestationObject, root, &err));
    CHECK(root.type == CborType::Map);
    CHECK(root.findStringKey("fmt")->text == "none");
    CHECK(root.findStringKey("attStmt")->type == CborType::Map);
    CHECK(root.findStringKey("attStmt")->size() == 0);

    const auto authDataOut = root.findStringKey("authData")->bytes;
    CHECK(BytesEqual(authDataOut, authData));

    // Offset layout: rpIdHash(32) | flags(1) | signCount(4) | aaguid(16) |
    // idLen(2) | credentialId | COSE CBOR.
    std::vector<uint8_t> rpIdHash(32);
    pvwebauthn::sha256(reinterpret_cast<const uint8_t*>(rpId.data()),
                       rpId.size(), rpIdHash.data());
    CHECK(authDataOut.size() >= 37 + 16 + 2);
    CHECK(BytesEqual(std::vector<uint8_t>(authDataOut.begin(),
                                           authDataOut.begin() + 32),
                     rpIdHash));
    CHECK(authDataOut[32] == 0x5D);  // UP|UV|BE|BS|AT
    const uint32_t signCount =
        (static_cast<uint32_t>(authDataOut[33]) << 24) |
        (static_cast<uint32_t>(authDataOut[34]) << 16) |
        (static_cast<uint32_t>(authDataOut[35]) << 8) | authDataOut[36];
    CHECK(signCount == 42);
    CHECK(BytesEqual(std::vector<uint8_t>(authDataOut.begin() + 37,
                                           authDataOut.begin() + 53),
                     aaguid));
    const uint16_t idLen =
        (static_cast<uint16_t>(authDataOut[53]) << 8) | authDataOut[54];
    CHECK(idLen == credentialId.size());
    CHECK(BytesEqual(std::vector<uint8_t>(authDataOut.begin() + 55,
                                           authDataOut.begin() + 55 + idLen),
                     credentialId));

    const auto coseSlice = std::vector<uint8_t>(
        authDataOut.begin() + 55 + idLen, authDataOut.end());
    CHECK(BytesEqual(coseSlice, cose));
    CborValue coseValue;
    CHECK(pvwebauthn::cbor::decodeCbor(coseSlice, coseValue, &err));
    CHECK(BytesEqual(coseValue.findIntKey(-2)->bytes, x));
    CHECK(BytesEqual(coseValue.findIntKey(-3)->bytes, y));
}

// ---- GetAssertion response map ------------------------------------------------

void TestGetAssertionResponse() {
    const std::vector<uint8_t> credentialId{0x01, 0x02, 0x03};
    const std::vector<uint8_t> authData(37, 0x77);
    const std::vector<uint8_t> signature{0xAA, 0xBB, 0xCC};
    const std::vector<uint8_t> userHandle{0xEE, 0xFF};

    const auto response = pvwebauthn::cbor::encodeGetAssertionResponse(
        credentialId, authData, signature, userHandle);

    CborValue root;
    std::string err;
    CHECK(pvwebauthn::cbor::decodeCbor(response, root, &err));
    CHECK(root.type == CborType::Map);
    CHECK(root.size() == 4);

    const CborValue* credential = root.findIntKey(1);
    CHECK(credential != nullptr && credential->type == CborType::Map);
    CHECK(credential->findStringKey("type") != nullptr);
    CHECK(credential->findStringKey("type")->text == "public-key");
    CHECK(BytesEqual(credential->findStringKey("id")->bytes, credentialId));

    CHECK(BytesEqual(root.findIntKey(2)->bytes, authData));
    CHECK(BytesEqual(root.findIntKey(3)->bytes, signature));

    const CborValue* user = root.findIntKey(4);
    CHECK(user != nullptr && user->type == CborType::Map);
    CHECK(BytesEqual(user->findStringKey("id")->bytes, userHandle));
}

}  // namespace

int main() {
    TestRfcVectors();
    TestLengthHeadRoundTrip();
    TestRejection();
    TestCosePublicKey();
    TestGetAssertionRequest();
    TestMakeCredentialRequest();
    TestAttestationObject();
    TestGetAssertionResponse();

    if (g_failures == 0) {
        std::cout << "All CBOR plugin core tests passed.\n";
        return 0;
    }
    std::cerr << g_failures << " CBOR test(s) failed.\n";
    return 1;
}
