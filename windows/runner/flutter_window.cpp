#include "flutter_window.h"

#include <cstdio>
#include <dxgi.h>
#include <optional>
#include <wrl/client.h>
#ifdef _DEBUG
#include <oleacc.h>
#pragma comment(lib, "oleacc.lib")
#endif

#include "debug_diagnostics.h"
#include "flutter/generated_plugin_registrant.h"

FlutterWindow::FlutterWindow(const flutter::DartProject& project, bool require_warp)
    : project_(project), require_warp_(require_warp) {}

FlutterWindow::~FlutterWindow() {
  Destroy();
}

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
  // Verify the actual Flutter device. D3D11's cached preferences are not
  // guaranteed to work on every Windows runtime.
  Microsoft::WRL::ComPtr<IDXGIAdapter> adapter;
  DXGI_ADAPTER_DESC desc{};
  if (flutter_controller_->engine()->GetGraphicsAdapter(&adapter) && adapter) {
    adapter->GetDesc(&desc);
  }
  const bool software = desc.VendorId == 0x1414 && desc.DeviceId == 0x008c;
#ifdef _DEBUG
  char line[80];
  std::snprintf(line, sizeof(line), "Workstation DXGI %04x:%04x WARP=%d",
                desc.VendorId, desc.DeviceId, software);
  std::puts(line);
  if (!debug_diagnostics::dump_path.empty()) {
    const auto path = debug_diagnostics::directory + L"adapter.log";
    std::ofstream(path.c_str()) << line << '\n';
  }
#endif
  if (require_warp_ && !software) {
    MessageBoxW(GetHandle(), L"未能启用软件渲染。可用 --graphics-hardware 启动硬件兼容模式。",
                L"帧集快拍", MB_OK | MB_ICONWARNING);
    return false;
  }
  RegisterPlugins(flutter_controller_->engine());
  SetChildContent(flutter_controller_->view()->GetNativeWindow());

  flutter_controller_->engine()->SetNextFrameCallback([&]() {
#ifdef _DEBUG
    // The isolated test needs a real WM_GETOBJECT request. Dart's
    // ensureSemantics alone does not activate the Windows AX bridge.
    if (GetEnvironmentVariableW(L"LVPAI_AX_STRESS", nullptr, 0) > 0) {
      Microsoft::WRL::ComPtr<IAccessible> client;
      AccessibleObjectFromWindow(
          flutter_controller_->view()->GetNativeWindow(),
          static_cast<DWORD>(OBJID_CLIENT), IID_IAccessible,
          reinterpret_cast<void**>(client.GetAddressOf()));
    }
#endif
    this->Show();
  });

  // Flutter can complete the first frame before the "show window" callback is
  // registered. The following call ensures a frame is pending to ensure the
  // window is shown. It is a no-op if the first frame hasn't completed yet.
  flutter_controller_->ForceRedraw();

  return true;
}

void FlutterWindow::OnDestroy() {
  // Destroying the controller can synchronously dispatch messages to its
  // parent window. Clear the member before the engine tears down its view.
  flutter_controller_.reset();

  Win32Window::OnDestroy();
}

LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                              WPARAM const wparam,
                              LPARAM const lparam) noexcept {
  // Give Flutter, including plugins, an opportunity to handle window messages.
  if (flutter_controller_) {
    std::optional<LRESULT> result =
        flutter_controller_->HandleTopLevelWindowProc(hwnd, message, wparam,
                                                      lparam);
    if (result) {
      return *result;
    }
  }

  if (message == WM_FONTCHANGE && flutter_controller_ &&
      flutter_controller_->view()) {
    flutter_controller_->engine()->ReloadSystemFonts();
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}
