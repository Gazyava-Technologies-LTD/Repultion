#include "flutter_window.h"

#include <shellapi.h>

#include <optional>
#include <string>
#include <vector>

#include "flutter/generated_plugin_registrant.h"
#include "resource.h"

namespace {

constexpr UINT kTrayIconMessage = WM_APP + 101;
constexpr UINT kTrayMenuOpenId = 1001;
constexpr UINT kTrayMenuQuitId = 1002;
constexpr DWORD kMaxCopyDataWorkspaceBytes = 32768;

Win32Window::AppThemeMode ParseThemeMode(const std::string& mode) {
  if (mode == "dark") {
    return Win32Window::AppThemeMode::kDark;
  }
  if (mode == "light") {
    return Win32Window::AppThemeMode::kLight;
  }
  return Win32Window::AppThemeMode::kSystem;
}

std::string WideToUtf8(const std::wstring& wide) {
  if (wide.empty()) return {};
  int size_needed = WideCharToMultiByte(
      CP_UTF8, 0, wide.data(), static_cast<int>(wide.size()), nullptr, 0,
      nullptr, nullptr);
  if (size_needed <= 0) return {};
  std::string out(size_needed, '\0');
  WideCharToMultiByte(CP_UTF8, 0, wide.data(), static_cast<int>(wide.size()),
                      out.data(), size_needed, nullptr, nullptr);
  return out;
}

}  // namespace

FlutterWindow::FlutterWindow(const flutter::DartProject& project)
    : project_(project) {}

FlutterWindow::~FlutterWindow() {}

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

  // Enable native Explorer file/folder drag-and-drop into the window.
  drop_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(), "agy_client/drop",
          &flutter::StandardMethodCodec::GetInstance());
  DragAcceptFiles(GetHandle(), TRUE);

  // Native Windows System Tray integration (minimize to tray on close).
  tray_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(), "agy_client/tray",
          &flutter::StandardMethodCodec::GetInstance());
  tray_channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                 result) {
        if (call.method_name() == "hideToTray") {
          HideToTray();
          result->Success();
        } else if (call.method_name() == "showFromTray") {
          ShowFromTray();
          result->Success();
        } else if (call.method_name() == "setThemeMode") {
          const auto* mode = std::get_if<std::string>(call.arguments());
          if (mode != nullptr) {
            SetAppThemeMode(ParseThemeMode(*mode));
            result->Success();
          } else {
            result->Error("INVALID_ARGS", "Expected string theme mode");
          }
        } else if (call.method_name() == "quitApp") {
          force_quit_ = true;
          DestroyWindow(GetHandle());
          result->Success();
        } else {
          result->NotImplemented();
        }
      });
  activate_instance_message_ =
      RegisterWindowMessageW(kRepultionActivateInstanceMessageName);
  CreateTrayIcon();

  flutter_controller_->engine()->SetNextFrameCallback([&]() {
    this->Show();
  });

  // Flutter can complete the first frame before the "show window" callback is
  // registered. The following call ensures a frame is pending to ensure the
  // window is shown. It is a no-op if the first frame hasn't completed yet.
  flutter_controller_->ForceRedraw();

  return true;
}

void FlutterWindow::OnDestroy() {
  RemoveTrayIcon();
  tray_channel_.reset();
  drop_channel_.reset();
  if (flutter_controller_) {
    flutter_controller_ = nullptr;
  }

  Win32Window::OnDestroy();
}

void FlutterWindow::CreateTrayIcon() {
  if (tray_icon_added_ || !GetHandle()) return;
  ZeroMemory(&tray_icon_, sizeof(tray_icon_));
  tray_icon_.cbSize = sizeof(tray_icon_);
  tray_icon_.hWnd = GetHandle();
  tray_icon_.uID = 1;
  tray_icon_.uFlags = NIF_ICON | NIF_MESSAGE | NIF_TIP;
  tray_icon_.uCallbackMessage = kTrayIconMessage;
  tray_icon_.hIcon =
      LoadIcon(GetModuleHandle(nullptr), MAKEINTRESOURCE(IDI_APP_ICON));
  wcsncpy_s(tray_icon_.szTip, L"Repultion", _TRUNCATE);
  tray_icon_added_ = Shell_NotifyIconW(NIM_ADD, &tray_icon_) == TRUE;
}

void FlutterWindow::RemoveTrayIcon() {
  if (!tray_icon_added_) return;
  Shell_NotifyIconW(NIM_DELETE, &tray_icon_);
  tray_icon_added_ = false;
}

void FlutterWindow::HideToTray() {
  if (!GetHandle()) return;
  if (!tray_icon_added_) {
    CreateTrayIcon();
  }
  ShowWindow(GetHandle(), SW_HIDE);
  if (!in_tray_) {
    in_tray_ = true;
    if (tray_channel_) {
      tray_channel_->InvokeMethod(
          "onTrayStateChanged",
          std::make_unique<flutter::EncodableValue>(true));
    }
  }
}

void FlutterWindow::ShowFromTray() {
  if (!GetHandle()) return;
  ShowWindow(GetHandle(), SW_SHOW);
  if (IsIconic(GetHandle())) {
    ShowWindow(GetHandle(), SW_RESTORE);
  }
  BringWindowToTop(GetHandle());
  SetForegroundWindow(GetHandle());
  if (in_tray_) {
    in_tray_ = false;
    if (tray_channel_) {
      tray_channel_->InvokeMethod(
          "onTrayStateChanged",
          std::make_unique<flutter::EncodableValue>(false));
    }
  }
}

void FlutterWindow::ShowTrayContextMenu() {
  RefreshTheme();
  HMENU menu = CreatePopupMenu();
  if (!menu) return;
  AppendMenuW(menu, MF_STRING, kTrayMenuOpenId, L"Open Repultion");
  AppendMenuW(menu, MF_SEPARATOR, 0, nullptr);
  AppendMenuW(menu, MF_STRING, kTrayMenuQuitId, L"Quit Repultion");

  POINT pt;
  GetCursorPos(&pt);
  SetForegroundWindow(GetHandle());
  TrackPopupMenu(menu, TPM_RIGHTBUTTON | TPM_BOTTOMALIGN, pt.x, pt.y, 0,
                 GetHandle(), nullptr);
  PostMessage(GetHandle(), WM_NULL, 0, 0);
  DestroyMenu(menu);
}

LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                              WPARAM const wparam,
                              LPARAM const lparam) noexcept {
  if (message == WM_SETTINGCHANGE &&
      (lparam == 0 ||
       CompareStringOrdinal(reinterpret_cast<const wchar_t*>(lparam), -1,
                            L"ImmersiveColorSet", -1, TRUE) == CSTR_EQUAL)) {
    RefreshTheme();
  }

  if (activate_instance_message_ != 0 &&
      message == activate_instance_message_) {
    ShowFromTray();
    return 0;
  }

  if (message == WM_COPYDATA) {
    const auto* cds = reinterpret_cast<const COPYDATASTRUCT*>(lparam);
    if (cds != nullptr && cds->dwData == kRepultionOpenWorkspaceCopyDataTag &&
        cds->lpData != nullptr && cds->cbData > 0 &&
        cds->cbData <= kMaxCopyDataWorkspaceBytes) {
      std::string workspace(static_cast<const char*>(cds->lpData), cds->cbData);
      ShowFromTray();
      if (tray_channel_ && !workspace.empty()) {
        tray_channel_->InvokeMethod(
            "onOpenWorkspace",
            std::make_unique<flutter::EncodableValue>(workspace));
      }
      return TRUE;
    }
  }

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
      if (!force_quit_) {
        HideToTray();
        return 0;
      }
      break;

    case kTrayIconMessage: {
      const UINT ev = static_cast<UINT>(lparam);
      if (ev == WM_LBUTTONUP || ev == WM_LBUTTONDBLCLK) {
        ShowFromTray();
      } else if (ev == WM_RBUTTONUP || ev == WM_CONTEXTMENU) {
        ShowTrayContextMenu();
      }
      return 0;
    }

    case WM_COMMAND: {
      const UINT cmd = LOWORD(wparam);
      if (cmd == kTrayMenuOpenId) {
        ShowFromTray();
        return 0;
      }
      if (cmd == kTrayMenuQuitId) {
        force_quit_ = true;
        DestroyWindow(hwnd);
        return 0;
      }
      break;
    }

    case WM_DROPFILES: {
      HDROP hdrop = reinterpret_cast<HDROP>(wparam);
      UINT count = DragQueryFileW(hdrop, 0xFFFFFFFF, nullptr, 0);
      flutter::EncodableList paths;
      for (UINT i = 0; i < count; ++i) {
        UINT len = DragQueryFileW(hdrop, i, nullptr, 0);
        if (len > 0) {
          std::wstring buf(len + 1, L'\0');
          DragQueryFileW(hdrop, i, buf.data(), len + 1);
          buf.resize(len);
          paths.push_back(flutter::EncodableValue(WideToUtf8(buf)));
        }
      }
      DragFinish(hdrop);
      if (drop_channel_ && !paths.empty()) {
        drop_channel_->InvokeMethod(
            "onFilesDropped",
            std::make_unique<flutter::EncodableValue>(paths));
      }
      return 0;
    }

    case WM_FONTCHANGE:
      flutter_controller_->engine()->ReloadSystemFonts();
      break;
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}
