// Minimal mock of the shell folder API used by device_key_store.h. Include
// <windows.h> first.

#ifndef PINEVAULT_STUB_SHLOBJ_H_
#define PINEVAULT_STUB_SHLOBJ_H_

// Roaming user profile (`%APPDATA%`).
#define CSIDL_APPDATA 0x001a

#ifdef __cplusplus
extern "C" {
#endif

// Returns 0 on success, a Win32 error code otherwise (real SDK: S_OK /
// HRESULT-style). The stub returns a nonzero failure code.
int SHGetFolderPathW(HWND hwndOwner, int nFolder, HANDLE hToken, DWORD dwFlags,
                     LPWSTR pszPath);

#ifdef __cplusplus
}
#endif

#endif  // PINEVAULT_STUB_SHLOBJ_H_
