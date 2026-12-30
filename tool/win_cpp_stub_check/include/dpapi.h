// Minimal mock of the DPAPI CryptoAPI surface used by device_key_store.h.
//
// Mirrors the real <dpapi.h> signatures closely enough for type checking;
// linkable reversible-XOR stubs live in stubs/mock_win32.cpp. Include
// <windows.h> first (as the real SDK headers do).

#ifndef PINEVAULT_STUB_DPAPI_H_
#define PINEVAULT_STUB_DPAPI_H_

#ifdef __cplusplus
extern "C" {
#endif

typedef struct _CRYPTOAPI_BLOB {
  DWORD cbData;
  BYTE* pbData;
} DATA_BLOB;

// Do not display any UI when protecting / unprotecting.
#define CRYPTPROTECT_UI_FORBIDDEN 0x1

BOOL CryptProtectData(DATA_BLOB* pDataIn, LPCWSTR pszDataDescription,
                      DATA_BLOB* pOptionalEntropy, LPVOID pvReserved,
                      LPVOID pPromptStruct, DWORD dwFlags, DATA_BLOB* pDataOut);

BOOL CryptUnprotectData(DATA_BLOB* pDataIn, LPWSTR* ppszDataDescription,
                        DATA_BLOB* pOptionalEntropy, LPVOID pvReserved,
                        LPVOID pPromptStruct, DWORD dwFlags, DATA_BLOB* pDataOut);

#ifdef __cplusplus
}
#endif

#endif  // PINEVAULT_STUB_DPAPI_H_
