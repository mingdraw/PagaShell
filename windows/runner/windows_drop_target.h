#ifndef RUNNER_WINDOWS_DROP_TARGET_H_
#define RUNNER_WINDOWS_DROP_TARGET_H_

#include <windows.h>

#include <flutter/binary_messenger.h>
#include <flutter/encodable_value.h>
#include <flutter/method_channel.h>

#include <memory>

class WindowsDropTarget {
 public:
  WindowsDropTarget(flutter::BinaryMessenger* messenger, HWND window_handle);
  ~WindowsDropTarget();

  WindowsDropTarget(const WindowsDropTarget&) = delete;
  WindowsDropTarget& operator=(const WindowsDropTarget&) = delete;

 private:
  class Impl;

  Impl* impl_ = nullptr;
  HWND window_handle_ = nullptr;
  bool registered_ = false;
  bool ole_initialized_ = false;
};

#endif  // RUNNER_WINDOWS_DROP_TARGET_H_
