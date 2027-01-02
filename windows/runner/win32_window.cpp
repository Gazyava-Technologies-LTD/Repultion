#include "win32_window.h"

#include <dwmapi.h>
#include <flutter_windows.h>

#include "resource.h"

namespace {

/// Window attribute that enables dark mode window decorations.
///
/// Redefined in case the developer's machine has a Windows SDK older than
/// version 10.0.22000.0.
/// See: https://docs.microsoft.com/windows/win32/api/dwmapi/ne-dwmapi-dwmwindowattribute
#ifndef DWMWA_USE_IMMERSIVE_DARK_MODE
#define DWMWA_USE_IMMERSIVE_DARK_MODE 20
#endif
#ifndef DWMWA_CLOAK
#define DWMWA_CLOAK 13
#endif
constexpr DWORD kDwmwaUseImmersiveDarkModeBefore20H1 = 19;

enum class PreferredAppMode : int {
  kDefault = 0,
  kAllowDark = 1,
  kForceDark = 2,
  kForceLight = 3,
  kMax = 4,
};

using RtlGetNtVersionNumbersFn = void(WINAPI*)(LPDWORD major, LPDWORD minor,
                                               LPDWORD build);
using AllowDarkModeForWindowFn = BOOL(WINAPI*)(HWND hwnd, BOOL allow);
using AllowDarkModeForAppFn = BOOL(WINAPI*)(BOOL allow);
using SetPreferredAppModeFn = PreferredAppMode(WINAPI*)(PreferredAppMode mode);
using FlushMenuThemesFn = void(WINAPI*)();

struct UxThemeDarkModeApi {
  bool initialized = false;
  DWORD nt_major = 0;
  DWORD nt_build = 0;
  AllowDarkModeForWindowFn allow_dark_mode_for_window = nullptr;
  AllowDarkModeForAppFn allow_dark_mode_for_app = nullptr;
  SetPreferredAppModeFn set_preferred_app_mode = nullptr;
  FlushMenuThemesFn flush_menu_themes = nullptr;
};

UxThemeDarkModeApi& GetUxThemeDarkModeApi() {
  static UxThemeDarkModeApi api;
  if (api.initialized) {
    return api;
  }
  api.initialized = true;

  HMODULE ntdll = GetModuleHandleW(L"ntdll.dll");
  if (ntdll != nullptr) {
    auto rtl_get_nt_version_numbers =
        reinterpret_cast<RtlGetNtVersionNumbersFn>(
            GetProcAddress(ntdll, "RtlGetNtVersionNumbers"));
    if (rtl_get_nt_version_numbers != nullptr) {
      DWORD minor = 0;
      DWORD raw_build = 0;
      rtl_get_nt_version_numbers(&api.nt_major, &minor, &raw_build);
      api.nt_build = raw_build & ~0xF0000000u;
    }
  }

  const bool supports_preferred_app_mode =
      api.nt_major > 10 || (api.nt_major == 10 && api.nt_build >= 18362);
  const bool supports_legacy_allow_dark =
      api.nt_major == 10 && api.nt_build >= 17763 && api.nt_build < 18362;
  if (!supports_preferred_app_mode && !supports_legacy_allow_dark) {
    return api;
  }

  HMODULE uxtheme = GetModuleHandleW(L"uxtheme.dll");
  if (uxtheme == nullptr) {
    uxtheme = LoadLibraryExW(L"uxtheme.dll", nullptr,
                             LOAD_LIBRARY_SEARCH_SYSTEM32);
  }
  if (uxtheme == nullptr) {
    return api;
  }

  api.allow_dark_mode_for_window = reinterpret_cast<AllowDarkModeForWindowFn>(
      GetProcAddress(uxtheme, MAKEINTRESOURCEA(133)));
  if (supports_preferred_app_mode) {
    api.set_preferred_app_mode = reinterpret_cast<SetPreferredAppModeFn>(
        GetProcAddress(uxtheme, MAKEINTRESOURCEA(135)));
  } else {
    api.allow_dark_mode_for_app = reinterpret_cast<AllowDarkModeForAppFn>(
        GetProcAddress(uxtheme, MAKEINTRESOURCEA(135)));
  }
  api.flush_menu_themes = reinterpret_cast<FlushMenuThemesFn>(
      GetProcAddress(uxtheme, MAKEINTRESOURCEA(136)));
  return api;
}

constexpr const wchar_t kWindowClassName[] = L"FLUTTER_RUNNER_WIN32_WINDOW";
constexpr UINT_PTR kResizeTimerId = 1;
constexpr UINT_PTR kStartupRevealFallbackTimerId = 3;
constexpr UINT kResizeCoalesceIntervalMs = 16;

/// Registry key for app theme preference.
///
/// A value of 0 indicates apps should use dark mode. A non-zero or missing
/// value indicates apps should use light mode.
constexpr const wchar_t kGetPreferredBrightnessRegKey[] =
    L"Software\\Microsoft\\Windows\\CurrentVersion\\Themes\\Personalize";
constexpr const wchar_t kGetPreferredBrightnessRegValue[] = L"AppsUseLightTheme";

bool QuerySystemDarkMode(bool* read_ok = nullptr) {
  DWORD light_mode = 0;
  DWORD light_mode_size = sizeof(light_mode);
  LSTATUS result = RegGetValueW(HKEY_CURRENT_USER,
                                kGetPreferredBrightnessRegKey,
                                kGetPreferredBrightnessRegValue,
                                RRF_RT_REG_DWORD, nullptr, &light_mode,
                                &light_mode_size);
  if (read_ok != nullptr) {
    *read_ok = (result == ERROR_SUCCESS);
  }
  return (result == ERROR_SUCCESS) ? (light_mode == 0) : true;
}

void ApplyUxThemeDarkMode(HWND window, bool enable_dark_mode) {
  auto& api = GetUxThemeDarkModeApi();
  if (api.set_preferred_app_mode != nullptr) {
    api.set_preferred_app_mode(enable_dark_mode
                                   ? PreferredAppMode::kForceDark
                                   : PreferredAppMode::kForceLight);
  } else if (api.allow_dark_mode_for_app != nullptr) {
    api.allow_dark_mode_for_app(enable_dark_mode ? TRUE : FALSE);
  }
  if (window != nullptr && api.allow_dark_mode_for_window != nullptr) {
    api.allow_dark_mode_for_window(window, enable_dark_mode ? TRUE : FALSE);
  }
  if (api.flush_menu_themes != nullptr) {
    api.flush_menu_themes();
  }
}

// The number of Win32Window objects that currently exist.
static int g_active_window_count = 0;

using EnableNonClientDpiScaling = BOOL __stdcall(HWND hwnd);

// Scale helper to convert logical scaler values to physical using passed in
// scale factor
int Scale(int source, double scale_factor) {
  return static_cast<int>(source * scale_factor);
}

// Dynamically loads the |EnableNonClientDpiScaling| from the User32 module.
// This API is only needed for PerMonitor V1 awareness mode.
void EnableFullDpiSupportIfAvailable(HWND hwnd) {
  HMODULE user32_module = LoadLibraryA("User32.dll");
  if (!user32_module) {
    return;
  }
  auto enable_non_client_dpi_scaling =
      reinterpret_cast<EnableNonClientDpiScaling*>(
          GetProcAddress(user32_module, "EnableNonClientDpiScaling"));
  if (enable_non_client_dpi_scaling != nullptr) {
    enable_non_client_dpi_scaling(hwnd);
  }
  FreeLibrary(user32_module);
}

}  // namespace

// Manages the Win32Window's window class registration.
class WindowClassRegistrar {
 public:
  ~WindowClassRegistrar() = default;

  // Returns the singleton registrar instance.
  static WindowClassRegistrar* GetInstance() {
    if (!instance_) {
      instance_ = new WindowClassRegistrar();
    }
    return instance_;
  }

  // Returns the name of the window class, registering the class if it hasn't
  // previously been registered.
  const wchar_t* GetWindowClass();

  // Unregisters the window class. Should only be called if there are no
  // instances of the window.
  void UnregisterWindowClass();

 private:
  WindowClassRegistrar() = default;

  static WindowClassRegistrar* instance_;

  bool class_registered_ = false;
};

WindowClassRegistrar* WindowClassRegistrar::instance_ = nullptr;

const wchar_t* WindowClassRegistrar::GetWindowClass() {
  if (!class_registered_) {
    WNDCLASS window_class{};
    window_class.hCursor = LoadCursor(nullptr, IDC_ARROW);
    window_class.lpszClassName = kWindowClassName;
    window_class.style = 0;
    window_class.cbClsExtra = 0;
    window_class.cbWndExtra = 0;
    window_class.hInstance = GetModuleHandle(nullptr);
    window_class.hIcon =
        LoadIcon(window_class.hInstance, MAKEINTRESOURCE(IDI_APP_ICON));
    window_class.hbrBackground = 0;
    window_class.lpszMenuName = nullptr;
    window_class.lpfnWndProc = Win32Window::WndProc;
    RegisterClass(&window_class);
    class_registered_ = true;
  }
  return kWindowClassName;
}

void WindowClassRegistrar::UnregisterWindowClass() {
  UnregisterClass(kWindowClassName, nullptr);
  class_registered_ = false;
}

Win32Window::Win32Window() {
  ++g_active_window_count;
}

Win32Window::~Win32Window() {
  --g_active_window_count;
  Destroy();
}

bool Win32Window::Create(const std::wstring& title,
                         const Point& origin,
                         const Size& size) {
  Destroy();

  const wchar_t* window_class =
      WindowClassRegistrar::GetInstance()->GetWindowClass();

  const POINT target_point = {static_cast<LONG>(origin.x),
                              static_cast<LONG>(origin.y)};
  HMONITOR monitor = MonitorFromPoint(target_point, MONITOR_DEFAULTTONEAREST);
  UINT dpi = FlutterDesktopGetDpiForMonitor(monitor);
  double scale_factor = dpi / 96.0;

  HWND window = CreateWindow(
      window_class, title.c_str(), WS_OVERLAPPEDWINDOW | WS_CLIPCHILDREN,
      Scale(origin.x, scale_factor), Scale(origin.y, scale_factor),
      Scale(size.width, scale_factor), Scale(size.height, scale_factor),
      nullptr, nullptr, GetModuleHandle(nullptr), this);

  if (!window) {
    return false;
  }

  UpdateTheme(window);

  // Keep the native frame cloaked by DWM until the first Flutter frame is
  // ready to present so the user never sees a blank white startup flash.
  BOOL cloak = TRUE;
  DwmSetWindowAttribute(window, DWMWA_CLOAK, &cloak, sizeof(cloak));

  return OnCreate();
}

bool Win32Window::Show() {
  return ShowWindow(window_handle_, SW_SHOWNORMAL);
}

void Win32Window::RevealAfterFirstFrame() {
  if (first_frame_shown_) {
    return;
  }
  first_frame_shown_ = true;
  if (window_handle_ != nullptr) {
    KillTimer(window_handle_, kStartupRevealFallbackTimerId);
    if (!IsWindowVisible(window_handle_)) {
      ShowWindow(window_handle_, SW_SHOWNORMAL);
    }
    BOOL cloak = FALSE;
    DwmSetWindowAttribute(window_handle_, DWMWA_CLOAK, &cloak, sizeof(cloak));
  }
}

// static
LRESULT CALLBACK Win32Window::WndProc(HWND const window,
                                      UINT const message,
                                      WPARAM const wparam,
                                      LPARAM const lparam) noexcept {
  if (message == WM_NCCREATE) {
    auto window_struct = reinterpret_cast<CREATESTRUCT*>(lparam);
    SetWindowLongPtr(window, GWLP_USERDATA,
                     reinterpret_cast<LONG_PTR>(window_struct->lpCreateParams));

    auto that = static_cast<Win32Window*>(window_struct->lpCreateParams);
    EnableFullDpiSupportIfAvailable(window);
    that->window_handle_ = window;
  } else if (Win32Window* that = GetThisFromHandle(window)) {
    return that->MessageHandler(window, message, wparam, lparam);
  }

  return DefWindowProc(window, message, wparam, lparam);
}

LRESULT
Win32Window::MessageHandler(HWND hwnd,
                            UINT const message,
                            WPARAM const wparam,
                            LPARAM const lparam) noexcept {
  switch (message) {
    case WM_DESTROY:
      window_handle_ = nullptr;
      Destroy();
      if (quit_on_close_) {
        PostQuitMessage(0);
      }
      return 0;

    case WM_DPICHANGED: {
      auto newRectSize = reinterpret_cast<RECT*>(lparam);
      LONG newWidth = newRectSize->right - newRectSize->left;
      LONG newHeight = newRectSize->bottom - newRectSize->top;

      SetWindowPos(hwnd, nullptr, newRectSize->left, newRectSize->top, newWidth,
                   newHeight, SWP_NOZORDER | SWP_NOACTIVATE);

      return 0;
    }
    case WM_ERASEBKGND:
      if (background_brush_ != nullptr &&
          (child_content_ == nullptr || in_size_move_ || !first_frame_shown_)) {
        RECT rect = GetClientArea();
        FillRect(reinterpret_cast<HDC>(wparam), &rect, background_brush_);
        return 1;
      }
      if (child_content_ != nullptr) {
        return 1;
      }
      break;

    case WM_ENTERSIZEMOVE:
      in_size_move_ = true;
      pending_resize_ = false;
      SetTimer(hwnd, kResizeTimerId, kResizeCoalesceIntervalMs, nullptr);
      return 0;

    case WM_EXITSIZEMOVE:
      KillTimer(hwnd, kResizeTimerId);
      in_size_move_ = false;
      if (pending_resize_) {
        pending_resize_ = false;
        SyncChildContentSize(true);
      }
      return 0;

    case WM_TIMER:
      if (wparam == kResizeTimerId) {
        if (pending_resize_) {
          pending_resize_ = false;
          SyncChildContentSize(false);
        }
        return 0;
      }
      if (wparam == kStartupRevealFallbackTimerId) {
        RevealAfterFirstFrame();
        return 0;
      }
      break;

    case WM_SIZE: {
      if (child_content_ != nullptr) {
        if (in_size_move_) {
          // Coalesce high-frequency mouse WM_SIZE events on a 16ms timer so
          // Flutter's synchronous swapchain resize never stalls the Win32
          // window border behind the cursor.
          pending_resize_ = true;
        } else {
          SyncChildContentSize(true);
        }
      }
      return 0;
    }

    case WM_ACTIVATE:
      if (child_content_ != nullptr) {
        SetFocus(child_content_);
      }
      return 0;

    case WM_DWMCOLORIZATIONCOLORCHANGED:
      UpdateTheme(hwnd);
      return 0;

    case WM_SETTINGCHANGE:
      if (theme_mode_ == AppThemeMode::kSystem &&
          (lparam == 0 ||
           CompareStringOrdinal(reinterpret_cast<const wchar_t*>(lparam), -1,
                                L"ImmersiveColorSet", -1, TRUE) == CSTR_EQUAL)) {
        UpdateTheme(hwnd);
      }
      break;
  }

  return DefWindowProc(window_handle_, message, wparam, lparam);
}

void Win32Window::SyncChildContentSize(bool repaint) {
  if (child_content_ == nullptr || window_handle_ == nullptr) {
    return;
  }
  RECT rect = GetClientArea();
  UINT flags = SWP_NOZORDER | SWP_NOACTIVATE;
  if (!repaint) {
    flags |= SWP_NOREDRAW;
  }
  SetWindowPos(child_content_, nullptr, rect.left, rect.top,
               rect.right - rect.left, rect.bottom - rect.top, flags);
}

void Win32Window::Destroy() {
  OnDestroy();

  if (window_handle_) {
    KillTimer(window_handle_, kResizeTimerId);
    DestroyWindow(window_handle_);
    window_handle_ = nullptr;
  }
  if (background_brush_) {
    DeleteObject(background_brush_);
    background_brush_ = nullptr;
  }
  if (g_active_window_count == 0) {
    WindowClassRegistrar::GetInstance()->UnregisterWindowClass();
  }
}

Win32Window* Win32Window::GetThisFromHandle(HWND const window) noexcept {
  return reinterpret_cast<Win32Window*>(
      GetWindowLongPtr(window, GWLP_USERDATA));
}

void Win32Window::SetChildContent(HWND content) {
  child_content_ = content;
  SetParent(content, window_handle_);
  RECT frame = GetClientArea();

  MoveWindow(content, frame.left, frame.top, frame.right - frame.left,
             frame.bottom - frame.top, true);

  SetFocus(child_content_);
}

RECT Win32Window::GetClientArea() {
  RECT frame;
  GetClientRect(window_handle_, &frame);
  return frame;
}

HWND Win32Window::GetHandle() {
  return window_handle_;
}

void Win32Window::SetQuitOnClose(bool quit_on_close) {
  quit_on_close_ = quit_on_close;
}

bool Win32Window::OnCreate() {
  // No-op; provided for subclasses.
  return true;
}

void Win32Window::OnDestroy() {
  // No-op; provided for subclasses.
}

void Win32Window::SetAppThemeMode(AppThemeMode mode) {
  theme_mode_ = mode;
  if (window_handle_ != nullptr) {
    UpdateTheme(window_handle_);
  }
}

void Win32Window::RefreshTheme() {
  if (window_handle_ != nullptr) {
    UpdateTheme(window_handle_);
  }
}

void Win32Window::UpdateTheme(HWND const window) {
  bool enable_dark = true;
  bool should_set_dwm = true;
  switch (theme_mode_) {
    case AppThemeMode::kDark:
      enable_dark = true;
      break;
    case AppThemeMode::kLight:
      enable_dark = false;
      break;
    case AppThemeMode::kSystem: {
      bool read_ok = false;
      enable_dark = QuerySystemDarkMode(&read_ok);
      should_set_dwm = read_ok;
      break;
    }
  }

  dark_mode_active_ = enable_dark;
  BOOL enable_dark_mode = enable_dark ? TRUE : FALSE;
  if (should_set_dwm && window != nullptr) {
    HRESULT hr = DwmSetWindowAttribute(window, DWMWA_USE_IMMERSIVE_DARK_MODE,
                                       &enable_dark_mode,
                                       sizeof(enable_dark_mode));
    if (FAILED(hr)) {
      DwmSetWindowAttribute(window, kDwmwaUseImmersiveDarkModeBefore20H1,
                            &enable_dark_mode, sizeof(enable_dark_mode));
    }
  }
  ApplyUxThemeDarkMode(window, enable_dark);
  if (background_brush_) {
    DeleteObject(background_brush_);
  }
  background_brush_ = CreateSolidBrush(
      enable_dark ? RGB(17, 19, 24) : RGB(248, 249, 250));
}
