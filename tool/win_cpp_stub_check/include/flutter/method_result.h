// Mock of flutter::MethodResult. See encodable_value.h for the mock rationale.

#ifndef PINEVAULT_STUB_FLUTTER_METHOD_RESULT_H_
#define PINEVAULT_STUB_FLUTTER_METHOD_RESULT_H_

#include <string>

namespace flutter {

template <typename T>
class MethodResult {
 public:
  virtual ~MethodResult() = default;

  virtual void Success(const T& result) = 0;
  virtual void Error(const std::string& error_code,
                     const std::string& error_message,
                     const T& error_details) = 0;
  virtual void NotImplemented() = 0;
};

}  // namespace flutter

#endif  // PINEVAULT_STUB_FLUTTER_METHOD_RESULT_H_
