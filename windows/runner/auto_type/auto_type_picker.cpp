#include "auto_type_picker.h"

#include <dwmapi.h>
#include <ole2.h>
#include <oleauto.h>
#include <uiautomation.h>

#include <algorithm>
#include <cwctype>
#include <fstream>
#include <string>
#include <vector>

namespace pinevault::autotype {
namespace {
void PickerLog(const std::string& m) {
  char appdata[MAX_PATH] = {};
  DWORD n = GetEnvironmentVariableA("APPDATA", appdata, MAX_PATH);
  std::string base = n > 0 ? std::string(appdata, n) : "C:\\Temp";
  CreateDirectoryA((base + "\\PineVault").c_str(), nullptr);
  std::ofstream f(base + "\\PineVault\\autotype_debug.log", std::ios::app);
  if (f) f << "[picker] " << m << "\n";
}

using flutter::EncodableList;
using flutter::EncodableMap;
using flutter::EncodableValue;

const wchar_t kPickerClassName[] = L"PineVaultAutoTypePickerWindow";
const wchar_t kPropOwnerKey[] = L"PineVaultPickerOwner";

const COLORREF kBgColor = RGB(246, 247, 249);
const COLORREF kBrandColor = RGB(26, 86, 83);

RECT SearchContainerRect() { return RECT{16, 70, 480, 106}; }
RECT StatusTextRect() { return RECT{22, 115, 250, 145}; }

class PickerReplyResult : public flutter::MethodResult<EncodableValue> {
 public:
  explicit PickerReplyResult(std::function<void(const EncodableValue*)> cb)
      : cb_(std::move(cb)) {}

 protected:
  void SuccessInternal(const EncodableValue* result) override { cb_(result); }
  void ErrorInternal(const std::string&, const std::string&,
                     const EncodableValue*) override { cb_(nullptr); }
  void NotImplementedInternal() override { cb_(nullptr); }

 private:
  std::function<void(const EncodableValue*)> cb_;
};

std::wstring ToLower(std::wstring s) {
  std::transform(s.begin(), s.end(), s.begin(),
                 [](wchar_t c) { return static_cast<wchar_t>(std::towlower(c)); });
  return s;
}

std::string ToUtf8(const std::wstring& w) {
  if (w.empty()) return "";
  int n = WideCharToMultiByte(CP_UTF8, 0, w.data(), static_cast<int>(w.size()),
                              nullptr, 0, nullptr, nullptr);
  if (n <= 0) return "";
  std::string s(static_cast<size_t>(n), '\0');
  WideCharToMultiByte(CP_UTF8, 0, w.data(), static_cast<int>(w.size()),
                      s.data(), n, nullptr, nullptr);
  return s;
}

std::wstring Trim(const std::wstring& s) {
  size_t start = 0;
  while (start < s.size() && iswspace(s[start])) ++start;
  size_t end = s.size();
  while (end > start && iswspace(s[end - 1])) --end;
  return s.substr(start, end - start);
}

void FillRoundRect(HDC hdc, const RECT& rc, COLORREF fill, COLORREF border,
                   int radius) {
  HBRUSH br = CreateSolidBrush(fill);
  HPEN pen = CreatePen(PS_SOLID, 1, border);
  HGDIOBJ old_br = SelectObject(hdc, br);
  HGDIOBJ old_pen = SelectObject(hdc, pen);
  RoundRect(hdc, rc.left, rc.top, rc.right, rc.bottom, radius, radius);
  SelectObject(hdc, old_pen);
  SelectObject(hdc, old_br);
  DeleteObject(pen);
  DeleteObject(br);
}

bool IsHovering(HWND hwnd, const RECT& rc) {
  POINT pt{};
  GetCursorPos(&pt);
  ScreenToClient(hwnd, &pt);
  return PtInRect(&rc, pt) != FALSE;
}

std::wstring HostFromUrl(const std::wstring& raw) {
  std::wstring u = ToLower(Trim(raw));
  size_t start = 0;
  size_t scheme = u.find(L"://");
  if (scheme != std::wstring::npos) start = scheme + 3;
  size_t end = u.find_first_of(L"/?#:", start);
  std::wstring host =
      end == std::wstring::npos ? u.substr(start) : u.substr(start, end - start);
  if (host.rfind(L"www.", 0) == 0) host = host.substr(4);
  return host;
}

// Last two labels of a domain (e.g. login.example.com -> example.com).
std::wstring RootDomain(const std::wstring& host) {
  size_t last_dot = host.rfind(L'.');
  if (last_dot == std::wstring::npos || last_dot + 1 >= host.size()) return host;
  size_t prev_dot = host.rfind(L'.', last_dot - 1);
  if (prev_dot == std::wstring::npos) return host;
  return host.substr(prev_dot + 1);
}

std::wstring ReadElementValue(IUIAutomationElement* el) {
  if (el == nullptr) return L"";
  IUIAutomationValuePattern* vp = nullptr;
  std::wstring out;
  if (SUCCEEDED(el->GetCurrentPatternAs(
          UIA_ValuePatternId, IID_IUIAutomationValuePattern,
          reinterpret_cast<void**>(&vp))) &&
      vp != nullptr) {
    BSTR text = nullptr;
    if (SUCCEEDED(vp->get_CurrentValue(&text)) && text != nullptr) {
      out = text;
      SysFreeString(text);
    }
    vp->Release();
  }
  return out;
}

bool LooksLikeUrlText(const std::wstring& s) {
  if (s.size() < 4 || s.find(L' ') != std::wstring::npos) return false;
  return s.find(L"://") != std::wstring::npos ||
         s.find(L"www.") == 0 || s.find(L'.') != std::wstring::npos;
}

// Read the browser address bar URL via UI Automation for domain matching.
// Chromium keeps its full UIA tree disabled until WM_GETOBJECT(OBJID_CLIENT)
// is sent, and fills the address bar shortly after activation.
std::wstring ReadBrowserAddressBar(HWND hwnd) {
  if (hwnd == nullptr || !IsWindow(hwnd)) return L"";

  DWORD_PTR msg_res = 0;
  SendMessageTimeoutW(hwnd, WM_GETOBJECT, 0,
                      static_cast<LPARAM>(OBJID_CLIENT),
                      SMTO_ABORTIFHUNG, 300, &msg_res);

  HRESULT init_hr = CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);
  const bool should_uninit = SUCCEEDED(init_hr);
  std::wstring url;

  IUIAutomation* uia = nullptr;
  HRESULT hr = CoCreateInstance(CLSID_CUIAutomation8, nullptr,
                                CLSCTX_INPROC_SERVER, IID_IUIAutomation,
                                reinterpret_cast<void**>(&uia));
  if (SUCCEEDED(hr) && uia != nullptr) {
    IUIAutomationElement* root = nullptr;
    if (SUCCEEDED(uia->ElementFromHandle(hwnd, &root)) && root != nullptr) {
      VARIANT val;
      VariantInit(&val);
      val.vt = VT_I4;
      val.lVal = UIA_EditControlTypeId;
      IUIAutomationCondition* type_cond = nullptr;
      uia->CreatePropertyCondition(UIA_ControlTypePropertyId, val, &type_cond);

      VariantClear(&val);
      VariantInit(&val);
      val.vt = VT_BSTR;
      val.bstrVal = SysAllocString(L"addressEdit");
      IUIAutomationCondition* id_cond = nullptr;
      uia->CreatePropertyCondition(UIA_AutomationIdPropertyId, val, &id_cond);

      IUIAutomationCondition* and_cond = nullptr;
      if (type_cond != nullptr && id_cond != nullptr) {
        uia->CreateAndCondition(type_cond, id_cond, &and_cond);
      }
      VariantClear(&val);

      for (int attempt = 0; attempt < 5 && url.empty(); ++attempt) {
        if (attempt > 0) Sleep(90);

        if (and_cond != nullptr) {
          IUIAutomationElement* edit_el = nullptr;
          if (SUCCEEDED(root->FindFirst(TreeScope_Descendants, and_cond,
                                       &edit_el)) &&
              edit_el != nullptr) {
            url = Trim(ReadElementValue(edit_el));
            edit_el->Release();
          }
        }

        // Fallback for Chromium forks whose address bar AutomationId differs.
        if (url.empty() && type_cond != nullptr) {
          IUIAutomationElementArray* arr = nullptr;
          if (SUCCEEDED(root->FindAll(TreeScope_Descendants, type_cond, &arr)) &&
              arr != nullptr) {
            int count = 0;
            arr->get_Length(&count);
            const int limit = count < 12 ? count : 12;
            for (int i = 0; i < limit && url.empty(); ++i) {
              IUIAutomationElement* el = nullptr;
              if (SUCCEEDED(arr->GetElement(i, &el)) && el != nullptr) {
                std::wstring v = Trim(ReadElementValue(el));
                if (LooksLikeUrlText(v)) url = v;
                el->Release();
              }
            }
            arr->Release();
          }
        }
      }
      PickerLog("ReadBrowserAddressBar result url_size=" +
                std::to_string(url.size()) + " url=" + ToUtf8(url));

      if (and_cond != nullptr) and_cond->Release();
      if (id_cond != nullptr) id_cond->Release();
      if (type_cond != nullptr) type_cond->Release();
      root->Release();
    }
    uia->Release();
  }
  if (should_uninit) CoUninitialize();
  return url;
}

}  // namespace

AutoTypePicker::AutoTypePicker(
    flutter::MethodChannel<flutter::EncodableValue>* channel,
    PickCallback on_pick)
    : channel_(channel), on_pick_(std::move(on_pick)) {}

AutoTypePicker::~AutoTypePicker() {
  Destroy();
}

void AutoTypePicker::Show(bool totp_only, HWND target_hwnd, HWND owner_hwnd) {
  totp_only_ = totp_only;
  owner_hwnd_ = owner_hwnd;
  // Keep the previous non-self target when re-triggered from the picker itself.
  if (target_hwnd != nullptr && target_hwnd != hwnd_ &&
      target_hwnd != owner_hwnd_) {
    target_hwnd_ = target_hwnd;
  } else if (target_hwnd_ == nullptr) {
    target_hwnd_ = target_hwnd;
  }

  wchar_t title_buf[512] = {};
  std::wstring win_title;
  if (target_hwnd_ != nullptr && IsWindow(target_hwnd_)) {
    int len = GetWindowTextW(target_hwnd_, title_buf, 511);
    if (len > 0) win_title.assign(title_buf, static_cast<size_t>(len));
  }
  front_context_ = ToLower(win_title);
  front_url_host_ = HostFromUrl(ReadBrowserAddressBar(target_hwnd_));

  context_text_ = win_title.empty() ? L"当前窗口：（未识别标题）"
                                    : L"当前窗口：" + win_title;
  if (!front_url_host_.empty()) {
    context_text_ += L"（" + front_url_host_ + L"）";
  }

  const wchar_t* title =
      totp_only_ ? L"松匣 · 选择 TOTP 验证码" : L"松匣 · 选择填充条目";

  if (hwnd_ != nullptr && IsWindow(hwnd_)) {
    LoadEntries();
    ShowWindow(hwnd_, SW_SHOW);
    SetWindowPos(hwnd_, HWND_TOPMOST, 0, 0, 0, 0,
                 SWP_NOMOVE | SWP_NOSIZE | SWP_SHOWWINDOW);
    SetForegroundWindow(hwnd_);
    SetFocus(search_edit_);
    InvalidateRect(hwnd_, nullptr, FALSE);
    return;
  }

  WNDCLASSEXW wc{};
  wc.cbSize = sizeof(wc);
  wc.lpfnWndProc = &AutoTypePicker::StaticWndProc;
  wc.hInstance = GetModuleHandleW(nullptr);
  wc.lpszClassName = kPickerClassName;
  wc.hCursor = LoadCursorW(nullptr, IDC_ARROW);
  wc.hbrBackground = nullptr;
  RegisterClassExW(&wc);

  // WS_POPUP removes the native title bar; WS_THICKFRAME lets DWM draw the
  // drop shadow and Win11 rounded corners (WM_NCCALCSIZE strips non-client area).
  const DWORD style = WS_POPUP | WS_THICKFRAME;
  const int w = 496;
  const int h = 560;
  const int x = (GetSystemMetrics(SM_CXSCREEN) - w) / 2;
  const int y = (GetSystemMetrics(SM_CYSCREEN) - h) / 2;

  hwnd_ = CreateWindowExW(WS_EX_TOPMOST | WS_EX_TOOLWINDOW, kPickerClassName,
                          title, style, x, y, w, h, nullptr, nullptr,
                          wc.hInstance, this);
  if (hwnd_ == nullptr) {
    PickerLog("CreateWindowExW FAILED err=" + std::to_string(GetLastError()));
    return;
  }
#ifndef DWMWA_WINDOW_CORNER_PREFERENCE
#define DWMWA_WINDOW_CORNER_PREFERENCE 33
#endif
  DWORD corner = 2;  // DWMWCP_ROUND on Windows 11; ignored on Windows 10
  DwmSetWindowAttribute(hwnd_, DWMWA_WINDOW_CORNER_PREFERENCE, &corner,
                        sizeof(corner));

  BuildControls();
  LoadEntries();
  ShowWindow(hwnd_, SW_SHOW);
  SetForegroundWindow(hwnd_);
  SetFocus(search_edit_);
  InvalidateRect(hwnd_, nullptr, FALSE);
}

void AutoTypePicker::Destroy() {
  if (hwnd_ != nullptr) {
    if (old_edit_proc_ != nullptr && search_edit_ != nullptr) {
      SetWindowLongPtrW(search_edit_, GWLP_WNDPROC,
                        reinterpret_cast<LONG_PTR>(old_edit_proc_));
      old_edit_proc_ = nullptr;
    }
    if (old_password_proc_ != nullptr && password_edit_ != nullptr) {
      SetWindowLongPtrW(password_edit_, GWLP_WNDPROC,
                        reinterpret_cast<LONG_PTR>(old_password_proc_));
      old_password_proc_ = nullptr;
    }
    if (old_list_proc_ != nullptr && list_box_ != nullptr) {
      SetWindowLongPtrW(list_box_, GWLP_WNDPROC,
                        reinterpret_cast<LONG_PTR>(old_list_proc_));
      old_list_proc_ = nullptr;
    }
    DestroyWindow(hwnd_);
    hwnd_ = nullptr;
  }
  if (font_ != nullptr) { DeleteObject(font_); font_ = nullptr; }
  if (header_font_ != nullptr) { DeleteObject(header_font_); header_font_ = nullptr; }
  if (title_font_ != nullptr) { DeleteObject(title_font_); title_font_ = nullptr; }
  if (sub_font_ != nullptr) { DeleteObject(sub_font_); sub_font_ = nullptr; }
  if (badge_font_ != nullptr) { DeleteObject(badge_font_); badge_font_ = nullptr; }
  search_edit_ = password_edit_ = unlock_btn_ = refresh_btn_ = fill_btn_ =
      close_btn_ = list_box_ = nullptr;
}

void AutoTypePicker::BuildControls() {
  HINSTANCE inst = GetModuleHandleW(nullptr);
  font_ = CreateFontW(-14, 0, 0, 0, FW_NORMAL, FALSE, FALSE, FALSE,
                      DEFAULT_CHARSET, OUT_DEFAULT_PRECIS, CLIP_DEFAULT_PRECIS,
                      CLEARTYPE_QUALITY, DEFAULT_PITCH, L"Microsoft YaHei UI");
  header_font_ = CreateFontW(-17, 0, 0, 0, 600, FALSE, FALSE, FALSE,
                            DEFAULT_CHARSET, OUT_DEFAULT_PRECIS,
                            CLIP_DEFAULT_PRECIS, CLEARTYPE_QUALITY,
                            DEFAULT_PITCH, L"Microsoft YaHei UI");
  title_font_ = CreateFontW(-15, 0, 0, 0, 600, FALSE, FALSE, FALSE,
                            DEFAULT_CHARSET, OUT_DEFAULT_PRECIS,
                            CLIP_DEFAULT_PRECIS, CLEARTYPE_QUALITY,
                            DEFAULT_PITCH, L"Microsoft YaHei UI");
  sub_font_ = CreateFontW(-13, 0, 0, 0, FW_NORMAL, FALSE, FALSE, FALSE,
                          DEFAULT_CHARSET, OUT_DEFAULT_PRECIS,
                          CLIP_DEFAULT_PRECIS, CLEARTYPE_QUALITY,
                          DEFAULT_PITCH, L"Microsoft YaHei UI");
  badge_font_ = CreateFontW(-12, 0, 0, 0, 600, FALSE, FALSE, FALSE,
                            DEFAULT_CHARSET, OUT_DEFAULT_PRECIS,
                            CLIP_DEFAULT_PRECIS, CLEARTYPE_QUALITY,
                            DEFAULT_PITCH, L"Microsoft YaHei UI");

  auto make_ctrl = [&](const wchar_t* cls, const wchar_t* text, DWORD style,
                       int x, int y, int w, int h, int id) {
    HWND c = CreateWindowExW(0, cls, text, style | WS_CHILD | WS_VISIBLE, x, y, w,
                             h, hwnd_,
                             reinterpret_cast<HMENU>(static_cast<INT_PTR>(id)),
                             inst, nullptr);
    if (font_ != nullptr) {
      SendMessageW(c, WM_SETFONT, reinterpret_cast<WPARAM>(font_), TRUE);
    }
    return c;
  };

  close_btn_ = make_ctrl(L"BUTTON", L"×", BS_OWNERDRAW | WS_TABSTOP,
                         448, 14, 32, 30, 105);
  search_edit_ = make_ctrl(
      L"EDIT", L"", ES_AUTOHSCROLL | WS_TABSTOP, 28, 75, 440, 26, 101);
  SendMessageW(search_edit_, WM_SETFONT, reinterpret_cast<WPARAM>(font_), TRUE);
  SendMessageW(search_edit_, EM_SETCUEBANNER, TRUE,
               reinterpret_cast<LPARAM>(L"搜索标题、用户名或网址（回车填入）"));
  old_edit_proc_ = reinterpret_cast<WNDPROC>(GetWindowLongPtrW(
      search_edit_, GWLP_WNDPROC));
  SetPropW(search_edit_, kPropOwnerKey, this);
  SetWindowLongPtrW(search_edit_, GWLP_WNDPROC,
                    reinterpret_cast<LONG_PTR>(&AutoTypePicker::EditSubclassProc));

  password_edit_ = make_ctrl(
      L"EDIT", L"", ES_PASSWORD | ES_AUTOHSCROLL | WS_TABSTOP, 28, 75, 440, 26,
      106);
  SendMessageW(password_edit_, WM_SETFONT, reinterpret_cast<WPARAM>(font_), TRUE);
  SendMessageW(password_edit_, EM_SETCUEBANNER, TRUE,
               reinterpret_cast<LPARAM>(L"输入主密码解锁密码库（回车确认）"));
  old_password_proc_ = reinterpret_cast<WNDPROC>(
      GetWindowLongPtrW(password_edit_, GWLP_WNDPROC));
  SetPropW(password_edit_, kPropOwnerKey, this);
  SetWindowLongPtrW(
      password_edit_, GWLP_WNDPROC,
      reinterpret_cast<LONG_PTR>(&AutoTypePicker::EditSubclassProc));
  ShowWindow(password_edit_, SW_HIDE);

  unlock_btn_ = make_ctrl(L"BUTTON", L"解锁", BS_OWNERDRAW | WS_TABSTOP, 256,
                          115, 68, 30, 201);
  refresh_btn_ = make_ctrl(L"BUTTON", L"刷新", BS_OWNERDRAW | WS_TABSTOP, 332,
                           115, 68, 30, 202);
  fill_btn_ = make_ctrl(L"BUTTON", L"填入", BS_OWNERDRAW | WS_TABSTOP, 408,
                        115, 72, 30, 203);

  list_box_ = make_ctrl(
      L"LISTBOX", L"",
      LBS_NOTIFY | LBS_NOINTEGRALHEIGHT | LBS_OWNERDRAWFIXED | WS_VSCROLL |
          WS_TABSTOP,
      22, 162, 452, 376, 301);
  SendMessageW(list_box_, LB_SETITEMHEIGHT, 0, 62);
  old_list_proc_ = reinterpret_cast<WNDPROC>(GetWindowLongPtrW(list_box_,
                                                               GWLP_WNDPROC));
  SetPropW(list_box_, kPropOwnerKey, this);
  SetWindowLongPtrW(list_box_, GWLP_WNDPROC,
                    reinterpret_cast<LONG_PTR>(&AutoTypePicker::ListSubclassProc));
}

bool AutoTypePicker::IsMatchItem(const Item& item) const {
  // 1. Domain match against the foreground browser URL (strongest signal).
  if (!front_url_host_.empty()) {
    for (const std::wstring& u : item.urls) {
      std::wstring h = HostFromUrl(u);
      if (h.empty()) continue;
      if (h == front_url_host_) return true;
      const std::wstring root = RootDomain(h);
      if (root.size() >= 4 && root == RootDomain(front_url_host_)) return true;
    }
  }
  // 2. Fallback: window title contains the entry title (>= 2 chars).
  std::wstring t = Trim(item.title);
  if (t.size() >= 2 && !front_context_.empty() &&
      front_context_.find(ToLower(t)) != std::wstring::npos) {
    return true;
  }
  return false;
}

void AutoTypePicker::SetStatusText(const std::wstring& text) {
  status_text_ = text;
  if (hwnd_ != nullptr && IsWindow(hwnd_)) {
    RECT r = StatusTextRect();
    InvalidateRect(hwnd_, &r, FALSE);
  }
}

void AutoTypePicker::LoadEntries() {
  if (channel_ == nullptr) return;
  SetStatusText(L"正在加载密码库条目…");
  EncodableMap args;
  args[EncodableValue("onlyTotp")] = EncodableValue(totp_only_);
  channel_->InvokeMethod(
      "listAutoTypeEntries", std::make_unique<EncodableValue>(std::move(args)),
      std::make_unique<PickerReplyResult>(
          [this](const EncodableValue* reply) {
            if (hwnd_ == nullptr || !IsWindow(hwnd_)) return;
            const EncodableMap* map =
                reply != nullptr ? std::get_if<EncodableMap>(reply) : nullptr;
            bool is_unlocked = false;
            all_items_.clear();
            if (map != nullptr) {
              auto it = map->find(EncodableValue("unlocked"));
              if (it != map->end()) {
                if (const bool* b = std::get_if<bool>(&it->second)) is_unlocked = *b;
              }
              auto it_items = map->find(EncodableValue("items"));
              if (it_items != map->end()) {
                if (const EncodableList* list =
                        std::get_if<EncodableList>(&it_items->second)) {
                  for (const EncodableValue& v : *list) {
                    const EncodableMap* m = std::get_if<EncodableMap>(&v);
                    if (m == nullptr) continue;
                    auto read_str = [&](const char* key) -> std::wstring {
                      auto it_s = m->find(EncodableValue(key));
                      if (it_s == m->end()) return L"";
                      const std::string* s = std::get_if<std::string>(&it_s->second);
                      if (s == nullptr || s->empty()) return L"";
                      int n = MultiByteToWideChar(CP_UTF8, 0, s->data(),
                                                  static_cast<int>(s->size()),
                                                  nullptr, 0);
                      if (n <= 0) return L"";
                      std::wstring w(static_cast<size_t>(n), L'\0');
                      MultiByteToWideChar(CP_UTF8, 0, s->data(),
                                          static_cast<int>(s->size()), w.data(),
                                          n);
                      return w;
                    };
                    Item item;
                    item.id = read_str("id");
                    item.title = read_str("title");
                    item.username = read_str("username");
                    auto it_urls = m->find(EncodableValue("urls"));
                    if (it_urls != m->end()) {
                      if (const EncodableList* urls_list =
                              std::get_if<EncodableList>(&it_urls->second)) {
                        for (const EncodableValue& uv : *urls_list) {
                          if (const std::string* us =
                                  std::get_if<std::string>(&uv)) {
                            int n = MultiByteToWideChar(
                                CP_UTF8, 0, us->data(),
                                static_cast<int>(us->size()), nullptr, 0);
                            if (n > 0) {
                              std::wstring w(static_cast<size_t>(n), L'\0');
                              MultiByteToWideChar(
                                  CP_UTF8, 0, us->data(),
                                  static_cast<int>(us->size()), w.data(), n);
                              item.urls.push_back(std::move(w));
                            }
                          }
                        }
                      }
                    }
                    all_items_.push_back(std::move(item));
                  }
                }
              }
            }
            unlocked_ = is_unlocked;
            PickerLog(std::string("listAutoTypeEntries unlocked=") +
                      (is_unlocked ? "1" : "0") + " count=" +
                      std::to_string(all_items_.size()) + " front_host=" +
                      ToUtf8(front_url_host_));
            ApplyFilter();
          }));
}

void AutoTypePicker::Unlock() {
  if (channel_ == nullptr) return;
  wchar_t pwbuf[256] = {};
  if (password_edit_ != nullptr &&
      IsWindowVisible(password_edit_)) {
    GetWindowTextW(password_edit_, pwbuf, 255);
    SetWindowTextW(password_edit_, L"");
  }
  std::wstring pwd(pwbuf);
  SecureZeroMemory(pwbuf, sizeof(pwbuf));

  EnableWindow(unlock_btn_, FALSE);
  if (!pwd.empty()) {
    SetStatusText(L"正在验证主密码…");
    EncodableMap args;
    args[EncodableValue("password")] = EncodableValue(ToUtf8(pwd));
    pwd.clear();
    channel_->InvokeMethod(
        "unlockVaultWithPassword",
        std::make_unique<EncodableValue>(std::move(args)),
        std::make_unique<PickerReplyResult>(
            [this](const EncodableValue*) {
              if (hwnd_ == nullptr || !IsWindow(hwnd_)) return;
              EnableWindow(unlock_btn_, TRUE);
              LoadEntries();
            }));
    return;
  }
  pwd.clear();

  // Empty password input: try system device unlock (Windows Hello) if enabled.
  SetStatusText(L"正在验证解锁…");
  channel_->InvokeMethod(
      "unlockVaultForAutoType",
      std::make_unique<EncodableValue>(EncodableMap()),
      std::make_unique<PickerReplyResult>(
          [this](const EncodableValue*) {
            if (hwnd_ == nullptr || !IsWindow(hwnd_)) return;
            EnableWindow(unlock_btn_, TRUE);
            LoadEntries();
          }));
}

void AutoTypePicker::ApplyFilter() {
  wchar_t qbuf[256] = {};
  if (search_edit_ != nullptr) {
    GetWindowTextW(search_edit_, qbuf, 255);
  }
  const std::wstring query = ToLower(Trim(qbuf));

  filtered_.clear();
  for (const Item& item : all_items_) {
    if (query.empty()) {
      filtered_.push_back(item);
    } else if (ToLower(item.title).find(query) != std::wstring::npos ||
               ToLower(item.username).find(query) != std::wstring::npos) {
      filtered_.push_back(item);
    }
  }

  if (!filtered_.empty()) {
    std::stable_sort(filtered_.begin(), filtered_.end(),
                     [this](const Item& a, const Item& b) {
      return IsMatchItem(a) && !IsMatchItem(b);
    });
  }

  SendMessageW(list_box_, LB_RESETCONTENT, 0, 0);
  if (!unlocked_) {
    if (password_edit_ != nullptr) {
      ShowWindow(password_edit_, SW_SHOW);
      SetFocus(password_edit_);
    }
    if (search_edit_ != nullptr) ShowWindow(search_edit_, SW_HIDE);
    SetStatusText(L"密码库未解锁 · 输入主密码解锁");
    SendMessageW(list_box_, LB_ADDSTRING, 0,
                 reinterpret_cast<LPARAM>(L"未解锁"));
    InvalidateRect(hwnd_, nullptr, FALSE);
    return;
  }

  size_t match_count = 0;
  for (const Item& it : filtered_) {
    if (IsMatchItem(it)) ++match_count;
  }
  if (password_edit_ != nullptr) ShowWindow(password_edit_, SW_HIDE);
  if (search_edit_ != nullptr) ShowWindow(search_edit_, SW_SHOW);
  std::wstring status = L"共 " + std::to_wstring(filtered_.size()) + L" 项 · " +
                        std::to_wstring(match_count) + L" 项匹配当前窗口";
  SetStatusText(status);

  if (filtered_.empty()) {
    SendMessageW(list_box_, LB_ADDSTRING, 0,
                 reinterpret_cast<LPARAM>(L"空列表"));
    InvalidateRect(hwnd_, nullptr, FALSE);
    return;
  }

  for (const Item& item : filtered_) {
    std::wstring line = item.title + L"   |   " + item.username;
    SendMessageW(list_box_, LB_ADDSTRING, 0,
                 reinterpret_cast<LPARAM>(line.c_str()));
  }
  SendMessageW(list_box_, LB_SETCURSEL, 0, 0);
  InvalidateRect(hwnd_, nullptr, FALSE);
}

void AutoTypePicker::PaintChrome(HDC hdc, HWND hwnd) {
  RECT full{};
  GetClientRect(hwnd, &full);
  HBRUSH bg = CreateSolidBrush(kBgColor);
  FillRect(hdc, &full, bg);
  DeleteObject(bg);

  SetBkMode(hdc, TRANSPARENT);

  // Brand mark at top-left: rounded brand square with a small pine dot accent.
  RECT logo_rc{22, 15, 46, 39};
  FillRoundRect(hdc, logo_rc, kBrandColor, kBrandColor, 8);
  SelectObject(hdc, font_);
  SetTextColor(hdc, RGB(255, 255, 255));
  DrawTextW(hdc, L"松", 1, &logo_rc, DT_CENTER | DT_VCENTER | DT_SINGLELINE);

  SelectObject(hdc, header_font_);
  SetTextColor(hdc, RGB(22, 32, 46));
  RECT title_rc{56, 14, 420, 40};
  DrawTextW(hdc, totp_only_ ? L"松匣 · 动态验证码" : L"松匣 · 自动填充", -1,
            &title_rc, DT_LEFT | DT_VCENTER | DT_SINGLELINE);

  // Context line under the title (shows target window and detected host).
  SelectObject(hdc, sub_font_);
  SetTextColor(hdc, RGB(112, 122, 136));
  RECT ctx_rc{22, 43, 474, 65};
  DrawTextW(hdc, context_text_.c_str(), -1, &ctx_rc,
            DT_LEFT | DT_VCENTER | DT_SINGLELINE | DT_END_ELLIPSIS);

  // Search input container card with focus-aware border.
  RECT sb_rc = SearchContainerRect();
  const bool search_focus = (GetFocus() == search_edit_);
  FillRoundRect(hdc, sb_rc, RGB(255, 255, 255),
                search_focus ? kBrandColor : RGB(214, 220, 228), 12);

  // Status text on the left of the action buttons.
  SelectObject(hdc, sub_font_);
  SetTextColor(hdc, RGB(95, 106, 122));
  RECT st_rc = StatusTextRect();
  DrawTextW(hdc, status_text_.c_str(), -1, &st_rc,
            DT_LEFT | DT_VCENTER | DT_SINGLELINE | DT_END_ELLIPSIS);

  // List card container (the ListBox child sits inside with 6px padding).
  RECT list_card{16, 156, 480, 544};
  FillRoundRect(hdc, list_card, RGB(255, 255, 255), RGB(228, 232, 238), 14);
}

void AutoTypePicker::DrawButton(DRAWITEMSTRUCT* dis, HWND hwnd) {
  if (dis == nullptr || dis->hDC == nullptr) return;
  HDC hdc = dis->hDC;
  RECT rc = dis->rcItem;

  // Paint button region with surrounding background color first.
  HBRUSH bg = CreateSolidBrush(kBgColor);
  FillRect(hdc, &rc, bg);
  DeleteObject(bg);

  SetBkMode(hdc, TRANSPARENT);
  wchar_t text[64] = {};
  GetWindowTextW(dis->hwndItem, text, 63);

  const bool hover = IsHovering(hwnd, rc);
  const bool pressed = (dis->itemState & ODS_SELECTED) != 0;
  const bool disabled = (dis->itemState & ODS_DISABLED) != 0;

  SelectObject(hdc, badge_font_);

  if (dis->CtlID == 105) {
    if (hover) {
      RECT r = rc;
      InflateRect(&r, -2, -3);
      FillRoundRect(hdc, r, RGB(232, 236, 240), RGB(232, 236, 240), 8);
    }
    SetTextColor(hdc, hover ? RGB(30, 40, 52) : RGB(100, 112, 128));
    DrawTextW(hdc, text, -1, &rc, DT_CENTER | DT_VCENTER | DT_SINGLELINE);
    return;
  }

  if (dis->CtlID == 203) {
    // Primary action "填入".
    COLORREF fill = disabled ? RGB(150, 175, 174)
                             : (pressed ? RGB(20, 68, 65) : kBrandColor);
    RECT r = rc;
    FillRoundRect(hdc, r, fill, fill, 10);
    SetTextColor(hdc, RGB(255, 255, 255));
  } else {
    // Secondary actions "解锁" / "刷新".
    COLORREF fill = hover ? RGB(240, 247, 246) : RGB(255, 255, 255);
    COLORREF border = hover ? kBrandColor : RGB(214, 220, 228);
    RECT r = rc;
    FillRoundRect(hdc, r, fill, border, 10);
    SetTextColor(hdc, disabled ? RGB(160, 168, 178) : RGB(45, 56, 70));
  }
  DrawTextW(hdc, text, -1, &rc, DT_CENTER | DT_VCENTER | DT_SINGLELINE);
}

void AutoTypePicker::DrawListItem(DRAWITEMSTRUCT* dis) {
  if (dis == nullptr || dis->hDC == nullptr) return;
  HDC hdc = dis->hDC;
  RECT rc = dis->rcItem;

  const bool is_placeholder = (!unlocked_ || filtered_.empty());
  const bool has_item = !is_placeholder &&
                        dis->itemID != static_cast<UINT>(-1) &&
                        static_cast<size_t>(dis->itemID) < filtered_.size();

  COLORREF bg = RGB(255, 255, 255);
  if (has_item && (dis->itemState & ODS_SELECTED)) {
    bg = RGB(236, 244, 243);
  }
  HBRUSH bg_brush = CreateSolidBrush(bg);
  FillRect(hdc, &rc, bg_brush);
  DeleteObject(bg_brush);

  RECT sep{rc.left + 14, rc.bottom - 1, rc.right - 14, rc.bottom};
  HBRUSH sep_brush = CreateSolidBrush(RGB(239, 242, 245));
  FillRect(hdc, &sep, sep_brush);
  DeleteObject(sep_brush);

  SetBkMode(hdc, TRANSPARENT);
  HGDIOBJ old_font = SelectObject(hdc, sub_font_);

  if (!has_item) {
    SetTextColor(hdc, RGB(120, 130, 145));
    std::wstring msg;
    if (!unlocked_) {
      msg = L"密码库未解锁：点上方「解锁」验证";
    } else if (all_items_.empty()) {
      msg = totp_only_ ? L"暂无配置了动态验证码 (TOTP) 的条目"
                       : L"暂无可用登录条目";
    } else {
      msg = L"没有匹配的搜索条目";
    }
    RECT tr{rc.left + 18, rc.top, rc.right - 14, rc.bottom};
    DrawTextW(hdc, msg.c_str(), -1, &tr,
              DT_LEFT | DT_VCENTER | DT_SINGLELINE | DT_END_ELLIPSIS);
    SelectObject(hdc, old_font);
    return;
  }

  const Item& item = filtered_[static_cast<size_t>(dis->itemID)];
  const bool is_match = IsMatchItem(item);

  // Selection accent bar (selection != match, kept visually distinct).
  if (dis->itemState & ODS_SELECTED) {
    RECT bar{rc.left, rc.top + 12, rc.left + 3, rc.bottom - 12};
    HBRUSH bar_brush = CreateSolidBrush(kBrandColor);
    FillRect(hdc, &bar, bar_brush);
    DeleteObject(bar_brush);
  }

  // Avatar block.
  RECT av{rc.left + 16, rc.top + 13, rc.left + 52, rc.top + 49};
  FillRoundRect(hdc, av, is_match ? kBrandColor : RGB(92, 112, 130),
                is_match ? kBrandColor : RGB(92, 112, 130), 12);

  SelectObject(hdc, font_);
  SetTextColor(hdc, RGB(255, 255, 255));
  wchar_t initial[2] = {L'?', L'\0'};
  if (!item.title.empty()) {
    initial[0] = static_cast<wchar_t>(towupper(item.title[0]));
  }
  DrawTextW(hdc, initial, 1, &av, DT_CENTER | DT_VCENTER | DT_SINGLELINE);

  // Title + username.
  SelectObject(hdc, title_font_);
  SetTextColor(hdc, RGB(24, 34, 48));
  RECT title_rc{rc.left + 66, rc.top + 9,
                rc.right - (is_match ? 116 : 16), rc.top + 32};
  DrawTextW(hdc, item.title.c_str(), -1, &title_rc,
            DT_LEFT | DT_VCENTER | DT_SINGLELINE | DT_END_ELLIPSIS);

  SelectObject(hdc, sub_font_);
  SetTextColor(hdc, RGB(118, 128, 142));
  RECT user_rc{rc.left + 66, rc.top + 33, rc.right - 116, rc.bottom - 6};
  std::wstring uname =
      item.username.empty() ? L"无用户名" : item.username;
  DrawTextW(hdc, uname.c_str(), -1, &user_rc,
            DT_LEFT | DT_VCENTER | DT_SINGLELINE | DT_END_ELLIPSIS);

  // Solid, high-contrast "当前匹配" pill on matched entries only.
  if (is_match) {
    RECT badge{rc.right - 104, rc.top + 18, rc.right - 16, rc.top + 44};
    FillRoundRect(hdc, badge, kBrandColor, kBrandColor, 26);

    SelectObject(hdc, badge_font_);
    SetTextColor(hdc, RGB(255, 255, 255));
    DrawTextW(hdc, L"当前匹配", -1, &badge,
              DT_CENTER | DT_VCENTER | DT_SINGLELINE);
  }

  SelectObject(hdc, old_font);
}

void AutoTypePicker::PickIndex(int index) {
  if (!unlocked_ || index < 0 ||
      index >= static_cast<int>(filtered_.size())) {
    return;
  }
  std::string utf8_id;
  const std::wstring& wid = filtered_[static_cast<size_t>(index)].id;
  if (!wid.empty()) {
    int n = WideCharToMultiByte(CP_UTF8, 0, wid.data(), static_cast<int>(wid.size()),
                                nullptr, 0, nullptr, nullptr);
    if (n > 0) {
      utf8_id.resize(static_cast<size_t>(n));
      WideCharToMultiByte(CP_UTF8, 0, wid.data(), static_cast<int>(wid.size()),
                          utf8_id.data(), n, nullptr, nullptr);
    }
  }
  if (utf8_id.empty() || on_pick_ == nullptr) return;
  const HWND target = target_hwnd_;
  const bool is_totp = totp_only_;
  // Hide first so it never overlays the target app and releases foreground.
  ShowWindow(hwnd_, SW_HIDE);
  on_pick_(utf8_id, target, is_totp);
}

void AutoTypePicker::PickCurrentOrFirst() {
  if (filtered_.empty()) return;
  LRESULT sel = SendMessageW(list_box_, LB_GETCURSEL, 0, 0);
  int idx = sel != LB_ERR ? static_cast<int>(sel) : 0;
  if (idx >= static_cast<int>(filtered_.size())) idx = 0;
  PickIndex(idx);
}

LRESULT CALLBACK AutoTypePicker::StaticWndProc(HWND hwnd, UINT msg,
                                               WPARAM wparam,
                                               LPARAM lparam) {
  AutoTypePicker* self = nullptr;
  if (msg == WM_NCCREATE) {
    auto* cs = reinterpret_cast<CREATESTRUCTW*>(lparam);
    self = static_cast<AutoTypePicker*>(cs->lpCreateParams);
    SetWindowLongPtrW(hwnd, GWLP_USERDATA, reinterpret_cast<LONG_PTR>(self));
  } else {
    self = reinterpret_cast<AutoTypePicker*>(
        GetWindowLongPtrW(hwnd, GWLP_USERDATA));
  }
  if (self != nullptr) return self->WndProc(hwnd, msg, wparam, lparam);
  return DefWindowProcW(hwnd, msg, wparam, lparam);
}

LRESULT AutoTypePicker::WndProc(HWND hwnd, UINT msg, WPARAM wparam, LPARAM lparam) {
  switch (msg) {
    case WM_NCCALCSIZE:
      // Remove native non-client area (title bar/borders) while keeping DWM frame.
      if (wparam != 0) return 0;
      break;
    case WM_NCHITTEST:
      // Fixed-size popup: treat everything as client area so borders don't resize.
      return HTCLIENT;
    case WM_ERASEBKGND:
      return 1;
    case WM_PAINT: {
      PAINTSTRUCT ps{};
      HDC hdc = BeginPaint(hwnd, &ps);
      RECT rc{};
      GetClientRect(hwnd, &rc);
      HDC mem = CreateCompatibleDC(hdc);
      HBITMAP bmp = CreateCompatibleBitmap(hdc, rc.right, rc.bottom);
      HGDIOBJ old_bmp = SelectObject(mem, bmp);
      PaintChrome(mem, hwnd);
      BitBlt(hdc, 0, 0, rc.right, rc.bottom, mem, 0, 0, SRCCOPY);
      SelectObject(mem, old_bmp);
      DeleteObject(bmp);
      DeleteDC(mem);
      EndPaint(hwnd, &ps);
      return 0;
    }
    case WM_LBUTTONDOWN: {
      // Drag the borderless window by its top header area (below y=40 avoids title).
      POINT pt{static_cast<LONG>(static_cast<short>(LOWORD(lparam))),
               static_cast<LONG>(static_cast<short>(HIWORD(lparam)))};
      if (pt.y < 42) {
        ReleaseCapture();
        SendMessageW(hwnd, WM_NCLBUTTONDOWN, HTCAPTION, 0);
        return 0;
      }
      break;
    }
    case WM_DRAWITEM: {
      auto* dis = reinterpret_cast<DRAWITEMSTRUCT*>(lparam);
      if (dis != nullptr) {
        if (dis->CtlID == 301) {
          DrawListItem(dis);
          return TRUE;
        }
        if (dis->CtlID == 105 || dis->CtlID == 201 || dis->CtlID == 202 ||
            dis->CtlID == 203) {
          DrawButton(dis, hwnd);
          return TRUE;
        }
      }
      break;
    }
    case WM_CTLCOLOREDIT: {
      HDC hdc = reinterpret_cast<HDC>(wparam);
      SetBkMode(hdc, OPAQUE);
      SetBkColor(hdc, RGB(255, 255, 255));
      SetTextColor(hdc, RGB(28, 38, 52));
      static HBRUSH edit_brush = CreateSolidBrush(RGB(255, 255, 255));
      return reinterpret_cast<LRESULT>(edit_brush);
    }
    case WM_KEYDOWN:
      if (wparam == VK_ESCAPE) {
        ShowWindow(hwnd, SW_HIDE);
        return 0;
      }
      break;
  }
  switch (msg) {
    case WM_COMMAND: {
      const int id = LOWORD(wparam);
      const int code = HIWORD(wparam);
      if (id == 105 && code == BN_CLICKED) {
        ShowWindow(hwnd, SW_HIDE);
        return 0;
      }
      if (id == 201 && code == BN_CLICKED) {
        Unlock();
        return 0;
      }
      if (id == 202 && code == BN_CLICKED) {
        LoadEntries();
        return 0;
      }
      if (id == 203 && code == BN_CLICKED) {
        PickCurrentOrFirst();
        return 0;
      }
      if (id == 101 && code == EN_CHANGE) {
        ApplyFilter();
        return 0;
      }
      if (id == 101 && (code == EN_SETFOCUS || code == EN_KILLFOCUS)) {
        RECT r = SearchContainerRect();
        InvalidateRect(hwnd, &r, FALSE);
        return 0;
      }
      if (id == 301 && code == LBN_DBLCLK) {
        PickCurrentOrFirst();
        return 0;
      }
      break;
    }
    case WM_CLOSE:
      // Hide instead of destroying inside the WndProc callback so the instance
      // stays owned by FlutterWindow and can be reused safely.
      ShowWindow(hwnd, SW_HIDE);
      return 0;
  }
  return DefWindowProcW(hwnd, msg, wparam, lparam);
}

LRESULT CALLBACK AutoTypePicker::EditSubclassProc(HWND hwnd, UINT msg,
                                                  WPARAM wparam,
                                                  LPARAM lparam) {
  auto* self = static_cast<AutoTypePicker*>(
      GetPropW(hwnd, kPropOwnerKey));
  if (self != nullptr && hwnd == self->password_edit_) {
    if (msg == WM_KEYDOWN && wparam == VK_RETURN) {
      self->Unlock();
      return 0;
    }
    if (msg == WM_KEYDOWN && wparam == VK_ESCAPE && self->hwnd_ != nullptr) {
      ShowWindow(self->hwnd_, SW_HIDE);
      return 0;
    }
    if (self->old_password_proc_ != nullptr) {
      return CallWindowProcW(self->old_password_proc_, hwnd, msg, wparam,
                             lparam);
    }
  }
  if (self != nullptr && msg == WM_KEYDOWN) {
    if (wparam == VK_RETURN) {
      self->PickCurrentOrFirst();
      return 0;
    }
    if (wparam == VK_DOWN && self->list_box_ != nullptr) {
      SetFocus(self->list_box_);
      return 0;
    }
    if (wparam == VK_ESCAPE && self->hwnd_ != nullptr) {
      ShowWindow(self->hwnd_, SW_HIDE);
      return 0;
    }
  }
  if (self != nullptr && self->old_edit_proc_ != nullptr) {
    return CallWindowProcW(self->old_edit_proc_, hwnd, msg, wparam, lparam);
  }
  return DefWindowProcW(hwnd, msg, wparam, lparam);
}

LRESULT CALLBACK AutoTypePicker::ListSubclassProc(HWND hwnd, UINT msg,
                                                  WPARAM wparam,
                                                  LPARAM lparam) {
  auto* self = static_cast<AutoTypePicker*>(
      GetPropW(hwnd, kPropOwnerKey));
  if (self != nullptr && msg == WM_KEYDOWN) {
    if (wparam == VK_RETURN) {
      self->PickCurrentOrFirst();
      return 0;
    }
    if (wparam == VK_ESCAPE && self->hwnd_ != nullptr) {
      ShowWindow(self->hwnd_, SW_HIDE);
      return 0;
    }
  }
  if (self != nullptr && self->old_list_proc_ != nullptr) {
    return CallWindowProcW(self->old_list_proc_, hwnd, msg, wparam, lparam);
  }
  return DefWindowProcW(hwnd, msg, wparam, lparam);
}

}  // namespace pinevault::autotype
