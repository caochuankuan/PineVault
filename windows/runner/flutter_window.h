#ifndef RUNNER_FLUTTER_WINDOW_H_
#define RUNNER_FLUTTER_WINDOW_H_

#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>

#include <memory>
#include <mutex>
#include <string>
#include <vector>

#include "win32_window.h"
#include "auto_type/auto_type.h"

namespace flutter {
class EncodableValue;
template <typename T>
class MethodChannel;
}  // namespace flutter

namespace pinevault {
class PipeIpcServer;
}  // namespace pinevault

namespace pinevault::autotype {
class AutoTypeController;
class AutoTypePicker;
}  // namespace pinevault::autotype

// Matcher rule supplied from Dart and cached in memory: a foreground window
// matches when its title contains |title_pattern| and its process executable
// name equals |process_name| (either field may be empty, meaning "any").
struct AutoTypeMatcherRule {
  std::string title_pattern;
  std::string process_name;
};

// A window that does nothing but host a Flutter view.
class FlutterWindow : public Win32Window {
 public:
  // Creates a new FlutterWindow hosting a Flutter view running |project|.
  explicit FlutterWindow(const flutter::DartProject& project);
  virtual ~FlutterWindow();

 protected:
  // Win32Window:
  bool OnCreate() override;
  void OnDestroy() override;
  LRESULT MessageHandler(HWND window, UINT const message, WPARAM const wparam,
                         LPARAM const lparam) noexcept override;

 private:
  // The project to run.
  flutter::DartProject project_;

  // The Flutter instance hosted by this window.
  std::unique_ptr<flutter::FlutterViewController> flutter_controller_;

  // MethodChannel `app.pinevault.client/autofill_bridge`: bidirectional bridge
  // between Dart and the native Auto-Type / local IPC subsystems.
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> bridge_channel_;

  // Local named-pipe IPC server (browser Native Host bridge). Owned here;
  // frames are forwarded verbatim to Dart via the bridge channel.
  std::unique_ptr<pinevault::PipeIpcServer> pipe_server_;

  // Global hotkey + SendInput controllers for Auto-Type (main + TOTP).
  std::unique_ptr<pinevault::autotype::AutoTypeController> auto_type_;
  std::unique_ptr<pinevault::autotype::AutoTypeController> auto_type_totp_;

  // Foreground candidate picker popup and deferred post-focus switch fill.
  std::unique_ptr<pinevault::autotype::AutoTypePicker> picker_;
  std::vector<pinevault::autotype::Action> pending_fill_actions_;
  HWND main_hwnd_ = nullptr;
  bool allow_quit_ = false;
  bool tray_icon_added_ = false;

  void ShowTrayIcon();
  void RemoveTrayIcon();
  void RestoreMainWindow();
  void NotifyMainWindowShown();
  unsigned long long last_show_notify_ms_ = 0;

  void ShowAutoTypePicker(bool totp_only);
  void HandlePickerPick(const std::string& entry_id, HWND target_hwnd,
                        bool totp_only);
  void RunPendingFill();

  // Forwards a complete pipe frame from a client to Dart via the bridge
  // channel; the response frame is written back through the pipe server.
  void OnPipeFrame(uint64_t conn_id, const std::vector<uint8_t>& frame,
                   uint64_t request_tag);

  // Matcher rules cached from Dart; guarded because they are written on the
  // platform thread and read from the Auto-Type worker thread.
  std::mutex state_mutex_;
  std::vector<AutoTypeMatcherRule> matcher_rules_;

  // In-memory copy of the device-protected vault key supplied by Dart. On
  // Windows it is additionally persisted under DPAPI (see device_key_store.h);
  // other platforms keep the in-memory-only behavior.
  std::string device_protected_key_;
};

#endif  // RUNNER_FLUTTER_WINDOW_H_
