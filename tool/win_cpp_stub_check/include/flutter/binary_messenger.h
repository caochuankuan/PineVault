// Mock of flutter::BinaryMessenger. See encodable_value.h for the mock rationale.

#ifndef PINEVAULT_STUB_FLUTTER_BINARY_MESSENGER_H_
#define PINEVAULT_STUB_FLUTTER_BINARY_MESSENGER_H_

namespace flutter {

class BinaryMessenger {
 public:
  virtual ~BinaryMessenger() = default;
};

}  // namespace flutter

#endif  // PINEVAULT_STUB_FLUTTER_BINARY_MESSENGER_H_
