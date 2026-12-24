import 'dart:io' show Platform;
import 'dart:math' as math;
import 'dart:ui' show Offset, Rect;

import 'package:flutter/foundation.dart' show ObserverList;
import 'package:flutter/services.dart'
    show MethodChannel, MissingPluginException, SystemNavigator;
import 'package:window_manager/window_manager.dart';

import '../../domain/window/app_window.dart';

/// 基于 `window_manager` 0.7+ 原生接口实现的桌面窗口控制器。
class NativeAppWindow implements AppWindow {
  NativeAppWindow({Window? window}) {
    _cachedWindow =
        window ?? _tryNative<Window?>(WindowManager.instance.getCurrent);
  }

  static const _windowChannel = MethodChannel('pagashell/window');
  final _listeners = ObserverList<AppWindowListener>();

  Window? _cachedWindow;
  ListenerId? _listenerId;
  bool _isFullScreen = false;
  bool _isMaximized = false;
  bool _isDestroying = false;

  Window? get _window =>
      _cachedWindow ??= _tryNative<Window?>(WindowManager.instance.getCurrent);

  T? _tryNative<T>(T Function() body) {
    try {
      return body();
    } on ArgumentError {
      return null;
    }
  }

  void _ensureWired() {
    if (_listenerId != null) return;
    final window = _window;
    if (window == null) return;
    _isFullScreen = window.isFullScreen;
    _isMaximized = window.isMaximized;
    _listenerId = _tryNative(() => window.addListener(_onNativeEvent));
  }

  void _unwire() {
    final id = _listenerId;
    if (id == null) return;
    _cachedWindow?.removeListener(id);
    _listenerId = null;
  }

  void _onNativeEvent(WindowEvent event) {
    switch (event) {
      case WindowCloseRequestedEvent(:final request):
        final destroying = _isDestroying;
        _isDestroying = false;
        if (destroying) break;
        final closeRequest = _NativeCloseRequest(request);
        for (final listener in List<AppWindowListener>.from(_listeners)) {
          if (_listeners.contains(listener)) {
            listener.onWindowCloseRequested(closeRequest);
          }
        }
      case WindowEnteredFullScreenEvent():
        _setFullScreenState(true);
      case WindowExitedFullScreenEvent():
        _setFullScreenState(false);
      case WindowBlurredEvent():
        for (final listener in _listeners.toList()) {
          if (_listeners.contains(listener)) listener.onWindowBlur();
        }
      case WindowFocusedEvent():
        for (final listener in _listeners.toList()) {
          if (_listeners.contains(listener)) listener.onWindowFocus();
        }
      case WindowMinimizedEvent():
        for (final listener in _listeners.toList()) {
          if (_listeners.contains(listener)) listener.onWindowMinimized();
        }
      case WindowMaximizedEvent():
        _setMaximizedState(true);
      case WindowRestoredEvent():
        _setMaximizedState(_cachedWindow?.isMaximized ?? false);
        for (final listener in _listeners.toList()) {
          if (_listeners.contains(listener)) listener.onWindowRestored();
        }
      case _:
        // AppWindow does not expose other native events, such as scale changes.
        break;
    }
  }

  void _setMaximizedState(bool maximized) {
    if (maximized == _isMaximized) return;
    _isMaximized = maximized;
    for (final listener in _listeners.toList()) {
      if (!_listeners.contains(listener)) continue;
      if (maximized) {
        listener.onWindowMaximized();
      } else {
        listener.onWindowUnmaximized();
      }
    }
  }

  void _setFullScreenState(bool fullScreen) {
    if (fullScreen == _isFullScreen) return;
    _isFullScreen = fullScreen;
    for (final listener in List<AppWindowListener>.from(_listeners)) {
      if (!_listeners.contains(listener)) continue;
      if (fullScreen) {
        listener.onWindowEnterFullScreen();
      } else {
        listener.onWindowLeaveFullScreen();
      }
    }
  }

  @override
  void addListener(AppWindowListener listener) {
    _listeners.add(listener);
    _ensureWired();
  }

  @override
  void removeListener(AppWindowListener listener) {
    _listeners.remove(listener);
    if (_listeners.isEmpty) _unwire();
  }

  @override
  Future<bool> setGlassStyle(bool enabled) async {
    // macOS 的整窗材质会盖住桌面，让宿主直接清除窗口和 Flutter 视图的底色。
    if (Platform.isMacOS || Platform.isLinux) {
      return await _windowChannel.invokeMethod<bool>(
            'setGlassStyle',
            enabled,
          ) ??
          false;
    }
    final window = _window;
    if (window == null) return false;
    // Windows 由 window_manager 按系统版本选择 DWM/Accent。
    // 不设置整窗 opacity，确保文字、终端和远程纹理保持清晰。
    final effect = enabled ? VisualEffect.acrylic : VisualEffect.none;
    final applied = _tryNative(() => window.setVisualEffect(effect)) ?? false;
    if (Platform.isWindows) {
      // 自定义 Win32 窗口类负责 WM_ERASEBKGND，合成区域需清成黑色。
      try {
        await _windowChannel.invokeMethod<void>(
          'setGlassStyle',
          enabled && applied,
        );
      } on Exception {
        if (enabled && applied) window.setVisualEffect(VisualEffect.none);
        rethrow;
      }
    }
    return enabled && applied;
  }

  @override
  Future<bool> setGlassBlur(int radius) async {
    if (!Platform.isMacOS) return false;
    return await _windowChannel.invokeMethod<bool>('setGlassBlur', radius) ??
        false;
  }

  @override
  Future<bool> isFullScreen() async => _window?.isFullScreen ?? false;

  @override
  Future<void> setFullScreen(bool fullScreen) async {
    final window = _window;
    if (window == null) return;
    window.isFullScreen = fullScreen;
  }

  @override
  Future<bool> isMaximized() async => _window?.isMaximized ?? false;

  @override
  Future<void> maximize() async {
    _window?.maximize();
  }

  @override
  Future<void> unmaximize() async {
    final window = _window;
    if (window == null) return;
    if (window.isMaximizedVertically) window.setMaximizedVertically(false);
    window.unmaximize();
  }

  @override
  Future<void> minimize() async {
    _window?.minimize();
  }

  @override
  void setMaximizeButtonBounds(math.Rectangle<double>? bounds) {
    if (!Platform.isWindows) return;
    final rect = bounds == null
        ? Rect.zero
        : Rect.fromLTWH(bounds.left, bounds.top, bounds.width, bounds.height);
    _window?.setMaximizeButtonBounds(rect.toNative());
  }

  @override
  Future<bool> isVisible() async => _window?.isVisible ?? true;

  @override
  Future<void> show() async {
    try {
      await _windowChannel.invokeMethod<void>('showWindow');
      return;
    } on MissingPluginException {
      // Fall back to window_manager when no custom runner handler is mounted.
    }
    final window = _window;
    if (window == null) return;
    if (window.isMinimized) window.restore();
    window.show();
    window.focus();
  }

  @override
  Future<void> hide() async {
    try {
      await _windowChannel.invokeMethod<void>('hideWindow');
      return;
    } on MissingPluginException {
      // Fall back to window_manager when no custom runner handler is mounted.
    }
    _window?.hide();
  }

  @override
  Future<void> startDragging() async {
    _window?.startDragging();
  }

  @override
  void showSystemMenu(double x, double y) {
    final window = _window;
    if (window == null || !Window.isSystemMenuSupported()) return;
    window.showSystemMenu(Offset(x, y).toNative());
  }

  @override
  Future<void> close() async {
    _ensureWired();
    final window = _window;
    final closed =
        window != null &&
        (_tryNative(() {
              if (!Window.isCloseSupported()) return false;
              return window.close();
            }) ??
            false);
    if (!closed) {
      for (final listener in List<AppWindowListener>.from(_listeners)) {
        if (_listeners.contains(listener)) {
          listener.onWindowCloseRequested(_NoopCloseRequest());
        }
      }
    }
  }

  @override
  Future<void> exitToTray() async {
    _isDestroying = true;
    try {
      await _windowChannel.invokeMethod<void>('exitUiToTray');
      return;
    } on MissingPluginException {
      // Fall back to destroying when no custom runner handler is mounted.
    }
    await destroy();
  }

  @override
  Future<void> destroy() async {
    _isDestroying = true;
    try {
      await _windowChannel.invokeMethod<void>('destroyWindow');
      return;
    } on MissingPluginException {
      // Fall back to window_manager when no custom runner handler is mounted.
    }
    final window = _window;
    final closed =
        window != null &&
        (_tryNative(() {
              if (!Window.isCloseSupported()) return false;
              return window.close();
            }) ??
            false);
    if (!closed) {
      _isDestroying = false;
      await SystemNavigator.pop();
    }
  }
}

final class _NativeCloseRequest implements AppWindowCloseRequest {
  _NativeCloseRequest(this._request);

  final EventRequest _request;

  @override
  void cancel() {
    _request.cancel();
  }
}

final class _NoopCloseRequest implements AppWindowCloseRequest {
  @override
  void cancel() {}
}
