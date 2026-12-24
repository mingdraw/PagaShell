import 'dart:math' show Rectangle;

import 'package:flutter/foundation.dart' show ObserverList;
import 'package:pagashell/domain/window/app_window.dart';

class FakeAppWindowCloseRequest implements AppWindowCloseRequest {
  bool cancelled = false;

  @override
  void cancel() {
    cancelled = true;
  }
}

/// 桌面窗口内存替身，供组件测试记录窗口调用并触发关闭与全屏事件。
class FakeAppWindow implements AppWindow {
  final _listeners = ObserverList<AppWindowListener>();

  final calls = <String>[];
  final fullscreenRequests = <bool>[];
  final glassRequests = <bool>[];
  final glassBlurRequests = <int>[];
  bool glassSupported = true;
  bool glassBlurSupported = true;
  Rectangle<double>? maximizeButtonBounds;
  bool maximized = false;
  bool fullscreen = false;
  bool visible = true;
  bool exitedToTray = false;
  bool emitFullscreenEvents = true;
  bool failEnterFullScreen = false;
  bool failExitFullScreen = false;

  @override
  Future<bool> setGlassStyle(bool enabled) async {
    glassRequests.add(enabled);
    return glassSupported && enabled;
  }

  @override
  Future<bool> setGlassBlur(int radius) async {
    glassBlurRequests.add(radius);
    return glassBlurSupported;
  }

  @override
  void addListener(AppWindowListener listener) {
    _listeners.add(listener);
  }

  @override
  void removeListener(AppWindowListener listener) {
    _listeners.remove(listener);
  }

  bool requestClose() {
    final request = FakeAppWindowCloseRequest();
    for (final listener in List<AppWindowListener>.from(_listeners)) {
      if (_listeners.contains(listener)) {
        listener.onWindowCloseRequested(request);
      }
    }
    return !request.cancelled;
  }

  void emitFullScreen(bool entered) {
    fullscreen = entered;
    for (final listener in List<AppWindowListener>.from(_listeners)) {
      if (!_listeners.contains(listener)) continue;
      if (entered) {
        listener.onWindowEnterFullScreen();
      } else {
        listener.onWindowLeaveFullScreen();
      }
    }
  }

  void emitMinimized(bool minimized) {
    for (final listener in _listeners.toList()) {
      if (!_listeners.contains(listener)) continue;
      if (minimized) {
        listener.onWindowMinimized();
      } else {
        listener.onWindowRestored();
      }
    }
  }

  void emitMaximized(bool value) {
    maximized = value;
    for (final listener in _listeners.toList()) {
      if (!_listeners.contains(listener)) continue;
      if (value) {
        listener.onWindowMaximized();
      } else {
        listener.onWindowUnmaximized();
      }
    }
  }

  void emitFocused(bool focused) {
    for (final listener in _listeners.toList()) {
      if (!_listeners.contains(listener)) continue;
      if (focused) {
        listener.onWindowFocus();
      } else {
        listener.onWindowBlur();
      }
    }
  }

  @override
  Future<bool> isFullScreen() async {
    calls.add('isFullScreen');
    return fullscreen;
  }

  @override
  Future<void> setFullScreen(bool fullScreen) async {
    calls.add('setFullScreen');
    fullscreenRequests.add(fullScreen);
    if (fullScreen ? failEnterFullScreen : failExitFullScreen) {
      throw StateError('test-window-error');
    }
    fullscreen = fullScreen;
    if (emitFullscreenEvents) emitFullScreen(fullScreen);
  }

  @override
  Future<bool> isMaximized() async {
    calls.add('isMaximized');
    return maximized;
  }

  @override
  Future<void> maximize() async {
    calls.add('maximize');
    emitMaximized(true);
  }

  @override
  Future<void> unmaximize() async {
    calls.add('unmaximize');
    emitMaximized(false);
  }

  @override
  Future<void> minimize() async {
    calls.add('minimize');
  }

  @override
  void setMaximizeButtonBounds(Rectangle<double>? bounds) {
    maximizeButtonBounds = bounds;
  }

  @override
  Future<bool> isVisible() async {
    calls.add('isVisible');
    return visible;
  }

  @override
  Future<void> show() async {
    calls.add('show');
    visible = true;
  }

  @override
  Future<void> hide() async {
    calls.add('hide');
    visible = false;
  }

  @override
  Future<void> startDragging() async {
    calls.add('startDragging');
  }

  @override
  void showSystemMenu(double x, double y) {
    calls.add('showSystemMenu');
  }

  @override
  Future<void> close() async {
    calls.add('close');
  }

  @override
  Future<void> exitToTray() async {
    calls.add('exitToTray');
    exitedToTray = true;
    visible = false;
  }

  @override
  Future<void> destroy() async {
    calls.add('destroy');
  }
}
