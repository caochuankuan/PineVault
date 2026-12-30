// Mock of flutter::MethodChannel. See encodable_value.h for the mock rationale.

#ifndef PINEVAULT_STUB_FLUTTER_METHOD_CHANNEL_H_
#define PINEVAULT_STUB_FLUTTER_METHOD_CHANNEL_H_

#include <functional>
#include <memory>
#include <string>

#include "flutter/binary_messenger.h"
#include "flutter/method_call.h"
#include "flutter/method_codec.h"
#include "flutter/method_result.h"

namespace flutter {

template <typename T>
class MethodChannel {
 public:
  using MethodCallHandler = std::function<void(
      const MethodCall<T>& call, std::unique_ptr<MethodResult<T>> result)>;
  using ResultCallback = std::function<void(const T* reply)>;

  MethodChannel(BinaryMessenger* messenger, const std::string& name,
                const MethodCodec<T>* codec)
      : messenger_(messenger), name_(name), codec_(codec) {}

  void SetMethodCallHandler(MethodCallHandler handler) {
    handler_ = std::move(handler);
  }

  void InvokeMethod(const std::string& method, const T& arguments,
                    ResultCallback callback = nullptr) {
    (void)messenger_;
    (void)name_;
    (void)codec_;
    (void)method;
    (void)arguments;
    (void)callback;
  }

 private:
  BinaryMessenger* messenger_;
  std::string name_;
  const MethodCodec<T>* codec_;
  MethodCallHandler handler_;
};

}  // namespace flutter

#endif  // PINEVAULT_STUB_FLUTTER_METHOD_CHANNEL_H_
