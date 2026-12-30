// Mock of flutter::MethodCodec. See encodable_value.h for the mock rationale.

#ifndef PINEVAULT_STUB_FLUTTER_METHOD_CODEC_H_
#define PINEVAULT_STUB_FLUTTER_METHOD_CODEC_H_

namespace flutter {

template <typename T>
class MethodCodec {
 public:
  virtual ~MethodCodec() = default;
};

}  // namespace flutter

#endif  // PINEVAULT_STUB_FLUTTER_METHOD_CODEC_H_
