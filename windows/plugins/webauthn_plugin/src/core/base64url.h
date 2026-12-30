/*
 * PineVault WebAuthn plugin — base64url (no padding) codec.
 *
 * Pure C++17, standard library only. Cross-platform: compiles on Windows and
 * on macOS/Linux for host-side testing.
 *
 * Reference: WebAuthn / CTAP use base64url encoding per RFC 4648 §5 (URL-safe
 * alphabet) without trailing '=' padding:
 *   - RFC 4648 §5: https://datatracker.ietf.org/doc/html/rfc4648#section-5
 *   - W3C WebAuthn: https://www.w3.org/TR/webauthn-3/#sctn-base64url
 */
#ifndef PINEVAULT_WEBAUTHN_BASE64URL_H_
#define PINEVAULT_WEBAUTHN_BASE64URL_H_

#include <cstddef>
#include <cstdint>
#include <string>
#include <vector>

namespace pvwebauthn {

/// Encode raw bytes to unpadded base64url (alphabet `A-Z a-z 0-9 - _`).
std::string base64urlEncode(const std::vector<uint8_t>& data);
std::string base64urlEncode(const uint8_t* data, size_t len);

/// Decode an unpadded base64url string. Tolerates optional '=' padding and
/// standard `+` `/` characters (treated as their URL-safe equivalents) so
/// inputs produced by other encoders are accepted. Returns false on invalid
/// alphabet characters or a malformed length.
bool base64urlDecode(const std::string& input, std::vector<uint8_t>& out);

}  // namespace pvwebauthn

#endif  // PINEVAULT_WEBAUTHN_BASE64URL_H_
