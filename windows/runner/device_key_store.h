// DeviceKeyStore: DPAPI-backed persistence for the device-protected VaultKey on
// Windows; compile-only no-op stubs on other platforms.
//
// Header-only inline (mirrors auto_type/autofill_bridge_parser.h) so the
// protect / unprotect / memory-zeroing logic can be exercised by the offline
// stub-check unit tests against the mock DPAPI surface.
//
// Security model:
//   * The VaultKey handed over by Dart is already a wrapped/base64 value; this
//     layer protects its UTF-8 bytes directly with DPAPI (no extra base64
//     decode step). DPAPI binds the blob to the current Windows user account;
//     it cannot be decrypted under a different user or machine.
//   * The persisted blob lives under the roaming app-data directory:
//     `%APPDATA%\PineVault\vault_key.dpapi`. The file inherits the current
//     user's default ACL; only the interactive user and LocalSystem can read
//     it (same ACL posture as the pipe ACL described in pipe_ipc/README.md).
//   * Every intermediate plaintext / ciphertext buffer is wiped with
//     SecureZeroMemory before free; decrypted plaintext is returned as a
//     std::string and copied out of the DPAPI output buffer immediately.
//   * All failures are closed: missing file, malformed blob, DPAPI refusal, or
//     IO error return an empty / false result. They never throw and never
//     fabricate a success.

#ifndef PINEVAULT_DEVICE_KEY_STORE_H_
#define PINEVAULT_DEVICE_KEY_STORE_H_

#include <cstdint>
#include <string>
#include <vector>

#if defined(_WIN32)
#include <windows.h>
#include <dpapi.h>
#include <shlobj.h>
#endif

namespace pinevault {
namespace device_key_store {

#if defined(_WIN32)

namespace device_key_store_detail {

// Wipe a vector's backing bytes before it is destroyed or overwritten.
inline void WipeVector(std::vector<uint8_t>& buf) {
  if (!buf.empty()) {
    SecureZeroMemory(buf.data(), buf.size());
  }
}

}  // namespace device_key_store_detail

// Resolves `%APPDATA%\PineVault\vault_key.dpapi`. Returns an empty wstring
// when the app-data path cannot be resolved.
inline std::wstring ResolveKeyFilePath() {
  wchar_t appData[MAX_PATH] = {0};
  if (SHGetFolderPathW(nullptr, CSIDL_APPDATA, nullptr, 0, appData) != 0) {
    return L"";
  }
  std::wstring path = appData;
  path += L"\\PineVault\\vault_key.dpapi";
  return path;
}

// Protect the UTF-8 bytes of |plaintext| with DPAPI into |outBlob|. An empty
// plaintext is rejected (false). Internal temporary buffers are wiped.
inline bool ProtectBlob(const std::string& plaintext,
                       std::vector<uint8_t>& outBlob) {
  outBlob.clear();
  if (plaintext.empty()) {
    return false;
  }

  DATA_BLOB in;
  in.pbData = reinterpret_cast<BYTE*>(const_cast<char*>(plaintext.data()));
  in.cbData = static_cast<DWORD>(plaintext.size());

  DATA_BLOB out;
  out.pbData = nullptr;
  out.cbData = 0;

  // No optional entropy, no description, no prompt UI (CRYPTPROTECT_UI_FORBIDDEN).
  if (!CryptProtectData(&in, nullptr, nullptr, nullptr, nullptr,
                        CRYPTPROTECT_UI_FORBIDDEN, &out)) {
    return false;
  }
  if (out.pbData == nullptr || out.cbData == 0) {
    if (out.pbData != nullptr) LocalFree(out.pbData);
    return false;
  }

  outBlob.assign(out.pbData, out.pbData + out.cbData);
  SecureZeroMemory(out.pbData, out.cbData);
  LocalFree(out.pbData);
  return true;
}

// Reverse of ProtectBlob: decrypt |blob| into |plaintext|. Fails closed on
// empty / malformed input; internal temporary buffers are wiped.
inline bool UnprotectBlob(const std::vector<uint8_t>& blob,
                         std::string& plaintext) {
  plaintext.clear();
  if (blob.empty()) {
    return false;
  }

  DATA_BLOB in;
  in.pbData = reinterpret_cast<BYTE*>(const_cast<uint8_t*>(blob.data()));
  in.cbData = static_cast<DWORD>(blob.size());

  DATA_BLOB out;
  out.pbData = nullptr;
  out.cbData = 0;
  if (!CryptUnprotectData(&in, nullptr, nullptr, nullptr, nullptr,
                          CRYPTPROTECT_UI_FORBIDDEN, &out)) {
    return false;
  }
  if (out.pbData == nullptr || out.cbData == 0) {
    if (out.pbData != nullptr) LocalFree(out.pbData);
    return false;
  }

  plaintext.assign(reinterpret_cast<const char*>(out.pbData), out.cbData);
  SecureZeroMemory(out.pbData, out.cbData);
  LocalFree(out.pbData);
  return true;
}

// Persist |plaintext| to the DPAPI blob file (overwrite, CreateFileW). The
// parent directory is created if missing. Returns false on any DPAPI / IO
// failure; never throws.
inline bool Save(const std::string& plaintext) {
  std::vector<uint8_t> blob;
  if (!ProtectBlob(plaintext, blob)) {
    return false;
  }

  const std::wstring path = ResolveKeyFilePath();
  if (path.empty()) {
    device_key_store_detail::WipeVector(blob);
    return false;
  }

  // Ensure the parent directory exists; ignore ERROR_ALREADY_EXISTS.
  const size_t sep = path.find_last_of(L'\\');
  if (sep != std::wstring::npos) {
    CreateDirectoryW(path.substr(0, sep).c_str(), nullptr);
  }

  HANDLE handle = CreateFileW(path.c_str(), GENERIC_WRITE, 0, nullptr,
                              CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, nullptr);
  if (handle == INVALID_HANDLE_VALUE) {
    device_key_store_detail::WipeVector(blob);
    return false;
  }

  DWORD written = 0;
  const BOOL ok =
      WriteFile(handle, blob.data(), static_cast<DWORD>(blob.size()), &written,
                nullptr);
  const bool complete = ok != FALSE && written == blob.size();
  CloseHandle(handle);

  device_key_store_detail::WipeVector(blob);
  return complete;
}

// Read and decrypt the persisted blob file. Returns an empty string when the
// file is missing, unreadable, or fails to decrypt (safe default; never a
// forged success).
inline std::string Load() {
  const std::wstring path = ResolveKeyFilePath();
  if (path.empty()) {
    return "";
  }

  HANDLE handle = CreateFileW(path.c_str(), GENERIC_READ, FILE_SHARE_READ,
                              nullptr, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL,
                              nullptr);
  if (handle == INVALID_HANDLE_VALUE) {
    return "";
  }

  std::vector<uint8_t> blob;
  uint8_t buf[4096];
  while (true) {
    DWORD bytesRead = 0;
    const BOOL ok = ReadFile(handle, buf, sizeof(buf), &bytesRead, nullptr);
    if (ok == FALSE || bytesRead == 0) {
      break;
    }
    blob.insert(blob.end(), buf, buf + bytesRead);
  }
  CloseHandle(handle);

  std::string plaintext;
  if (!UnprotectBlob(blob, plaintext)) {
    device_key_store_detail::WipeVector(blob);
    return "";
  }
  device_key_store_detail::WipeVector(blob);
  return plaintext;
}

// Delete the persisted blob file; best-effort, no failure surfaced.
inline void Clear() {
  const std::wstring path = ResolveKeyFilePath();
  if (path.empty()) {
    return;
  }
  DeleteFileW(path.c_str());
}

#else  // !_WIN32 — stub declarations, no persistent storage.

inline std::wstring ResolveKeyFilePath() { return L""; }
inline bool ProtectBlob(const std::string&, std::vector<uint8_t>&) {
  return false;
}
inline bool UnprotectBlob(const std::vector<uint8_t>&, std::string&) {
  return false;
}
inline bool Save(const std::string&) { return false; }
inline std::string Load() { return ""; }
inline void Clear() {}

#endif  // _WIN32

}  // namespace device_key_store
}  // namespace pinevault

#endif  // PINEVAULT_DEVICE_KEY_STORE_H_
