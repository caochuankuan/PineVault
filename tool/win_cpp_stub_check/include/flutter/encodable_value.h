// Minimal mock of the Flutter embedding `flutter::EncodableValue` for offline
// strict type checking. Mirrors the real client-wrapper layout: EncodableValue
// publicly inherits a std::variant, which is why std::get_if / std::get /
// std::holds_alternative accept an EncodableValue pointer/object directly.
//
// Variant alternatives match the subset used by the PineVault runner; extra
// vector alternatives present in the real SDK are omitted intentionally.

#ifndef PINEVAULT_STUB_FLUTTER_ENCODABLE_VALUE_H_
#define PINEVAULT_STUB_FLUTTER_ENCODABLE_VALUE_H_

#include <cstdint>
#include <map>
#include <string>
#include <variant>
#include <vector>

namespace flutter {

class EncodableValue;

using EncodableList = std::vector<EncodableValue>;
using EncodableMap = std::map<EncodableValue, EncodableValue>;

class EncodableValue
    : public std::variant<std::monostate, bool, int32_t, int64_t, double,
                          std::string, std::vector<uint8_t>, EncodableList,
                          EncodableMap> {
 public:
  using super = std::variant<std::monostate, bool, int32_t, int64_t, double,
                             std::string, std::vector<uint8_t>, EncodableList,
                             EncodableMap>;
  using super::super;
  using super::operator=;

  EncodableValue() = default;

  // Avoid the char* -> bool pitfall, mirroring the real SDK.
  explicit EncodableValue(const char* string) : super(std::string(string)) {}
  EncodableValue& operator=(const char* other) {
    *this = std::string(other);
    return *this;
  }

  bool IsNull() const {
    return std::holds_alternative<std::monostate>(static_cast<const super&>(*this));
  }

  friend bool operator<(const EncodableValue& lhs, const EncodableValue& rhs) {
    return static_cast<const super&>(lhs) < static_cast<const super&>(rhs);
  }
};

}  // namespace flutter

#endif  // PINEVAULT_STUB_FLUTTER_ENCODABLE_VALUE_H_
