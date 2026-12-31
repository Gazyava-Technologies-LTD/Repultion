#ifndef RUNNER_FLUTTER_WINDOW_H_
#define RUNNER_FLUTTER_WINDOW_H_

#include <flutter/dart_project.h>
#include <flutter/encodable_value.h>
#include <flutter/flutter_view_controller.h>
#include <flutter/method_channel.h>
#include <flutter/standard_method_codec.h>

#include <ole2.h>
#include <shellapi.h>

#include <cstdint>
#include <memory>
#include <string>
#include <vector>

#include "win32_window.h"

constexpr const wchar_t kRepultionSingleInstanceMutexName[] =
    L"Local\\Repultion_SingleInstance_Mutex_{8F3B4D92-6C1E-4A7B-9E25-3D7A1C4E8B6F}";
constexpr const wchar_t kRepultionSingleInstanceMappingName[] =
    L"Local\\Repultion_SingleInstance_State_{8F3B4D92-6C1E-4A7B-9E25-3D7A1C4E8B6F}";
constexpr const wchar_t kRepultionActivateInstanceMessageName[] =
    L"Repultion_ActivateInstance_{8F3B4D92-6C1E-4A7B-9E25-3D7A1C4E8B6F}";
constexpr ULONG_PTR kRepultionOpenWorkspaceCopyDataTag = 0x52455057u;

struct RepultionSingleInstanceState {
  DWORD pid;
  std::uint64_t hwnd;
};

// A window that does nothing but host a Flutter view.
class FlutterWindow : public Win32Window {
 public:
  // Creates a new FlutterWindow hosting a Flutter view running |project|.
  explicit FlutterWindow(const flutter::DartProject& project);
  virtual ~FlutterWindow();

  // Notifies the focused Dart chat composer of a native paste trigger
  // (WM_PASTE or synthetic Ctrl+V from Windows Clipboard History / Win+V).
  void NotifyNativePaste();

 protected:
  // Win32Window:
  bool OnCreate() override;
  void OnDestroy() override;
  LRESULT MessageHandler(HWND window, UINT const message, WPARAM const wparam,
                         LPARAM const lparam) noexcept override;

 private:
  void RegisterNativeDropTarget();
  void UnregisterNativeDropTarget();
  void NotifyDragStateChanged(bool dragging);
  void NotifyFilesDropped(const std::vector<std::string>& paths);
  void CreateTrayIcon();
  void RemoveTrayIcon();
  void HideToTray();
  void ShowFromTray();
  void ShowTrayContextMenu();
  bool ShowTrayNotification(const std::string& title, const std::string& body,
                            bool silent = true);
  void RequestQuitFromTray();
  void ForceDestroyWindow();

  // The project to run.
  flutter::DartProject project_;

  // The Flutter instance hosted by this window.
  std::unique_ptr<flutter::FlutterViewController> flutter_controller_;

  // Native file drag-and-drop channel (IDropTarget / WM_DROPFILES -> Dart).
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> drop_channel_;
  // Native paste trigger channel (WM_PASTE / Win+V Ctrl+V -> Dart).
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> paste_channel_;
  IDropTarget* drop_target_ = nullptr;
  HWND drop_target_hwnd_ = nullptr;
  bool is_dragging_files_ = false;

  friend class FileDropTarget;

  // Native Windows System Tray channel (WM_CLOSE -> hide to tray).
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> tray_channel_;

  NOTIFYICONDATAW tray_icon_{};
  bool tray_icon_added_ = false;
  std::wstring tray_open_label_ = L"Open Repultion";
  std::wstring tray_quit_label_ = L"Quit Repultion";
  bool force_quit_ = false;
  bool quit_requested_ = false;
  bool in_tray_ = false;
  std::shared_ptr<bool> alive_;
  UINT activate_instance_message_ = 0;
  UINT taskbar_created_message_ = 0;
};

#endif  // RUNNER_FLUTTER_WINDOW_H_
