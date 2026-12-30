#include "auto_type_picker.h"

#include <dwmapi.h>

#include <fstream>
#include <mutex>

#include <algorithm>
#include <cwctype>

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

std::wstring Trim(const std::wstring& s) {
  size_t start = 0;
  while (start < s.size() && iswspace(s[start])) ++start;
  size_t end = s.size();
  while (end > start && iswspace(s[end - 1])) --end;
  return s.substr(start, end - start);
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

  const wchar_t* title =
      totp_only_ ? L"松匣 · 选择 TOTP 验证码" : L"松匣 · 选择填充条目";

  if (hwnd_ != nullptr && IsWindow(hwnd_)) {
    SetWindowTextW(hwnd_, title);
    if (context_label_ != nullptr) {
      std::wstring ctx =
          win_title.empty() ? L"当前窗口：（未识别标题）" : L"当前窗口：" + win_title;
      SetWindowTextW(context_label_, ctx.c_str());
    }
    LoadEntries();
    ShowWindow(hwnd_, SW_SHOW);
    SetWindowPos(hwnd_, HWND_TOPMOST, 0, 0, 0, 0,
                 SWP_NOMOVE | SWP_NOSIZE | SWP_SHOWWINDOW);
    SetForegroundWindow(hwnd_);
    SetFocus(search_edit_);
    return;
  }

  WNDCLASSEXW wc{};
  wc.cbSize = sizeof(wc);
  wc.lpfnWndProc = &AutoTypePicker::StaticWndProc;
  wc.hInstance = GetModuleHandleW(nullptr);
  wc.lpszClassName = kPickerClassName;
  wc.hCursor = LoadCursorW(nullptr, IDC_ARROW);
  wc.hbrBackground = reinterpret_cast<HBRUSH>(COLOR_WINDOW + 1);
  RegisterClassExW(&wc);

  const DWORD style = WS_OVERLAPPED | WS_CAPTION | WS_SYSMENU;
  RECT rc{0, 0, 488, 518};
  AdjustWindowRect(&rc, style, FALSE);
  const int w = rc.right - rc.left;
  const int h = rc.bottom - rc.top;
  const int x = (GetSystemMetrics(SM_CXSCREEN) - w) / 2;
  const int y = (GetSystemMetrics(SM_CYSCREEN) - h) / 2;

  hwnd_ = CreateWindowExW(WS_EX_TOPMOST, kPickerClassName, title, style, x, y, w,
                          h, nullptr, nullptr, wc.hInstance, this);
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
  PickerLog("CreateWindowExW OK");
  BuildControls();
  SetWindowTextW(hwnd_, title);
  if (context_label_ != nullptr) {
    std::wstring ctx =
        win_title.empty() ? L"当前窗口：（未识别标题）" : L"当前窗口：" + win_title;
    SetWindowTextW(context_label_, ctx.c_str());
  }
  LoadEntries();
  ShowWindow(hwnd_, SW_SHOW);
  SetForegroundWindow(hwnd_);
  SetFocus(search_edit_);
}

void AutoTypePicker::Destroy() {
  if (hwnd_ != nullptr) {
    if (old_edit_proc_ != nullptr && search_edit_ != nullptr) {
      SetWindowLongPtrW(search_edit_, GWLP_WNDPROC,
                        reinterpret_cast<LONG_PTR>(old_edit_proc_));
      old_edit_proc_ = nullptr;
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
  if (title_font_ != nullptr) { DeleteObject(title_font_); title_font_ = nullptr; }
  if (sub_font_ != nullptr) { DeleteObject(sub_font_); sub_font_ = nullptr; }
  if (badge_font_ != nullptr) { DeleteObject(badge_font_); badge_font_ = nullptr; }
  search_edit_ = context_label_ = status_label_ = unlock_btn_ =
      refresh_btn_ = fill_btn_ = list_box_ = nullptr;
}

void AutoTypePicker::BuildControls() {
  HINSTANCE inst = GetModuleHandleW(nullptr);
  font_ = CreateFontW(-14, 0, 0, 0, FW_NORMAL, FALSE, FALSE, FALSE,
                      DEFAULT_CHARSET, OUT_DEFAULT_PRECIS, CLIP_DEFAULT_PRECIS,
                      CLEARTYPE_QUALITY, DEFAULT_PITCH, L"Microsoft YaHei UI");
  title_font_ = CreateFontW(-16, 0, 0, 0, 600, FALSE, FALSE, FALSE,
                            DEFAULT_CHARSET, OUT_DEFAULT_PRECIS,
                            CLIP_DEFAULT_PRECIS, CLEARTYPE_QUALITY,
                            DEFAULT_PITCH, L"Microsoft YaHei UI");
  sub_font_ = CreateFontW(-13, 0, 0, 0, FW_NORMAL, FALSE, FALSE, FALSE,
                          DEFAULT_CHARSET, OUT_DEFAULT_PRECIS,
                          CLIP_DEFAULT_PRECIS, CLEARTYPE_QUALITY,
                          DEFAULT_PITCH, L"Microsoft YaHei UI");
  badge_font_ = CreateFontW(-13, 0, 0, 0, 600, FALSE, FALSE, FALSE,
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

  context_label_ = make_ctrl(L"STATIC", L"", SS_LEFT | SS_ENDELLIPSIS, 18, 12,
                             452, 20, 103);
  SendMessageW(context_label_, WM_SETFONT,
               reinterpret_cast<WPARAM>(sub_font_), TRUE);

  search_edit_ = make_ctrl(
      L"EDIT", L"", ES_AUTOHSCROLL | WS_TABSTOP, 20, 40, 448, 32, 101);
  SendMessageW(search_edit_, WM_SETFONT, reinterpret_cast<WPARAM>(font_), TRUE);
  SendMessageW(search_edit_, EM_SETCUEBANNER, TRUE,
               reinterpret_cast<LPARAM>(L"搜索标题或用户名（回车填入当前选中项）"));
  old_edit_proc_ = reinterpret_cast<WNDPROC>(GetWindowLongPtrW(
      search_edit_, GWLP_WNDPROC));
  SetPropW(search_edit_, kPropOwnerKey, this);
  SetWindowLongPtrW(search_edit_, GWLP_WNDPROC,
                    reinterpret_cast<LONG_PTR>(&AutoTypePicker::EditSubclassProc));

  status_label_ = make_ctrl(L"STATIC", L"正在读取…", SS_LEFT, 18, 87, 240, 24,
                            102);
  SendMessageW(status_label_, WM_SETFONT,
               reinterpret_cast<WPARAM>(sub_font_), TRUE);
  unlock_btn_ = make_ctrl(L"BUTTON", L"解锁", BS_PUSHBUTTON | WS_TABSTOP, 264,
                          82, 64, 32, 201);
  refresh_btn_ = make_ctrl(L"BUTTON", L"刷新", BS_PUSHBUTTON | WS_TABSTOP, 336,
                           82, 64, 32, 202);
  fill_btn_ = make_ctrl(L"BUTTON", L"填入",
                        BS_DEFPUSHBUTTON | WS_TABSTOP, 408, 82, 64, 32, 203);

  list_box_ = make_ctrl(
      L"LISTBOX", L"",
      LBS_NOTIFY | LBS_NOINTEGRALHEIGHT | LBS_OWNERDRAWFIXED | WS_VSCROLL |
          WS_TABSTOP,
      18, 124, 452, 376, 301);
  SendMessageW(list_box_, LB_SETITEMHEIGHT, 0, 64);
  old_list_proc_ = reinterpret_cast<WNDPROC>(GetWindowLongPtrW(list_box_,
                                                               GWLP_WNDPROC));
  SetPropW(list_box_, kPropOwnerKey, this);
  SetWindowLongPtrW(list_box_, GWLP_WNDPROC,
                    reinterpret_cast<LONG_PTR>(&AutoTypePicker::ListSubclassProc));
}

bool AutoTypePicker::IsMatchItem(const Item& item) const {
  std::wstring t = Trim(item.title);
  if (t.size() < 2 || front_context_.empty()) return false;
  return front_context_.find(ToLower(t)) != std::wstring::npos;
}

void AutoTypePicker::LoadEntries() {
  if (channel_ == nullptr) return;
  SetWindowTextW(status_label_, L"正在加载密码库条目…");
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
                    all_items_.push_back(std::move(item));
                  }
                }
              }
            }
            unlocked_ = is_unlocked;
            PickerLog(std::string("listAutoTypeEntries unlocked=") +
                      (is_unlocked ? "1" : "0") + " count=" +
                      std::to_string(all_items_.size()));
            ApplyFilter();
          }));
}

void AutoTypePicker::Unlock() {
  if (channel_ == nullptr) return;
  SetWindowTextW(status_label_, L"正在验证解锁…");
  EnableWindow(unlock_btn_, FALSE);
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
    SetWindowTextW(status_label_, L"密码库未解锁（点「解锁」验证）");
    SendMessageW(list_box_, LB_ADDSTRING, 0,
                 reinterpret_cast<LPARAM>(
                     L"密码库未解锁：点上方「解锁」验证，或到主窗口输主密码后点「刷新」"));
    return;
  }

  size_t match_count = 0;
  for (const Item& it : filtered_) {
    if (IsMatchItem(it)) ++match_count;
  }
  std::wstring status = L"已解锁 · 共 " +
                        std::to_wstring(filtered_.size()) + L" 项";
  if (match_count > 0) {
    status += L"（" + std::to_wstring(match_count) + L" 匹配）";
  }
  SetWindowTextW(status_label_, status.c_str());

  if (filtered_.empty()) {
    const wchar_t* empty_msg =
        all_items_.empty()
            ? (totp_only_ ? L"暂无配置了动态验证码(TOTP)的条目" : L"暂无可用登录条目")
            : L"没有匹配的条目";
    SendMessageW(list_box_, LB_ADDSTRING, 0,
                 reinterpret_cast<LPARAM>(empty_msg));
    return;
  }

  for (const Item& item : filtered_) {
    std::wstring line = item.title + L"   |   " + item.username;
    SendMessageW(list_box_, LB_ADDSTRING, 0,
                 reinterpret_cast<LPARAM>(line.c_str()));
  }
  SendMessageW(list_box_, LB_SETCURSEL, 0, 0);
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
    bg = RGB(230, 243, 242);
  }
  HBRUSH bg_brush = CreateSolidBrush(bg);
  FillRect(hdc, &rc, bg_brush);
  DeleteObject(bg_brush);

  // Subtle separator line at bottom of each row.
  RECT sep{rc.left + 14, rc.bottom - 1, rc.right - 14, rc.bottom};
  HBRUSH sep_brush = CreateSolidBrush(RGB(238, 241, 244));
  FillRect(hdc, &sep, sep_brush);
  DeleteObject(sep_brush);

  SetBkMode(hdc, TRANSPARENT);
  HFONT old_font = static_cast<HFONT>(SelectObject(hdc, sub_font_));

  if (!has_item) {
    SetTextColor(hdc, RGB(120, 130, 145));
    std::wstring msg;
    if (!unlocked_) {
      msg = L"密码库未解锁：点上方「解锁」验证后点「刷新」";
    } else if (all_items_.empty()) {
      msg = totp_only_ ? L"暂无配置了动态验证码 (TOTP) 的条目"
                       : L"暂无可用登录条目";
    } else {
      msg = L"没有匹配的条目";
    }
    RECT tr{rc.left + 18, rc.top, rc.right - 14, rc.bottom};
    DrawTextW(hdc, msg.c_str(), -1, &tr,
              DT_LEFT | DT_VCENTER | DT_SINGLELINE | DT_END_ELLIPSIS);
    SelectObject(hdc, old_font);
    return;
  }

  const Item& item = filtered_[dis->itemID];
  const bool is_match = IsMatchItem(item);

  if (has_item && (dis->itemState & ODS_SELECTED)) {
    RECT bar{rc.left, rc.top + 8, rc.left + 4, rc.bottom - 8};
    HBRUSH bar_brush = CreateSolidBrush(RGB(26, 86, 83));
    FillRect(hdc, &bar, bar_brush);
    DeleteObject(bar_brush);
  }

  // Rounded brand avatar square with the first letter of the title.
  RECT av{rc.left + 14, rc.top + 14, rc.left + 50, rc.top + 50};
  HBRUSH av_brush = CreateSolidBrush(RGB(30, 90, 86));
  HBRUSH old_brush = static_cast<HBRUSH>(SelectObject(hdc, av_brush));
  HPEN pen = CreatePen(PS_SOLID, 1, RGB(30, 90, 86));
  HPEN old_pen = static_cast<HPEN>(SelectObject(hdc, pen));
  RoundRect(hdc, av.left, av.top, av.right, av.bottom, 12, 12);
  SelectObject(hdc, old_brush);
  SelectObject(hdc, old_pen);
  DeleteObject(pen);
  DeleteObject(av_brush);

  SetTextColor(hdc, RGB(255, 255, 255));
  wchar_t initial[2] = {L'?', L'\0'};
  if (!item.title.empty()) {
    initial[0] = static_cast<wchar_t>(towupper(item.title[0]));
  }
  DrawTextW(hdc, initial, 1, &av, DT_CENTER | DT_VCENTER | DT_SINGLELINE);

  // Title line (bold) + username line (muted).
  SelectObject(hdc, title_font_);
  SetTextColor(hdc, RGB(28, 38, 52));
  RECT title_rc{rc.left + 64, rc.top + 10,
                rc.right - (is_match ? 122 : 16), rc.top + 32};
  DrawTextW(hdc, item.title.c_str(), -1, &title_rc,
            DT_LEFT | DT_VCENTER | DT_SINGLELINE | DT_END_ELLIPSIS);

  SelectObject(hdc, sub_font_);
  SetTextColor(hdc, RGB(115, 126, 140));
  RECT user_rc{rc.left + 64, rc.top + 34, rc.right - 122, rc.bottom - 6};
  std::wstring uname =
      item.username.empty() ? L"无用户名" : item.username;
  DrawTextW(hdc, uname.c_str(), -1, &user_rc,
            DT_LEFT | DT_VCENTER | DT_SINGLELINE | DT_END_ELLIPSIS);

  // Green badge on the right for items matching the current foreground window.
  if (is_match) {
    RECT badge{rc.right - 108, rc.top + 20, rc.right - 16, rc.top + 44};
    HBRUSH b_brush = CreateSolidBrush(RGB(220, 252, 231));
    HPEN b_pen = CreatePen(PS_SOLID, 1, RGB(187, 247, 208));
    old_brush = static_cast<HBRUSH>(SelectObject(hdc, b_brush));
    old_pen = static_cast<HPEN>(SelectObject(hdc, b_pen));
    RoundRect(hdc, badge.left, badge.top, badge.right, badge.bottom, 12, 12);
    SelectObject(hdc, old_brush);
    SelectObject(hdc, old_pen);
    DeleteObject(b_brush);
    DeleteObject(b_pen);

    SelectObject(hdc, badge_font_);
    SetTextColor(hdc, RGB(21, 128, 61));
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
    case WM_ERASEBKGND: {
      HDC hdc = reinterpret_cast<HDC>(wparam);
      RECT r;
      GetClientRect(hwnd, &r);
      HBRUSH br = CreateSolidBrush(RGB(247, 248, 250));
      FillRect(hdc, &r, br);
      DeleteObject(br);
      return 1;
    }
    case WM_DRAWITEM: {
      auto* dis = reinterpret_cast<DRAWITEMSTRUCT*>(lparam);
      if (dis != nullptr && dis->CtlID == 301) {
        DrawListItem(dis);
        return TRUE;
      }
      break;
    }
    case WM_CTLCOLORSTATIC: {
      HDC hdc = reinterpret_cast<HDC>(wparam);
      SetBkMode(hdc, TRANSPARENT);
      SetTextColor(hdc, RGB(100, 112, 128));
      static HBRUSH bg_brush = CreateSolidBrush(RGB(247, 248, 250));
      return reinterpret_cast<LRESULT>(bg_brush);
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
