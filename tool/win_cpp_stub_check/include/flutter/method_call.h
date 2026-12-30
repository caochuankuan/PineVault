// Mock of flutter::MethodCall. See encodable_value.h for the mock rationale.

#ifndef PINEVAULT_STUB_FLUTTER_METHOD_CALL_H_
#define PINEVAULT_STUB_FLUTTER_METHOD_CALL_H_

#include <memory>
#include <string>

namespace flutter {

template <typename T>
class MethodCall {
 public:
  MethodCall(std::string method_name, std::unique_ptr<T> arguments)
      : method_name_(std::move(method_name)), arguments_(std::move(arguments)) {}

  const std::string& method_name() const { return method_name_; }
  const T& arguments() const { return *arguments_; }

 private:
  std::string method_name_;
  std::unique_ptr<T> arguments_;
};

}  // namespace flutter

#endif  // PINEVAULT_STUB_FLUTTER_METHOD_CALL_H_
