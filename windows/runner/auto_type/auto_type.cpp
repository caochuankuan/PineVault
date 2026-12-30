#include "auto_type.h"

#include <atomic>
#include <future>
#include <mutex>
#include <thread>

#ifdef _WIN32
#include <windows.h>
#endif

namespace pinevault::autotype {

#ifdef _WIN32

// ---------------------------------------------------------------------------
// Windows implementation
// ---------------------------------------------------------------------------

struct AutoTypeController::Impl {
  HotKeyConfig config;
  TargetMatcher matcher;
  TriggerCallback on_trigger;

  std::thread worker;
  DWORD worker_tid = 0;
  HWND hwnd = nullptr;
  std::atomic<bool> running{false};

  std::mutex secret_mutex;
  std::string last_secret_utf8;

  static LRESULT CALLBACK WndProc(HWND hwnd, UINT message, WPARAM wparam,
                                  LPARAM lparam);
  void OnHotkey(WPARAM wparam);
};

namespace {

std::string WideToUtf8(const std::wstring& wide) {
  if (wide.empty()) return {};
  int len = WideCharToMultiByte(CP_UTF8, 0, wide.c_str(),
                                static_cast<int>(wide.size()), nullptr, 0,
                                nullptr, nullptr);
  std::string out(static_cast<size_t>(len), '\0');
  WideCharToMultiByte(CP_UTF8, 0, wide.c_str(), static_cast<int>(wide.size()),
                      &out[0], len, nullptr, nullptr);
  return out;
}

std::wstring Utf8ToWide(const std::string& utf8) {
  if (utf8.empty()) return {};
  int len = MultiByteToWideChar(CP_UTF8, 0, utf8.c_str(),
                                static_cast<int>(utf8.size()), nullptr, 0);
  std::wstring out(static_cast<size_t>(len), L'\0');
  MultiByteToWideChar(CP_UTF8, 0, utf8.c_str(), static_cast<int>(utf8.size()),
                      &out[0], len);
  return out;
}

std::wstring BaseName(const std::wstring& path) {
  size_t pos = path.find_last_of(L"\\/");
  return pos == std::wstring::npos ? path : path.substr(pos + 1);
}

WORD VkFor(KeyName key) {
  switch (key) {
    case KeyName::kTab: return VK_TAB;
    case KeyName::kEnter: return VK_RETURN;
    case KeyName::kSpace: return VK_SPACE;
    case KeyName::kBackspace: return VK_BACK;
    case KeyName::kEscape: return VK_ESCAPE;
  }
  return VK_RETURN;
}

void SendKey(WORD vk) {
  INPUT input[2] = {};
  input[0].type = INPUT_KEYBOARD;
  input[0].ki.wVk = vk;
  input[1].type = INPUT_KEYBOARD;
  input[1].ki.wVk = vk;
  input[1].ki.dwFlags = KEYEVENTF_KEYUP;
  SendInput(2, input, sizeof(INPUT));
}

void SendUnicode(wchar_t code_unit) {
  INPUT input[2] = {};
  input[0].type = INPUT_KEYBOARD;
  input[0].ki.wScan = code_unit;
  input[0].ki.dwFlags = KEYEVENTF_UNICODE;
  input[1].type = INPUT_KEYBOARD;
  input[1].ki.wScan = code_unit;
  input[1].ki.dwFlags = KEYEVENTF_UNICODE | KEYEVENTF_KEYUP;
  SendInput(2, input, sizeof(INPUT));
}

}  // namespace

LRESULT CALLBACK AutoTypeController::Impl::WndProc(HWND hwnd, UINT message,
                                                    WPARAM wparam,
                                                    LPARAM lparam) {
  auto* self = reinterpret_cast<Impl*>(GetWindowLongPtrW(hwnd, GWLP_USERDATA));
  if (message == WM_HOTKEY && self != nullptr) {
    self->OnHotkey(wparam);
  }
  return DefWindowProcW(hwnd, message, wparam, lparam);
}

void AutoTypeController::Impl::OnHotkey(WPARAM wparam) {
  if (!running.load()) return;
  if (static_cast<int>(wparam) != config.hotkey_id) return;
  if (on_trigger) on_trigger();
}

AutoTypeController::AutoTypeController() : impl_(new Impl) {}

AutoTypeController::~AutoTypeController() {
  Stop();
  delete impl_;
}

bool AutoTypeController::IsPlatformSupported() { return true; }

ControllerResult AutoTypeController::Start(const HotKeyConfig& config,
                                           TargetMatcher matcher,
                                           TriggerCallback on_trigger) {
  if (impl_->running.load()) {
    return {ControllerStatus::kAlreadyRunning, "controller already running"};
  }

  impl_->config = config;
  impl_->matcher = std::move(matcher);
  impl_->on_trigger = std::move(on_trigger);

  std::promise<ControllerResult> ready_promise;
  auto ready_future = ready_promise.get_future();

  impl_->worker = std::thread(
      [this, config, promise = std::move(ready_promise)]() mutable {
    impl_->worker_tid = GetCurrentThreadId();

    HMODULE instance = GetModuleHandleW(nullptr);
    WNDCLASSEXW window_class{};
    window_class.cbSize = sizeof(window_class);
    window_class.lpfnWndProc = &Impl::WndProc;
    window_class.hInstance = instance;
    window_class.lpszClassName = L"PineVaultAutoTypeHiddenWindow";
    RegisterClassExW(&window_class);

    impl_->hwnd = CreateWindowExW(0, window_class.lpszClassName, L"", 0, 0, 0,
                                   0, 0, HWND_MESSAGE, nullptr, instance, impl_);
    if (impl_->hwnd == nullptr) {
      promise.set_value({ControllerStatus::kExecutionFailed,
                         "CreateWindowEx(HWND_MESSAGE) failed: " +
                             std::to_string(GetLastError())});
      return;
    }
    SetWindowLongPtrW(impl_->hwnd, GWLP_USERDATA,
                      reinterpret_cast<LONG_PTR>(impl_));

    if (!RegisterHotKey(impl_->hwnd, config.hotkey_id, config.modifiers,
                        config.virtual_key)) {
      promise.set_value({ControllerStatus::kHotKeyRegistrationFailed,
                         "RegisterHotKey failed: " +
                             std::to_string(GetLastError())});
      DestroyWindow(impl_->hwnd);
      impl_->hwnd = nullptr;
      return;
    }

    impl_->running.store(true);
    promise.set_value({ControllerStatus::kOk, ""});

    MSG message;
    while (GetMessage(&message, nullptr, 0, 0) > 0) {
      TranslateMessage(&message);
      DispatchMessage(&message);
    }

    UnregisterHotKey(impl_->hwnd, config.hotkey_id);
    DestroyWindow(impl_->hwnd);
    impl_->hwnd = nullptr;
  });

  return ready_future.get();
}

void AutoTypeController::Stop() {
  if (impl_->running.exchange(false)) {
    PostThreadMessageW(impl_->worker_tid, WM_QUIT, 0, 0);
  }
  // Always join when the thread object is joinable; this also covers a
  // Start() failure path where the worker never entered the message loop.
  if (impl_->worker.joinable()) impl_->worker.join();
}

bool AutoTypeController::IsRunning() const {
  return impl_->running.load();
}

ControllerResult AutoTypeController::RunAgainstForeground(
    const std::vector<Action>& actions, const TargetMatcher& matcher) {
  HWND foreground = GetForegroundWindow();
  if (foreground == nullptr) {
    return {ControllerStatus::kForegroundUnavailable,
            "GetForegroundWindow returned null"};
  }

  wchar_t title_buffer[1024];
  int title_len = GetWindowTextW(foreground, title_buffer, 1024);
  std::wstring title(title_buffer, static_cast<size_t>(title_len));

  DWORD process_id = 0;
  GetWindowThreadProcessId(foreground, &process_id);

  std::wstring process_name;
  HANDLE process = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE,
                               process_id);
  if (process != nullptr) {
    wchar_t path[MAX_PATH];
    DWORD path_size = MAX_PATH;
    if (QueryFullProcessImageNameW(process, 0, path, &path_size)) {
      process_name = BaseName(std::wstring(path, path_size));
    }
    CloseHandle(process);
  }

  const std::string title_u8 = WideToUtf8(title);
  const std::string process_u8 = WideToUtf8(process_name);

  // Self-target guard: do not type into PineVault's own window.
  wchar_t self_path[MAX_PATH];
  DWORD self_len = GetModuleFileNameW(nullptr, self_path, MAX_PATH);
  if (self_len > 0) {
    std::wstring self_name = BaseName(std::wstring(self_path, self_len));
    if (!process_name.empty() &&
        _wcsicmp(process_name.c_str(), self_name.c_str()) == 0) {
      return {ControllerStatus::kSelfTarget,
              "foreground window belongs to this application"};
    }
  }

  if (matcher && !matcher(title_u8, process_u8)) {
    return {ControllerStatus::kMatcherRejected,
            "target window does not match the active entry"};
  }

  Sleep(impl_->config.startup_delay_ms);

  for (const Action& action : actions) {
    switch (action.type) {
      case ActionType::kDelay:
        Sleep(action.delay_ms);
        break;
      case ActionType::kKey:
        SendKey(VkFor(action.key));
        Sleep(impl_->config.key_delay_ms);
        break;
      case ActionType::kText: {
        std::wstring wide = Utf8ToWide(action.text);
        for (wchar_t code_unit : wide) {
          SendUnicode(code_unit);
          Sleep(impl_->config.key_delay_ms);
        }
        break;
      }
    }
  }

  return {ControllerStatus::kOk, ""};
}

void AutoTypeController::RememberClipboardSecret(const std::string& secret_utf8) {
  std::lock_guard<std::mutex> lock(impl_->secret_mutex);
  impl_->last_secret_utf8 = secret_utf8;
}

void AutoTypeController::ClearClipboardIfSecretMatches() {
  std::string secret;
  {
    std::lock_guard<std::mutex> lock(impl_->secret_mutex);
    secret = impl_->last_secret_utf8;
  }
  if (secret.empty()) return;

  if (!OpenClipboard(nullptr)) return;

  bool matches = false;
  HANDLE data_handle = GetClipboardData(CF_UNICODETEXT);
  if (data_handle != nullptr) {
    LPCWSTR data = static_cast<LPCWSTR>(GlobalLock(data_handle));
    if (data != nullptr) {
      matches = (std::wstring(data) == Utf8ToWide(secret));
      GlobalUnlock(data_handle);
    }
  }
  if (matches) {
    EmptyClipboard();
  }
  CloseClipboard();
}

#else  // !_WIN32

// ---------------------------------------------------------------------------
// Non-Windows stubs: keep the runner compiling on macOS/Linux host builds.
// ---------------------------------------------------------------------------

AutoTypeController::AutoTypeController() : impl_(nullptr) {}

AutoTypeController::~AutoTypeController() = default;

bool AutoTypeController::IsPlatformSupported() { return false; }

ControllerResult AutoTypeController::Start(const HotKeyConfig&,
                                            TargetMatcher,
                                            TriggerCallback) {
  return {ControllerStatus::kNotSupported, "not_supported_on_this_platform"};
}

void AutoTypeController::Stop() {}

bool AutoTypeController::IsRunning() const { return false; }

ControllerResult AutoTypeController::RunAgainstForeground(
    const std::vector<Action>&, const TargetMatcher&) {
  return {ControllerStatus::kNotSupported, "not_supported_on_this_platform"};
}

void AutoTypeController::RememberClipboardSecret(const std::string&) {}

void AutoTypeController::ClearClipboardIfSecretMatches() {}

#endif  // _WIN32

}  // namespace pinevault::autotype
