// Unit tests for the pure bridge argument parser (autofill_bridge_parser.h).
// Build/run on macOS/Linux against the stub-check mocks:
//
//   clang++ -std=c++17 -Wall -Wextra -I <stub>/include -I <runner> \
//     bridge_parser_test.cpp -o /tmp/bridge_parser_test && /tmp/bridge_parser_test

#include <cassert>
#include <cstdint>
#include <iostream>
#include <string>
#include <vector>

#include "auto_type/autofill_bridge_parser.h"
#include "flutter/encodable_value.h"

namespace flutter {
}  // namespace flutter

namespace {

using pinevault::autotype::bridge_parser::ExtractTemplateFields;
using pinevault::autotype::bridge_parser::GetInt64;
using pinevault::autotype::bridge_parser::GetString;
using pinevault::autotype::bridge_parser::GetUint8List;

int checks = 0;
int failures = 0;

#define CHECK(cond)                                                        \
  do {                                                                     \
    ++checks;                                                              \
    if (!(cond)) {                                                         \
      ++failures;                                                          \
      std::cerr << "FAIL " << __LINE__ << ": " << #cond << "\n";           \
    }                                                                      \
  } while (0)

flutter::EncodableMap SampleMap() {
  flutter::EncodableMap m;
  m[flutter::EncodableValue("s")] = flutter::EncodableValue("hello");
  m[flutter::EncodableValue("i64")] = flutter::EncodableValue(int64_t(-123));
  m[flutter::EncodableValue("i32")] = flutter::EncodableValue(int32_t(7));
  std::vector<uint8_t> bin{0x01, 0x02, 0x03, 0xff};
  m[flutter::EncodableValue("bin")] = flutter::EncodableValue(bin);
  m[flutter::EncodableValue("wrong")] = flutter::EncodableValue(true);
  return m;
}

void TestGetString() {
  const flutter::EncodableMap m = SampleMap();
  CHECK(GetString(m, "s") == "hello");
  CHECK(GetString(m, "missing", "fb") == "fb");
  CHECK(GetString(m, "missing") == "");
  // Wrong type (bool) must fall back, not coerce.
  CHECK(GetString(m, "wrong", "fb") == "fb");
}

void TestGetInt64() {
  const flutter::EncodableMap m = SampleMap();
  CHECK(GetInt64(m, "i64") == -123);
  CHECK(GetInt64(m, "i32") == 7);
  CHECK(GetInt64(m, "missing", 99) == 99);
  CHECK(GetInt64(m, "missing") == 0);
  // Wrong type (string) must fall back.
  CHECK(GetInt64(m, "s", 5) == 5);
}

void TestGetUint8List() {
  const flutter::EncodableMap m = SampleMap();
  const std::vector<uint8_t>* bin = GetUint8List(m, "bin");
  CHECK(bin != nullptr);
  if (bin != nullptr) {
    CHECK(bin->size() == 4);
    CHECK((*bin)[3] == 0xff);
  }
  CHECK(GetUint8List(m, "missing") == nullptr);
  CHECK(GetUint8List(m, "s") == nullptr);    // string, not bytes
  CHECK(GetUint8List(m, "wrong") == nullptr); // bool, not bytes
}

void TestExtractTemplateFields() {
  flutter::EncodableMap m;
  m[flutter::EncodableValue("template")] = flutter::EncodableValue("u{pwd}");
  m[flutter::EncodableValue("username")] = flutter::EncodableValue("alice");
  m[flutter::EncodableValue("password")] = flutter::EncodableValue("s3cret");
  m[flutter::EncodableValue("totp")] = flutter::EncodableValue("123456");

  const auto f = ExtractTemplateFields(m);
  CHECK(f.tpl == "u{pwd}");
  CHECK(f.username == "alice");
  CHECK(f.password == "s3cret");
  CHECK(f.totp == "123456");

  const flutter::EncodableMap empty;
  const auto e = ExtractTemplateFields(empty);
  CHECK(e.tpl.empty());
  CHECK(e.username.empty());
  CHECK(e.password.empty());
  CHECK(e.totp.empty());
}

}  // namespace

int main() {
  TestGetString();
  TestGetInt64();
  TestGetUint8List();
  TestExtractTemplateFields();

  std::cout << "Checks: " << checks << ", failures: " << failures << "\n";
  if (failures != 0) return 1;
  std::cout << "ALL BRIDGE PARSER TESTS PASSED\n";
  return 0;
}
