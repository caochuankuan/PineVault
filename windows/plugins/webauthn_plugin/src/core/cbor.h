/*
 * PineVault WebAuthn plugin — RFC 8949 CBOR subset codec for CTAP2 messages.
 *
 * Pure C++17, standard library only. Cross-platform: compiles on Windows and
 * on macOS/Linux for host-side testing. No third-party CBOR library.
 *
 * Implemented major types:
 *   0  unsigned integer
 *   1  negative integer
 *   2  byte string
 *   3  text string (UTF-8 bytes; length is the byte length)
 *   4  array
 *   5  map (integer keys and text keys both supported)
 *   6  tag (number captured; inner value preserved for COSE / tagged bstr)
 *   7  false / true / null / undefined / simple value (floats rejected)
 *
 * Defensive limits (anti-DoS against a hostile browser/host request):
 *   - maximum nesting depth            : kMaxDepth (32)
 *   - maximum byte/text string length  : kMaxItemBytes (1 MiB)
 *   - maximum array / map element count: kMaxArrayElements / kMaxMapEntries
 *     (4096)
 * Indefinite-length items (info 31) and reserved additional-information values
 * 28/29/30 are rejected; truncated trailing input is rejected.
 *
 * References:
 *   - RFC 8949 CBOR: https://datatracker.ietf.org/doc/html/rfc8949
 *   - CTAP 2.1 authenticatorMakeCredential / GetAssertion maps:
 *     https://fidoalliance.org/specs/fido-v2.1-ps-20221005/fido-client-to-authenticator-protocol-v2.1-ps-20221005.html
 *   - COSE_Key (RFC 9052): https://datatracker.ietf.org/doc/html/rfc9052
 */
#ifndef PINEVAULT_WEBAUTHN_CBOR_H_
#define PINEVAULT_WEBAUTHN_CBOR_H_

#include <cstddef>
#include <cstdint>
#include <memory>
#include <string>
#include <utility>
#include <vector>

namespace pvwebauthn {
namespace cbor {

/// Maximum recursive nesting accepted by the decoder.
constexpr size_t kMaxDepth = 32;
/// Maximum length of a single byte string / text string.
constexpr size_t kMaxItemBytes = 1u << 20;
/// Maximum number of elements in an array.
constexpr size_t kMaxArrayElements = 4096;
/// Maximum number of entries in a map.
constexpr size_t kMaxMapEntries = 4096;

enum class CborType {
    Invalid,
    Uint,
    Nint,      // negative integer; value = -1 - uintValue
    Bool,
    Null,
    Simple,    // other simple value (0..19, 32..255)
    Bytes,
    String,
    Array,
    Map,
    Tag,
};

/// Lightweight CBOR value variant. Maps keep key/value pairs in decoded order;
/// duplicate keys are retained and lookup returns the first match.
struct CborValue {
    CborType type = CborType::Invalid;
    uint64_t uintValue = 0;  // Uint: unsigned value; Nint: negative argument n
    bool boolValue = false;
    std::vector<uint8_t> bytes;
    std::string text;
    std::vector<CborValue> array;
    std::vector<std::pair<CborValue, CborValue>> map;
    uint64_t tagNumber = 0;
    std::unique_ptr<CborValue> tagInner;  // valid when type == Tag

    bool valid() const { return type != CborType::Invalid; }

    /// Signed integer view. For Nint the result is -1 - uintValue.
    int64_t toInt() const;

    /// Map lookup by integer key (keys encoded as Uint or Nint).
    const CborValue* findIntKey(int64_t key) const;
    /// Map lookup by text key (keys encoded as String).
    const CborValue* findStringKey(const std::string& key) const;
    /// Array element access (nullptr when out of range / not an array).
    const CborValue* at(size_t index) const;
    /// Number of array elements / map entries.
    size_t size() const;
};

// ---- Encoder ----------------------------------------------------------------

class CborWriter {
public:
    void writeUint(uint64_t value);
    void writeNint(int64_t value);
    void writeBool(bool value);
    void writeNull();
    void writeSimple(uint8_t simple);
    void writeBytes(const uint8_t* data, size_t len);
    void writeBytes(const std::vector<uint8_t>& data);
    void writeString(const std::string& text);
    void writeArray(size_t count);
    void writeMap(size_t count);
    void writeTag(uint64_t number);
    void writeValue(const CborValue& value);

    const std::vector<uint8_t>& data() const { return out_; }
    std::vector<uint8_t> takeData() { return std::move(out_); }

private:
    void head(uint8_t major, uint64_t argument);
    std::vector<uint8_t> out_;
};

/// Encode a value recursively; returns the CBOR byte stream.
std::vector<uint8_t> encodeCbor(const CborValue& value);

// ---- Decoder ----------------------------------------------------------------

/// Decode one CBOR document. `err` (optional) receives a short reason on
/// failure. Returns false on malformed input, over-limit items, depth overflow,
/// floats, indefinite-length items or trailing bytes.
bool decodeCbor(const uint8_t* data, size_t len, CborValue& out,
                std::string* err = nullptr);
bool decodeCbor(const std::vector<uint8_t>& data, CborValue& out,
                std::string* err = nullptr);

// ---- WebAuthn / CTAP2 request DTOs ------------------------------------------

/// Parsed authenticatorMakeCredential request (plugin request CBOR map).
struct MakeCredentialRequest {
    std::vector<uint8_t> clientDataHash;          // key 1, must be 32 bytes
    std::string rpId;                              // key 2: rp.id
    std::string rpName;                            // key 2: rp.name
    std::vector<uint8_t> userId;                   // key 3: user.id
    std::string userName;                          // key 3: user.name
    std::string userDisplayName;                   // key 3: user.displayName
    bool supportsEs256 = false;                    // key 4: alg -7 present
    std::vector<std::vector<uint8_t>> excludeCredentials;  // key 5 excludeList ids (descriptor "id")
    bool userVerificationRequired = false;         // key 7 options.uv (bool) or key 8 pinUvAuthParam
};

/// Parsed authenticatorGetAssertion request (plugin request CBOR map).
struct GetAssertionRequest {
    std::string rpId;                              // key 1
    std::vector<uint8_t> clientDataHash;          // key 2, must be 32 bytes
    std::vector<std::vector<uint8_t>> allowList;  // key 3 allowList ids (descriptor "id")
    bool userVerificationRequired = false;         // key 5 options.uv (bool) or key 6 pinUvAuthParam
};

/// Parse a decoded makeCredential request map. Missing optional fields are
/// left at their defaults; a missing required field (clientDataHash/rp/user)
/// or a non-32-byte clientDataHash reports an error.
bool parseMakeCredentialRequest(const CborValue& root,
                                MakeCredentialRequest& out,
                                std::string* err = nullptr);

/// Parse a decoded getAssertion request map.
bool parseGetAssertionRequest(const CborValue& root, GetAssertionRequest& out,
                              std::string* err = nullptr);

// ---- WebAuthn / CTAP2 response encoders -------------------------------------

/// COSE_Key EC2 P-256 ES256 public key map:
///   1:2 (kty EC2), 3:-7 (alg ES256), -1:1 (crv P-256),
///   -2: x(32B), -3: y(32B). x/y must each be 32 bytes.
std::vector<uint8_t> encodeCoseEs256PublicKey(const std::vector<uint8_t>& x,
                                             const std::vector<uint8_t>& y);

/// Attested credential data: aaguid(16B) || credentialIdLen(BE16) ||
/// credentialId || COSE public key CBOR.
std::vector<uint8_t> encodeAttestedCredentialData(
    const std::vector<uint8_t>& aaguid,
    const std::vector<uint8_t>& credentialId,
    const std::vector<uint8_t>& cosePublicKey);

/// attestationObject with fmt="none": { "fmt": "none", "attStmt": {},
/// "authData": authenticatorData }.
std::vector<uint8_t> encodeAttestationObjectNone(
    const std::vector<uint8_t>& authenticatorData);

/// GetAssertion response map:
///   1: { 1: "public-key", 2: credentialId }
///   2: authenticatorData
///   3: signature bytes
///   4: { 1: userHandle }
std::vector<uint8_t> encodeGetAssertionResponse(
    const std::vector<uint8_t>& credentialId,
    const std::vector<uint8_t>& authenticatorData,
    const std::vector<uint8_t>& signature,
    const std::vector<uint8_t>& userHandle);

}  // namespace cbor
}  // namespace pvwebauthn

#endif  // PINEVAULT_WEBAUTHN_CBOR_H_
