#ifndef RUNNER_AUTOFILL_BRIDGE_PARSER_H_
#define RUNNER_AUTOFILL_BRIDGE_PARSER_H_

// Pure-C++17 helpers for decoding MethodChannel arguments received by the
// autofill bridge (`app.pinevault.client/autofill_bridge`).
//
// The only embedding dependency is flutter::EncodableValue; no Win32 or
// runner-window symbols are referenced here, so these functions can be unit
// tested on macOS / Linux with the stub-check mocks under
// tool/win_cpp_stub_check/. Definitions are inline so no additional
// translation unit / CMakeLists entry is required.

#include <cstdint>
#include <string>
#include <vector>

#include <flutter/encodable_value.h>

namespace pinevault::autotype::bridge_parser {

// Returns the EncodableValue stored under |key| in |map|, or nullptr when the
// key is absent. Does not perform type coercion.
inline const flutter::EncodableValue* LookupArg(const flutter::EncodableMap& map,
                                                const char* key) {
  auto it = map.find(flutter::EncodableValue(key));
  return it == map.end() ? nullptr : &it->second;
}

// String argument extraction. Returns |fallback| when the key is absent or the
// stored value is not a string.
inline std::string GetString(const flutter::EncodableMap& map, const char* key,
                             const std::string& fallback = "") {
  const flutter::EncodableValue* value = LookupArg(map, key);
  if (value != nullptr) {
    if (const std::string* str = std::get_if<std::string>(value)) {
      return *str;
    }
  }
  return fallback;
}

// Integer argument extraction. Accepts both int32 and int64 variants; returns
// |fallback| when the key is absent or the value is not an integer.
inline int64_t GetInt64(const flutter::EncodableMap& map, const char* key,
                        int64_t fallback = 0) {
  const flutter::EncodableValue* value = LookupArg(map, key);
  if (value != nullptr) {
    if (const int64_t* i64 = std::get_if<int64_t>(value)) return *i64;
    if (const int32_t* i32 = std::get_if<int32_t>(value)) return *i32;
  }
  return fallback;
}

// Binary (Uint8List) argument extraction. Returns nullptr when the key is
// absent or the stored value is not a byte vector.
inline const std::vector<uint8_t>* GetUint8List(const flutter::EncodableMap& map,
                                                const char* key) {
  const flutter::EncodableValue* value = LookupArg(map, key);
  if (value == nullptr) return nullptr;
  return std::get_if<std::vector<uint8_t>>(value);
}

// Decoded template-run arguments carried by a `runAutoType` / `parseTemplate` /
// hotkey-triggered reply.
struct TemplateFields {
  std::string tpl;
  std::string username;
  std::string password;
  std::string totp;
};

// Extracts the four template substitution fields from an arguments map.
// Missing fields default to empty strings.
inline TemplateFields ExtractTemplateFields(const flutter::EncodableMap& map) {
  TemplateFields fields;
  fields.tpl = GetString(map, "template");
  fields.username = GetString(map, "username");
  fields.password = GetString(map, "password");
  fields.totp = GetString(map, "totp");
  return fields;
}

}  // namespace pinevault::autotype::bridge_parser

#endif  // RUNNER_AUTOFILL_BRIDGE_PARSER_H_
