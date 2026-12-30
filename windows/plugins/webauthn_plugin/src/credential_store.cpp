/*
 * PineVault WebAuthn plugin — credential metadata cache implementation.
 * See credential_store.h for references.
 */
#include "credential_store.h"

namespace pvwebauthn {

bool CredentialStore::upsert(const MetadataRecord& record) {
    std::lock_guard<std::mutex> lock(mutex_);
    for (auto& existing : records_) {
        if (bytesEqual(existing.credentialId, record.credentialId)) {
            if (existing.userId == record.userId && existing.rpId == record.rpId &&
                existing.rpName == record.rpName && existing.userName == record.userName &&
                existing.displayName == record.displayName &&
                existing.hostKeyHandle == record.hostKeyHandle) {
                return false;  // identical, no change
            }
            existing = record;
            return true;
        }
    }
    records_.push_back(record);
    return true;
}

size_t CredentialStore::upsertAll(const std::vector<MetadataRecord>& records) {
    size_t changed = 0;
    for (const auto& rec : records) {
        if (upsert(rec)) ++changed;
    }
    return changed;
}

bool CredentialStore::remove(const std::vector<uint8_t>& credentialId) {
    std::lock_guard<std::mutex> lock(mutex_);
    for (size_t i = 0; i < records_.size(); ++i) {
        if (bytesEqual(records_[i].credentialId, credentialId)) {
            records_.erase(records_.begin() + static_cast<std::ptrdiff_t>(i));
            return true;
        }
    }
    return false;
}

void CredentialStore::clear() {
    std::lock_guard<std::mutex> lock(mutex_);
    records_.clear();
}

size_t CredentialStore::count() const {
    std::lock_guard<std::mutex> lock(mutex_);
    return records_.size();
}

std::vector<MetadataRecord> CredentialStore::all() const {
    std::lock_guard<std::mutex> lock(mutex_);
    return records_;
}

std::vector<MetadataRecord> CredentialStore::filterByRpId(
    const std::string& rpId,
    const std::vector<std::vector<uint8_t>>& allowList) const {
    std::lock_guard<std::mutex> lock(mutex_);
    const auto matches = matchCredentials(records_, rpId, allowList);
    std::vector<MetadataRecord> out;
    out.reserve(matches.size());
    for (const auto* p : matches) out.push_back(*p);
    return out;
}

const MetadataRecord* CredentialStore::find(
    const std::vector<uint8_t>& credentialId) const {
    std::lock_guard<std::mutex> lock(mutex_);
    for (const auto& rec : records_) {
        if (bytesEqual(rec.credentialId, credentialId)) return &rec;
    }
    return nullptr;
}

void CredentialStore::setLocked(bool locked) {
    std::lock_guard<std::mutex> lock(mutex_);
    locked_ = locked;
}

bool CredentialStore::isLocked() const {
    std::lock_guard<std::mutex> lock(mutex_);
    return locked_;
}

}  // namespace pvwebauthn
