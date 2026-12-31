#pragma once

#ifdef _DEBUG
#include <windows.h>
#include <dbghelp.h>
#include <fstream>
#include <string>

#pragma comment(lib, "dbghelp.lib")

namespace debug_diagnostics {
inline std::wstring dump_path;
inline std::wstring directory;
inline LPTOP_LEVEL_EXCEPTION_FILTER previous_filter = nullptr;

inline LONG WINAPI WriteDump(EXCEPTION_POINTERS* exception) {
  HANDLE file = CreateFileW(dump_path.c_str(), GENERIC_WRITE, 0, nullptr,
                            CREATE_NEW, FILE_ATTRIBUTE_NORMAL, nullptr);
  if (file != INVALID_HANDLE_VALUE) {
    MINIDUMP_EXCEPTION_INFORMATION info{GetCurrentThreadId(), exception, FALSE};
    const BOOL ok = MiniDumpWriteDump(GetCurrentProcess(), GetCurrentProcessId(),
                                      file, MiniDumpNormal, &info, nullptr, nullptr);
    CloseHandle(file);
    if (!ok) DeleteFileW(dump_path.c_str());
  }
  return previous_filter ? previous_filter(exception) : EXCEPTION_CONTINUE_SEARCH;
}

inline void Start() {
  wchar_t path[MAX_PATH];
  const DWORD size = GetEnvironmentVariableW(L"LVPAI_DEBUG_DIR", path, MAX_PATH);
  if (!size || size >= MAX_PATH) return;
  directory = std::wstring(path) + L"\\";
  const auto& base = directory;
  dump_path = base + L"crash.dmp";
  previous_filter = SetUnhandledExceptionFilter(WriteDump);
  // Let the launcher acquire a process handle before Flutter initialization.
  const auto temp = base + L"app.pid.tmp";
  std::ofstream pid(temp.c_str());
  pid << GetCurrentProcessId();
  pid.close();
  if (!pid || !MoveFileW(temp.c_str(), (base + L"app.pid").c_str())) return;
  const auto ready = base + L"watching";
  for (int i = 0; i < 100; ++i) {
    if (GetFileAttributesW(ready.c_str()) != INVALID_FILE_ATTRIBUTES) break;
    Sleep(20);
  }
}
}  // namespace debug_diagnostics
#endif
