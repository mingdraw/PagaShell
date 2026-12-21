#include "system_tray.h"

#include <cstdlib>
#include <cstring>
#include <cwchar>
#include <utility>

#include "resource.h"

namespace {
using Value = flutter::EncodableValue;
using Map = flutter::EncodableMap;
using List = flutter::EncodableList;
using Result = flutter::MethodResult<Value>;

constexpr UINT kTrayIconId = 1;
constexpr UINT kTrayCallbackMessage = WM_APP + 2;
constexpr GUID kTrayIconGuid{
    0x854e7211, 0x745c, 0x4d7e, {0x9b, 0xc5, 0x5b, 0xb1, 0x4c, 0x4f, 0x71, 0x8b}};

enum class PreferredMenuMode { kAllowDark = 1, kForceDark, kForceLight };

bool SupportsPreferredMenuMode() {
  // Ordinal 135 has a different signature on Windows versions before 1903.
  using GetVersion = LONG(WINAPI*)(OSVERSIONINFOW*);
  const auto ntdll = GetModuleHandleW(L"ntdll.dll");
  const auto get_version = ntdll
      ? reinterpret_cast<GetVersion>(GetProcAddress(ntdll, "RtlGetVersion"))
      : nullptr;
  OSVERSIONINFOW version{};
  version.dwOSVersionInfoSize = sizeof(version);
  return get_version && get_version(&version) == 0 &&
         (version.dwMajorVersion > 10 ||
          (version.dwMajorVersion == 10 && version.dwBuildNumber >= 18362));
}

void ApplyMenuTheme(std::optional<bool> dark_mode) {
  static const HMODULE theme = SupportsPreferredMenuMode()
      ? LoadLibraryExW(L"uxtheme.dll", nullptr, LOAD_LIBRARY_SEARCH_SYSTEM32)
      : nullptr;
  if (!theme) return;
  using SetMode = PreferredMenuMode(WINAPI*)(PreferredMenuMode);
  using FlushThemes = void(WINAPI*)();
  static const auto set_mode = reinterpret_cast<SetMode>(
      GetProcAddress(theme, MAKEINTRESOURCEA(135)));
  static const auto flush = reinterpret_cast<FlushThemes>(
      GetProcAddress(theme, MAKEINTRESOURCEA(136)));
  if (!set_mode || !flush) return;
  HIGHCONTRASTW contrast{};
  contrast.cbSize = sizeof(contrast);
  if (SystemParametersInfoW(SPI_GETHIGHCONTRAST, sizeof(contrast), &contrast, 0) &&
      (contrast.dwFlags & HCF_HIGHCONTRASTON) != 0) {
    dark_mode.reset();
  }
  set_mode(!dark_mode ? PreferredMenuMode::kAllowDark
                      : *dark_mode ? PreferredMenuMode::kForceDark
                                   : PreferredMenuMode::kForceLight);
  flush();
}

const Value* FindArgument(const Map& map, const char* name) {
  const auto found = map.find(Value(name));
  return found == map.end() ? nullptr : &found->second;
}

std::string ReadString(const Map& map, const char* name,
                       const std::string& fallback = {}) {
  const auto* value = FindArgument(map, name);
  if (!value) return fallback;
  const auto* text = std::get_if<std::string>(value);
  return text ? *text : fallback;
}

bool ReadBool(const Map& map, const char* name, bool fallback) {
  const auto* value = FindArgument(map, name);
  if (!value) return fallback;
  const auto* flag = std::get_if<bool>(value);
  return flag ? *flag : fallback;
}

std::wstring Utf8ToWide(const std::string& text) {
  if (text.empty()) return {};
  const int length = MultiByteToWideChar(
      CP_UTF8, 0, text.data(), static_cast<int>(text.size()), nullptr, 0);
  if (length <= 0) return {};
  std::wstring out(static_cast<size_t>(length), L'\0');
  MultiByteToWideChar(CP_UTF8, 0, text.data(), static_cast<int>(text.size()),
                      out.data(), length);
  return out;
}

std::wstring EscapeMenuLabel(const std::wstring& label) {
  std::wstring escaped;
  escaped.reserve(label.size());
  for (wchar_t ch : label) {
    if (ch == L'&') {
      escaped.push_back(L'&');
    }
    escaped.push_back(ch);
  }
  return escaped;
}

bool IsSystemTaskbarLight() {
  DWORD light_theme = 0;
  DWORD size = sizeof(light_theme);
  const LSTATUS status = RegGetValueW(
      HKEY_CURRENT_USER,
      L"Software\\Microsoft\\Windows\\CurrentVersion\\Themes\\Personalize",
      L"SystemUsesLightTheme", RRF_RT_REG_DWORD, nullptr, &light_theme, &size);
  return status == ERROR_SUCCESS && light_theme != 0;
}

UINT ResolveWindowDpi(HWND hwnd, UINT requested_dpi) {
  if (requested_dpi > 0) {
    return requested_dpi;
  }
  if (hwnd != nullptr) {
    using GetDpiForWindowFn = UINT(WINAPI*)(HWND);
    HMODULE user32 = GetModuleHandleW(L"user32.dll");
    if (user32 != nullptr) {
      auto get_dpi = reinterpret_cast<GetDpiForWindowFn>(
          GetProcAddress(user32, "GetDpiForWindow"));
      if (get_dpi != nullptr) {
        const UINT dpi = get_dpi(hwnd);
        if (dpi > 0) {
          return dpi;
        }
      }
    }
  }
  return 0;
}

int ResolveSmallIconMetric(int index, UINT dpi) {
  if (dpi > 0) {
    using GetSystemMetricsForDpiFn = int(WINAPI*)(int, UINT);
    HMODULE user32 = GetModuleHandleW(L"user32.dll");
    if (user32 != nullptr) {
      auto get_metric = reinterpret_cast<GetSystemMetricsForDpiFn>(
          GetProcAddress(user32, "GetSystemMetricsForDpi"));
      if (get_metric != nullptr) {
        const int value = get_metric(index, dpi);
        if (value > 0) {
          return value;
        }
      }
    }
  }
  return GetSystemMetrics(index);
}

HICON LoadTrayIcon(HWND hwnd, UINT requested_dpi, bool has_active_services,
                   bool* owns_icon) {
  const HWND taskbar = FindWindowW(L"Shell_TrayWnd", nullptr);
  UINT taskbar_dpi = 0;
  if (taskbar != nullptr) {
    using GetDpiForMonitorFn = HRESULT(WINAPI*)(HMONITOR, int, UINT*, UINT*);
    static const HMODULE shcore =
        LoadLibraryExW(L"shcore.dll", nullptr, LOAD_LIBRARY_SEARCH_SYSTEM32);
    static const auto get_dpi_for_monitor = shcore != nullptr
        ? reinterpret_cast<GetDpiForMonitorFn>(
              GetProcAddress(shcore, "GetDpiForMonitor"))
        : nullptr;
    if (get_dpi_for_monitor != nullptr) {
      UINT dpi_x = 0;
      UINT dpi_y = 0;
      if (SUCCEEDED(get_dpi_for_monitor(
              MonitorFromWindow(taskbar, MONITOR_DEFAULTTOPRIMARY), 0, &dpi_x,
              &dpi_y))) {
        taskbar_dpi = dpi_x;
      }
    }
  }
  const UINT dpi = taskbar_dpi > 0 ? taskbar_dpi
                                   : ResolveWindowDpi(hwnd, requested_dpi);
  const int cx = ResolveSmallIconMetric(SM_CXSMICON, dpi);
  const int cy = ResolveSmallIconMetric(SM_CYSMICON, dpi);
  const HINSTANCE instance = GetModuleHandleW(nullptr);
  const bool light_taskbar = IsSystemTaskbarLight();
  const auto load = [&](WORD resource_id) {
    return static_cast<HICON>(LoadImageW(instance, MAKEINTRESOURCEW(resource_id),
                                        IMAGE_ICON, cx, cy, LR_DEFAULTCOLOR));
  };
  HICON icon = nullptr;
  if (has_active_services) {
    icon = load(light_taskbar ? IDI_TRAY_ICON_DARK_ACTIVE
                              : IDI_TRAY_ICON_LIGHT_ACTIVE);
  }
  if (!icon) {
    icon = load(light_taskbar ? IDI_TRAY_ICON_DARK : IDI_TRAY_ICON_LIGHT);
  }
  if (!icon) {
    icon = load(IDI_APP_ICON);
  }
  if (icon) {
    *owns_icon = true;
    return icon;
  }
  *owns_icon = false;
  return static_cast<HICON>(LoadImageW(nullptr, IDI_APPLICATION, IMAGE_ICON, cx,
                                       cy, LR_SHARED));
}
}  // namespace

WindowsSystemTray::WindowsSystemTray(
    HWND hwnd,
    flutter::MethodChannel<flutter::EncodableValue>* channel)
    : hwnd_(hwnd), channel_(channel) {}

WindowsSystemTray::WindowsSystemTray(
    HWND hwnd,
    std::function<void()> on_icon_activated,
    std::function<void(const std::string&)> on_menu_item_selected)
    : hwnd_(hwnd),
      on_icon_activated_(std::move(on_icon_activated)),
      on_menu_item_selected_(std::move(on_menu_item_selected)) {}

WindowsSystemTray::~WindowsSystemTray() { Dispose(); }

void WindowsSystemTray::ApplyState(const std::string& tooltip,
                                   bool has_active_services,
                                   std::vector<MenuItem> items) {
  if (disposed_) return;
  if (!initialized_) {
    Initialize();
  }
  if (has_active_services_ != has_active_services) {
    has_active_services_ = has_active_services;
    ReloadIcon();
  }
  UpdateTooltip(tooltip.empty() ? "PagaShell" : tooltip);
  items_ = std::move(items);
}

void WindowsSystemTray::Handle(const flutter::MethodCall<Value>& call,
                               std::unique_ptr<Result> result) {
  if (call.method_name() == "initialize") {
    Initialize();
    result->Success();
    return;
  }
  if (call.method_name() == "update") {
    const auto* args =
        call.arguments() ? std::get_if<Map>(call.arguments()) : nullptr;
    if (!args) {
      result->Error("tray_invalid", "Invalid tray payload");
      return;
    }
    const auto* raw_items = FindArgument(*args, "items");
    const auto* item_list =
        raw_items ? std::get_if<List>(raw_items) : nullptr;
    ApplyState(
        ReadString(*args, "tooltip", "PagaShell"),
        ReadBool(*args, "hasActiveServices", false),
        item_list ? ParseMenuItems(*item_list) : std::vector<MenuItem>{});
    result->Success();
    return;
  }
  if (call.method_name() == "setBackgroundMode") {
    result->Success();
    return;
  }
  if (call.method_name() == "dispose") {
    Dispose();
    result->Success();
    return;
  }
  result->NotImplemented();
}

bool WindowsSystemTray::Initialize() {
  if (disposed_ || !hwnd_) return false;
  if (initialized_) return active_;
  initialized_ = true;

  taskbar_created_message_ = RegisterWindowMessageW(L"TaskbarCreated");
  ChangeWindowMessageFilterEx(hwnd_, kTrayCallbackMessage, MSGFLT_ALLOW,
                              nullptr);
  if (taskbar_created_message_ != 0) {
    ChangeWindowMessageFilterEx(hwnd_, taskbar_created_message_, MSGFLT_ALLOW,
                                nullptr);
  }

  icon_ = LoadTrayIcon(hwnd_, 0, has_active_services_, &owns_icon_);
  ZeroMemory(&nid_, sizeof(nid_));
  nid_.cbSize = sizeof(nid_);
  nid_.hWnd = hwnd_;
  nid_.uID = kTrayIconId;
  nid_.uFlags = NIF_MESSAGE | NIF_ICON | NIF_TIP;
  nid_.uCallbackMessage = kTrayCallbackMessage;
  nid_.hIcon = icon_;
  constexpr size_t kTipCapacity = sizeof(nid_.szTip) / sizeof(nid_.szTip[0]);
  wcsncpy_s(nid_.szTip, kTipCapacity, L"PagaShell", _TRUNCATE);

  active_ = AddIcon();
  return active_;
}

bool WindowsSystemTray::AddIcon() {
  nid_.guidItem = kTrayIconGuid;
  nid_.uFlags = NIF_MESSAGE | NIF_ICON | NIF_TIP | NIF_GUID;
  if (Shell_NotifyIconW(NIM_ADD, &nid_)) return true;
  nid_.uFlags &= ~static_cast<UINT>(NIF_GUID);
  return Shell_NotifyIconW(NIM_ADD, &nid_) == TRUE;
}

void WindowsSystemTray::SetDarkModeOverride(std::optional<bool> dark_mode) {
  dark_mode_override_ = dark_mode;
  ApplyMenuTheme(dark_mode_override_);
}

void WindowsSystemTray::UpdateTooltip(const std::string& tooltip) {
  if (disposed_ || !hwnd_) return;
  std::wstring wide = Utf8ToWide(tooltip.empty() ? "PagaShell" : tooltip);
  constexpr size_t kTipCapacity = sizeof(nid_.szTip) / sizeof(nid_.szTip[0]);
  constexpr size_t kMaxChars = kTipCapacity - 1;
  if (wide.size() > kMaxChars) {
    size_t cut = kMaxChars;
    if (cut > 0 && wide[cut - 1] >= 0xD800 && wide[cut - 1] <= 0xDBFF) {
      --cut;
    }
    wide.resize(cut);
  }
  wcsncpy_s(nid_.szTip, kTipCapacity, wide.c_str(), _TRUNCATE);
  if (active_) {
    auto update = nid_;
    update.uFlags = NIF_TIP | (nid_.uFlags & NIF_GUID);
    Shell_NotifyIconW(NIM_MODIFY, &update);
  }
}

void WindowsSystemTray::ReloadIcon(UINT dpi) {
  if (disposed_ || !initialized_ || !hwnd_) return;
  bool next_owns = false;
  HICON next_icon = LoadTrayIcon(hwnd_, dpi, has_active_services_, &next_owns);
  if (!next_icon) return;
  HICON previous = icon_;
  bool previous_owns = owns_icon_;
  icon_ = next_icon;
  owns_icon_ = next_owns;
  nid_.hIcon = icon_;
  if (active_) {
    auto update = nid_;
    update.uFlags = NIF_ICON | (nid_.uFlags & NIF_GUID);
    Shell_NotifyIconW(NIM_MODIFY, &update);
  }
  if (previous && previous_owns) {
    DestroyIcon(previous);
  }
}

std::optional<LRESULT> WindowsSystemTray::HandleMessage(HWND hwnd,
                                                        UINT message,
                                                        WPARAM wparam,
                                                        LPARAM lparam) {
  if (disposed_ || hwnd != hwnd_) return std::nullopt;

  if (taskbar_created_message_ != 0 && message == taskbar_created_message_) {
    if (initialized_) {
      active_ = false;
      ReloadIcon();
      active_ = AddIcon();
    }
    return 0;
  }

  if (message == WM_DPICHANGED && active_) {
    ReloadIcon(static_cast<UINT>(HIWORD(wparam)));
    return std::nullopt;
  }

  if (message == WM_SETTINGCHANGE && active_) {
    const auto* section = reinterpret_cast<LPCWSTR>(lparam);
    if (!section || _wcsicmp(section, L"ImmersiveColorSet") == 0) {
      ReloadIcon();
    }
    return std::nullopt;
  }

  if (message != kTrayCallbackMessage || wparam != kTrayIconId) {
    return std::nullopt;
  }

  const UINT event = LOWORD(lparam);
  if (event == WM_LBUTTONUP) {
    if (on_icon_activated_) {
      on_icon_activated_();
    } else if (channel_) {
      channel_->InvokeMethod("onIconActivated", nullptr);
    }
    return 0;
  }
  if (event == WM_RBUTTONUP || event == WM_CONTEXTMENU) {
    ShowContextMenu();
    return 0;
  }
  return 0;
}

void WindowsSystemTray::ShowContextMenu() {
  if (disposed_ || menu_open_ || !hwnd_ || items_.empty()) return;
  menu_open_ = true;
  ApplyMenuTheme(dark_mode_override_);

  std::vector<std::string> command_ids;
  HMENU menu = BuildPopupMenu(items_, &command_ids);
  if (!menu) {
    menu_open_ = false;
    return;
  }

  const auto alive = alive_;
  const HWND hwnd = hwnd_;
  POINT cursor{};
  GetCursorPos(&cursor);
  SetForegroundWindow(hwnd);
  const UINT selected = static_cast<UINT>(TrackPopupMenuEx(
      menu, TPM_RIGHTBUTTON | TPM_RETURNCMD | TPM_NONOTIFY, cursor.x, cursor.y,
      hwnd, nullptr));
  DestroyMenu(menu);
  if (!*alive) return;
  PostMessageW(hwnd, WM_NULL, 0, 0);
  menu_open_ = false;

  if (!disposed_ && selected >= 1 && selected <= command_ids.size()) {
    const std::string& item_id = command_ids[selected - 1];
    if (on_menu_item_selected_) {
      on_menu_item_selected_(item_id);
    } else if (channel_) {
      channel_->InvokeMethod(
          "onMenuItemSelected",
          std::make_unique<Value>(Map{{Value("id"), Value(item_id)}}));
    }
  }
}

HMENU WindowsSystemTray::BuildPopupMenu(
    const std::vector<MenuItem>& items,
    std::vector<std::string>* command_ids) const {
  HMENU menu = CreatePopupMenu();
  if (!menu) return nullptr;

  for (const auto& item : items) {
    if (item.kind == "separator") {
      AppendMenuW(menu, MF_SEPARATOR, 0, nullptr);
      continue;
    }

    const std::wstring label = EscapeMenuLabel(Utf8ToWide(item.label));
    if (item.kind == "submenu") {
      HMENU submenu = BuildPopupMenu(item.children, command_ids);
      if (!submenu) continue;
      UINT flags = MF_POPUP | MF_STRING;
      if (!item.enabled) flags |= MF_GRAYED;
      if (!AppendMenuW(menu, flags, reinterpret_cast<UINT_PTR>(submenu),
                       label.c_str())) {
        DestroyMenu(submenu);
      }
      continue;
    }

    UINT flags = MF_STRING;
    if (!item.enabled || item.id.empty()) {
      flags |= MF_GRAYED;
    }
    if (item.kind == "checkbox") {
      flags |= item.checked ? MF_CHECKED : MF_UNCHECKED;
    }

    UINT_PTR command_id = 0;
    if (item.enabled && !item.id.empty()) {
      command_ids->push_back(item.id);
      command_id = static_cast<UINT_PTR>(command_ids->size());
    }
    AppendMenuW(menu, flags, command_id, label.c_str());
  }

  return menu;
}

std::vector<WindowsSystemTray::MenuItem> WindowsSystemTray::ParseMenuItems(
    const List& list) {
  std::vector<MenuItem> parsed;
  parsed.reserve(list.size());
  for (const auto& entry : list) {
    const auto* map = std::get_if<Map>(&entry);
    if (!map) continue;
    MenuItem item;
    item.id = ReadString(*map, "id");
    item.label = ReadString(*map, "label");
    item.kind = ReadString(*map, "kind", "normal");
    item.enabled = ReadBool(*map, "enabled", true);
    item.checked = ReadBool(*map, "checked", false);
    if (const auto* raw_children = FindArgument(*map, "children")) {
      if (const auto* children = std::get_if<List>(raw_children)) {
        item.children = ParseMenuItems(*children);
      }
    }
    parsed.push_back(std::move(item));
  }
  return parsed;
}

void WindowsSystemTray::Dispose() {
  if (disposed_) return;
  disposed_ = true;
  if (alive_) {
    *alive_ = false;
  }
  if (menu_open_) {
    EndMenu();
  }
  if (active_ && hwnd_) {
    Shell_NotifyIconW(NIM_DELETE, &nid_);
    active_ = false;
  }
  if (icon_ && owns_icon_) {
    DestroyIcon(icon_);
  }
  icon_ = nullptr;
  owns_icon_ = false;
  channel_ = nullptr;
  on_icon_activated_ = nullptr;
  on_menu_item_selected_ = nullptr;
  items_.clear();
}
