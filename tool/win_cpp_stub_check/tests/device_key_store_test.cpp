// Pure-function tests for the DPAPI blob protect/unprotect wrapper in
// device_key_store.h, against the reversible-XOR DPAPI mock. The real
// CryptProtectData / CryptUnprotectData only run on Windows; this verifies the
// wrapper's round-trip, empty-input rejection and byte handling.
//
// Build/run on macOS/Linux (see tool/win_cpp_stub_check/run_checks.sh):
//   clang++ -std=c++17 -Wall -Wextra -Werror -D_WIN32 \
//     -I <stub>/include -I <runner> \
//     device_key_store_test.cpp ../stubs/mock_win32.cpp -o /tmp/device_key_store_test

#include <cstdio>
#include <string>
#include <vector>

#include "device_key_store.h"

namespace dks = pinevault::device_key_store;

namespace {

int failures = 0;
int checks = 0;

#define CHECK(cond, message)                                                \
  do {                                                                      \
    ++checks;                                                               \
    if (!(cond)) {                                                          \
      std::fprintf(stderr, "  FAIL: %s (%s:%d)\n", message, __FILE__,       \
                   __LINE__);                                                \
      ++failures;                                                            \
    }                                                                      \
  } while (0)

std::vector<uint8_t> Bytes(const std::string& s) {
  return std::vector<uint8_t>(s.begin(), s.end());
}

// 1. UTF-8 (incl. multibyte / emoji) round-trip through the DPAPI wrapper.
void TestRoundTripUtf8() {
  std::printf("[1] DPAPI protect/unprotect round-trip (UTF-8)\n");
  const std::string plain = u8"pinevault:wrapped:松匣🔑base64==1234";

  std::vector<uint8_t> blob;
  CHECK(dks::ProtectBlob(plain, blob), "protect succeeds");
  CHECK(!blob.empty(), "blob is non-empty");
  CHECK(blob != Bytes(plain), "ciphertext differs from plaintext");

  std::string back;
  CHECK(dks::UnprotectBlob(blob, back), "unprotect succeeds");
  CHECK(back == plain, "round-trip plaintext matches");
}

// 2. ASCII base64-shaped value round-trip.
void TestRoundTripAscii() {
  std::printf("[2] DPAPI round-trip (ASCII base64-shaped)\n");
  const std::string plain = "SGVsbG8gRGFydCBWYWx1dSBLZXk=";

  std::vector<uint8_t> blob;
  CHECK(dks::ProtectBlob(plain, blob), "protect succeeds");
  std::string back;
  CHECK(dks::UnprotectBlob(blob, back), "unprotect succeeds");
  CHECK(back == plain, "ASCII round-trip matches");
}

// 3. Empty / malformed inputs fail closed, never fabricate plaintext.
void TestEmptyInputsRejected() {
  std::printf("[3] empty / malformed inputs rejected\n");
  std::vector<uint8_t> blob;
  CHECK(!dks::ProtectBlob("", blob), "empty plaintext rejected");
  CHECK(blob.empty(), "no blob emitted for empty plaintext");

  std::string back = "leftover";
  CHECK(!dks::UnprotectBlob({}, back), "empty blob rejected");
  CHECK(back.empty(), "plaintext cleared on unprotect failure");
}

}  // namespace

int main() {
  TestRoundTripUtf8();
  TestRoundTripAscii();
  TestEmptyInputsRejected();

  std::printf("Checks: %d, failures: %d\n", checks, failures);
  if (failures == 0) {
    std::printf("ALL DEVICE KEY STORE TESTS PASSED\n");
    return 0;
  }
  return 1;
}
