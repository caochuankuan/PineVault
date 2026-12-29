/*
 * PineVault shared core — public C ABI.
 *
 * This header is kept in lock-step with the Rust exports in `src/ffi.rs`.
 * All functions that return `char*` hand back a NUL-terminated UTF-8 JSON
 * string allocated by the Rust side; the caller must release it with
 * `pv_free_string`. A response always has the shape:
 *
 *   {"ok": true,  ...domain fields...}
 *   {"ok": false, "error": "human-readable reason"}
 *
 * `handle` is an opaque, non-NUL token (UTF-8 string) identifying an unlocked
 * vault held in the Rust registry. Release it with `pv_close_handle`.
 *
 * Pointer / string contract for every `const char*` argument below:
 *   - The argument may be NULL only where explicitly documented (e.g.
 *     `query_utf8`, `request_json`); passing NULL elsewhere is a bad request
 *     reported through the JSON envelope, not a crash.
 *   - Every non-NULL `const char*` must point to a NUL-terminated byte buffer
 *     that is valid for the duration of the call and holds valid UTF-8. The
 *     callee reads up to the first NUL; a buffer without a terminating NUL is
 *     out of caller contract (out-of-bounds read is not detectable here).
 *   - `bytes` / `len`: when `len > 0`, `bytes` must be a non-NULL, correctly
 *     aligned pointer to `len` readable bytes. `len == 0` with NULL bytes is
 *     accepted as an empty buffer.
 *
 * Thread safety: the registry behind `handle` is internally synchronized.
 * The same handle may be used from multiple threads concurrently; closing a
 * handle races safely against reads (reads after close return an
 * `unknown handle` error envelope). Closing the same handle twice, or closing
 * an unknown handle, is an idempotent no-op.
 */

#ifndef PINEVAULT_CORE_H
#define PINEVAULT_CORE_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/*
 * Unlock a vault envelope (.pvlt file bytes) with a master password.
 *
 * bytes / len : raw bytes of the JSON envelope file (must not be NULL when len > 0).
 * password    : UTF-8 master password.
 *
 * On success the response contains `"handle"` and `"vaultId"`.
 */
char* pv_vault_unlock(const uint8_t* bytes,
                      size_t len,
                      const char* password_utf8);

/*
 * Unlock a vault envelope directly with the raw 32-byte vault key, provided as
 * standard base64. No password KDF is performed.
 */
char* pv_vault_unlock_with_key(const uint8_t* bytes,
                               size_t len,
                               const char* vault_key_b64);

/*
 * List entries stored in an unlocked vault. `query_utf8` may be NULL; an empty
 * or NULL query returns all entries. The response field is `"entries"`.
 */
char* pv_vault_list_entries(const char* handle,
                            const char* query_utf8);

/*
 * Fetch a single entry by its stable id. The response field is `"item"`, or the
 * response reports `ok:false` when no entry matches.
 */
char* pv_vault_get_item(const char* handle,
                        const char* id_utf8);

/*
 * Produce a passkey assertion for the entry matching `credential_id_utf8`.
 *
 * client_data_hash_b64 : standard base64 of the client data hash (SHA-256).
 * origin_utf8          : relying-party origin, e.g. "https://example.com".
 */
char* pv_vault_passkey_assertion(const char* handle,
                                 const char* credential_id_utf8,
                                 const char* client_data_hash_b64,
                                 const char* origin_utf8);

/*
 * Run an in-process self-test of the crypto core. `request_json` may be NULL
 * or an empty string to run the built-in round-trip vector. Request fields are
 * documented in `src/CONTRACT.md`; the response confirms the tested primitives.
 */
char* pv_crypto_self_test(const char* request_json);

/*
 * Release a string previously returned by any `pv_*` function.
 * A NULL pointer is accepted and ignored. The pointer must be one that the
 * Rust side handed back; releasing a non-Rust pointer, or releasing the same
 * pointer twice, is undefined behavior and is not guarded against.
 */
void pv_free_string(char* ptr);

/*
 * Close an unlocked vault handle: remove it from the registry and drop the
 * held key and vault JSON. A NULL or unknown handle is ignored.
 */
void pv_close_handle(const char* handle);

#ifdef __cplusplus
}
#endif

#endif /* PINEVAULT_CORE_H */
