#ifndef RUNNER_AUTO_TYPE_CONTROLLER_H_
#define RUNNER_AUTO_TYPE_CONTROLLER_H_

#include <functional>
#include <string>
#include <vector>

#include "auto_type_template.h"

namespace pinevault::autotype {

// Global hotkey configuration. Modifiers use Win32 MOD_* bit values so the
// mapping is stable when registered on Windows:
//   MOD_ALT 0x0001, MOD_CONTROL 0x0002, MOD_SHIFT 0x0004, MOD_WIN 0x0008.
struct HotKeyConfig {
  int modifiers = 0x0003;  // MOD_CONTROL | MOD_ALT
  int virtual_key = 0x41;  // 'A'
  int hotkey_id = 1;

  // Pause between individual actions, milliseconds.
  int key_delay_ms = 20;

  // Pause after the foreground target is acquired and before SendInput.
  int startup_delay_ms = 200;
};

// Target match callback. Receives the foreground window title and the
// target process executable name (UTF-8 basename, e.g. "chrome.exe").
// Return true to proceed with typing; false to abort without sending input.
using TargetMatcher = std::function<bool(const std::string& title_utf8,
                                         const std::string& process_name_utf8)>;

// Invoked on the worker thread when the hotkey fires. The caller typically
// hides the own window, resolves the active entry and calls
// RunAgainstForeground(); the callback runs on a dedicated thread so the
// Flutter UI thread is never blocked.
using TriggerCallback = std::function<void()>;

enum class ControllerStatus : uint8_t {
  kOk,
  kNotSupported,                 // non-Windows build
  kAlreadyRunning,
  kHotKeyRegistrationFailed,
  kForegroundUnavailable,
  kSelfTarget,                   // foreground window belongs to this app
  kMatcherRejected,
  kExecutionFailed,
};

struct ControllerResult {
  ControllerStatus status = ControllerStatus::kOk;
  std::string message;
};

// Owns the global hotkey registration and the SendInput execution path.
//
// Windows: a dedicated worker thread creates a message-only window
// (HWND_MESSAGE), registers the global hotkey and pumps GetMessage; WM_HOTKEY
// is dispatched to the trigger callback on that worker thread.
//
// Non-Windows: every entry point is a no-op stub returning
// kNotSupported / "not_supported_on_this_platform" so the runner still
// compiles on macOS/Linux host builds.
class AutoTypeController {
 public:
  AutoTypeController();
  ~AutoTypeController();

  AutoTypeController(const AutoTypeController&) = delete;
  AutoTypeController& operator=(const AutoTypeController&) = delete;

  static bool IsPlatformSupported();

  // Starts the worker thread and registers the global hotkey. Must be
  // called once; Stop() releases the thread and unregisters the hotkey.
  ControllerResult Start(const HotKeyConfig& config,
                         TargetMatcher matcher,
                         TriggerCallback on_trigger);

  // Stops the worker thread and unregisters the hotkey. Safe to call when
  // not running.
  void Stop();

  bool IsRunning() const;

  // Resolves the current foreground window, validates it against the
  // matcher and self-app check, then sends |actions| via SendInput.
  // Never touches the clipboard. Returns an explicit error when the
  // target cannot be safely identified.
  ControllerResult RunAgainstForeground(const std::vector<Action>& actions,
                                        const TargetMatcher& matcher);

  // Remembers a secret the caller copied to the clipboard (copy-mode
  // fallback). The clipboard is only cleared when its current text still
  // equals this secret; other clipboard contents are left alone.
  void RememberClipboardSecret(const std::string& secret_utf8);

  // Clears the clipboard if it still holds the remembered secret.
  void ClearClipboardIfSecretMatches();

 private:
  struct Impl;
  Impl* impl_;
};

}  // namespace pinevault::autotype

#endif  // RUNNER_AUTO_TYPE_CONTROLLER_H_
