#ifndef RUNNER_AUTO_TYPE_AUTO_TYPE_PICKER_H_
#define RUNNER_AUTO_TYPE_AUTO_TYPE_PICKER_H_

#include <functional>
#include <string>
#include <vector>

#include <windows.h>
#include <commctrl.h>
#include <flutter/encodable_value.h>
#include <flutter/method_result.h>
#include <flutter/method_channel.h>

namespace pinevault::autotype {

// Native foreground selection popup for Auto-Type. Borderless rounded card
// window with owner-drawn chrome, search box, buttons and item rows. Entries
// matching the current browser domain or window title are sorted to the top
// and tagged with a solid "当前匹配" badge; only an explicit pick types.
class AutoTypePicker {
 public:
  struct Item {
    std::wstring id;
    std::wstring title;
    std::wstring username;
    std::vector<std::wstring> urls;
  };

  using PickCallback =
      std::function<void(const std::string& entry_id, HWND target_hwnd,
                         bool totp_only)>;

  AutoTypePicker(
      flutter::MethodChannel<flutter::EncodableValue>* channel,
      PickCallback on_pick);
  ~AutoTypePicker();

  void Show(bool totp_only, HWND target_hwnd, HWND owner_hwnd);
  void Destroy();

 private:
  static LRESULT CALLBACK StaticWndProc(HWND hwnd, UINT msg, WPARAM wparam,
                                        LPARAM lparam);
  LRESULT WndProc(HWND hwnd, UINT msg, WPARAM wparam, LPARAM lparam);

  static LRESULT CALLBACK EditSubclassProc(HWND hwnd, UINT msg, WPARAM wparam,
                                           LPARAM lparam);
  static LRESULT CALLBACK ListSubclassProc(HWND hwnd, UINT msg, WPARAM wparam,
                                           LPARAM lparam);

  void BuildControls();
  void LoadEntries();
  void ApplyFilter();
  void Unlock();
  void PickIndex(int index);
  void PickCurrentOrFirst();
  void PaintChrome(HDC hdc, HWND hwnd);
  void DrawListItem(DRAWITEMSTRUCT* dis);
  void DrawButton(DRAWITEMSTRUCT* dis, HWND hwnd);
  void SetStatusText(const std::wstring& text);
  bool IsMatchItem(const Item& item) const;

  flutter::MethodChannel<flutter::EncodableValue>* channel_;
  PickCallback on_pick_;

  HWND hwnd_ = nullptr;
  HWND owner_hwnd_ = nullptr;
  HWND target_hwnd_ = nullptr;
  HWND search_edit_ = nullptr;
  HWND password_edit_ = nullptr;
  HWND unlock_btn_ = nullptr;
  HWND refresh_btn_ = nullptr;
  HWND fill_btn_ = nullptr;
  HWND close_btn_ = nullptr;
  HWND list_box_ = nullptr;
  HFONT font_ = nullptr;
  HFONT header_font_ = nullptr;
  HFONT title_font_ = nullptr;
  HFONT sub_font_ = nullptr;
  HFONT badge_font_ = nullptr;

  WNDPROC old_edit_proc_ = nullptr;
  WNDPROC old_password_proc_ = nullptr;
  WNDPROC old_list_proc_ = nullptr;

  bool totp_only_ = false;
  bool unlocked_ = false;
  std::wstring context_text_;
  std::wstring status_text_ = L"正在读取…";
  std::wstring front_context_;
  std::wstring front_url_host_;
  std::vector<Item> all_items_;
  std::vector<Item> filtered_;
};

}  // namespace pinevault::autotype

#endif  // RUNNER_AUTO_TYPE_AUTO_TYPE_PICKER_H_
