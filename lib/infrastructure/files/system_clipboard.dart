import 'dart:io';

import 'package:flutter/services.dart';

import '../../domain/rdp/rdp_clipboard.dart';

class SystemClipboard
    implements ObservableLocalClipboard, DeferredLocalClipboard {
  SystemClipboard();
  static const _channel = MethodChannel('pagashell/clipboard');
  static final _windowsChanges = const EventChannel(
    'pagashell/clipboardChanges',
  ).receiveBroadcastStream().map<void>((_) {});
  ClipboardSnapshot? _cached;
  final _offers = <String, ClipboardOffer>{};
  int _nextOffer = 0;

  @override
  Stream<void>? get changes => Platform.isWindows ? _windowsChanges : null;

  Future<T> _retryOnBusy<T>(Future<T> Function() invoke) async {
    for (var attempt = 0; ; attempt++) {
      try {
        return await invoke();
      } on PlatformException catch (error) {
        if (error.code != 'clipboard_busy' || attempt == 3) rethrow;
        // 短暂让出时间片，等待其他进程关闭 Windows 剪贴板句柄。
        await Future<void>.delayed(Duration(milliseconds: 25 << attempt));
      }
    }
  }

  Future<Map<String, Object?>?> _readNative() => _retryOnBusy(
    () => _channel.invokeMapMethod<String, Object?>('read', {
      'afterChangeId': _cached?.changeId,
    }),
  );

  @override
  Future<ClipboardSnapshot> read() async {
    final data = await _readNative();
    if (data == null) {
      if (_cached != null) return _cached!;
      throw StateError('Clipboard unavailable');
    }
    return _cached = ClipboardSnapshot(
      data['changeId']! as String,
      ClipboardContent(
        text: data['text'] as String?,
        files: List<String>.from(data['files']! as List<Object?>),
      ),
      isRemoteOffer: data['remoteOffer'] == true,
    );
  }

  @override
  Future<ClipboardSnapshot?> write(
    ClipboardContent content, {
    required String expectedChangeId,
  }) async {
    final changeId = await _retryOnBusy(
      () => _channel.invokeMethod<String>('write', {
        'expectedChangeId': expectedChangeId,
        'text': content.text,
        'files': content.files,
      }),
    );
    return changeId == null
        ? null
        : (_cached = ClipboardSnapshot(changeId, content));
  }

  @override
  Future<ClipboardSnapshot?> offer(
    ClipboardOffer copy, {
    required String expectedChangeId,
  }) async {
    _channel.setMethodCallHandler(_provide);
    final id = (++_nextOffer).toString();
    _offers[id] = copy;
    try {
      final changeId = await _retryOnBusy(
        () => _channel.invokeMethod<String>('offer', {
          'expectedChangeId': expectedChangeId,
          'id': id,
          'files': copy.files,
          'fileCount': copy.fileCount,
        }),
      );
      if (changeId != null) {
        // Another remote copy can revoke the handler while the native write
        // is in flight. The change ID still belongs to our write.
        return _cached = ClipboardSnapshot(
          changeId,
          const ClipboardContent(),
          isRemoteOffer: true,
        );
      }
      _offers.remove(id);
      return null;
    } on Object {
      _offers.remove(id);
      rethrow;
    }
  }

  Future<Object?> _provide(MethodCall call) async {
    if (call.method != 'materialize' || call.arguments is! String) {
      throw MissingPluginException();
    }
    final id = call.arguments as String;
    final copy = _offers[id];
    if (copy == null) return null;
    final content = await copy.read();
    if (content == null || !identical(_offers[id], copy)) return null;
    return {'text': content.text, 'files': content.files};
  }

  @override
  void revoke(ClipboardOffer copy) =>
      _offers.removeWhere((_, current) => identical(current, copy));
}
