#pragma once

#include <windows.h>
#include <d3d11.h>
#include <wrl/client.h>

#include <string>

namespace workstation_graphics {

// Flutter Windows does not expose D3D_DRIVER_TYPE_WARP. The D3D11 runtime
// caches its per-executable DirectX Control Panel settings on first use.
// Prime it BEFORE COM, Flutter, plugins or worker threads start. Use a
// private volatile tree, never the user's real Direct3D settings.
inline bool PrimeWarp() {
  wchar_t exe[MAX_PATH];
  const DWORD length = GetModuleFileNameW(nullptr, exe, MAX_PATH);
  if (length == 0 || length >= MAX_PATH) return false;

  const auto path = L"Software\\ZhenjiGraphics-" +
                    std::to_wstring(GetCurrentProcessId()) + L"-" +
                    std::to_wstring(GetTickCount64());
  HKEY root = nullptr;
  DWORD disposition = 0;
  if (RegCreateKeyExW(HKEY_CURRENT_USER, path.c_str(), 0, nullptr,
                      REG_OPTION_VOLATILE, KEY_ALL_ACCESS, nullptr, &root,
                      &disposition) != ERROR_SUCCESS) {
    return false;
  }
  if (disposition != REG_CREATED_NEW_KEY) {
    RegCloseKey(root);
    return false;
  }

  HKEY app = nullptr;
  bool ready = false;
  if (RegCreateKeyExW(root, L"Software\\Microsoft\\Direct3D\\Application0", 0,
                      nullptr, REG_OPTION_VOLATILE, KEY_SET_VALUE, nullptr,
                      &app, nullptr) == ERROR_SUCCESS) {
    constexpr wchar_t behavior[] = L"ForceWARP=1";
    ready = RegSetValueExW(app, L"Name", 0, REG_SZ,
                           reinterpret_cast<const BYTE*>(exe),
                           (length + 1) * sizeof(wchar_t)) == ERROR_SUCCESS &&
            RegSetValueExW(app, L"D3DBehaviors", 0, REG_SZ,
                           reinterpret_cast<const BYTE*>(behavior),
                           sizeof(behavior)) == ERROR_SUCCESS;
    RegCloseKey(app);
  }

  HRESULT hr = E_FAIL;
  if (ready && RegOverridePredefKey(HKEY_CURRENT_USER, root) == ERROR_SUCCESS) {
    Microsoft::WRL::ComPtr<ID3D11Device> device;
    hr = D3D11CreateDevice(nullptr, D3D_DRIVER_TYPE_HARDWARE, nullptr, 0,
                           nullptr, 0, D3D11_SDK_VERSION, &device, nullptr,
                           nullptr);
    if (RegOverridePredefKey(HKEY_CURRENT_USER, nullptr) != ERROR_SUCCESS) {
      // Never start the application with a redirected user profile.
      ExitProcess(ERROR_BAD_ENVIRONMENT);
    }
  }
  RegCloseKey(root);
  const auto removed = RegDeleteTreeW(HKEY_CURRENT_USER, path.c_str());
  return SUCCEEDED(hr) && removed == ERROR_SUCCESS;
}
}  // namespace workstation_graphics
