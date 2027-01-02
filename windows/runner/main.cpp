#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>
#include <ole2.h>
#include <windows.h>

#include <cstdint>
#include <string>
#include <vector>

#include "flutter_window.h"
#include "utils.h"

namespace {

constexpr size_t kMaxCopyDataWorkspaceBytes = 32768;
constexpr int kMaxActivateAttempts = 30;
constexpr int kMaxSendFailedAttempts = 3;
constexpr ULONGLONG kMaxActivateBudgetMs = 5000;

std::string ExtractWorkspaceArg(const std::vector<std::string>& args) {
  constexpr const char kWorkspacePrefix[] = "--workspace=";
  constexpr size_t kWorkspacePrefixLen = sizeof(kWorkspacePrefix) - 1;
  for (size_t i = 0; i < args.size(); ++i) {
    if (args[i] == "--workspace") {
      if (i + 1 < args.size()) {
        if (!args[i + 1].empty()) {
          return args[i + 1];
        }
        ++i;
      }
      continue;
    }
    if (args[i].rfind(kWorkspacePrefix, 0) == 0 &&
        args[i].size() > kWorkspacePrefixLen) {
      return args[i].substr(kWorkspacePrefixLen);
    }
  }
  return {};
}

bool HasNewWindowFlag(const std::vector<std::string>& args) {
  for (size_t i = 0; i < args.size(); ++i) {
    if (args[i] == "--workspace") {
      ++i;
      continue;
    }
    if (args[i].rfind("--workspace=", 0) == 0) {
      continue;
    }
    if (args[i] == "--new-window") {
      return true;
    }
  }
  return false;
}

HWND FindPrimaryInstanceWindow(DWORD* out_pid) {
  const DWORD current_pid = ::GetCurrentProcessId();
  HANDLE mapping = ::OpenFileMappingW(FILE_MAP_READ, FALSE,
                                      kRepultionSingleInstanceMappingName);
  if (mapping != nullptr) {
    const auto* state = static_cast<const RepultionSingleInstanceState*>(
        ::MapViewOfFile(mapping, FILE_MAP_READ, 0, 0,
                        sizeof(RepultionSingleInstanceState)));
    if (state != nullptr) {
      const DWORD state_pid = state->pid;
      MemoryBarrier();
      const std::uint64_t raw_hwnd = state->hwnd;
      ::UnmapViewOfFile(state);
      ::CloseHandle(mapping);
      if (state_pid != 0 && state_pid != current_pid && raw_hwnd != 0) {
        HWND hwnd = reinterpret_cast<HWND>(static_cast<uintptr_t>(raw_hwnd));
        DWORD window_pid = 0;
        if (::IsWindow(hwnd) &&
            ::GetWindowThreadProcessId(hwnd, &window_pid) != 0 &&
            window_pid == state_pid) {
          if (out_pid != nullptr) {
            *out_pid = state_pid;
          }
          return hwnd;
        }
      }
    } else {
      ::CloseHandle(mapping);
    }
  }

  HWND fallback = ::FindWindowW(L"FLUTTER_RUNNER_WIN32_WINDOW", L"Repultion");
  if (fallback != nullptr) {
    DWORD window_pid = 0;
    if (::GetWindowThreadProcessId(fallback, &window_pid) != 0 &&
        window_pid != 0 && window_pid != current_pid) {
      if (out_pid != nullptr) {
        *out_pid = window_pid;
      }
      return fallback;
    }
  }
  return nullptr;
}

bool ActivateExistingInstance(const std::vector<std::string>& args,
                              bool* out_send_failed = nullptr) {
  if (out_send_failed != nullptr) {
    *out_send_failed = false;
  }
  DWORD target_pid = 0;
  HWND target_hwnd = FindPrimaryInstanceWindow(&target_pid);
  if (target_hwnd == nullptr) {
    return false;
  }

  if (target_pid != 0) {
    ::AllowSetForegroundWindow(target_pid);
  }

  const std::string workspace = ExtractWorkspaceArg(args);
  if (!workspace.empty()) {
    if (workspace.size() > kMaxCopyDataWorkspaceBytes) {
      // Do not silently downgrade an oversized --workspace handoff to plain
      // window activation; let the new instance handle it.
      if (out_send_failed != nullptr) {
        *out_send_failed = true;
      }
      return false;
    }
    COPYDATASTRUCT cds{};
    cds.dwData = kRepultionOpenWorkspaceCopyDataTag;
    cds.cbData = static_cast<DWORD>(workspace.size());
    cds.lpData = const_cast<char*>(workspace.data());
    DWORD_PTR result = 0;
    const LRESULT sent = ::SendMessageTimeoutW(
        target_hwnd, WM_COPYDATA, 0, reinterpret_cast<LPARAM>(&cds),
        SMTO_ABORTIFHUNG | SMTO_NORMAL, 2000, &result);
    if (sent == 0 || result == 0) {
      if (out_send_failed != nullptr) {
        *out_send_failed = true;
      }
    }
    return sent != 0 && result != 0;
  }

  const UINT activate_msg =
      ::RegisterWindowMessageW(kRepultionActivateInstanceMessageName);
  const bool posted = activate_msg != 0 &&
                      ::PostMessageW(target_hwnd, activate_msg, 0, 0) != 0;
  if (!posted && out_send_failed != nullptr) {
    *out_send_failed = true;
  }
  return posted;
}

class SingleInstanceGuard {
 public:
  SingleInstanceGuard() = default;
  ~SingleInstanceGuard() { Release(); }

  SingleInstanceGuard(const SingleInstanceGuard&) = delete;
  SingleInstanceGuard& operator=(const SingleInstanceGuard&) = delete;

  // Returns true if this process is the primary instance and may continue
  // launching; returns false if an existing instance was detected/activated.
  bool AcquireOrActivateExisting(const std::vector<std::string>& args) {
    mutex_ = ::CreateMutexW(nullptr, TRUE, kRepultionSingleInstanceMutexName);
    const DWORD last_err = ::GetLastError();

    if (mutex_ == nullptr) {
      if (last_err == ERROR_ACCESS_DENIED) {
        // Another instance is likely running at a higher integrity level.
        // DT-25: Retry briefly while an elevated primary starts up, and only
        // continue launching without mutex_/shared_state_ to avoid losing
        // --workspace when an elevated primary is hung or blocked by UIPI.
        if (ExtractWorkspaceArg(args).empty()) {
          ActivateExistingInstance(args);
          return false;
        }
        const ULONGLONG start_tick = ::GetTickCount64();
        int send_failed_attempts = 0;
        bool last_send_failed = false;
        for (int attempt = 0; attempt < kMaxActivateAttempts; ++attempt) {
          bool send_failed = false;
          if (ActivateExistingInstance(args, &send_failed)) {
            return false;
          }
          if (send_failed) {
            last_send_failed = true;
            ++send_failed_attempts;
          }
          if ((send_failed && send_failed_attempts >= kMaxSendFailedAttempts) ||
              ::GetTickCount64() - start_tick >= kMaxActivateBudgetMs) {
            break;
          }
          if (attempt + 1 < kMaxActivateAttempts) {
            ::Sleep(50);
          }
        }
        return last_send_failed;
      }
      return true;
    }

    if (last_err == ERROR_ALREADY_EXISTS) {
      // Wait briefly in case the primary instance is either still creating its
      // window or is in the middle of shutting down, while bounding retries
      // when SendMessageTimeoutW fails against a hung window.
      const ULONGLONG start_tick = ::GetTickCount64();
      int send_failed_attempts = 0;
      bool last_send_failed = false;
      for (int attempt = 0; attempt < kMaxActivateAttempts; ++attempt) {
        bool send_failed = false;
        if (ActivateExistingInstance(args, &send_failed)) {
          ::CloseHandle(mutex_);
          mutex_ = nullptr;
          return false;
        }
        last_send_failed = send_failed;
        if (send_failed) {
          ++send_failed_attempts;
        }
        const DWORD wait_res = ::WaitForSingleObject(mutex_, 50);
        if (wait_res == WAIT_OBJECT_0 || wait_res == WAIT_ABANDONED) {
          owns_mutex_ = true;
          InitializeSharedState();
          return true;
        }
        if ((send_failed && send_failed_attempts >= kMaxSendFailedAttempts) ||
            ::GetTickCount64() - start_tick >= kMaxActivateBudgetMs) {
          break;
        }
      }
      // Recheck mutex ownership before giving up in case the primary instance
      // exited right after our final handoff attempt.
      const DWORD final_wait_res = ::WaitForSingleObject(mutex_, 50);
      if (final_wait_res == WAIT_OBJECT_0 ||
          final_wait_res == WAIT_ABANDONED) {
        owns_mutex_ = true;
        InitializeSharedState();
        return true;
      }
      if (!last_send_failed) {
        bool final_send_failed = false;
        if (ActivateExistingInstance(args, &final_send_failed)) {
          ::CloseHandle(mutex_);
          mutex_ = nullptr;
          return false;
        }
        last_send_failed = final_send_failed;
        if (last_send_failed) {
          const DWORD post_fail_wait = ::WaitForSingleObject(mutex_, 50);
          if (post_fail_wait == WAIT_OBJECT_0 ||
              post_fail_wait == WAIT_ABANDONED) {
            owns_mutex_ = true;
            InitializeSharedState();
            return true;
          }
        }
      }
      ::CloseHandle(mutex_);
      mutex_ = nullptr;
      if (last_send_failed && !ExtractWorkspaceArg(args).empty()) {
        // DT-25: Primary still holds the mutex but failed to accept handoff
        // within the retry/time budget (likely hung). Launch without mutex_ or
        // shared_state_ so --workspace is not silently dropped.
        return true;
      }
      // Primary window was not found within the startup/shutdown wait window;
      // keep existing behavior rather than treating absence as send failure.
      return false;
    }

    owns_mutex_ = true;
    InitializeSharedState();
    return true;
  }

  void PublishWindow(HWND hwnd) {
    if (shared_state_ == nullptr || hwnd == nullptr) {
      return;
    }
    shared_state_->hwnd = static_cast<std::uint64_t>(
        reinterpret_cast<uintptr_t>(hwnd));
    MemoryBarrier();
    shared_state_->pid = ::GetCurrentProcessId();
  }

  void ClearWindow() {
    if (shared_state_ == nullptr) {
      return;
    }
    shared_state_->pid = 0;
    MemoryBarrier();
    shared_state_->hwnd = 0;
  }

 private:
  void InitializeSharedState() {
    mapping_ = ::CreateFileMappingW(
        INVALID_HANDLE_VALUE, nullptr, PAGE_READWRITE, 0,
        static_cast<DWORD>(sizeof(RepultionSingleInstanceState)),
        kRepultionSingleInstanceMappingName);
    if (mapping_ != nullptr) {
      shared_state_ = static_cast<RepultionSingleInstanceState*>(
          ::MapViewOfFile(mapping_, FILE_MAP_ALL_ACCESS, 0, 0,
                          sizeof(RepultionSingleInstanceState)));
      if (shared_state_ != nullptr) {
        shared_state_->pid = 0;
        shared_state_->hwnd = 0;
      }
    }
  }

  void Release() {
    ClearWindow();
    if (shared_state_ != nullptr) {
      ::UnmapViewOfFile(shared_state_);
      shared_state_ = nullptr;
    }
    if (mapping_ != nullptr) {
      ::CloseHandle(mapping_);
      mapping_ = nullptr;
    }
    if (mutex_ != nullptr) {
      if (owns_mutex_) {
        ::ReleaseMutex(mutex_);
        owns_mutex_ = false;
      }
      ::CloseHandle(mutex_);
      mutex_ = nullptr;
    }
  }

  HANDLE mutex_ = nullptr;
  bool owns_mutex_ = false;
  HANDLE mapping_ = nullptr;
  RepultionSingleInstanceState* shared_state_ = nullptr;
};

// Patches missing OEM scan codes on synthetic SendInput key messages (such as
// Windows Clipboard History / Win+V injecting Ctrl+V with wScan == 0) so
// Flutter's KeyboardKeyEmbedderHandler resolves PhysicalKeyboardKey across all
// keyboard layouts (including Russian/Cyrillic and other non-Latin layouts).
void NormalizeSyntheticKeyboardMessage(MSG* msg) {
  if (msg == nullptr) {
    return;
  }
  if (msg->message != WM_KEYDOWN && msg->message != WM_KEYUP &&
      msg->message != WM_SYSKEYDOWN && msg->message != WM_SYSKEYUP) {
    return;
  }
  const UINT existing_scancode =
      static_cast<UINT>((msg->lParam >> 16) & 0xFF);
  if (existing_scancode != 0) {
    return;
  }
  UINT vk = static_cast<UINT>(msg->wParam);
  if (vk == VK_PACKET || vk == VK_PROCESSKEY) {
    return;
  }
  if (vk == VK_CONTROL) {
    vk = VK_LCONTROL;
  } else if (vk == VK_SHIFT) {
    vk = VK_LSHIFT;
  } else if (vk == VK_MENU) {
    vk = VK_LMENU;
  }
  const UINT mapped = ::MapVirtualKeyW(vk, MAPVK_VK_TO_VSC_EX);
  const UINT scancode = mapped & 0xFF;
  if (scancode == 0) {
    return;
  }
  msg->lParam |= (static_cast<LPARAM>(scancode) << 16);
  if ((mapped & 0xFF00) == 0xE000) {
    msg->lParam |= (static_cast<LPARAM>(1) << 24);
  }
}

}  // namespace

int APIENTRY wWinMain(_In_ HINSTANCE instance, _In_opt_ HINSTANCE prev,
                      _In_ wchar_t *command_line, _In_ int show_command) {
  // Attach to console when present (e.g., 'flutter run') or create a
  // new console when running with a debugger.
  if (!::AttachConsole(ATTACH_PARENT_PROCESS) && ::IsDebuggerPresent()) {
    CreateAndAttachConsole();
  }

  std::vector<std::string> command_line_arguments =
      GetCommandLineArguments();

  const bool new_window = HasNewWindowFlag(command_line_arguments);
  SingleInstanceGuard single_instance;
  if (!new_window &&
      !single_instance.AcquireOrActivateExisting(command_line_arguments)) {
    return EXIT_SUCCESS;
  }

  // Initialize OLE/COM (STA) so OLE drag-and-drop (IDropTarget) and plugins
  // are available on the UI thread.
  const HRESULT ole_hr = ::OleInitialize(nullptr);

  flutter::DartProject project(L"data");
  // Keep Dart UI frames on a dedicated thread so animations never stall
  // behind Win32/DWM presentation on high-refresh displays.
  project.set_ui_thread_policy(flutter::UIThreadPolicy::RunOnSeparateThread);
  // Explicitly request the Impeller rendering backend on Windows.
  project.set_impeller_switch(flutter::ImpellerSwitch::Enabled);

  project.set_dart_entrypoint_arguments(std::move(command_line_arguments));

  FlutterWindow window(project);
  Win32Window::Point origin(10, 10);
  Win32Window::Size size(1340, 860);
  if (!window.Create(L"Repultion", origin, size)) {
    if (SUCCEEDED(ole_hr)) {
      ::OleUninitialize();
    }
    return EXIT_FAILURE;
  }
  single_instance.PublishWindow(window.GetHandle());
  window.SetQuitOnClose(true);

  ::MSG msg;
  while (::GetMessage(&msg, nullptr, 0, 0)) {
    const HWND root_hwnd = window.GetHandle();
    const bool is_app_hwnd =
        root_hwnd != nullptr &&
        (msg.hwnd == root_hwnd || ::IsChild(root_hwnd, msg.hwnd) != FALSE);
    if (is_app_hwnd) {
      NormalizeSyntheticKeyboardMessage(&msg);
      if (msg.message == WM_PASTE) {
        window.NotifyNativePaste();
        continue;
      }
      if (msg.message == WM_KEYDOWN && msg.wParam == 'V' &&
          (msg.lParam & (static_cast<LPARAM>(1) << 30)) == 0 &&
          ((::GetKeyState(VK_CONTROL) & 0x8000) != 0) &&
          ((::GetKeyState(VK_MENU) & 0x8000) == 0)) {
        window.NotifyNativePaste();
      }
    }
    ::TranslateMessage(&msg);
    ::DispatchMessage(&msg);
  }

  single_instance.ClearWindow();
  if (SUCCEEDED(ole_hr)) {
    ::OleUninitialize();
  }
  return EXIT_SUCCESS;
}
