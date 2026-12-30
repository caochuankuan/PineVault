/*
 * PineVault WebAuthn plugin — WebAuthn neutral pure-logic core.
 *
 * Cross-platform C++17, standard library only. Contains no Windows headers and
 * no SDK types so the same code compiles and is unit-tested on macOS/Linux.
 *
 * Covered here:
 *   - clientDataJSON construction (type / challenge / origin / crossOrigin) and
 *     its SHA-256 clientDataHash,
 *   - authenticatorData byte layout (rpIdHash, flags, signCount, attested
 *     credential data),
 *   - neutral credential metadata record + RP-id / allow-list matching.
 *
 * References:
 *   - W3C WebAuthn Level 3: https://www.w3.org/TR/webauthn-3/
 *       §6.1  Authenticator data: https://www.w3.org/TR/webauthn-3/#sctn-authenticator-data
 *       §5.1  ClientDataJSON:     https://www.w3.org/TR/webauthn-3/#dictdef-collectedclientdata
 *       §7.1  Public key credential: https://www.w3.org/TR/webauthn-3/#sctn-public-key-easy
 *   - CTAP 2.1: https://fidoalliance.org/specs/fido-v2.1-ps-20221005/fido-client-to-authenticator-protocol-v2.1-ps-20221005.html
 */
#ifndef PINEVAULT_WEBAUTHN_CORE_H_
#define PINEVAULT_WEBAUTHN_CORE_H_

#include <cstdint>
#include <string>
#include <vector>

namespace pvwebauthn {

/// Neutral credential metadata record. Mirrors the fields of the Windows
/// SDK `WEBAUTHN_PLUGIN_CREDENTIAL_DETAILS` (see credential store bridge), but
/// carries no Windows types. `hostKeyHandle` is an opaque reference to the
/// encrypted vault key held by the unlocked PineVault app; the plugin never
/// holds the plaintext private key.
struct MetadataRecord {
    std::vector<uint8_t> credentialId;
    std::vector<uint8_t> userId;
    std::string rpId;
    std::string rpName;
    std::string userName;
    std::string displayName;
    /// Opaque handle (UTF-8) to the encrypted key material in the host vault.
    /// Empty when the private key lives in a platform/TPM/Ncrypt key store
    /// referenced by name instead.
    std::string hostKeyHandle;
};

/// Type of the ceremony, mapped to the `type` field of clientDataJSON.
enum class ClientDataType {
    Create,  // "webauthn.create"
    Get,     // "webauthn.get"
};

/// Collected client data, serialized to the clientDataJSON bytes hashed by the
/// authenticator.
struct ClientData {
    ClientDataType type = ClientDataType::Get;
    std::vector<uint8_t> challenge;  // raw challenge bytes
    std::string origin;               // e.g. "https://example.com"
    bool crossOrigin = false;

    /// Serialize to the clientDataJSON UTF-8 bytes (challenge as base64url).
    std::vector<uint8_t> toJson() const;

    /// clientDataHash = SHA-256(clientDataJSON bytes).
    std::vector<uint8_t> clientDataHash() const;
};

// ---- Authenticator data flags (W3C §6.1, bit positions) ---------------------
constexpr uint8_t kFlagUP = 0x01;  // user present
constexpr uint8_t kFlagUV = 0x04; // user verified
constexpr uint8_t kFlagBE = 0x08; // backup eligible
constexpr uint8_t kFlagBS = 0x10; // backup state
constexpr uint8_t kFlagAT = 0x40;  // attested credential data included
constexpr uint8_t kFlagED = 0x80; // extension data included

/// Attested credential data appended after signCount when the AT flag is set.
struct AttestedCredentialData {
    std::vector<uint8_t> aaguid;          // exactly 16 bytes
    std::vector<uint8_t> credentialId;
    std::vector<uint8_t> cosePublicKey;   // COSE_Key CBOR
};

/// Build authenticatorData for a getAssertion ceremony (no attested credential
/// data). Layout: rpIdHash(32) || flags(1) || signCount(4, BE).
std::vector<uint8_t> buildAuthenticatorDataGetAssertion(
    const std::string& rpId, bool userPresent, bool userVerified,
    bool backupEligible, bool backupState, uint32_t signCount);

/// Build authenticatorData for a makeCredential ceremony (AT flag set, attested
/// credential data appended).
std::vector<uint8_t> buildAuthenticatorDataMakeCredential(
    const std::string& rpId, bool userPresent, bool userVerified,
    bool backupEligible, bool backupState, uint32_t signCount,
    const AttestedCredentialData& attested);

/// SHA-256 of the RP id (the rpIdHash used in authenticator data).
std::vector<uint8_t> hashRpId(const std::string& rpId);

/// Select records matching `rpId`. If `allowList` is non-empty, only records
/// whose credentialId appears in the allow list are returned. Order follows
/// the input record order.
std::vector<const MetadataRecord*> matchCredentials(
    const std::vector<MetadataRecord>& records, const std::string& rpId,
    const std::vector<std::vector<uint8_t>>& allowList);

/// Compare two byte vectors for equality (constant-time-ish not required here;
/// plain equality is sufficient for metadata matching).
bool bytesEqual(const std::vector<uint8_t>& a, const std::vector<uint8_t>& b);

}  // namespace pvwebauthn

#endif  // PINEVAULT_WEBAUTHN_CORE_H_
