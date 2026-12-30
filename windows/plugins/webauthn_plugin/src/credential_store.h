/*
 * PineVault WebAuthn plugin — in-memory credential metadata cache.
 *
 * Holds only public metadata plus an opaque handle to the encrypted vault key.
 * The plaintext private key never lives in this cache; signing happens in the
 * unlocked host app (Rust PasskeyCrypto) through the crypto bridge.
 *
 * Thread-safe. Cross-platform neutral types; Windows SDK structs are mapped in
 * the export layer.
 *
 * References:
 *   - WEBAUTHN_PLUGIN_CREDENTIAL_DETAILS:
 *     https://learn.microsoft.com/en-us/windows/win32/api/webauthnplugin/ns-webauthnplugin-webauthn_plugin_credential_details
 */
#ifndef PINEVAULT_WEBAUTHN_CREDENTIAL_STORE_H_
#define PINEVAULT_WEBAUTHN_CREDENTIAL_STORE_H_

#include <mutex>
#include <string>
#include <vector>

#include "core/webauthn_core.h"

namespace pvwebauthn {

class CredentialStore {
public:
    CredentialStore() = default;

    /// Insert or update a record, de-duplicated by credentialId.
    /// Returns true if the cache changed.
    bool upsert(const MetadataRecord& record);

    /// Bulk upsert. Returns the number of records added or replaced.
    size_t upsertAll(const std::vector<MetadataRecord>& records);

    /// Remove a single credential by id. Returns true if it was present.
    bool remove(const std::vector<uint8_t>& credentialId);

    /// Remove every cached record.
    void clear();

    /// Number of cached records.
    size_t count() const;

    /// All cached records (copies), in unspecified order.
    std::vector<MetadataRecord> all() const;

    /// Records matching rpId; allow-list applied when non-empty.
    std::vector<MetadataRecord> filterByRpId(
        const std::string& rpId,
        const std::vector<std::vector<uint8_t>>& allowList) const;

    /// Look up a record by credentialId; returns nullptr when absent.
    const MetadataRecord* find(const std::vector<uint8_t>& credentialId) const;

    /// Vault lock state. The OS queries this through IPluginAuthenticator::
    /// GetLockStatus; the host app pushes unlock/lock transitions through the
    /// exported C API.
    void setLocked(bool locked);
    bool isLocked() const;

private:
    mutable std::mutex mutex_;
    std::vector<MetadataRecord> records_;
    bool locked_ = true;
};

}  // namespace pvwebauthn

#endif  // PINEVAULT_WEBAUTHN_CREDENTIAL_STORE_H_
