/*
 * PineVault WebAuthn plugin — self-contained SHA-256.
 *
 * Pure C++17, standard library only. Used for:
 *   - rpIdHash (SHA-256 of the RP id) in authenticator data,
 *   - clientDataHash (SHA-256 of the clientDataJSON),
 *   - cross-platform unit testing where BCrypt is unavailable (macOS/Linux).
 *
 * On Windows the production path may instead use BCrypt (BCRYPT_SHA256_ALG_HANDLE);
 * this implementation is kept as a portable reference and test oracle.
 *
 * FIPS 180-4: https://doi.org/10.6028/NIST.FIPS.180-4
 */
#ifndef PINEVAULT_WEBAUTHN_SHA256_PURE_H_
#define PINEVAULT_WEBAUTHN_SHA256_PURE_H_

#include <cstddef>
#include <cstdint>
#include <vector>

namespace pvwebauthn {

/// Compute SHA-256 of `data[0..len)`, writing the 32-byte digest to `out`.
/// `out` must hold at least 32 bytes.
void sha256(const uint8_t* data, size_t len, uint8_t out[32]);

/// Convenience overload returning the digest as a 32-byte vector.
std::vector<uint8_t> sha256(const std::vector<uint8_t>& data);

}  // namespace pvwebauthn

#endif  // PINEVAULT_WEBAUTHN_SHA256_PURE_H_
