#include "flutter_window.h"

#include <flutter/method_result_functions.h>
#include <shellapi.h>
#include <shlobj.h>

#include <climits>
#include <cwchar>
#include <optional>
#include <string>
#include <vector>

#include "flutter/generated_plugin_registrant.h"
#include "resource.h"

namespace {

constexpr UINT kTrayIconMessage = WM_APP + 101;
constexpr UINT kTrayMenuOpenId = 1001;
constexpr UINT kTrayMenuQuitId = 1002;
constexpr UINT_PTR kQuitFallbackTimerId = 2;  // Keep distinct from Win32Window's kResizeTimerId (1).
constexpr UINT kQuitFallbackTimeoutMs = 3000;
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

std::wstring Utf8ToWide(const std::string& utf8) {
  if (utf8.empty() || utf8.size() > static_cast<size_t>(INT_MAX)) return {};
  int size_needed = MultiByteToWideChar(
      CP_UTF8, 0, utf8.data(), static_cast<int>(utf8.size()), nullptr, 0);
  if (size_needed <= 0) return {};
  std::wstring out(size_needed, L'\0');
  int written = MultiByteToWideChar(
      CP_UTF8, 0, utf8.data(), static_cast<int>(utf8.size()), out.data(),
      size_needed);
  if (written <= 0) return {};
  out.resize(written);
  return out;
}

template <size_t N>
void CopyTruncatedWide(wchar_t (&dest)[N], const std::wstring& src) {
  static_assert(N > 0, "Destination buffer must be non-empty");
  size_t len = src.size();
  if (len >= N) {
    len = N - 1;
    // Avoid splitting a UTF-16 surrogate pair at the truncation boundary.
    if (len > 0 && src[len - 1] >= 0xD800 && src[len - 1] <= 0xDBFF) {
      --len;
    }
  }
  if (len > 0) {
    std::wmemcpy(dest, src.data(), len);
  }
  dest[len] = L'\0';
}

std::vector<std::string> ExtractPathsFromHDrop(HDROP hdrop) {
  std::vector<std::string> paths;
  if (hdrop == nullptr) return paths;
  const UINT count = DragQueryFileW(hdrop, 0xFFFFFFFF, nullptr, 0);
  paths.reserve(count);
  for (UINT i = 0; i < count; ++i) {
    const UINT len = DragQueryFileW(hdrop, i, nullptr, 0);
    if (len > 0) {
      std::wstring buf(len + 1, L'\0');
      DragQueryFileW(hdrop, i, buf.data(), len + 1);
      buf.resize(len);
      std::string utf8 = WideToUtf8(buf);
      if (!utf8.empty()) {
        paths.push_back(std::move(utf8));
      }
    }
  }
  return paths;
}

}  // namespace

class FileDropTarget final : public IDropTarget {
 public:
  FileDropTarget(FlutterWindow* window, std::shared_ptr<bool> alive)
      : window_(window), alive_(std::move(alive)) {}

  // IUnknown:
  HRESULT STDMETHODCALLTYPE QueryInterface(REFIID riid,
                                           void** ppv_object) override {
    if (ppv_object == nullptr) return E_POINTER;
    if (IsEqualIID(riid, IID_IUnknown) || IsEqualIID(riid, IID_IDropTarget)) {
      *ppv_object = static_cast<IDropTarget*>(this);
      AddRef();
      return S_OK;
    }
    *ppv_object = nullptr;
    return E_NOINTERFACE;
  }

  ULONG STDMETHODCALLTYPE AddRef() override {
    return static_cast<ULONG>(InterlockedIncrement(&ref_count_));
  }

  ULONG STDMETHODCALLTYPE Release() override {
    const ULONG count = static_cast<ULONG>(InterlockedDecrement(&ref_count_));
    if (count == 0) {
      delete this;
    }
    return count;
  }

  // IDropTarget:
  HRESULT STDMETHODCALLTYPE DragEnter(IDataObject* data_obj, DWORD /*grf_key*/,
                                      POINTL /*pt*/,
                                      DWORD* pdw_effect) override {
    accept_ = HasFiles(data_obj);
    if (pdw_effect != nullptr) {
      *pdw_effect = accept_ ? DROPEFFECT_COPY : DROPEFFECT_NONE;
    }
    if (accept_ && alive_ && *alive_ && window_ != nullptr) {
      window_->NotifyDragStateChanged(true);
    }
    return S_OK;
  }

  HRESULT STDMETHODCALLTYPE DragOver(DWORD /*grf_key*/, POINTL /*pt*/,
                                     DWORD* pdw_effect) override {
    if (pdw_effect != nullptr) {
      *pdw_effect = accept_ ? DROPEFFECT_COPY : DROPEFFECT_NONE;
    }
    return S_OK;
  }

  HRESULT STDMETHODCALLTYPE DragLeave() override {
    const bool was_accept = accept_;
    accept_ = false;
    if (was_accept && alive_ && *alive_ && window_ != nullptr) {
      window_->NotifyDragStateChanged(false);
    }
    return S_OK;
  }

  HRESULT STDMETHODCALLTYPE Drop(IDataObject* data_obj, DWORD /*grf_key*/,
                                 POINTL /*pt*/, DWORD* pdw_effect) override {
    const bool had_files = HasFiles(data_obj);
    accept_ = false;
    if (alive_ && *alive_ && window_ != nullptr) {
      window_->NotifyDragStateChanged(false);
    }
    if (!had_files) {
      if (pdw_effect != nullptr) *pdw_effect = DROPEFFECT_NONE;
      return S_OK;
    }
    FORMATETC fmt = {CF_HDROP, nullptr, DVASPECT_CONTENT, -1, TYMED_HGLOBAL};
    STGMEDIUM stg{};
    if (SUCCEEDED(data_obj->GetData(&fmt, &stg))) {
      std::vector<std::string> paths;
      if (stg.tymed == TYMED_HGLOBAL && stg.hGlobal != nullptr) {
        // CF_HDROP's STGMEDIUM.hGlobal IS the HDROP handle directly; passing a
        // GlobalLock() pointer to DragQueryFileW fails for GMEM_MOVEABLE blocks.
        paths = ExtractPathsFromHDrop(reinterpret_cast<HDROP>(stg.hGlobal));
      }
      ReleaseStgMedium(&stg);
      if (!paths.empty() && alive_ && *alive_ && window_ != nullptr) {
        window_->NotifyFilesDropped(paths);
        if (pdw_effect != nullptr) *pdw_effect = DROPEFFECT_COPY;
        return S_OK;
      }
    }
    if (pdw_effect != nullptr) *pdw_effect = DROPEFFECT_NONE;
    return S_OK;
  }

 private:
  static bool HasFiles(IDataObject* data_obj) {
    if (data_obj == nullptr) return false;
    FORMATETC fmt = {CF_HDROP, nullptr, DVASPECT_CONTENT, -1, TYMED_HGLOBAL};
    return data_obj->QueryGetData(&fmt) == S_OK;
  }

  volatile LONG ref_count_ = 1;
  FlutterWindow* window_;
  std::shared_ptr<bool> alive_;
  bool accept_ = false;
};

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
  alive_ = std::make_shared<bool>(true);
  drop_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(), "agy_client/drop",
          &flutter::StandardMethodCodec::GetInstance());
  paste_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(), "agy_client/paste",
          &flutter::StandardMethodCodec::GetInstance());
  RegisterNativeDropTarget();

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
        } else if (call.method_name() == "setMenuLabels") {
          const auto* labels =
              std::get_if<flutter::EncodableList>(call.arguments());
          if (!labels || labels->size() != 2) {
            result->Error("INVALID_ARGS", "Expected two menu labels");
            return;
          }
          const auto* open = std::get_if<std::string>(&labels->at(0));
          const auto* quit = std::get_if<std::string>(&labels->at(1));
          if (!open || !quit) {
            result->Error("INVALID_ARGS", "Expected string menu labels");
            return;
          }
          tray_open_label_ = Utf8ToWide(*open);
          tray_quit_label_ = Utf8ToWide(*quit);
          result->Success();
        } else if (call.method_name() == "setThemeMode") {
          const auto* mode = std::get_if<std::string>(call.arguments());
          if (mode != nullptr) {
            SetAppThemeMode(ParseThemeMode(*mode));
            result->Success();
          } else {
            result->Error("INVALID_ARGS", "Expected string theme mode");
          }
        } else if (call.method_name() == "showNotification") {
          const auto* args =
              std::get_if<flutter::EncodableMap>(call.arguments());
          if (args == nullptr) {
            result->Error("INVALID_ARGS", "Expected notification map");
            return;
          }
          std::string title = "Repultion";
          std::string body;
          auto title_it = args->find(flutter::EncodableValue("title"));
          if (title_it != args->end()) {
            if (const auto* s = std::get_if<std::string>(&title_it->second)) {
              title = *s;
            } else {
              result->Error("INVALID_ARGS", "Expected string title");
              return;
            }
          }
          auto body_it = args->find(flutter::EncodableValue("body"));
          if (body_it != args->end()) {
            if (const auto* s = std::get_if<std::string>(&body_it->second)) {
              body = *s;
            } else {
              result->Error("INVALID_ARGS", "Expected string body");
              return;
            }
          }
          if (body.empty()) {
            result->Error("INVALID_ARGS", "Expected non-empty body");
            return;
          }
          bool silent = true;
          auto silent_it = args->find(flutter::EncodableValue("silent"));
          if (silent_it != args->end()) {
            if (const auto* b = std::get_if<bool>(&silent_it->second)) {
              silent = *b;
            }
          }
          const bool shown = ShowTrayNotification(title, body, silent);
          result->Success(flutter::EncodableValue(shown));
        } else if (call.method_name() == "revealInFileManager") {
          const auto* args =
              std::get_if<flutter::EncodableMap>(call.arguments());
          if (args == nullptr) {
            result->Error("INVALID_ARGS", "Expected reveal map");
            return;
          }
          std::string path;
          auto path_it = args->find(flutter::EncodableValue("path"));
          if (path_it != args->end()) {
            if (const auto* s = std::get_if<std::string>(&path_it->second)) {
              path = *s;
            }
          }
          if (path.empty()) {
            result->Error("INVALID_ARGS", "Expected non-empty path");
            return;
          }
          bool is_directory = false;
          auto dir_it = args->find(flutter::EncodableValue("isDirectory"));
          if (dir_it != args->end()) {
            if (const auto* b = std::get_if<bool>(&dir_it->second)) {
              is_directory = *b;
            }
          }
          const std::wstring wpath = Utf8ToWide(path);
          if (wpath.empty()) {
            result->Success(flutter::EncodableValue(false));
            return;
          }
          if (is_directory) {
            const HINSTANCE res = ShellExecuteW(
                nullptr, L"open", wpath.c_str(), nullptr, nullptr,
                SW_SHOWNORMAL);
            result->Success(flutter::EncodableValue(
                reinterpret_cast<INT_PTR>(res) > 32));
          } else {
            PIDLIST_ABSOLUTE pidl = ILCreateFromPathW(wpath.c_str());
            if (pidl == nullptr) {
              result->Success(flutter::EncodableValue(false));
              return;
            }
            const HRESULT hr =
                SHOpenFolderAndSelectItems(pidl, 0, nullptr, 0);
            ILFree(pidl);
            result->Success(flutter::EncodableValue(SUCCEEDED(hr)));
          }
        } else if (call.method_name() == "revealAfterFirstFrame") {
          if (flutter_controller_ && flutter_controller_->engine()) {
            flutter_controller_->engine()->SetNextFrameCallback(
                [this]() { this->RevealAfterFirstFrame(); });
            flutter_controller_->ForceRedraw();
          } else {
            RevealAfterFirstFrame();
          }
          result->Success();
        } else if (call.method_name() == "quitApp") {
          ForceDestroyWindow();
          result->Success();
        } else {
          result->NotImplemented();
        }
      });
  activate_instance_message_ =
      RegisterWindowMessageW(kRepultionActivateInstanceMessageName);
  taskbar_created_message_ = RegisterWindowMessageW(L"TaskbarCreated");
#if defined(_WIN32_WINNT) && _WIN32_WINNT >= 0x0601
  if (GetHandle() != nullptr) {
    // DT-25: Allow non-elevated --workspace delivery and instance activation
    // into an elevated window (intentional UIPI trade-off).
    ChangeWindowMessageFilterEx(GetHandle(), WM_COPYDATA, MSGFLT_ALLOW,
                                 nullptr);
    if (activate_instance_message_ != 0) {
      ChangeWindowMessageFilterEx(GetHandle(), activate_instance_message_,
                                   MSGFLT_ALLOW, nullptr);
    }
    if (taskbar_created_message_ != 0) {
      ChangeWindowMessageFilterEx(GetHandle(), taskbar_created_message_,
                                   MSGFLT_ALLOW, nullptr);
    }
  }
#endif
  CreateTrayIcon();

  // Window reveal is triggered from Dart after the first themed Flutter frame
  // has been presented (avoiding a blank white Impeller/DWM flash). Keep a
  // safety fallback timer so the window still appears if Dart fails early.
  if (GetHandle() != nullptr) {
    SetTimer(GetHandle(), 3, 2500, nullptr);
  }

  return true;
}

void FlutterWindow::RegisterNativeDropTarget() {
  HWND target_hwnd =
      (flutter_controller_ && flutter_controller_->view())
          ? flutter_controller_->view()->GetNativeWindow()
          : GetHandle();
  if (target_hwnd == nullptr) {
    target_hwnd = GetHandle();
  }
  if (target_hwnd == nullptr) return;
  auto* target = new FileDropTarget(this, alive_);
  if (SUCCEEDED(RegisterDragDrop(target_hwnd, target))) {
    drop_target_ = target;
    drop_target_hwnd_ = target_hwnd;
  } else {
    target->Release();
    if (GetHandle() != nullptr) {
      DragAcceptFiles(GetHandle(), TRUE);
    }
  }
}

void FlutterWindow::UnregisterNativeDropTarget() {
  if (drop_target_hwnd_ != nullptr) {
    RevokeDragDrop(drop_target_hwnd_);
    drop_target_hwnd_ = nullptr;
  }
  if (drop_target_ != nullptr) {
    drop_target_->Release();
    drop_target_ = nullptr;
  }
  is_dragging_files_ = false;
}

void FlutterWindow::NotifyDragStateChanged(bool dragging) {
  if (is_dragging_files_ == dragging) return;
  is_dragging_files_ = dragging;
  if (drop_channel_) {
    drop_channel_->InvokeMethod(
        "onDragStateChanged",
        std::make_unique<flutter::EncodableValue>(dragging));
  }
}

void FlutterWindow::NotifyFilesDropped(const std::vector<std::string>& paths) {
  if (!drop_channel_ || paths.empty()) return;
  flutter::EncodableList list;
  list.reserve(paths.size());
  for (const auto& p : paths) {
    list.push_back(flutter::EncodableValue(p));
  }
  drop_channel_->InvokeMethod(
      "onFilesDropped",
      std::make_unique<flutter::EncodableValue>(std::move(list)));
}

void FlutterWindow::NotifyNativePaste() {
  if (paste_channel_) {
    paste_channel_->InvokeMethod("onNativePaste", nullptr);
  }
}

void FlutterWindow::OnDestroy() {
  if (GetHandle()) {
    KillTimer(GetHandle(), kQuitFallbackTimerId);
  }
  if (alive_) {
    *alive_ = false;
  }
  UnregisterNativeDropTarget();
  RemoveTrayIcon();
  tray_channel_.reset();
  paste_channel_.reset();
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
  AppendMenuW(menu, MF_STRING, kTrayMenuOpenId, tray_open_label_.c_str());
  AppendMenuW(menu, MF_SEPARATOR, 0, nullptr);
  AppendMenuW(menu, MF_STRING, kTrayMenuQuitId, tray_quit_label_.c_str());

  POINT pt;
  GetCursorPos(&pt);
  SetForegroundWindow(GetHandle());
  TrackPopupMenu(menu, TPM_RIGHTBUTTON | TPM_BOTTOMALIGN, pt.x, pt.y, 0,
                 GetHandle(), nullptr);
  PostMessage(GetHandle(), WM_NULL, 0, 0);
  DestroyMenu(menu);
}

bool FlutterWindow::ShowTrayNotification(const std::string& title,
                                         const std::string& body,
                                         bool silent) {
  if (!GetHandle() || body.empty()) return false;
  if (!tray_icon_added_) {
    CreateTrayIcon();
  }
  if (!tray_icon_added_) return false;
  NOTIFYICONDATAW nid{};
  nid.cbSize = sizeof(nid);
  nid.hWnd = GetHandle();
  nid.uID = 1;
  nid.uFlags = NIF_INFO;
  nid.dwInfoFlags = silent ? (NIIF_INFO | NIIF_NOSOUND) : NIIF_INFO;
  CopyTruncatedWide(nid.szInfoTitle,
                    Utf8ToWide(title.empty() ? "Repultion" : title));
  CopyTruncatedWide(nid.szInfo, Utf8ToWide(body));
  return Shell_NotifyIconW(NIM_MODIFY, &nid) == TRUE;
}

void FlutterWindow::ForceDestroyWindow() {
  if (force_quit_) return;
  force_quit_ = true;
  if (GetHandle()) {
    KillTimer(GetHandle(), kQuitFallbackTimerId);
    DestroyWindow(GetHandle());
  }
}

void FlutterWindow::RequestQuitFromTray() {
  if (!GetHandle() || quit_requested_) return;
  if (!tray_channel_) {
    ForceDestroyWindow();
    return;
  }
  quit_requested_ = true;
  SetTimer(GetHandle(), kQuitFallbackTimerId, kQuitFallbackTimeoutMs, nullptr);
  auto alive = alive_;
  auto result = std::make_unique<
      flutter::MethodResultFunctions<flutter::EncodableValue>>(
      [this, alive](const flutter::EncodableValue*) {
        if (alive && *alive) ForceDestroyWindow();
      },
      [this, alive](const std::string&, const std::string&,
                    const flutter::EncodableValue*) {
        if (alive && *alive) ForceDestroyWindow();
      },
      [this, alive]() {
        if (alive && *alive) ForceDestroyWindow();
      });
  tray_channel_->InvokeMethod("onQuitRequested", nullptr, std::move(result));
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

  if (taskbar_created_message_ != 0 && message == taskbar_created_message_) {
    tray_icon_added_ = false;
    CreateTrayIcon();
    return 0;
  }

  if (message == WM_COPYDATA) {
    const auto* cds = reinterpret_cast<const COPYDATASTRUCT*>(lparam);
    if (cds != nullptr && cds->dwData == kRepultionOpenWorkspaceCopyDataTag &&
        cds->lpData != nullptr && cds->cbData > 0 &&
        cds->cbData <= kMaxCopyDataWorkspaceBytes) {
      if (!tray_channel_) {
        return FALSE;
      }
      std::string workspace(static_cast<const char*>(cds->lpData), cds->cbData);
      if (workspace.find('\0') != std::string::npos ||
          MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, workspace.data(),
                              static_cast<int>(workspace.size()), nullptr,
                              0) <= 0) {
        return FALSE;
      }
      ShowFromTray();
      tray_channel_->InvokeMethod(
          "onOpenWorkspace",
          std::make_unique<flutter::EncodableValue>(workspace));
      return TRUE;
    }
  }

  // Give Flutter, including plugins, an opportunity to handle window messages.
  if (flutter_controller_) {
    std::optional<LRESULT> result =
        flutter_controller_->HandleTopLevelWindowProc(hwnd, message, wparam,
                                                      lparam);
    // window_manager returns 0 for SIZE_MINIMIZED before Win32Window updates
    // the child view to 0x0, leaving Flutter in `inactive` instead of `hidden`.
    if (result && !(message == WM_SIZE && wparam == SIZE_MINIMIZED)) {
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

    case WM_TIMER:
      if (wparam == kQuitFallbackTimerId && quit_requested_) {
        ForceDestroyWindow();
        return 0;
      }
      break;

    case WM_ACTIVATE: {
      const bool focused = LOWORD(wparam) != WA_INACTIVE;
      if (tray_channel_) {
        tray_channel_->InvokeMethod(
            "onWindowFocusChanged",
            std::make_unique<flutter::EncodableValue>(focused));
      }
      break;
    }

    case kTrayIconMessage: {
      const UINT ev = static_cast<UINT>(lparam);
      if (ev == WM_LBUTTONUP || ev == WM_LBUTTONDBLCLK ||
          ev == NIN_BALLOONUSERCLICK) {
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
        RequestQuitFromTray();
        return 0;
      }
      break;
    }

    case WM_PASTE:
      NotifyNativePaste();
      return 0;

    case WM_DROPFILES: {
      HDROP hdrop = reinterpret_cast<HDROP>(wparam);
      const auto paths = ExtractPathsFromHDrop(hdrop);
      DragFinish(hdrop);
      NotifyDragStateChanged(false);
      NotifyFilesDropped(paths);
      return 0;
    }

    case WM_FONTCHANGE:
      if (flutter_controller_ && flutter_controller_->engine()) {
        flutter_controller_->engine()->ReloadSystemFonts();
      }
      break;
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}
