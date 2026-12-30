// Minimal mock of the Win32 API surface used by the PineVault Windows runner.
//
// This header exists ONLY for offline strict syntax/type checking on macOS /
// Linux (there is no MSVC or Windows SDK on this host). It is intentionally
// placed under tool/win_cpp_stub_check/include and is never installed onto a
// system include path; check builds add it explicitly with -I.
//
// Only the types, constants and functions referenced by auto_type/, pipe_ipc/
// and flutter_window.cpp are declared. Signatures mirror the real Win32 ABI
// closely enough to expose type mismatches, missing includes and constant
// typos, but behavior is intentionally absent (linkable stubs live in
// stubs/mock_win32.cpp).

#ifndef PINEVAULT_STUB_WINDOWS_H_
#define PINEVAULT_STUB_WINDOWS_H_

#include <cstddef>
#include <cstdint>
#include <cstring>

#ifdef __cplusplus
extern "C" {
#endif

// --- Primitive handle / integer types --------------------------------------

typedef void* HANDLE;
typedef HANDLE HWND;
typedef HANDLE HMODULE;
typedef HANDLE HINSTANCE;
typedef HANDLE HMENU;
typedef HANDLE HKEY;
typedef HANDLE HLOCAL;

typedef unsigned long DWORD;
typedef unsigned char BYTE;
typedef unsigned int UINT;
typedef unsigned short WORD;
typedef long LONG;
typedef long long LONG_PTR;
typedef uintptr_t ULONG_PTR;
typedef uintptr_t UINT_PTR;

typedef UINT_PTR WPARAM;
typedef LONG_PTR LPARAM;
typedef LONG_PTR LRESULT;

typedef int BOOL;

typedef wchar_t WCHAR;
typedef WCHAR* LPWSTR;
typedef const WCHAR* LPCWSTR;
typedef char* LPSTR;
typedef const char* LPCSTR;
typedef void* LPVOID;
typedef const void* LPCVOID;
typedef size_t SIZE_T;

typedef LONG_PTR ATOM;

#define TRUE 1
#define FALSE 0
#define MAX_PATH 260

#define INVALID_HANDLE_VALUE ((HANDLE)(intptr_t)-1)

// CALLBACK / APIENTRY are __stdcall on x86 Windows; irrelevant on this host.
#define CALLBACK
#define APIENTRY

// --- Keyboard / input -------------------------------------------------------

#define INPUT_KEYBOARD 1

#define KEYEVENTF_EXTENDEDKEY 0x0001
#define KEYEVENTF_KEYUP 0x0002
#define KEYEVENTF_UNICODE 0x0004
#define KEYEVENTF_SCANCODE 0x0008

#define VK_TAB 0x09
#define VK_RETURN 0x0D
#define VK_SPACE 0x20
#define VK_BACK 0x08
#define VK_ESCAPE 0x1B

typedef struct _KEYBDINPUT {
  WORD wVk;
  WORD wScan;
  DWORD dwFlags;
} KEYBDINPUT;

typedef struct _MOUSEINPUT {
  DWORD dummy;
} MOUSEINPUT;

typedef struct _INPUT {
  UINT type;
  union {
    MOUSEINPUT mi;
    KEYBDINPUT ki;
  };
} INPUT;

// --- Messages / windows -----------------------------------------------------

#define GWLP_USERDATA (-21)
#define WM_HOTKEY 0x0312
#define WM_QUIT 0x0012
#define WM_FONTCHANGE 0x001D

#define HWND_MESSAGE ((HWND)(intptr_t)-3)

typedef struct _RECT {
  LONG left;
  LONG top;
  LONG right;
  LONG bottom;
} RECT;

typedef struct _MSG {
  HWND hwnd;
  UINT message;
  WPARAM wParam;
  LPARAM lParam;
} MSG, *LPMSG;

typedef LRESULT(CALLBACK* WNDPROC)(HWND, UINT, WPARAM, LPARAM);

typedef struct _WNDCLASSEXW {
  DWORD cbSize;
  WNDPROC lpfnWndProc;
  HINSTANCE hInstance;
  LPCWSTR lpszClassName;
} WNDCLASSEXW;

// --- Clipboard / process info ----------------------------------------------

#define CP_UTF8 65001
#define CF_UNICODETEXT 13
#define PROCESS_QUERY_LIMITED_INFORMATION 0x1000

// --- Security / tokens / SIDs ----------------------------------------------

#define TOKEN_QUERY 0x0008
#define TokenUser 1

#define LPTR 0x0040

typedef void* PSECURITY_DESCRIPTOR;
typedef void* PSID;

typedef struct _SID_AND_ATTRIBUTES {
  PSID Sid;
  DWORD Attributes;
} SID_AND_ATTRIBUTES;

typedef struct _TOKEN_USER {
  SID_AND_ATTRIBUTES User;
} TOKEN_USER;

typedef int TOKEN_INFORMATION_CLASS;

typedef struct _SECURITY_ATTRIBUTES {
  DWORD nLength;
  LPVOID lpSecurityDescriptor;
  BOOL bInheritHandle;
} SECURITY_ATTRIBUTES, *LPSECURITY_ATTRIBUTES;

// --- Named pipes / overlapped I/O -------------------------------------------

#define PIPE_ACCESS_DUPLEX 0x00000003
#define FILE_FLAG_OVERLAPPED 0x40000000

#define PIPE_TYPE_MESSAGE 0x00000004
#define PIPE_READMODE_MESSAGE 0x00000002
#define PIPE_WAIT 0x00000000
#define PIPE_REJECT_REMOTE_CLIENTS 0x00000008

#define ERROR_IO_PENDING 997
#define ERROR_PIPE_CONNECTED 535
#define WAIT_OBJECT_0 0x00000000

// File access / sharing / disposition flags (CreateFileW).
#define GENERIC_READ 0x80000000
#define GENERIC_WRITE 0x40000000
#define FILE_SHARE_READ 0x00000001
#define CREATE_ALWAYS 2
#define OPEN_EXISTING 3
#define FILE_ATTRIBUTE_NORMAL 0x80
#define ERROR_ALREADY_EXISTS 183

// Securely zero a buffer (real SDK maps to RtlSecureZeroMemory; the optimizer
// must not elide it). The stub memset is sufficient for offline checks.
#ifndef SecureZeroMemory
#define SecureZeroMemory(ptr, size) memset((ptr), 0, (size))
#endif

typedef struct _OVERLAPPED {
  ULONG_PTR Internal;
  ULONG_PTR InternalHigh;
  HANDLE hEvent;
} OVERLAPPED, *LPOVERLAPPED;

// --- Function declarations -------------------------------------------------

// Unicode <-> UTF-8 conversion
int WideCharToMultiByte(UINT codePage, DWORD flags, LPCWSTR wideString,
                       int wideLength, LPSTR multiByteStr, int multiByteLength,
                       LPCSTR defaultChar, BOOL* usedDefaultChar);
int MultiByteToWideChar(UINT codePage, DWORD flags, LPCSTR multiByteStr,
                        int multiByteLength, LPWSTR wideStr, int wideLength);

// Keyboard input
UINT SendInput(UINT nInputs, INPUT* pInputs, int cbSize);

// Window management
LONG_PTR GetWindowLongPtrW(HWND hWnd, int nIndex);
LRESULT DefWindowProcW(HWND hWnd, UINT message, WPARAM wParam, LPARAM lParam);
DWORD GetCurrentThreadId();
HMODULE GetModuleHandleW(LPCWSTR moduleName);
ATOM RegisterClassExW(const WNDCLASSEXW* windowClass);
HWND CreateWindowExW(DWORD exStyle, LPCWSTR className, LPCWSTR windowName,
                     DWORD style, int x, int y, int width, int height,
                     HWND parent, HMENU menu, HINSTANCE instance, LPVOID param);
LONG_PTR SetWindowLongPtrW(HWND hWnd, int nIndex, LONG_PTR newLong);
BOOL RegisterHotKey(HWND hWnd, int id, UINT modifiers, UINT virtualKey);
DWORD GetLastError();
BOOL DestroyWindow(HWND hWnd);
BOOL GetMessage(LPMSG message, HWND hWnd, UINT filterMin, UINT filterMax);
BOOL TranslateMessage(const MSG* message);
LRESULT DispatchMessage(LPMSG message);
BOOL UnregisterHotKey(HWND hWnd, int id);
BOOL PostThreadMessageW(DWORD threadId, UINT message, WPARAM wParam,
                        LPARAM lParam);

// Foreground window / process inspection
HWND GetForegroundWindow();
int GetWindowTextW(HWND hWnd, LPWSTR string, int maxCount);
DWORD GetWindowThreadProcessId(HWND hWnd, DWORD* processId);
HANDLE OpenProcess(DWORD desiredAccess, BOOL inheritHandle, DWORD processId);
BOOL QueryFullProcessImageNameW(HANDLE process, DWORD flags, LPWSTR buffer,
                                DWORD* size);
BOOL CloseHandle(HANDLE object);
DWORD GetModuleFileNameW(HMODULE module, LPWSTR buffer, int size);
int _wcsicmp(LPCWSTR left, LPCWSTR right);
wchar_t* _wgetenv(const wchar_t* name);
void Sleep(DWORD milliseconds);

// Clipboard
BOOL OpenClipboard(HWND hWnd);
HANDLE GetClipboardData(UINT format);
LPVOID GlobalLock(HANDLE mem);
BOOL GlobalUnlock(HANDLE mem);
BOOL EmptyClipboard();
BOOL CloseClipboard();

// Tokens / security descriptors
HANDLE GetCurrentProcess();
BOOL OpenProcessToken(HANDLE process, DWORD desiredAccess, HANDLE* token);
BOOL GetTokenInformation(HANDLE token, TOKEN_INFORMATION_CLASS infoClass,
                         LPVOID info, DWORD infoLength, DWORD* returnLength);
DWORD GetLengthSid(PSID sid);
LPVOID LocalAlloc(UINT flags, SIZE_T bytes);
BOOL CopySid(DWORD destinationLength, PSID destinationSid, PSID sourceSid);
BOOL ConvertSidToStringSidW(PSID sid, LPWSTR* stringSid);
BOOL ConvertStringSecurityDescriptorToSecurityDescriptorW(
    LPCWSTR securityDescriptorString, BOOL isStringSDDL,
    PSECURITY_DESCRIPTOR* securityDescriptor);
HLOCAL LocalFree(LPVOID mem);

// Named pipes / overlapped I/O
HANDLE CreateNamedPipeW(LPCWSTR name, DWORD openMode, DWORD pipeMode,
                        DWORD maxInstances, DWORD outBufferSize,
                        DWORD inBufferSize, DWORD defaultTimeOut,
                        LPSECURITY_ATTRIBUTES securityAttributes);
HANDLE CreateEventW(LPSECURITY_ATTRIBUTES securityAttributes, BOOL manualReset,
                     BOOL initialState, LPCWSTR name);
BOOL ConnectNamedPipe(HANDLE pipe, LPOVERLAPPED overlapped);
DWORD WaitForSingleObject(HANDLE handle, DWORD milliseconds);
BOOL GetOverlappedResult(HANDLE file, LPOVERLAPPED overlapped, DWORD* transferred,
                          BOOL wait);
BOOL CancelIoEx(HANDLE file, LPOVERLAPPED overlapped);
BOOL ReadFile(HANDLE file, LPVOID buffer, DWORD bytesToRead, DWORD* bytesRead,
              LPOVERLAPPED overlapped);
BOOL WriteFile(HANDLE file, LPCVOID buffer, DWORD bytesToWrite,
               DWORD* bytesWritten, LPOVERLAPPED overlapped);
BOOL SetEvent(HANDLE event);

// File system (DPAPI blob persistence)
HANDLE CreateFileW(LPCWSTR fileName, DWORD desiredAccess, DWORD shareMode,
                  LPSECURITY_ATTRIBUTES securityAttributes,
                  DWORD creationDisposition, DWORD flagsAndAttributes,
                  HANDLE templateFile);
BOOL DeleteFileW(LPCWSTR fileName);
BOOL CreateDirectoryW(LPCWSTR path, LPSECURITY_ATTRIBUTES securityAttributes);

#ifdef __cplusplus
}
#endif

#endif  // PINEVAULT_STUB_WINDOWS_H_
