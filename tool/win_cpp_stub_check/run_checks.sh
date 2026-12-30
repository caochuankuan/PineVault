#!/usr/bin/env bash
#
# Offline strict C++ syntax/type check + unit tests for the PineVault Windows
# runner modules that have never been compiled under MSVC:
#
#   windows/runner/auto_type/
#   windows/runner/pipe_ipc/
#   windows/runner/flutter_window.cpp / .h
#
# Strategy:
#   * Win32 / Flutter embedding headers are replaced by minimal mocks under
#     ./include (isolated here; never installed onto a system include path).
#   * The `_WIN32` branch of each module is compiled with -D_WIN32 so the real
#     Win32 code paths are type-checked (the host is macOS/Linux, no SDK).
#   * The non-Windows stub branch is compiled without -D_WIN32 to prove the
#     host-build stubs still build cleanly.
#   * Pure parser logic (auto_type/autofill_bridge_parser.h) is built into a
#     runnable unit-test binary and executed.
#
# Usage:  ./tool/win_cpp_stub_check/run_checks.sh
# Exit 0 when every check passes; nonzero otherwise.

set -u
set -o pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
RUNNER="$REPO_ROOT/windows/runner"
STUB="$REPO_ROOT/tool/win_cpp_stub_check"
BUILD="$STUB/build"

CXX="${CXX:-clang++}"
CXXFLAGS="-std=c++17 -Wall -Wextra -Werror"
MOCK_INCLUDE="-I $STUB/include"
RUNNER_INCLUDE="-I $RUNNER"
PREFIX="-include $STUB/include/prefix_win32_check.h"

WIN32_SOURCES=(
  "auto_type/auto_type.cpp"
  "auto_type/auto_type_template.cpp"
  "pipe_ipc/pipe_frame.cpp"
  "pipe_ipc/pipe_ipc_server.cpp"
  "flutter_window.cpp"
)
STUB_SOURCES=(
  "auto_type/auto_type.cpp"
  "auto_type/auto_type_template.cpp"
  "pipe_ipc/pipe_frame.cpp"
  "pipe_ipc/pipe_ipc_server.cpp"
  "flutter_window.cpp"
)

failures=0

step() { echo; echo "== $* =="; }

# Syntax-only compile of one source. $1 = source (relative to runner),
# $2 = "win32" | "stub".
syntax_check() {
  local src="$1" mode="$2"
  local flags="$CXXFLAGS -fsyntax-only $MOCK_INCLUDE $RUNNER_INCLUDE"
  if [ "$mode" = "win32" ]; then
    flags="$flags -D_WIN32 $PREFIX"
  fi
  if ! "$CXX" $flags "$RUNNER/$src" 2>&1; then
    echo "FAIL [$mode] $src"
    failures=1
  else
    echo "OK   [$mode] $src"
  fi
}

run_test_binary() {
  local binary="$1"; shift
  if ! "$CXX" $CXXFLAGS $MOCK_INCLUDE $RUNNER_INCLUDE "$@" -o "$binary" 2>&1; then
    echo "FAIL (compile) $binary"
    failures=1
    return
  fi
  if ! "$binary" 2>&1; then
    echo "FAIL (run) $binary"
    failures=1
  fi
}

# Win32-branch test: compiles the `_WIN32` code paths against the mocks and
# links the stub Win32 implementations. $3 = extra compile flags (e.g. TSan).
run_win32_test_binary() {
  local binary="$1"; shift
  local extra="$1"; shift
  local win32flags="$CXXFLAGS -D_WIN32 $PREFIX $MOCK_INCLUDE $RUNNER_INCLUDE $extra"
  if ! "$CXX" $win32flags "$@" -o "$binary" 2>&1; then
    echo "FAIL (compile) $binary"
    failures=1
    return
  fi
  if ! "$binary" 2>&1; then
    echo "FAIL (run) $binary"
    failures=1
  fi
}

mkdir -p "$BUILD"

step "1/4  Win32-branch strict syntax checks (mocks, -D_WIN32)"
for src in "${WIN32_SOURCES[@]}"; do
  syntax_check "$src" win32
done

step "2/4  Non-Windows stub-branch syntax checks"
for src in "${STUB_SOURCES[@]}"; do
  syntax_check "$src" stub
done

step "3/4  Mock Win32 stub implementations compile"
if ! "$CXX" $CXXFLAGS -fsyntax-only $MOCK_INCLUDE "$STUB/stubs/mock_win32.cpp" 2>&1; then
  echo "FAIL mock stub implementations"
  failures=1
else
  echo "OK   stubs/mock_win32.cpp"
fi

step "4/4  Unit tests (compiled and executed)"
run_test_binary "$BUILD/auto_type_test" \
  "$RUNNER/auto_type/auto_type_template.cpp" \
  "$RUNNER/auto_type/auto_type.cpp" \
  "$RUNNER/auto_type/test/template_test.cpp"

run_test_binary "$BUILD/pipe_frame_test" \
  "$RUNNER/pipe_ipc/pipe_frame.cpp" \
  "$RUNNER/pipe_ipc/pipe_ipc_server.cpp" \
  "$RUNNER/pipe_ipc/test/pipe_frame_test.cpp"

run_test_binary "$BUILD/bridge_parser_test" \
  "$STUB/tests/bridge_parser_test.cpp"

run_win32_test_binary "$BUILD/device_key_store_test" "" \
  "$STUB/tests/device_key_store_test.cpp" \
  "$STUB/stubs/mock_win32.cpp"

run_win32_test_binary "$BUILD/pipe_ipc_concurrency_test" "-fsanitize=thread -g" \
  "$RUNNER/pipe_ipc/test/pipe_ipc_concurrency_test.cpp" \
  "$RUNNER/pipe_ipc/pipe_frame.cpp" \
  "$STUB/stubs/mock_win32.cpp"

# Clean temporary binaries.
rm -rf "$BUILD"

echo
if [ "$failures" -ne 0 ]; then
  echo "CHECKS FAILED"
  exit 1
fi
echo "ALL WIN C++ STUB CHECKS PASSED"
exit 0
