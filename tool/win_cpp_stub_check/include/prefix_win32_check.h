// Pre-included prefix for offline _WIN32-branch checks on a macOS host.
//
// Defining _WIN32 makes Xcode's libc++ enter its MSVCRT-like C runtime branch
// (__config.h -> _LIBCPP_MSVCRT_LIKE), which expects the classic MSVCRT
// ctype mask macros (_SPACE, _BLANK, ...) that do not exist on macOS. Provide
// the standard values here so the MSVCRT branch compiles. This prefix is only
// ever pulled in by run_checks.sh via -include; it does not ship in the app.

#ifndef PINEVAULT_STUB_PREFIX_WIN32_CHECK_H_
#define PINEVAULT_STUB_PREFIX_WIN32_CHECK_H_

// MSVCRT ctype mask bits (values match the Windows CRT <ctype.h>).
#define _UPPER 0x01
#define _LOWER 0x02
#define _DIGIT 0x04
#define _SPACE 0x08
#define _PUNCT 0x10
#define _CONTROL 0x20
#define _BLANK 0x40
#define _HEX 0x80
#define _ALPHA (_UPPER | _LOWER)

#endif  // PINEVAULT_STUB_PREFIX_WIN32_CHECK_H_
