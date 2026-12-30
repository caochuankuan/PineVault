// Mock of flutter::DartProject. See encodable_value.h for the mock rationale.

#ifndef PINEVAULT_STUB_FLUTTER_DART_PROJECT_H_
#define PINEVAULT_STUB_FLUTTER_DART_PROJECT_H_

#include <string>

namespace flutter {

class DartProject {
 public:
  DartProject() = default;
  explicit DartProject(std::string entrypoint) : entrypoint_(std::move(entrypoint)) {}

 private:
  std::string entrypoint_;
};

}  // namespace flutter

#endif  // PINEVAULT_STUB_FLUTTER_DART_PROJECT_H_
