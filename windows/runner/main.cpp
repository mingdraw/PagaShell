#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>
#include <windows.h>

#include <cstdint>
#include <cstring>
#include <filesystem>
#include <memory>
#include <mutex>
#include <optional>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

#include "flutter_window.h"
#include "single_instance.h"
#include "system_tray.h"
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

extern "C" {
struct PagaTrayItemC {
  int32_t parent_index;
  const char* id;
  const char* label;
  uint8_t kind;
  bool enabled;
  bool checked;
};

struct PagaTrayStateC {
  const char* tooltip;
  bool has_active_services;
  const PagaTrayItemC* items;
  size_t item_count;
};

struct PagaDaemonCallbacksC {
  void* ctx;
  void(__cdecl* update_tray)(void*, const PagaTrayStateC*);
  void(__cdecl* set_background_mode)(void*, bool);
  bool(__cdecl* copy_text)(void*, const char*);
  void(__cdecl* exit_loop)(void*);
};
}  // extern "C"

struct PendingTrayUpdate {
  std::string tooltip;
  bool has_active_services = false;
  std::vector<WindowsSystemTray::MenuItem> items;
};

struct DaemonTrayHost {
  HWND hwnd = nullptr;
  void* daemon = nullptr;
  std::unique_ptr<WindowsSystemTray> tray;
  std::mutex mu;
  std::optional<PendingTrayUpdate> pending_tray;
  void(__stdcall* tray_activated)(void*) = nullptr;
  void(__stdcall* tray_menu_selected)(void*, const char*) = nullptr;
  void(__stdcall* request_quit)(void*) = nullptr;
};

constexpr UINT kDaemonUpdateTrayMsg = WM_APP + 10;
constexpr UINT kDaemonExitLoopMsg = WM_APP + 11;

std::vector<WindowsSystemTray::MenuItem> ConvertTrayItemsC(
    const PagaTrayItemC* items, size_t count) {
  if (!items || count == 0) return {};
  struct Node {
    WindowsSystemTray::MenuItem item;
    int32_t parent_index = -1;
    std::vector<size_t> child_indices;
  };
  std::vector<Node> nodes;
  nodes.reserve(count);
  for (size_t i = 0; i < count; ++i) {
    Node node;
    node.item.id = items[i].id ? std::string(items[i].id) : std::string();
    node.item.label =
        items[i].label ? std::string(items[i].label) : std::string();
    switch (items[i].kind) {
      case 1: node.item.kind = "checkbox"; break;
      case 2: node.item.kind = "separator"; break;
      case 3: node.item.kind = "submenu"; break;
      default: node.item.kind = "normal"; break;
    }
    node.item.enabled = items[i].enabled;
    node.item.checked = items[i].checked;
    node.parent_index = items[i].parent_index;
    nodes.push_back(std::move(node));
  }
  std::vector<size_t> roots;
  for (size_t i = 0; i < nodes.size(); ++i) {
    const int32_t p = nodes[i].parent_index;
    if (p >= 0 && static_cast<size_t>(p) < i) {
      nodes[static_cast<size_t>(p)].child_indices.push_back(i);
    } else {
      roots.push_back(i);
    }
  }
  auto build = [&](auto& self, size_t idx) -> WindowsSystemTray::MenuItem {
    auto out = nodes[idx].item;
    out.children.reserve(nodes[idx].child_indices.size());
    for (size_t child_idx : nodes[idx].child_indices) {
      out.children.push_back(self(self, child_idx));
    }
    return out;
  };
  std::vector<WindowsSystemTray::MenuItem> roots_out;
  roots_out.reserve(roots.size());
  for (size_t root_idx : roots) {
    roots_out.push_back(build(build, root_idx));
  }
  return roots_out;
}

bool CopyUtf8ToClipboard(HWND hwnd, const char* utf8) {
  if (!utf8) return false;
  const int len = static_cast<int>(std::strlen(utf8));
  const int wide_len = ::MultiByteToWideChar(CP_UTF8, 0, utf8, len, nullptr, 0);
  if (wide_len < 0) return false;
  const size_t bytes = (static_cast<size_t>(wide_len) + 1) * sizeof(wchar_t);
  HGLOBAL mem = ::GlobalAlloc(GMEM_MOVEABLE, bytes);
  if (!mem) return false;
  auto* dst = static_cast<wchar_t*>(::GlobalLock(mem));
  if (!dst) {
    ::GlobalFree(mem);
    return false;
  }
  if (wide_len > 0) {
    ::MultiByteToWideChar(CP_UTF8, 0, utf8, len, dst, wide_len);
  }
  dst[wide_len] = L'\0';
  ::GlobalUnlock(mem);
  if (!::OpenClipboard(hwnd)) {
    ::GlobalFree(mem);
    return false;
  }
  ::EmptyClipboard();
  if (!::SetClipboardData(CF_UNICODETEXT, mem)) {
    ::CloseClipboard();
    ::GlobalFree(mem);
    return false;
  }
  ::CloseClipboard();
  return true;
}

LRESULT CALLBACK DaemonTrayWndProc(HWND hwnd, UINT message, WPARAM wparam,
                                     LPARAM lparam) {
  if (message == WM_NCCREATE) {
    auto* cs = reinterpret_cast<CREATESTRUCTW*>(lparam);
    ::SetWindowLongPtrW(hwnd, GWLP_USERDATA,
                        reinterpret_cast<LONG_PTR>(cs->lpCreateParams));
    return TRUE;
  }
  auto* host = reinterpret_cast<DaemonTrayHost*>(
      ::GetWindowLongPtrW(hwnd, GWLP_USERDATA));
  if (host) {
    if (host->tray) {
      if (auto res = host->tray->HandleMessage(hwnd, message, wparam, lparam)) {
        return *res;
      }
    }
    if (message == kDaemonUpdateTrayMsg) {
      std::optional<PendingTrayUpdate> update;
      {
        std::lock_guard<std::mutex> lock(host->mu);
        update = std::move(host->pending_tray);
        host->pending_tray.reset();
      }
      if (update && host->tray) {
        host->tray->ApplyState(update->tooltip, update->has_active_services,
                               std::move(update->items));
      }
      return 0;
    }
    if (message == kDaemonExitLoopMsg) {
      ::PostQuitMessage(0);
      return 0;
    }
    if (message == WM_CLOSE || message == WM_QUERYENDSESSION ||
        message == WM_ENDSESSION) {
      if (host->daemon && host->request_quit) {
        host->request_quit(host->daemon);
      }
      if (message == WM_QUERYENDSESSION) return TRUE;
      return 0;
    }
  }
  return ::DefWindowProcW(hwnd, message, wparam, lparam);
}

int RunDaemon() {
  const auto library = LoadRustLibrary();
  if (!library) return EXIT_FAILURE;

  using StartFn = void*(WINAPI*)(const PagaDaemonCallbacksC*);
  using StopFn = void(WINAPI*)(void*);
  using ActivatedFn = void(WINAPI*)(void*);
  using MenuFn = void(WINAPI*)(void*, const char*);
  using QuitFn = void(WINAPI*)(void*);

  const auto daemon_start =
      reinterpret_cast<StartFn>(::GetProcAddress(library, "pagashell_daemon_start"));
  const auto daemon_stop =
      reinterpret_cast<StopFn>(::GetProcAddress(library, "pagashell_daemon_stop"));
  const auto tray_activated = reinterpret_cast<ActivatedFn>(
      ::GetProcAddress(library, "pagashell_daemon_tray_activated"));
  const auto tray_menu = reinterpret_cast<MenuFn>(
      ::GetProcAddress(library, "pagashell_daemon_tray_menu_selected"));
  const auto request_quit = reinterpret_cast<QuitFn>(
      ::GetProcAddress(library, "pagashell_daemon_request_quit"));
  if (!daemon_start || !daemon_stop) {
    return EXIT_FAILURE;
  }

  ::CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);
  const HINSTANCE instance = ::GetModuleHandleW(nullptr);
  constexpr wchar_t kClassName[] = L"PAGASHELL_DAEMON_TRAY_WINDOW";
  WNDCLASSW wc{};
  wc.lpfnWndProc = DaemonTrayWndProc;
  wc.hInstance = instance;
  wc.lpszClassName = kClassName;
  ::RegisterClassW(&wc);

  DaemonTrayHost host;
  host.tray_activated = tray_activated;
  host.tray_menu_selected = tray_menu;
  host.request_quit = request_quit;

  // Use a hidden top-level window (not HWND_MESSAGE) so taskbar/theme broadcasts arrive.
  host.hwnd = ::CreateWindowExW(0, kClassName, L"PagaShell Daemon", WS_OVERLAPPED,
                                0, 0, 0, 0, nullptr, nullptr, instance, &host);
  if (!host.hwnd) {
    ::CoUninitialize();
    return EXIT_FAILURE;
  }

  host.tray = std::make_unique<WindowsSystemTray>(
      host.hwnd,
      [&host]() {
        if (host.daemon && host.tray_activated) {
          host.tray_activated(host.daemon);
        }
      },
      [&host](const std::string& id) {
        if (host.daemon && host.tray_menu_selected) {
          host.tray_menu_selected(host.daemon, id.c_str());
        }
      });

  PagaDaemonCallbacksC callbacks{};
  callbacks.ctx = &host;
  callbacks.update_tray = [](void* raw, const PagaTrayStateC* state) {
    if (!raw || !state) return;
    auto* h = static_cast<DaemonTrayHost*>(raw);
    PendingTrayUpdate next;
    next.tooltip = state->tooltip ? std::string(state->tooltip) : "PagaShell";
    next.has_active_services = state->has_active_services;
    next.items = ConvertTrayItemsC(state->items, state->item_count);
    {
      std::lock_guard<std::mutex> lock(h->mu);
      h->pending_tray = std::move(next);
    }
    ::PostMessageW(h->hwnd, kDaemonUpdateTrayMsg, 0, 0);
  };
  callbacks.set_background_mode = nullptr;
  callbacks.copy_text = [](void* raw, const char* text) -> bool {
    auto* h = static_cast<DaemonTrayHost*>(raw);
    return h && CopyUtf8ToClipboard(h->hwnd, text);
  };
  callbacks.exit_loop = [](void* raw) {
    auto* h = static_cast<DaemonTrayHost*>(raw);
    if (h && h->hwnd) {
      ::PostMessageW(h->hwnd, kDaemonExitLoopMsg, 0, 0);
    }
  };

  host.daemon = daemon_start(&callbacks);
  if (!host.daemon) {
    host.tray->Dispose();
    ::DestroyWindow(host.hwnd);
    ::CoUninitialize();
    return EXIT_FAILURE;
  }

  ::MSG msg;
  while (::GetMessage(&msg, nullptr, 0, 0)) {
    ::TranslateMessage(&msg);
    ::DispatchMessage(&msg);
  }

  void* daemon_ptr = host.daemon;
  host.daemon = nullptr;
  daemon_stop(daemon_ptr);
  host.tray->Dispose();
  host.tray.reset();
  ::DestroyWindow(host.hwnd);
  host.hwnd = nullptr;
  ::CoUninitialize();
  return EXIT_SUCCESS;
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
  if (command_line_arguments.size() == 1) {
    if (command_line_arguments.front() == "--pagashell-rdp-worker") {
      return RunRustCommand("pagashell_rdp_worker_main");
    }
    if (command_line_arguments.front() == "--pagashell-daemon") {
      return RunDaemon();
    }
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
