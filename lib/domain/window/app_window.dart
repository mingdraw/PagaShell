import 'dart:math' show Rectangle;

/// 可同步取消的原生窗口关闭请求。
abstract interface class AppWindowCloseRequest {
  void cancel();
}

/// 桌面窗口状态与生命周期事件监听。
mixin AppWindowListener {
  void onWindowCloseRequested(AppWindowCloseRequest request) {}
  void onWindowEnterFullScreen() {}
  void onWindowLeaveFullScreen() {}
  void onWindowBlur() {}
  void onWindowFocus() {}
  void onWindowMinimized() {}
  void onWindowRestored() {}
  void onWindowMaximized() {}
  void onWindowUnmaximized() {}
}

/// 桌面主窗口操作抽象，便于生产环境对接原生实现并在测试中注入替身。
abstract interface class AppWindow {
  void addListener(AppWindowListener listener);
  void removeListener(AppWindowListener listener);

  /// 返回窗口是否已启用原生透景。不可用时由 Flutter 绘制完整底色。
  Future<bool> setGlassStyle(bool enabled);

  /// 只调整窗口背后的模糊半径。0 恢复清晰，返回宿主是否支持调节。
  Future<bool> setGlassBlur(int radius);

  Future<bool> isFullScreen();
  Future<void> setFullScreen(bool fullScreen);

  Future<bool> isMaximized();
  Future<void> maximize();
  Future<void> unmaximize();
  Future<void> minimize();

  /// Maximize button bounds in window logical coordinates, or null to clear.
  void setMaximizeButtonBounds(Rectangle<double>? bounds);

  Future<void> startDragging();
  void showSystemMenu(double x, double y);

  Future<bool> isVisible();
  Future<void> show();
  Future<void> hide();

  Future<void> close();
  Future<void> exitToTray();
  Future<void> destroy();
}
