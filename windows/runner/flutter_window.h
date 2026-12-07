#ifndef RUNNER_FLUTTER_WINDOW_H_
#define RUNNER_FLUTTER_WINDOW_H_

#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>
#include <flutter/event_channel.h>
#include <flutter/event_sink.h>
#include <flutter/method_channel.h>
#include <flutter/encodable_value.h>

#include <memory>
#include <cstdint>
#include <vector>

#include "win32_window.h"

class SystemNetworkProxy;
class WindowsSystemTray;
class RdpTextureRegistry;
class RdpCursorRegistry;
class RdpKeyboardCapture;
class WindowsDropTarget;
struct RemoteClipboardOffer;
struct MonospaceFontScan;

// A window that does nothing but host a Flutter view.
class FlutterWindow : public Win32Window {
 public:
  // Creates a new FlutterWindow hosting a Flutter view running |project|.
  explicit FlutterWindow(const flutter::DartProject& project);
  virtual ~FlutterWindow();

 protected:
  // Win32Window:
  bool OnCreate() override;
  void OnDestroy() override;
  LRESULT MessageHandler(HWND window, UINT const message, WPARAM const wparam,
                         LPARAM const lparam) noexcept override;

 private:
  void StopClipboardListener();
  void StartFontScan();
  void FinishFontScan();
  void StopFontScan();

  // The project to run.
  flutter::DartProject project_;
  UINT activate_window_message_ = 0;
  bool first_frame_presented_ = false;
  bool initial_maximized_ = false;

  // The Flutter instance hosted by this window.
  std::unique_ptr<flutter::FlutterViewController> flutter_controller_;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> window_channel_;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> fonts_channel_;
  uint64_t font_generation_ = 0;
  std::optional<flutter::EncodableList> cached_monospace_fonts_;
  std::shared_ptr<MonospaceFontScan> font_scan_;
  std::vector<std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>>
      pending_font_results_;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> clipboard_channel_;
  std::shared_ptr<RemoteClipboardOffer> clipboard_offer_;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> rdp_keyboard_channel_;
  std::unique_ptr<flutter::EventChannel<flutter::EncodableValue>> clipboard_changes_;
  std::unique_ptr<flutter::EventSink<flutter::EncodableValue>> clipboard_sink_;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> system_proxy_channel_;
  std::unique_ptr<SystemNetworkProxy> system_proxy_;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> tray_channel_;
  std::unique_ptr<WindowsSystemTray> system_tray_;
  std::unique_ptr<RdpTextureRegistry> rdp_textures_;
  std::unique_ptr<RdpCursorRegistry> rdp_cursors_;
  std::unique_ptr<RdpKeyboardCapture> rdp_keyboard_;
  std::unique_ptr<WindowsDropTarget> drop_target_;
};

#endif  // RUNNER_FLUTTER_WINDOW_H_
