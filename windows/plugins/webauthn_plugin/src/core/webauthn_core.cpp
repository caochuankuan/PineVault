/*
 * PineVault WebAuthn plugin — WebAuthn neutral pure-logic core implementation.
 * See webauthn_core.h for references.
 */
#include "webauthn_core.h"

#include <cstdio>

#include "base64url.h"
#include "sha256_pure.h"

namespace pvwebauthn {
namespace {

std::string jsonEscape(const std::string& s) {
    std::string out;
    out.reserve(s.size());
    for (char c : s) {
        switch (c) {
            case '"': out += "\\\""; break;
            case '\\': out += "\\\\"; break;
            case '\n': out += "\\n"; break;
            case '\r': out += "\\r"; break;
            case '\t': out += "\\t"; break;
            default:
                if (static_cast<unsigned char>(c) < 0x20) {
                    char buf[8];
                    std::snprintf(buf, sizeof(buf), "\\u%04x",
                                  static_cast<unsigned char>(c));
                    out += buf;
                } else {
                    out.push_back(c);
                }
        }
    }
    return out;
}

void appendBe16(std::vector<uint8_t>& out, uint16_t v) {
    out.push_back(static_cast<uint8_t>((v >> 8) & 0xFF));
    out.push_back(static_cast<uint8_t>(v & 0xFF));
}

void appendBe32(std::vector<uint8_t>& out, uint32_t v) {
    out.push_back(static_cast<uint8_t>((v >> 24) & 0xFF));
    out.push_back(static_cast<uint8_t>((v >> 16) & 0xFF));
    out.push_back(static_cast<uint8_t>((v >> 8) & 0xFF));
    out.push_back(static_cast<uint8_t>(v & 0xFF));
}

uint8_t assembleFlags(bool up, bool uv, bool be, bool bs, bool at) {
    uint8_t f = 0;
    if (up) f |= kFlagUP;
    if (uv) f |= kFlagUV;
    if (be) f |= kFlagBE;
    if (bs) f |= kFlagBS;
    if (at) f |= kFlagAT;
    return f;
}

}  // namespace

std::vector<uint8_t> ClientData::toJson() const {
    const char* typeStr =
        (type == ClientDataType::Create) ? "webauthn.create" : "webauthn.get";
    const std::string challengeB64 = base64urlEncode(challenge);

    std::string json;
    json.reserve(64 + challengeB64.size() + origin.size());
    json += "{\"type\":\"";
    json += typeStr;
    json += "\",\"challenge\":\"";
    json += challengeB64;
    json += "\",\"origin\":\"";
    json += jsonEscape(origin);
    json += "\",\"crossOrigin\":";
    json += crossOrigin ? "true" : "false";
    json += "}";

    return std::vector<uint8_t>(json.begin(), json.end());
}

std::vector<uint8_t> ClientData::clientDataHash() const {
    const auto json = toJson();
    std::vector<uint8_t> digest(32);
    sha256(json.data(), json.size(), digest.data());
    return digest;
}

std::vector<uint8_t> hashRpId(const std::string& rpId) {
    std::vector<uint8_t> digest(32);
    sha256(reinterpret_cast<const uint8_t*>(rpId.data()), rpId.size(),
           digest.data());
    return digest;
}

std::vector<uint8_t> buildAuthenticatorDataGetAssertion(
    const std::string& rpId, bool userPresent, bool userVerified,
    bool backupEligible, bool backupState, uint32_t signCount) {
    std::vector<uint8_t> out;
    const auto rpIdHash = hashRpId(rpId);
    out.insert(out.end(), rpIdHash.begin(), rpIdHash.end());
    out.push_back(assembleFlags(userPresent, userVerified, backupEligible,
                                backupState, /*at=*/false));
    appendBe32(out, signCount);
    return out;
}

std::vector<uint8_t> buildAuthenticatorDataMakeCredential(
    const std::string& rpId, bool userPresent, bool userVerified,
    bool backupEligible, bool backupState, uint32_t signCount,
    const AttestedCredentialData& attested) {
    std::vector<uint8_t> out = buildAuthenticatorDataGetAssertion(
        rpId, userPresent, userVerified, backupEligible, backupState, signCount);

    // Set the AT flag (the getAssertion builder cleared it).
    out[32] |= kFlagAT;

    // Attested credential data: aaguid || credentialIdLen(BE16) || credentialId
    // || COSE public key.
    out.insert(out.end(), attested.aaguid.begin(), attested.aaguid.end());
    appendBe16(out, static_cast<uint16_t>(attested.credentialId.size()));
    out.insert(out.end(), attested.credentialId.begin(),
               attested.credentialId.end());
    out.insert(out.end(), attested.cosePublicKey.begin(),
               attested.cosePublicKey.end());
    return out;
}

bool bytesEqual(const std::vector<uint8_t>& a,
                const std::vector<uint8_t>& b) {
    if (a.size() != b.size()) return false;
    for (size_t i = 0; i < a.size(); ++i) {
        if (a[i] != b[i]) return false;
    }
    return true;
}

std::vector<const MetadataRecord*> matchCredentials(
    const std::vector<MetadataRecord>& records, const std::string& rpId,
    const std::vector<std::vector<uint8_t>>& allowList) {
    std::vector<const MetadataRecord*> matches;
    for (const auto& rec : records) {
        if (rec.rpId != rpId) continue;
        if (!allowList.empty()) {
            bool inAllow = false;
            for (const auto& allowedId : allowList) {
                if (bytesEqual(rec.credentialId, allowedId)) {
                    inAllow = true;
                    break;
                }
            }
            if (!inAllow) continue;
        }
        matches.push_back(&rec);
    }
    return matches;
}

}  // namespace pvwebauthn
