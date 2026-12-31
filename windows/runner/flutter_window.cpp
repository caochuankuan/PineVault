#include "flutter_window.h"

#include <shellapi.h>
#include "resource.h"

#include <optional>
#include <fstream>
#include <cstdio>
#include <mutex>

#include <functional>
#include <string>
#include <utility>
#include <vector>

#include <flutter/encodable_value.h>
#include <flutter/method_channel.h>
#include <flutter/method_result.h>
#include <flutter/standard_method_codec.h>

#include "flutter/generated_plugin_registrant.h"

#include "auto_type/auto_type.h"
#include "auto_type/auto_type_template.h"
#include "auto_type/auto_type_picker.h"
#include "auto_type/autofill_bridge_parser.h"
#include "device_key_store.h"
#include "pipe_ipc/pipe_ipc_server.h"

namespace {

using flutter::EncodableList;
using flutter::EncodableMap;
using flutter::EncodableValue;

namespace autotype = pinevault::autotype;
namespace {
std::mutex g_log_mutex;
void WriteAutoTypeLog(const std::string& msg) {
  char appdata[MAX_PATH] = {};
  DWORD n = GetEnvironmentVariableA("APPDATA", appdata, MAX_PATH);
  std::string dir = n > 0 ? std::string(appdata, n) : std::string("C:\\Temp");
  std::string dir_pine = dir + "\\PineVault";
  CreateDirectoryA(dir_pine.c_str(), nullptr);
  std::string path = dir_pine + "\\autotype_debug.log";
  std::lock_guard<std::mutex> lock(g_log_mutex);
  std::ofstream f(path, std::ios::app | std::ios::binary);
  if (f) {
    SYSTEMTIME st;
    GetLocalTime(&st);
    char tbuf[32];
    sprintf_s(tbuf, "[%02d:%02d:%02d.%03d] ", st.wHour, st.wMinute, st.wSecond, st.wMilliseconds);
    f << tbuf << msg << "\n";
    f.flush();
  }
}
}
constexpr UINT kMsgAutoTypeHotkey = WM_APP + 0x2B;
constexpr UINT kMsgTrayIcon = WM_APP + 0x33;
constexpr UINT kTrayMenuOpen = 4101;
constexpr UINT kTrayMenuQuit = 4102;
constexpr UINT_PTR kFillTimerId = 0xB01;

// Adapts a C++ lambda to flutter::MethodResult for MethodChannel::InvokeMethod replies.
class ReplyCallbackResult : public flutter::MethodResult<EncodableValue> {
 public:
  explicit ReplyCallbackResult(std::function<void(const EncodableValue*)> cb)
      : cb_(std::move(cb)) {}

 protected:
  void SuccessInternal(const EncodableValue* result) override { cb_(result); }
  void ErrorInternal(const std::string&, const std::string&,
                     const EncodableValue*) override { cb_(nullptr); }
  void NotImplementedInternal() override { cb_(nullptr); }

 private:
  std::function<void(const EncodableValue*)> cb_;
};
namespace bp = pinevault::autotype::bridge_parser;

// Maps a native ControllerStatus to the status string surfaced to Dart.
// Keep in sync with windows/runner/auto_type/README.md.
const char* AutoTypeStatusCode(autotype::ControllerStatus status) {
  switch (status) {
    case autotype::ControllerStatus::kOk:
      return "ok";
    case autotype::ControllerStatus::kNotSupported:
      return "not_supported_on_this_platform";
    case autotype::ControllerStatus::kAlreadyRunning:
      return "already_running";
    case autotype::ControllerStatus::kHotKeyRegistrationFailed:
      return "hotkey_registration_failed";
    case autotype::ControllerStatus::kForegroundUnavailable:
      return "foreground_unavailable";
    case autotype::ControllerStatus::kSelfTarget:
      return "self_target";
    case autotype::ControllerStatus::kMatcherRejected:
      return "matcher_rejected";
    case autotype::ControllerStatus::kExecutionFailed:
      return "execution_failed";
  }
  return "execution_failed";
}

// Resolves the named-pipe endpoint: PINEVAULT_PIPE_NAME environment variable
// overrides the compiled-in default. The default matches the Rust Native Host
// default Windows endpoint (`pipe://\\.\pipe\pinevault_bridge`, see
// native/browser_host/src/protocol.rs `default_endpoint()` and
// windows_transport.rs).
std::wstring ResolvePipeName() {
#ifdef _WIN32
  wchar_t buf[32767];
  DWORD len = GetEnvironmentVariableW(L"PINEVAULT_PIPE_NAME", buf, 32767);
  if (len > 0 && len < 32767) {
    return std::wstring(buf, len);
  }
#endif
  return L"\\\\.\\pipe\\pinevault_bridge";
}

}  // namespace

FlutterWindow::FlutterWindow(const flutter::DartProject& project)
    : project_(project) {}

FlutterWindow::~FlutterWindow() {}

// ---------------------------------------------------------------------------
// Bridge channel: Dart -> Native method handlers.
// ---------------------------------------------------------------------------

namespace {

// Builds the matcher used both for hotkey-triggered auto-type and for direct
// runAutoType calls. |rules| may be empty, in which case the foreground
// window is accepted (the self-target guard inside the controller still
// protects the app itself).
autotype::TargetMatcher BuildMatcher(
    const std::vector<AutoTypeMatcherRule>& rules) {
  return [rules](const std::string& title, const std::string& process_name) {
    if (rules.empty()) return true;
    for (const AutoTypeMatcherRule& rule : rules) {
      const bool title_ok = rule.title_pattern.empty() ||
                            title.find(rule.title_pattern) != std::string::npos;
      const bool process_ok =
          rule.process_name.empty() || process_name == rule.process_name;
      if (title_ok && process_ok) return true;
    }
    return false;
  };
}

}  // namespace

bool FlutterWindow::OnCreate() {
  if (!Win32Window::OnCreate()) {
    return false;
  }

  RECT frame = GetClientArea();

  // The size here must match the window dimensions to avoid unnecessary surface
  // creation / destruction in the startup path.
  flutter_controller_ = std::make_unique<flutter::FlutterViewController>(
      frame.right - frame.left, frame.bottom - frame.top, project_);
  // Ensure that basic setup of the controller was successful.
  if (!flutter_controller_->engine() || !flutter_controller_->view()) {
    return false;
  }
  RegisterPlugins(flutter_controller_->engine());
  SetChildContent(flutter_controller_->view()->GetNativeWindow());
  main_hwnd_ = GetHandle();
  WriteAutoTypeLog("FlutterWindow OnCreate hwnd=" + std::to_string(reinterpret_cast<uintptr_t>(main_hwnd_)));

#if defined(_WIN32)
  // Restore the DPAPI-protected device vault key into the in-memory cache.
  // A missing / unreadable / undecryptable file yields an empty value (safe
  // default); we never fabricate a recovered key here.
  device_protected_key_ = pinevault::device_key_store::Load();
#endif

  // --- Auto-Type controllers (global hotkey + SendInput) -------------------
  auto_type_ = std::make_unique<autotype::AutoTypeController>();
  auto_type_totp_ = std::make_unique<autotype::AutoTypeController>();

  // --- Bridge MethodChannel: app.pinevault.client/autofill_bridge ----------
  bridge_channel_ = std::make_unique<flutter::MethodChannel<EncodableValue>>(
      flutter_controller_->engine()->messenger(),
      "app.pinevault.client/autofill_bridge",
      &flutter::StandardMethodCodec::GetInstance());

  bridge_channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<EncodableValue>> result) {
        const std::string& method = call.method_name();
        const EncodableMap* args =
            std::get_if<EncodableMap>(call.arguments());

        // ---- NativeAutofillBridge methods (Dart -> Native) -----------------

        if (method == "syncMinimalIndexToNative") {
          // Windows has no separate credential-provider extension to sync the
          // minimal index to; acknowledge the call and discard the payload.
          result->Success(EncodableValue());
          return;
        }

        if (method == "storeDeviceProtectedVaultKey") {
          std::string key;
          if (args != nullptr) {
            key = bp::GetString(*args, "key", device_protected_key_);
          }
          device_protected_key_ = key;
#if defined(_WIN32)
          // Persist the wrapped/base64 value under DPAPI; the in-memory copy
          // remains the fast path. A persistence failure does not fail the
          // call: the session copy is still valid for this process lifetime.
          pinevault::device_key_store::Save(key);
#endif
          result->Success(EncodableValue());
          return;
        }

        if (method == "clearNativeVaultKey") {
          device_protected_key_.clear();
#if defined(_WIN32)
          pinevault::device_key_store::Clear();
#endif
          result->Success(EncodableValue());
          return;
        }

        if (method == "getNativeAutofillStatus") {
          EncodableMap status;
          status[EncodableValue("credentialProviderEnabled")] =
              EncodableValue(false);
          status[EncodableValue("autofillEnabled")] = EncodableValue(false);
          status[EncodableValue("appGroupAvailable")] = EncodableValue(false);
          // On Windows the in-app fallback path is always required.
          status[EncodableValue("fallbackNeeded")] = EncodableValue(true);
          result->Success(EncodableValue(std::move(status)));
          return;
        }

        if (method == "activateMainWindow") {
          HWND hwnd = GetHandle();
          WriteAutoTypeLog("activateMainWindow hwnd ok");
          if (hwnd != nullptr) {
            ShowWindow(hwnd, SW_RESTORE);
            ShowWindow(hwnd, SW_SHOW);
            BringWindowToTop(hwnd);
            SetForegroundWindow(hwnd);
          }
          result->Success(EncodableValue(true));
          return;
        }

        if (method == "openAutoFillSystemSettings") {
          // No Windows system autofill settings page applies here; no-op.
          result->Success(EncodableValue());
          return;
        }

        if (method == "syncPasskeyCredentialsToPlatform") {
          // Platform credential store sync is a no-op on this Windows runner.
          result->Success(EncodableValue());
          return;
        }

        if (method == "triggerMacAutoType") {
          // Legacy macOS-only entry point. Windows auto-type goes through the
          // registered global hotkey (onHotkeyTriggered) or `runAutoType`.
          result->Error("not_supported_on_this_platform",
                        "Windows uses the hotkey / runAutoType flow",
                        EncodableValue());
          return;
        }

        // ---- Auto-Type extension methods (Windows runner surface) ----------

        if (method == "registerHotkey" || method == "registerTotpHotkey") {
          const bool is_totp = (method == "registerTotpHotkey");
          auto& controller = is_totp ? auto_type_totp_ : auto_type_;
          if (!controller) {
            controller = std::make_unique<autotype::AutoTypeController>();
          }
          autotype::HotKeyConfig config;
          if (is_totp) config.virtual_key = 0x54;  // 'T' for TOTP fallback
          if (args != nullptr) {
            const int64_t modifiers = bp::GetInt64(*args, "modifiers", config.modifiers);
            const int64_t vkey =
                bp::GetInt64(*args, "virtualKey", config.virtual_key);
            config.modifiers = static_cast<int>(modifiers);
            config.virtual_key = static_cast<int>(vkey);
          }
          config.hotkey_id = is_totp ? 2 : 1;

          std::vector<AutoTypeMatcherRule> rules;
          {
            std::lock_guard<std::mutex> lock(state_mutex_);
            rules = matcher_rules_;
          }

          WriteAutoTypeLog(std::string("registerHotkey is_totp=") + (is_totp ? "1" : "0") +
                           " modifiers=" + std::to_string(config.modifiers) +
                           " vk=" + std::to_string(config.virtual_key));
          controller->Stop();
          autotype::ControllerResult start_result = controller->Start(
              config, BuildMatcher(rules),
              [this, is_totp]() {
                // Runs on the hotkey worker thread: marshal UI to main window.
                const BOOL ok = PostMessageW(main_hwnd_, kMsgAutoTypeHotkey,
                                             is_totp ? 1 : 0, 0);
                WriteAutoTypeLog(std::string("WM_HOTKEY fired is_totp=") +
                                 (is_totp ? "1" : "0") + " PostMessage ok=" +
                                 std::to_string(ok ? 1 : 0) + " err=" +
                                 std::to_string(GetLastError()));
              });

          EncodableMap response;
          response[EncodableValue("ok")] =
              EncodableValue(start_result.status ==
                             autotype::ControllerStatus::kOk);
          response[EncodableValue("status")] =
              EncodableValue(AutoTypeStatusCode(start_result.status));
          response[EncodableValue("message")] =
              EncodableValue(start_result.message);
          result->Success(EncodableValue(std::move(response)));
          return;
        }

        if (method == "unregisterHotkey" || method == "unregisterTotpHotkey") {
          auto& controller = (method == "unregisterTotpHotkey")
                                 ? auto_type_totp_
                                 : auto_type_;
          if (controller) controller->Stop();
          result->Success(EncodableValue(EncodableMap{
              {EncodableValue("ok"), EncodableValue(true)},
          }));
          return;
        }

        if (method == "setMatcher") {
          if (args != nullptr) {
            const EncodableValue* rules_value = bp::LookupArg(*args, "rules");
            if (rules_value == nullptr) {
              rules_value = bp::LookupArg(*args, "entries");
            }
            std::vector<AutoTypeMatcherRule> rules;
            if (const EncodableList* list =
                    std::get_if<EncodableList>(rules_value)) {
              for (const EncodableValue& item : *list) {
                const EncodableMap* rule_map =
                    std::get_if<EncodableMap>(&item);
                if (rule_map == nullptr) continue;
                AutoTypeMatcherRule rule;
                rule.title_pattern = bp::GetString(*rule_map, "titlePattern");
                rule.process_name = bp::GetString(*rule_map, "processName");
                rules.push_back(std::move(rule));
              }
            }
            std::lock_guard<std::mutex> lock(state_mutex_);
            matcher_rules_ = std::move(rules);
          }
          result->Success(EncodableValue());
          return;
        }

        if (method == "parseTemplate") {
          if (args == nullptr) {
            result->NotImplemented();
            return;
          }
          const bp::TemplateFields fields = bp::ExtractTemplateFields(*args);
          autotype::ParseResult parsed = autotype::ParseAutoTypeSequence(
              fields.tpl, fields.username, fields.password, fields.totp);

          EncodableMap response;
          response[EncodableValue("ok")] = EncodableValue(parsed.ok);
          response[EncodableValue("warnOnly")] =
              EncodableValue(parsed.warn_only);
          EncodableList warnings;
          for (const std::string& warning : parsed.warnings) {
            warnings.push_back(EncodableValue(warning));
          }
          response[EncodableValue("warnings")] =
              EncodableValue(std::move(warnings));
          // Plain-text action JSON is for in-process preview only; never log it.
          response[EncodableValue("actionsJson")] =
              EncodableValue(autotype::SerializeActionsToJson(parsed.actions,
                                                             /*redact=*/false));
          response[EncodableValue("message")] = EncodableValue(parsed.error);
          result->Success(EncodableValue(std::move(response)));
          return;
        }

        if (method == "runAutoType") {
          if (args == nullptr) {
            result->NotImplemented();
            return;
          }
          const bp::TemplateFields fields = bp::ExtractTemplateFields(*args);
          autotype::ParseResult parsed = autotype::ParseAutoTypeSequence(
              fields.tpl, fields.username, fields.password, fields.totp);
          if (!parsed.ok) {
            EncodableMap response;
            response[EncodableValue("ok")] = EncodableValue(false);
            response[EncodableValue("status")] = EncodableValue("parse_failed");
            response[EncodableValue("message")] =
                EncodableValue(parsed.error);
            result->Success(EncodableValue(std::move(response)));
            return;
          }

          std::vector<AutoTypeMatcherRule> rules;
          {
            std::lock_guard<std::mutex> lock(state_mutex_);
            rules = matcher_rules_;
          }
          autotype::ControllerResult exec_result =
              auto_type_->RunAgainstForeground(parsed.actions,
                                              BuildMatcher(rules));

          EncodableMap response;
          response[EncodableValue("ok")] =
              EncodableValue(exec_result.status ==
                             autotype::ControllerStatus::kOk);
          response[EncodableValue("status")] =
              EncodableValue(AutoTypeStatusCode(exec_result.status));
          response[EncodableValue("message")] =
              EncodableValue(exec_result.message);
          result->Success(EncodableValue(std::move(response)));
          return;
        }

        if (method == "rememberClipboardSecret") {
          if (args != nullptr) {
            auto_type_->RememberClipboardSecret(bp::GetString(*args, "secret"));
          }
          result->Success(EncodableValue());
          return;
        }

        if (method == "clearClipboardIfSecretMatches") {
          auto_type_->ClearClipboardIfSecretMatches();
          result->Success(EncodableValue());
          return;
        }

        result->NotImplemented();
      });

  // --- Local named-pipe IPC server (browser Native Host bridge) ------------
  // The server delivers complete wire frames (4-byte LE header + JSON body) on
  // a worker thread; the runner only forwards bytes to Dart and writes the
  // response frame back verbatim. HMAC/challenge validation and all business
  // logic live in Dart `LocalIpcService`.
  pipe_server_ = std::make_unique<pinevault::PipeIpcServer>(ResolvePipeName());
  pipe_server_->Start(
      [this](uint64_t conn_id, const std::vector<uint8_t>& frame,
             uint64_t request_tag) {
        OnPipeFrame(conn_id, frame, request_tag);
      });

  flutter_controller_->engine()->SetNextFrameCallback([&]() {
    this->Show();
  });

  // Flutter can complete the first frame before the "show window" callback is
  // registered. The following call ensures a frame is pending to ensure the
  // window is shown. It is a no-op if the first frame hasn't completed yet.
  flutter_controller_->ForceRedraw();

  ShowTrayIcon();
  return true;
}

void FlutterWindow::ShowTrayIcon() {
  if (tray_icon_added_ || main_hwnd_ == nullptr) return;
  NOTIFYICONDATAW nid{};
  nid.cbSize = sizeof(nid);
  nid.hWnd = main_hwnd_;
  nid.uID = 1;
  nid.uFlags = NIF_MESSAGE | NIF_ICON | NIF_TIP;
  nid.uCallbackMessage = kMsgTrayIcon;
  HICON icon = static_cast<HICON>(
      LoadImageW(GetModuleHandleW(nullptr), MAKEINTRESOURCEW(IDI_APP_ICON),
                 IMAGE_ICON, 0, 0, LR_DEFAULTSIZE));
  if (icon == nullptr) {
    icon = LoadIconW(nullptr, IDI_APPLICATION);
  }
  nid.hIcon = icon;
  wcscpy_s(nid.szTip, L"松匣 PineVault");
  if (Shell_NotifyIconW(NIM_ADD, &nid)) {
    tray_icon_added_ = true;
  }
}

void FlutterWindow::RemoveTrayIcon() {
  if (!tray_icon_added_) return;
  NOTIFYICONDATAW nid{};
  nid.cbSize = sizeof(nid);
  nid.hWnd = main_hwnd_ != nullptr ? main_hwnd_ : GetHandle();
  nid.uID = 1;
  Shell_NotifyIconW(NIM_DELETE, &nid);
  tray_icon_added_ = false;
}

void FlutterWindow::NotifyMainWindowShown() {
  if (!bridge_channel_) return;
  const unsigned long long now = GetTickCount64();
  if (now - last_show_notify_ms_ < 500) return;
  last_show_notify_ms_ = now;
  bridge_channel_->InvokeMethod(
      "mainWindowBecameVisible",
      std::make_unique<EncodableValue>(EncodableMap()));
}

void FlutterWindow::RestoreMainWindow() {
  HWND hwnd = main_hwnd_ != nullptr ? main_hwnd_ : GetHandle();
  if (hwnd == nullptr) return;
  ShowWindow(hwnd, SW_RESTORE);
  ShowWindow(hwnd, SW_SHOW);
  SetWindowPos(hwnd, HWND_TOP, 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE);
  SetForegroundWindow(hwnd);
  NotifyMainWindowShown();
}

void FlutterWindow::OnDestroy() {
  // Stop the IPC worker threads first: joining them guarantees no
  // `OnPipeFrame` / `onHotkeyTriggered` callback runs after the channel and
  // controllers below are torn down.
  if (pipe_server_) {
    pipe_server_->Stop();
    pipe_server_.reset();
  }
  if (auto_type_) {
    auto_type_->Stop();
    auto_type_.reset();
  }
  if (auto_type_totp_) {
    auto_type_totp_->Stop();
    auto_type_totp_.reset();
  }
  picker_.reset();
  bridge_channel_.reset();

  if (flutter_controller_) {
    flutter_controller_ = nullptr;
  }

  Win32Window::OnDestroy();
}

// ---------------------------------------------------------------------------
// Native -> Dart forwarding.
// ---------------------------------------------------------------------------

void FlutterWindow::OnPipeFrame(uint64_t conn_id,
                                 const std::vector<uint8_t>& frame,
                                 uint64_t request_tag) {
  if (!bridge_channel_) return;

  EncodableMap args;
  args[EncodableValue("connId")] =
      EncodableValue(static_cast<int64_t>(conn_id));
  args[EncodableValue("requestTag")] =
      EncodableValue(static_cast<int64_t>(request_tag));
  args[EncodableValue("frame")] = EncodableValue(frame);

  // The reply (a response frame as Uint8List) arrives back on the platform
  // thread; DeliverResponse is thread-safe and ignores stale connection ids.
  bridge_channel_->InvokeMethod(
      "handleIpcFrame", std::make_unique<EncodableValue>(std::move(args)),
      std::make_unique<ReplyCallbackResult>(
          [this, conn_id, request_tag](const EncodableValue* reply) {
        if (!pipe_server_) return;
        const std::vector<uint8_t>* response =
            reply != nullptr ? std::get_if<std::vector<uint8_t>>(reply)
                             : nullptr;
          if (response != nullptr && !response->empty()) {
            pipe_server_->DeliverResponse(conn_id, request_tag, *response);
          }
        }));
}

void FlutterWindow::ShowAutoTypePicker(bool totp_only) {
  WriteAutoTypeLog(std::string("ShowAutoTypePicker enter totp=") + (totp_only ? "1" : "0"));
  if (!bridge_channel_) return;
  const HWND target = GetForegroundWindow();
  if (!picker_) {
    picker_ = std::make_unique<autotype::AutoTypePicker>(
        bridge_channel_.get(),
        [this](const std::string& entry_id, HWND target_hwnd, bool is_totp) {
          HandlePickerPick(entry_id, target_hwnd, is_totp);
        });
  }
  picker_->Show(totp_only, target, GetHandle());
}

void FlutterWindow::HandlePickerPick(const std::string& entry_id,
                                     HWND target_hwnd, bool totp_only) {
  WriteAutoTypeLog("HandlePickerPick entryId=" + entry_id);
  if (!bridge_channel_ || !auto_type_) return;
  HWND target = target_hwnd;
  if (target == nullptr || target == GetHandle() || !IsWindow(target)) {
    target = nullptr;
  }

  EncodableMap args;
  args[EncodableValue("entryId")] = EncodableValue(entry_id);
  bridge_channel_->InvokeMethod(
      "requestAutoTypeCredentials",
      std::make_unique<EncodableValue>(std::move(args)),
      std::make_unique<ReplyCallbackResult>(
          [this, target, totp_only](const EncodableValue* reply) {
            if (!auto_type_) return;
            const EncodableMap* spec =
                reply != nullptr ? std::get_if<EncodableMap>(reply) : nullptr;
            if (spec == nullptr) return;

            bp::TemplateFields fields = bp::ExtractTemplateFields(*spec);
            if (totp_only) {
              fields.tpl = "{TOTP}";
            }
            if (fields.tpl.empty()) return;

            autotype::ParseResult parsed = autotype::ParseAutoTypeSequence(
                fields.tpl, fields.username, fields.password, fields.totp);
            if (!parsed.ok || parsed.actions.empty()) return;
            pending_fill_actions_ = std::move(parsed.actions);

            // Return focus to the target app, then type on a short non-blocking
            // timer once the foreground switch has settled.
            if (target != nullptr) {
              SetForegroundWindow(target);
            }
            SetTimer(GetHandle(), kFillTimerId, 250, nullptr);
          }));
}

void FlutterWindow::RunPendingFill() {
  if (!auto_type_ || pending_fill_actions_.empty()) return;
  auto_type_->RunAgainstForeground(
      pending_fill_actions_, autotype::TargetMatcher());
  pending_fill_actions_.clear();
}

LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                              WPARAM const wparam,
                              LPARAM const lparam) noexcept {
  // Give Flutter, including plugins, an opportunity to handle window messages.
  if (flutter_controller_) {
    std::optional<LRESULT> result =
        flutter_controller_->HandleTopLevelWindowProc(hwnd, message, wparam,
                                                      lparam);
    if (result) {
      return *result;
    }
  }

  switch (message) {
    case WM_CLOSE:
      // Close button hides to system tray so hotkeys and autofill keep working.
      // Real exit is available from the tray icon right-click menu.
      if (!allow_quit_) {
        ShowWindow(hwnd, SW_HIDE);
        return 0;
      }
      break;
    case kMsgTrayIcon: {
      const UINT evt = LOWORD(lparam);
      if (evt == WM_LBUTTONUP || evt == WM_LBUTTONDBLCLK) {
        RestoreMainWindow();
      } else if (evt == WM_RBUTTONUP) {
        HMENU menu = CreatePopupMenu();
        if (menu != nullptr) {
          AppendMenuW(menu, MF_STRING, kTrayMenuOpen, L"打开松匣");
          AppendMenuW(menu, MF_STRING, kTrayMenuQuit, L"退出松匣");
          POINT pt{};
          GetCursorPos(&pt);
          SetForegroundWindow(hwnd);
          UINT cmd = TrackPopupMenu(menu,
                                    TPM_RIGHTBUTTON | TPM_RETURNCMD |
                                        TPM_NONOTIFY,
                                    pt.x, pt.y, 0, hwnd, nullptr);
          DestroyMenu(menu);
          if (cmd == kTrayMenuOpen) {
            RestoreMainWindow();
          } else if (cmd == kTrayMenuQuit) {
            allow_quit_ = true;
            DestroyWindow(hwnd);
          }
        }
      }
      return 0;
    }
    case WM_FONTCHANGE:
      flutter_controller_->engine()->ReloadSystemFonts();
      break;
    case WM_SYSCOMMAND:
      if ((wparam & 0xFFF0) == SC_RESTORE) {
        NotifyMainWindowShown();
      }
      break;
    case kMsgAutoTypeHotkey:
      WriteAutoTypeLog("MessageHandler got kMsgAutoTypeHotkey");
      ShowAutoTypePicker(wparam == 1);
      return 0;
    case WM_TIMER:
      if (wparam == kFillTimerId) {
        KillTimer(hwnd, kFillTimerId);
        RunPendingFill();
        return 0;
      }
      break;
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}
