#include "desktop_windows.h"

#include <flutter/standard_method_codec.h>
#include <flutter_windows.h>

#include <cstring>
#include <string>
#include <utility>

#include "rdp_cursor.h"
#include "rdp_keyboard.h"
#include "resource.h"

namespace {
using Value = flutter::EncodableValue;
using Map = flutter::EncodableMap;
using Channel = flutter::MethodChannel<Value>;
using Result = flutter::MethodResult<Value>;
constexpr wchar_t kWindowClass[] = L"PagaShellRemoteDesktop";

// Flutter 3.50 exports this non-owning entry point in flutter_windows_internal.h
// but does not distribute that header with desktop builds. Fail in the tab if
// the runtime lacks it. The public Create function would take engine ownership.
struct ViewProperties {
  int width;
  int height;
};
using GetEngine = FlutterDesktopEngineRef (*)(int64_t);
using AddView = FlutterDesktopViewControllerRef (*)(FlutterDesktopEngineRef,
                                                   const ViewProperties*);

template <typename T>
T EngineFunction(const char* name) {
  HMODULE module = GetModuleHandleW(L"flutter_windows.dll");
  FARPROC entry = module ? GetProcAddress(module, name) : nullptr;
  T function = nullptr;
  static_assert(sizeof(function) == sizeof(entry));
  std::memcpy(&function, &entry, sizeof(function));
  return function;
}

int64_t Integer(const Map& args, const char* name) {
  const auto it = args.find(Value(name));
  if (it == args.end()) return -1;
  if (const auto* n = std::get_if<int32_t>(&it->second)) return *n;
  if (const auto* n = std::get_if<int64_t>(&it->second)) return *n;
  return -1;
}

std::wstring Title(const Map& args) {
  const auto it = args.find(Value("title"));
  const auto* title = it == args.end() ? nullptr :
      std::get_if<std::string>(&it->second);
  if (!title || title->empty()) return L"PagaShell";
  const int length = static_cast<int>(title->size());
  const int n = MultiByteToWideChar(CP_UTF8, 0, title->data(), length, nullptr, 0);
  std::wstring result(n, L'\0');
  MultiByteToWideChar(CP_UTF8, 0, title->data(), length, result.data(), n);
  return result;
}

bool Screen(HWND hwnd, RECT* area) {
  MONITORINFO monitor{};
  monitor.cbSize = sizeof(monitor);
  if (!GetMonitorInfoW(MonitorFromWindow(hwnd, MONITOR_DEFAULTTONEAREST),
                       &monitor)) return false;
  *area = monitor.rcMonitor;
  return true;
}
}  // namespace

struct DesktopWindows::Desktop {
  Channel* events;
  HWND window = nullptr;
  HWND view = nullptr;
  FlutterDesktopViewControllerRef controller = nullptr;
  int64_t id = -1;
  std::unique_ptr<RdpKeyboardCapture> keyboard;
  bool minimized = false;

  explicit Desktop(Channel* channel) : events(channel) {}

  ~Desktop() {
    events = nullptr;
    keyboard.reset();
    if (window) ShowWindow(window, SW_HIDE);
    view = nullptr;
    if (controller) FlutterDesktopViewControllerDestroy(controller);
    controller = nullptr;
    if (window) DestroyWindow(window);
  }

  bool Create(HWND main, const Map& args, Channel* keys, RdpCursorRegistry* cursors) {
    const auto get_engine = EngineFunction<GetEngine>("FlutterDesktopEngineForId");
    const auto add_view =
        EngineFunction<AddView>("FlutterDesktopEngineCreateViewController");
    const auto engine_id = Integer(args, "engineId");
    RECT r{};
    if (!get_engine || !add_view || engine_id == -1 || !Screen(main, &r)) return false;
    const auto engine = get_engine(engine_id);
    if (!engine) return false;
    WNDCLASSW wc{};
    wc.hInstance = GetModuleHandleW(nullptr);
    wc.lpszClassName = kWindowClass;
    wc.lpfnWndProc = WindowProc;
    wc.hIcon = LoadIconW(wc.hInstance, MAKEINTRESOURCEW(IDI_APP_ICON));
    wc.hCursor = LoadCursorW(nullptr, IDC_ARROW);
    wc.hbrBackground = static_cast<HBRUSH>(GetStockObject(BLACK_BRUSH));
    if (!RegisterClassW(&wc) && GetLastError() != ERROR_CLASS_ALREADY_EXISTS) return false;

    const ViewProperties size{static_cast<int>(r.right - r.left),
                              static_cast<int>(r.bottom - r.top)};
    // No owner or TOPMOST style: each session participates in Alt+Tab and
    // minimizing the main window must not minimize the desktops.
    window = CreateWindowExW(WS_EX_APPWINDOW, kWindowClass, Title(args).c_str(),
        WS_POPUP | WS_MINIMIZEBOX | WS_SYSMENU | WS_CLIPCHILDREN,
        r.left, r.top, size.width, size.height, nullptr, nullptr, wc.hInstance, this);
    if (!window) return false;
    controller = add_view(engine, &size);
    if (!controller) return false;
    id = FlutterDesktopViewControllerGetViewId(controller);
    view = FlutterDesktopViewGetHWND(FlutterDesktopViewControllerGetView(controller));
    if (id <= 0 || !view) return false;
    SetParent(view, window);
    if (GetParent(view) != window) return false;
    MoveWindow(view, 0, 0, size.width, size.height, TRUE);
    keyboard = std::make_unique<RdpKeyboardCapture>(window, view, keys);
    return cursors->AttachView(view);
  }

  void Notify(const char* name) {
    if (events && id > 0) events->InvokeMethod(name, std::make_unique<Value>(id));
  }

  void Activate() {
    ShowWindow(window, IsIconic(window) ? SW_RESTORE : SW_SHOW);
    SetForegroundWindow(window);
    if (GetForegroundWindow() == window) SetFocus(view);
    FlutterDesktopViewControllerForceRedraw(controller);
  }

  static LRESULT CALLBACK WindowProc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp) {
    auto* self = reinterpret_cast<Desktop*>(GetWindowLongPtrW(hwnd, GWLP_USERDATA));
    if (msg == WM_NCCREATE) {
      self = static_cast<Desktop*>(reinterpret_cast<CREATESTRUCTW*>(lp)->lpCreateParams);
      SetWindowLongPtrW(hwnd, GWLP_USERDATA, reinterpret_cast<LONG_PTR>(self));
    }
    if (!self) return DefWindowProcW(hwnd, msg, wp, lp);
    switch (msg) {
      case WM_CLOSE:
        self->Notify("close");
        return 0;
      case RdpKeyboardCapture::kKeyMessage:
        if (self->keyboard) self->keyboard->Dispatch(wp, lp);
        return 0;
      case WM_ACTIVATE:
        if (LOWORD(wp) == WA_INACTIVE) {
          if (self->keyboard) self->keyboard->Deactivate();
          self->Notify("blur");
        } else if (self->view) {
          SetFocus(self->view);
          self->Notify("focus");
        }
        break;
      case WM_SETFOCUS:
        if (self->view) SetFocus(self->view);
        break;
      case WM_SIZE:
        if ((wp == SIZE_MINIMIZED) != self->minimized) {
          self->minimized = wp == SIZE_MINIMIZED;
          self->Notify(self->minimized ? "hide" : "restore");
        }
        if (self->view && !self->minimized)
          MoveWindow(self->view, 0, 0, LOWORD(lp), HIWORD(lp), TRUE);
        break;
      case WM_DISPLAYCHANGE:
      case WM_DPICHANGED: {
        RECT r{};
        if (Screen(hwnd, &r)) {
          SetWindowPos(hwnd, nullptr, r.left, r.top, r.right - r.left,
                       r.bottom - r.top, SWP_NOZORDER | SWP_NOACTIVATE);
        }
        break;
      }
      case WM_NCDESTROY:
        SetWindowLongPtrW(hwnd, GWLP_USERDATA, 0);
        self->window = nullptr;
        break;
    }
    LRESULT result = 0;
    if (self->controller && FlutterDesktopViewControllerHandleTopLevelWindowProc(
            self->controller, hwnd, msg, wp, lp, &result)) return result;
    return DefWindowProcW(hwnd, msg, wp, lp);
  }
};

DesktopWindows::DesktopWindows(HWND main, flutter::BinaryMessenger* messenger,
                               Channel* keyboard, RdpCursorRegistry* cursors)
    : channel_(messenger, "pagashell/desktopWindows",
               &flutter::StandardMethodCodec::GetInstance()) {
  channel_.SetMethodCallHandler(
      [this, main, keyboard, cursors](const flutter::MethodCall<Value>& call,
                                     std::unique_ptr<Result> result) {
        const auto* args = call.arguments() ? std::get_if<Map>(call.arguments()) : nullptr;
        if (!args) {
          result->Error("desktop_arguments", "Expected a map");
          return;
        }
        const auto& name = call.method_name();
        if (name == "create") {
          auto desktop = std::make_unique<Desktop>(&channel_);
          if (!desktop->Create(main, *args, keyboard, cursors)) {
            result->Error("desktop_create", "Could not add a Flutter desktop view");
            return;
          }
          const auto id = desktop->id;
          windows_.emplace(id, std::move(desktop));
          result->Success(Value(id));
          return;
        }
        auto it = windows_.find(Integer(*args, "viewId"));
        if (it == windows_.end()) {
          result->Success(Value(false));
          return;
        }
        Desktop& desktop = *it->second;
        if (name == "show" || name == "activate") {
          desktop.Activate();
        } else if (name == "leave") {
          ShowWindow(desktop.window, SW_HIDE);
        } else if (name == "destroy") {
          windows_.erase(it);
        } else if (name == "requestClose") {
          SendMessageW(desktop.window, WM_CLOSE, 0, 0);
        } else if (name == "isFullscreen") {
          result->Success(Value(IsWindowVisible(desktop.window) != FALSE));
          return;
        } else {
          result->NotImplemented();
          return;
        }
        result->Success(Value(true));
      });
}

DesktopWindows::~DesktopWindows() {
  channel_.SetMethodCallHandler(nullptr);
  windows_.clear();
}

bool DesktopWindows::StartCapture(int64_t view_id, int32_t owner) {
  auto it = windows_.find(view_id);
  return it != windows_.end() && it->second->keyboard->Start(owner);
}

void DesktopWindows::StopCapture(int32_t owner) {
  for (auto& pair : windows_) pair.second->keyboard->Stop(owner, false);
}
