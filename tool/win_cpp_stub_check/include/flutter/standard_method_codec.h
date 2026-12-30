// Mock of flutter::StandardMethodCodec. See encodable_value.h.

#ifndef PINEVAULT_STUB_FLUTTER_STANDARD_METHOD_CODEC_H_
#define PINEVAULT_STUB_FLUTTER_STANDARD_METHOD_CODEC_H_

#include "flutter/encodable_value.h"
#include "flutter/method_codec.h"

namespace flutter {

class StandardMethodCodec : public MethodCodec<EncodableValue> {
 public:
  static const StandardMethodCodec& GetInstance() {
    static StandardMethodCodec instance;
    return instance;
  }
};

}  // namespace flutter

#endif  // PINEVAULT_STUB_FLUTTER_STANDARD_METHOD_CODEC_H_
