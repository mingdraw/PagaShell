import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../../domain/rdp/rdp_engine.dart';

class RdpWindowsCursor extends MouseCursor {
  RdpWindowsCursor._(this._id);

  static const _setting = 'PAGASHELL_RDP_NATIVE_CURSOR';
  static const _channel = MethodChannel('pagashell/rdpCursor');
  final int _id;
  // Cache ownership. The panel separately retains the active cursor.
  final _references = _CursorReferences();

  static bool get _enabled =>
      Platform.isWindows &&
      switch (Platform.environment[_setting] ??
          const String.fromEnvironment(_setting, defaultValue: '1')) {
        '0' || 'false' => false,
        _ => true,
      };

  static Future<RdpWindowsCursor?> _create(RdpCursor bitmap) async {
    try {
      final id = await _channel.invokeMethod<int>('create', {
        'width': bitmap.width,
        'height': bitmap.height,
        'hotspotX': bitmap.hotspotX,
        'hotspotY': bitmap.hotspotY,
        'rgba': bitmap.rgba,
      });
      return id == null ? null : RdpWindowsCursor._(id);
    } on PlatformException {
      return null;
    } on MissingPluginException {
      return null;
    }
  }

  Future<void> _send(String method) async {
    try {
      await _channel.invokeMethod<void>(method, _id);
    } on PlatformException {
      // A cursor can outlive its HWND while the view is shutting down.
    } on MissingPluginException {
      // The window also releases cursors when the engine closes.
    }
  }

  RdpWindowsCursor _retain() {
    _references.count++;
    return this;
  }

  void release() {
    if (--_references.count == 0) unawaited(_send('release'));
  }

  @override
  String get debugDescription => 'Remote desktop cursor';

  @override
  MouseCursorSession createSession(int device) =>
      _RdpCursorSession(this, device);
}

class _CursorReferences {
  int count = 1;
}

/// Reuse native handles when the remote switches between familiar shapes.
/// A handle stays alive while the panel (or a pending frame) is using it.
class RdpWindowsCursorCache {
  static const _capacity = 8;
  final _entries = <_CursorKey, RdpWindowsCursor>{};
  bool _disposed = false;

  Future<RdpWindowsCursor?> acquire(RdpCursor bitmap) async {
    if (_disposed || !RdpWindowsCursor._enabled) return null;
    final key = _CursorKey(bitmap);
    final existing = _entries.remove(key);
    if (existing != null) {
      _entries[key] = existing;
      return existing._retain();
    }
    final created = await RdpWindowsCursor._create(bitmap);
    if (created == null) return null;
    if (_disposed) {
      created.release();
      return null;
    }
    if (_entries.length >= _capacity) {
      _entries.remove(_entries.keys.first)?.release();
    }
    _entries[key] = created;
    return created._retain();
  }

  void dispose() {
    _disposed = true;
    for (final cursor in _entries.values) {
      cursor.release();
    }
    _entries.clear();
  }
}

class _CursorKey {
  _CursorKey(this.bitmap)
    : hashCode = Object.hash(
        bitmap.width,
        bitmap.height,
        bitmap.hotspotX,
        bitmap.hotspotY,
        Object.hashAll(bitmap.rgba),
      );

  final RdpCursor bitmap;
  @override
  final int hashCode;

  @override
  bool operator ==(Object other) =>
      other is _CursorKey &&
      hashCode == other.hashCode &&
      bitmap.width == other.bitmap.width &&
      bitmap.height == other.bitmap.height &&
      bitmap.hotspotX == other.bitmap.hotspotX &&
      bitmap.hotspotY == other.bitmap.hotspotY &&
      listEquals(bitmap.rgba, other.bitmap.rgba);
}

class _RdpCursorSession extends MouseCursorSession {
  _RdpCursorSession(this.nativeCursor, int device)
    : super(nativeCursor, device);

  final RdpWindowsCursor nativeCursor;

  @override
  Future<void> activate() => nativeCursor._send('activate');

  @override
  void dispose() => unawaited(nativeCursor._send('deactivate'));
}
