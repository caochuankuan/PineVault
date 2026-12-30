// Mock of flutter::FlutterViewController and its engine/view collaborators.
// Only the members called from the PineVault runner are declared.

#ifndef PINEVAULT_STUB_FLUTTER_VIEW_CONTROLLER_H_
#define PINEVAULT_STUB_FLUTTER_VIEW_CONTROLLER_H_

#include <functional>
#include <optional>

#include <windows.h>

#include "flutter/binary_messenger.h"
#include "flutter/dart_project.h"

namespace flutter {

class FlutterEngine {
 public:
  BinaryMessenger* messenger() { return &messenger_; }

  void SetNextFrameCallback(std::function<void()> callback) {
    next_frame_callback_ = std::move(callback);
  }

  void ReloadSystemFonts() {}

 private:
  BinaryMessenger messenger_;
  std::function<void()> next_frame_callback_;
};

class FlutterView {
 public:
  HWND GetNativeWindow() const { return window_; }

 private:
  HWND window_ = nullptr;
};

class FlutterViewController {
 public:
  FlutterViewController(int width, int height, const DartProject& project) {
    (void)width;
    (void)height;
    (void)project;
  }

  FlutterEngine* engine() { return &engine_; }
  FlutterView* view() { return &view_; }

  std::optional<LRESULT> HandleTopLevelWindowProc(HWND, UINT, WPARAM, LPARAM) {
    return std::nullopt;
  }

  void ForceRedraw() {}

 private:
  FlutterEngine engine_;
  FlutterView view_;
};

}  // namespace flutter

#endif  // PINEVAULT_STUB_FLUTTER_VIEW_CONTROLLER_H_
