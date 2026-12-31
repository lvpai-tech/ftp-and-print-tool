#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>
#include <windows.h>

#include <algorithm>
#include <cstdlib>
#include <cwchar>
#include <memory>

#include "debug_diagnostics.h"
#include "flutter_window.h"
#include "utils.h"
#include "warp.h"

namespace {

constexpr wchar_t kWorkstationMutex[] = L"Local\\ai.lvpai.zhenji.workstation";
constexpr wchar_t kWorkstationTitle[] = L"帧集快拍 · 上传与打印工作台";
constexpr ULONGLONG kWindowStartupTimeoutMs = 5000;

// Repeated igd10umt64xe+0xb7373 crashes on Arc B390. Match the PCI ID
// even when a virtual display is primary. Skia still uses ANGLE on Windows.
bool NeedsGraphicsCompatibility() {
  DISPLAY_DEVICEW adapter{};
  adapter.cb = sizeof(adapter);
  constexpr wchar_t id[] = L"PCI\\VEN_8086&DEV_B082&";
  for (DWORD i = 0; EnumDisplayDevicesW(nullptr, i, &adapter, 0); ++i) {
    if (_wcsnicmp(adapter.DeviceID, id, _countof(id) - 1) == 0) {
      return true;
    }
  }
  return false;
}

struct CloseHandleOnExit {
  void operator()(HANDLE handle) const { ::CloseHandle(handle); }
};

HWND FindOtherWorkstationWindow(const DWORD excluded_pid) {
  HWND window = nullptr;
  while ((window = ::FindWindowExW(nullptr, window, Win32Window::kClassName,
                                   kWorkstationTitle))) {
    DWORD owner_pid = 0;
    ::GetWindowThreadProcessId(window, &owner_pid);
    if (owner_pid && owner_pid != excluded_pid) return window;
  }
  return nullptr;
}

bool ActivateExistingWindow(HWND window) {
  if (!window) {
    return false;
  }
  DWORD owner_pid = 0;
  ::GetWindowThreadProcessId(window, &owner_pid);
  if (!owner_pid) {
    return false;
  }
  // Explorer can grant foreground activation to the existing instance.
  ::AllowSetForegroundWindow(owner_pid);
  DWORD_PTR activated = 0;
  return ::SendMessageTimeoutW(window, Win32Window::ActivationMessage(), 0, 0,
                               SMTO_ABORTIFHUNG | SMTO_BLOCK, 500, &activated) &&
         activated == 1;
}

int StartupError(const wchar_t* message) {
  ::MessageBoxW(nullptr, message, L"帧集快拍", MB_OK | MB_ICONWARNING);
  return EXIT_FAILURE;
}

}  // namespace

extern "C" __declspec(dllexport) int LvpaiOtherWorkstation(int activate) {
  const HWND window = FindOtherWorkstationWindow(::GetCurrentProcessId());
  return activate ? ActivateExistingWindow(window) : window != nullptr;
}

int APIENTRY wWinMain(_In_ HINSTANCE instance, _In_opt_ HINSTANCE prev,
                      _In_ wchar_t *command_line, _In_ int show_command) {
  const auto arguments = GetCommandLineArguments();
  if (arguments.size() == 2 &&
      (arguments[0] == "--find-other-workstation" ||
       arguments[0] == "--open-other-workstation")) {
    char* end = nullptr;
    const DWORD excluded_pid = std::strtoul(arguments[1].c_str(), &end, 10);
    if (!excluded_pid || *end != '\0') return EXIT_FAILURE;
    const HWND window = FindOtherWorkstationWindow(excluded_pid);
    const bool found = arguments[0] == "--find-other-workstation"
                           ? window != nullptr
                           : ActivateExistingWindow(window);
    return found ? EXIT_SUCCESS : EXIT_FAILURE;
  }
#ifdef _DEBUG
  debug_diagnostics::Start();
#endif
  // Take the mutex before starting Flutter, the tray or the print service.
  const std::unique_ptr<void, CloseHandleOnExit> mutex(
      ::CreateMutexW(nullptr, FALSE, kWorkstationMutex));
  if (!mutex || !Win32Window::ActivationMessage()) {
    return StartupError(L"暂时无法打开工作台，请稍后再试。");
  }
  const ULONGLONG deadline = ::GetTickCount64() + kWindowStartupTimeoutMs;
  for (;;) {
    const DWORD state = ::WaitForSingleObject(mutex.get(), 0);
    if (state == WAIT_OBJECT_0 || state == WAIT_ABANDONED) {
      break;
    }
    if (state != WAIT_TIMEOUT) {
      return StartupError(L"暂时无法打开工作台，请稍后再试。");
    }
    if (ActivateExistingWindow(
            ::FindWindowW(Win32Window::kClassName, nullptr))) {
      return EXIT_SUCCESS;
    }
    if (::GetTickCount64() >= deadline) {
      return StartupError(L"帧集快拍已经在运行，请从任务栏或系统托盘打开。");
    }
    // A launch at the same time as the first one may beat window creation.
    ::Sleep(50);
  }

  // Attach to console when present (e.g., 'flutter run') or create a
  // new console when running with a debugger.
  if (!::AttachConsole(ATTACH_PARENT_PROCESS) && ::IsDebuggerPresent()) {
    CreateAndAttachConsole();
  }

  const bool affected = NeedsGraphicsCompatibility();
  const bool warp = affected &&
      std::find(arguments.begin(), arguments.end(), "--graphics-hardware") ==
          arguments.end();
  if (warp && !workstation_graphics::PrimeWarp()) {
    return StartupError(L"软件渲染初始化失败。可用 --graphics-hardware 启动硬件兼容模式。");
  }

  // Initialize COM, so that it is available for use in the library and/or
  // plugins.
  const HRESULT com_result = ::CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);

  flutter::DartProject project(L"data");

  auto command_line_arguments = arguments;

  const bool requested =
      std::find(command_line_arguments.begin(), command_line_arguments.end(),
                "--graphics-compatibility") != command_line_arguments.end();
  if (requested || affected) {
    if (!requested) {
      command_line_arguments.emplace_back("--graphics-compatibility");
    }
    // Select the supported Skia renderer before initializing Flutter.
    project.set_impeller_switch(flutter::ImpellerSwitch::Disabled);
  }
  project.set_dart_entrypoint_arguments(std::move(command_line_arguments));

  FlutterWindow window(project, warp);
  Win32Window::Point origin(10, 10);
  Win32Window::Size size(1280, 720);
  int exit_code = EXIT_FAILURE;
  if (window.Create(kWorkstationTitle, origin, size)) {
    window.SetQuitOnClose(true);

    ::MSG msg;
    BOOL status;
    while ((status = ::GetMessage(&msg, nullptr, 0, 0)) > 0) {
      ::TranslateMessage(&msg);
      ::DispatchMessage(&msg);
    }
    if (status == 0) exit_code = EXIT_SUCCESS;
  }

  window.Destroy();
  if (SUCCEEDED(com_result)) ::CoUninitialize();
  return exit_code;
}
