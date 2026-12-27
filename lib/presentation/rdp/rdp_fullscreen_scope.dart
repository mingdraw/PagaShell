import 'package:flutter/widgets.dart';

/// The shell owns the OS window; the desktop keeps its connection and surface.
class const RdpFullscreenScope({
  required final String? sessionId,
  required final bool busy,
  required final Future<void> Function(String sessionId) enter,
  required final Future<void> Function() exit,
  required final Future<void> Function(String sessionId) closeTab,
  required super.child,
  super.key,
}) extends InheritedWidget {
  bool get fullscreen => sessionId != null;

  static RdpFullscreenScope? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<RdpFullscreenScope>();

  @override
  bool updateShouldNotify(RdpFullscreenScope oldWidget) =>
      sessionId != oldWidget.sessionId || busy != oldWidget.busy;
}
