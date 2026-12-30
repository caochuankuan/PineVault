// Linkable stub implementations for the mocked Win32 surface. These are only
// used when a check build actually links the _WIN32 branch; syntax-only checks
// (-fsyntax-only) do not need them. Bodies return zero/null/FALSE and perform
// no OS interaction.

#include <windows.h>
#include <dpapi.h>

#include <cstring>
#include <cwchar>

extern "C" {

int WideCharToMultiByte(UINT, DWORD, LPCWSTR, int, LPSTR, int, LPCSTR,
                        BOOL*) {
  return 0;
}

int MultiByteToWideChar(UINT, DWORD, LPCSTR, int, LPWSTR, int) { return 0; }

UINT SendInput(UINT, INPUT*, int) { return 0; }

LONG_PTR GetWindowLongPtrW(HWND, int) { return 0; }
LRESULT DefWindowProcW(HWND, UINT, WPARAM, LPARAM) { return 0; }
DWORD GetCurrentThreadId() { return 0; }
HMODULE GetModuleHandleW(LPCWSTR) { return nullptr; }
ATOM RegisterClassExW(const WNDCLASSEXW*) { return 0; }
HWND CreateWindowExW(DWORD, LPCWSTR, LPCWSTR, DWORD, int, int, int, int, HWND,
                     HMENU, HINSTANCE, LPVOID) {
  return nullptr;
}
LONG_PTR SetWindowLongPtrW(HWND, int, LONG_PTR) { return 0; }
BOOL RegisterHotKey(HWND, int, UINT, UINT) { return FALSE; }
DWORD GetLastError() { return 0; }
BOOL DestroyWindow(HWND) { return FALSE; }
BOOL GetMessage(LPMSG, HWND, UINT, UINT) { return FALSE; }
BOOL TranslateMessage(const MSG*) { return FALSE; }
LRESULT DispatchMessage(LPMSG) { return 0; }
BOOL UnregisterHotKey(HWND, int) { return FALSE; }
BOOL PostThreadMessageW(DWORD, UINT, WPARAM, LPARAM) { return FALSE; }

HWND GetForegroundWindow() { return nullptr; }
int GetWindowTextW(HWND, LPWSTR, int) { return 0; }
DWORD GetWindowThreadProcessId(HWND, DWORD* pid) {
  if (pid) *pid = 0;
  return 0;
}
HANDLE OpenProcess(DWORD, BOOL, DWORD) { return nullptr; }
BOOL QueryFullProcessImageNameW(HANDLE, DWORD, LPWSTR, DWORD*) { return FALSE; }
BOOL CloseHandle(HANDLE) { return TRUE; }
DWORD GetModuleFileNameW(HMODULE, LPWSTR, int) { return 0; }
int _wcsicmp(LPCWSTR a, LPCWSTR b) { return std::wcscmp(a, b); }
wchar_t* _wgetenv(const wchar_t*) { return nullptr; }
void Sleep(DWORD) {}

BOOL OpenClipboard(HWND) { return FALSE; }
HANDLE GetClipboardData(UINT) { return nullptr; }
LPVOID GlobalLock(HANDLE) { return nullptr; }
BOOL GlobalUnlock(HANDLE) { return FALSE; }
BOOL EmptyClipboard() { return FALSE; }
BOOL CloseClipboard() { return FALSE; }

HANDLE GetCurrentProcess() { return nullptr; }
BOOL OpenProcessToken(HANDLE, DWORD, HANDLE*) { return FALSE; }
BOOL GetTokenInformation(HANDLE, TOKEN_INFORMATION_CLASS, LPVOID, DWORD,
                         DWORD*) {
  return FALSE;
}
DWORD GetLengthSid(PSID) { return 0; }
LPVOID LocalAlloc(UINT, SIZE_T) { return nullptr; }
BOOL CopySid(DWORD, PSID, PSID) { return FALSE; }
BOOL ConvertSidToStringSidW(PSID, LPWSTR*) { return FALSE; }
BOOL ConvertStringSecurityDescriptorToSecurityDescriptorW(LPCWSTR, BOOL,
                                                          PSECURITY_DESCRIPTOR*) {
  return FALSE;
}
HLOCAL LocalFree(LPVOID) { return nullptr; }

HANDLE CreateNamedPipeW(LPCWSTR, DWORD, DWORD, DWORD, DWORD, DWORD, DWORD,
                        LPSECURITY_ATTRIBUTES) {
  return INVALID_HANDLE_VALUE;
}
HANDLE CreateEventW(LPSECURITY_ATTRIBUTES, BOOL, BOOL, LPCWSTR) {
  return nullptr;
}
BOOL ConnectNamedPipe(HANDLE, LPOVERLAPPED) { return FALSE; }
DWORD WaitForSingleObject(HANDLE, DWORD) { return WAIT_OBJECT_0; }
BOOL GetOverlappedResult(HANDLE, LPOVERLAPPED, DWORD*, BOOL) { return FALSE; }
BOOL CancelIoEx(HANDLE, LPOVERLAPPED) { return FALSE; }
BOOL ReadFile(HANDLE, LPVOID, DWORD, DWORD*, LPOVERLAPPED) { return FALSE; }
BOOL WriteFile(HANDLE, LPCVOID, DWORD, DWORD*, LPOVERLAPPED) { return FALSE; }
BOOL SetEvent(HANDLE) { return FALSE; }

// File system (DPAPI blob persistence) — no real FS interaction in the stub.
HANDLE CreateFileW(LPCWSTR, DWORD, DWORD, LPSECURITY_ATTRIBUTES, DWORD, DWORD,
                  HANDLE) {
  return INVALID_HANDLE_VALUE;
}
BOOL DeleteFileW(LPCWSTR) { return FALSE; }
BOOL CreateDirectoryW(LPCWSTR, LPSECURITY_ATTRIBUTES) { return FALSE; }

int SHGetFolderPathW(HWND, int, HANDLE, DWORD, LPWSTR) {
  return 1;  // nonzero = failure; ResolveKeyFilePath falls back to empty.
}

// --- DPAPI stubs: reversible single-byte XOR so ProtectBlob/UnprotectBlob
// round-trip under the offline test. This is NOT real DPAPI; real encryption
// only happens on Windows against the OS DPAPI service.
constexpr BYTE kStubDpapiXorKey = 0x5A;

BOOL CryptProtectData(DATA_BLOB* pDataIn, LPCWSTR, DATA_BLOB*, LPVOID, LPVOID,
                     DWORD, DATA_BLOB* pDataOut) {
  pDataOut->pbData = nullptr;
  pDataOut->cbData = 0;
  if (pDataIn == nullptr || pDataIn->pbData == nullptr || pDataIn->cbData == 0) {
    return FALSE;
  }
  BYTE* buf = new BYTE[pDataIn->cbData];
  for (DWORD i = 0; i < pDataIn->cbData; ++i) {
    buf[i] = pDataIn->pbData[i] ^ kStubDpapiXorKey;
  }
  pDataOut->pbData = buf;
  pDataOut->cbData = pDataIn->cbData;
  return TRUE;
}

BOOL CryptUnprotectData(DATA_BLOB* pDataIn, LPWSTR*, DATA_BLOB*, LPVOID, LPVOID,
                        DWORD, DATA_BLOB* pDataOut) {
  pDataOut->pbData = nullptr;
  pDataOut->cbData = 0;
  if (pDataIn == nullptr || pDataIn->pbData == nullptr || pDataIn->cbData == 0) {
    return FALSE;
  }
  BYTE* buf = new BYTE[pDataIn->cbData];
  for (DWORD i = 0; i < pDataIn->cbData; ++i) {
    buf[i] = pDataIn->pbData[i] ^ kStubDpapiXorKey;
  }
  pDataOut->pbData = buf;
  pDataOut->cbData = pDataIn->cbData;
  return TRUE;
}

}  // extern "C"
