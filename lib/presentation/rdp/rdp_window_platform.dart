import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/services.dart';

/// Each native window is an extra view of the running engine. Only lifetime
/// commands and view IDs cross this channel, never pixels, keys or credentials.
class RdpWindowPlatform {
  static const _channel = MethodChannel('pagashell/desktopWindows');

  void listen(void Function(int id, String event)? onEvent) {
    _channel.setMethodCallHandler(
      onEvent == null
          ? null
          : (call) async {
              if (call.arguments case final int id) onEvent(id, call.method);
            },
    );
  }

  Future<ui.FlutterView> create(String title) async {
    final engine = ui.PlatformDispatcher.instance;
    final id = await _channel.invokeMethod<int>('create', {
      'engineId': engine.engineId,
      'title': title,
    });
    if (id == null || id == engine.implicitView?.viewId) {
      throw StateError('Failed to create a separate desktop view');
    }
    // GTK registers the view when the widget is realized.
    for (var i = 0; i < 80; i++) {
      final view = engine.view(id: id);
      if (view != null) return view;
      await Future<void>.delayed(const Duration(milliseconds: 16));
    }
    await action(id, 'destroy');
    throw StateError('Desktop view was not attached');
  }

  Future<bool> action(int id, String method) async {
    Future<bool> invoke(String command) async =>
        await _channel.invokeMethod<bool>(command, {'viewId': id}) == true;
    try {
      return await invoke(method).timeout(const Duration(seconds: 6));
    } on TimeoutException {
      if (method != 'show' && method != 'leave') rethrow;
      // Some window managers omit a redundant transition notification.
      final full = await invoke('isFullscreen')
          .timeout(const Duration(seconds: 1));
      return full == (method == 'show');
    }
  }
}
