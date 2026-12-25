#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>
#include <windows.h>

#include <cstdlib>
#include <filesystem>
#include <string>
#include <string_view>
#include <utility>

#include "flutter_window.h"
#include "single_instance.h"
#include "utils.h"

namespace {
struct UniqueHandle {
  HANDLE handle = nullptr;
  ~UniqueHandle() {
    if (handle != nullptr) {
      ::CloseHandle(handle);
    }
  }
};

struct ActivateWindowSearch {
  UINT message = 0;
  bool activated = false;
};

BOOL CALLBACK EnumActivateWindowProc(HWND hwnd, LPARAM lparam) noexcept {
  auto* search = reinterpret_cast<ActivateWindowSearch*>(lparam);
  if (search == nullptr || search->message == 0) {
    return FALSE;
  }
  wchar_t class_name[64] = {};
  const int length = ::GetClassNameW(hwnd, class_name, 64);
  if (length <= 0 || std::wstring_view(class_name, length) !=
                         L"FLUTTER_RUNNER_WIN32_WINDOW") {
    return TRUE;
  }
  DWORD_PTR reply = 0;
  if (::SendMessageTimeoutW(hwnd, search->message, 0, 0,
                            SMTO_ABORTIFHUNG | SMTO_NORMAL, 2000, &reply) !=
          0 &&
      static_cast<LRESULT>(reply) == kSingleInstanceAck) {
    search->activated = true;
    return FALSE;
  }
  return TRUE;
}

bool NotifyExistingInstance() {
  ::AllowSetForegroundWindow(ASFW_ANY);
  const UINT activate_msg = ::RegisterWindowMessageW(kActivateWindowMessageName);
  if (activate_msg == 0) {
    return false;
  }
  ActivateWindowSearch search{activate_msg, false};
  ::EnumWindows(EnumActivateWindowProc, reinterpret_cast<LPARAM>(&search));
  return search.activated;
}

HMODULE LoadRustLibrary() {
  std::wstring executable(32768, L'\0');
  const auto length = ::GetModuleFileNameW(
      nullptr, executable.data(), static_cast<DWORD>(executable.size()));
  if (length == 0 || length >= executable.size()) {
    return nullptr;
  }
  executable.resize(length);
  const auto library_path = std::filesystem::path(executable).parent_path() /
                            L"rust_lib_pagashell.dll";
  return ::LoadLibraryExW(
      library_path.c_str(), nullptr,
      LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR | LOAD_LIBRARY_SEARCH_SYSTEM32);
}

int RunRustCommand(const char* entry_point) {
  const auto library = LoadRustLibrary();
  if (library == nullptr) {
    return EXIT_FAILURE;
  }
  // The Rust entry point returns INT_PTR using the Windows calling convention.
  const auto run = ::GetProcAddress(library, entry_point);
  // Keep the library loaded until process exit, including if Rust has
  // abandoned a stalled pipe thread during shutdown.
  return run && run() == 0 ? EXIT_SUCCESS : EXIT_FAILURE;
}

void EnableProcessDpiAwareness() {
  using SetProcessDpiAwarenessContextFn = BOOL(WINAPI*)(DPI_AWARENESS_CONTEXT);
  HMODULE user32 = ::GetModuleHandleW(L"user32.dll");
  if (user32 == nullptr) {
    return;
  }
  auto set_context = reinterpret_cast<SetProcessDpiAwarenessContextFn>(
      ::GetProcAddress(user32, "SetProcessDpiAwarenessContext"));
  if (set_context != nullptr) {
    set_context(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
  }
}
}  // namespace

int APIENTRY wWinMain(_In_ HINSTANCE instance, _In_opt_ HINSTANCE prev,
                      _In_ wchar_t *command_line, _In_ int show_command) {
  auto command_line_arguments = GetCommandLineArguments();
  // Preserve inherited stdio pipes. Skip the UI mutex and AttachConsole.
  if (!command_line_arguments.empty() &&
      command_line_arguments.front() == "--mcp-stdio") {
    return RunRustCommand("pagashell_mcp_stdio_main");
  }
  if (command_line_arguments.size() == 1 &&
      command_line_arguments.front() == "--pagashell-rdp-worker") {
    return RunRustCommand("pagashell_rdp_worker_main");
  }

  UniqueHandle instance_mutex{
      ::CreateMutexW(nullptr, FALSE, kSingleInstanceMutexName)};
  if (instance_mutex.handle != nullptr &&
      ::GetLastError() == ERROR_ALREADY_EXISTS) {
    NotifyExistingInstance();
    return EXIT_SUCCESS;
  }

  EnableProcessDpiAwareness();

  // Attach to console when present (e.g., 'flutter run') or create a
  // new console when running with a debugger.
  if (!::AttachConsole(ATTACH_PARENT_PROCESS) && ::IsDebuggerPresent()) {
    CreateAndAttachConsole();
  }

  // Initialize COM, so that it is available for use in the library and/or
  // plugins.
  ::CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);

  flutter::DartProject project(L"data");

  project.set_dart_entrypoint_arguments(std::move(command_line_arguments));

  FlutterWindow window(project);
  Win32Window::Point origin(10, 10);
  Win32Window::Size size(1200, 760);
  if (!window.Create(L"PagaShell", origin, size)) {
    return EXIT_FAILURE;
  }
  window.SetQuitOnClose(true);

  ::MSG msg;
  while (::GetMessage(&msg, nullptr, 0, 0)) {
    ::TranslateMessage(&msg);
    ::DispatchMessage(&msg);
  }

  // Plugins may own COM objects. Release them before uninitializing the
  // apartment, also when the loop exits through an external WM_QUIT.
  window.Destroy();
  ::CoUninitialize();
  return EXIT_SUCCESS;
}
