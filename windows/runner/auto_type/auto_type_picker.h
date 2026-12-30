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

// Native foreground selection popup for Auto-Type (Windows counterpart of the
// macOS AutoTypePickerController NSPanel). Shows matching entries first, lets
// the user search / unlock / refresh, and only types after an explicit pick.
class AutoTypePicker {
 public:
  struct Item {
    std::wstring id;
    std::wstring title;
    std::wstring username;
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
  void DrawListItem(DRAWITEMSTRUCT* dis);
  bool IsMatchItem(const Item& item) const;

  flutter::MethodChannel<flutter::EncodableValue>* channel_;
  PickCallback on_pick_;

  HWND hwnd_ = nullptr;
  HWND owner_hwnd_ = nullptr;
  HWND target_hwnd_ = nullptr;
  HWND search_edit_ = nullptr;
  HWND context_label_ = nullptr;
  HWND status_label_ = nullptr;
  HWND unlock_btn_ = nullptr;
  HWND refresh_btn_ = nullptr;
  HWND fill_btn_ = nullptr;
  HWND list_box_ = nullptr;
  HFONT font_ = nullptr;
  HFONT title_font_ = nullptr;
  HFONT sub_font_ = nullptr;
  HFONT badge_font_ = nullptr;

  WNDPROC old_edit_proc_ = nullptr;
  WNDPROC old_list_proc_ = nullptr;

  bool totp_only_ = false;
  bool unlocked_ = false;
  std::wstring front_context_;
  std::vector<Item> all_items_;
  std::vector<Item> filtered_;
};

}  // namespace pinevault::autotype

#endif  // RUNNER_AUTO_TYPE_AUTO_TYPE_PICKER_H_
