#ifndef RUNNER_DESKTOP_WINDOWS_H_
#define RUNNER_DESKTOP_WINDOWS_H_

#include <flutter/encodable_value.h>
#include <flutter/method_channel.h>
#include <windows.h>

#include <map>
#include <memory>

class RdpCursorRegistry;

// Owner of the extra views, never of the engine. Destroy before the main view.
class DesktopWindows {
 public:
  DesktopWindows(HWND main, flutter::BinaryMessenger* messenger,
                 flutter::MethodChannel<flutter::EncodableValue>* keyboard,
                 RdpCursorRegistry* cursors);
  ~DesktopWindows();
  bool StartCapture(int64_t view_id, int32_t owner);
  void StopCapture(int32_t owner);

 private:
  struct Desktop;
  flutter::MethodChannel<flutter::EncodableValue> channel_;
  std::map<int64_t, std::unique_ptr<Desktop>> windows_;
};

#endif  // RUNNER_DESKTOP_WINDOWS_H_
