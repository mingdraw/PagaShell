import 'dart:async';
import 'dart:convert';
import 'dart:io' show pid;

import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show AnyhowException;

import '../../domain/daemon/daemon_client.dart';
import '../../src/desktop_payload.dart';
import '../../src/rust/api/daemon.dart' as rust;

/// 解析后的本地服务下行帧类型。
sealed class DaemonIncomingFrame {
  const DaemonIncomingFrame();
}

final class const DaemonHelloFrame(final DaemonConnectInfo info)
    extends DaemonIncomingFrame;

final class const DaemonEventFrame(final DaemonEvent event)
    extends DaemonIncomingFrame;

final class const DaemonCallbackFrame(final DaemonCallback callback)
    extends DaemonIncomingFrame;

/// 通过 FRB 访问主进程内的 Rust 服务。窗口隐藏时连接保持有效。
class RustDaemonClient implements DaemonClient, DaemonConnectionIdentity {
  RustDaemonClient({
    Future<int> Function()? ensureStartedFn,
    Stream<String> Function()? connectStreamFn,
    Future<String> Function({
      required String method,
      required String paramsJson,
    })?
    requestFn,
    Future<void> Function({
      required BigInt id,
      String? resultJson,
      String? errorCode,
      String? errorMessage,
    })?
    replyCallbackFn,
    Future<void> Function()? disconnectFn,
    this.cancelTimeout = const Duration(milliseconds: 250),
  }) : _ensureStartedFn = ensureStartedFn ?? rust.daemonEnsureStarted,
       _connectStreamFn = connectStreamFn ?? rust.daemonConnect,
       _requestFn = requestFn ?? rust.daemonRequest,
       _replyCallbackFn = replyCallbackFn ?? rust.daemonReplyCallback,
       _disconnectFn = disconnectFn ?? rust.daemonDisconnect;

  final Future<int> Function() _ensureStartedFn;
  final Stream<String> Function() _connectStreamFn;
  final Future<String> Function({
    required String method,
    required String paramsJson,
  })
  _requestFn;
  final Future<void> Function({
    required BigInt id,
    String? resultJson,
    String? errorCode,
    String? errorMessage,
  })
  _replyCallbackFn;
  final Future<void> Function() _disconnectFn;
  final Duration cancelTimeout;

  static const _disconnected = DaemonException(
    'daemon_disconnected',
    '本地服务连接已断开',
  );
  static const _released = DaemonException('daemon_disconnected', '本地服务连接已释放');

  final _events = StreamController<DaemonEvent>.broadcast();
  final _callbacks = StreamController<DaemonCallback>.broadcast();
  // 订阅与握手属于同一连接。先释放 Rust StreamSink，再限时取消订阅。
  ({StreamSubscription<String> frames, Completer<DaemonConnectInfo> hello})?
  _connection;
  Future<DaemonConnectInfo>? _connecting;
  Future<void>? _closing;
  Future<void>? _disposeFuture;
  int _disconnectEpoch = 0;
  bool _hasConnected = false;
  DaemonException? _unavailable;

  bool get _disposed => _unavailable == _released;

  @override
  Object? get connectionIdentity => _unavailable == null && _connecting == null
      ? _connection?.hello.future
      : null;

  @override
  Stream<DaemonEvent> get events => _events.stream;

  @override
  Stream<DaemonCallback> get callbacks => _callbacks.stream;

  /// 解析一条本地服务发送的 JSON 帧（供客户端接收与单测共用）。
  static DaemonIncomingFrame? parseIncomingFrame(String raw) {
    final decoded = jsonDecode(raw);
    if (decoded is! Map<String, dynamic>) {
      throw const FormatException('本地服务帧格式无效');
    }
    switch (decoded['type']) {
      case 'hello_ok':
        final pid = decoded['pid'];
        final version = decoded['version'];
        final already = decoded['ui_already_attached'];
        if (pid is! int || version is! int || already is! bool) {
          throw const FormatException('本地服务握手信息无效');
        }
        return DaemonHelloFrame(
          DaemonConnectInfo(
            pid: pid,
            protocolVersion: version,
            uiAlreadyAttached: already,
          ),
        );
      case 'event':
        final name = decoded['event'];
        if (name is! String || name.isEmpty) return null;
        final data = decoded['data'];
        return DaemonEventFrame(
          DaemonEvent(
            event: name,
            data: data is Map<String, dynamic>
                ? data
                : const <String, dynamic>{},
          ),
        );
      case 'callback':
        final id = decoded['id'];
        final method = decoded['method'];
        if (id is! int || method is! String || method.isEmpty) return null;
        final params = decoded['params'];
        return DaemonCallbackFrame(
          DaemonCallback(
            id: id,
            method: method,
            params: params is Map<String, dynamic>
                ? params
                : const <String, dynamic>{},
          ),
        );
      default:
        return null;
    }
  }

  @override
  Future<int> ensureStarted() async {
    try {
      return await _ensureStartedFn();
    } on AnyhowException catch (e) {
      throw DaemonException.fromErrorMessage(e.message);
    }
  }

  @override
  Future<DaemonConnectInfo> connect() {
    if (_disposed) return Future.error(_released);
    if (_connecting case final pending?) return pending;
    late final Future<DaemonConnectInfo> opening;
    opening = _openConnection(_disconnectEpoch).whenComplete(() {
      if (identical(_connecting, opening)) _connecting = null;
    });
    return _connecting = opening;
  }

  Future<DaemonConnectInfo> _openConnection(int entryEpoch) async {
    if (_connection != null || _closing != null) await _closeConnection();
    if (_disposed || entryEpoch != _disconnectEpoch) throw _disconnected;
    _unavailable = null;
    final hello = Completer<DaemonConnectInfo>();
    void fail(Object error, [StackTrace? stack]) {
      if (hello.isCompleted) return;
      hello.completeError(
        error is AnyhowException
            ? DaemonException.fromErrorMessage(error.message)
            : error,
        stack,
      );
    }

    try {
      // listen 同步失败时不能留下一个无人等待的握手。
      _connection = (
        hello: hello,
        frames: _connectStreamFn().listen(
          (raw) {
            if (_unavailable != null || entryEpoch != _disconnectEpoch) return;
            try {
              switch (parseIncomingFrame(raw)) {
                case DaemonHelloFrame(:final info):
                  if (!hello.isCompleted) hello.complete(info);
                case DaemonEventFrame(:final event):
                  _events.add(event);
                case DaemonCallbackFrame(:final callback):
                  _callbacks.add(callback);
                case null:
                  break;
              }
            } on Object catch (error, stack) {
              fail(error, stack);
            }
          },
          onError: fail,
          onDone: () {
            if (entryEpoch == _disconnectEpoch) {
              _unavailable = _disconnected;
              _notifyDisconnected();
            }
            fail(_disconnected);
          },
        ),
      );
      final info = await hello.future.timeout(const Duration(seconds: 5));
      if (_unavailable != null || entryEpoch != _disconnectEpoch) {
        throw _disconnected;
      }
      if (_hasConnected) {
        _events.add(const DaemonEvent(event: 'daemon.reconnected', data: {}));
      }
      _hasConnected = true;
      return info;
    } on Object {
      if (entryEpoch == _disconnectEpoch && !_disposed) await disconnect();
      rethrow;
    }
  }

  /// 仅探测本进程中已启动的服务。
  Future<DaemonConnectInfo?> tryConnectExisting() async {
    if (_disposed) return null;
    try {
      return await connect();
    } on Object {
      return null;
    }
  }

  /// 返回 false 表示本次启动只唤醒了已经运行的窗口。
  Future<bool> connectForLaunch() async {
    if (_disposed) throw _released;
    final epoch = _disconnectEpoch;
    final owner = await ensureStarted();
    if (_disposed || _disconnectEpoch != epoch) throw _disconnected;
    if (owner != pid) return false;
    await connect();
    return true;
  }

  @override
  Future<Map<String, dynamic>> request(
    String method, [
    Map<String, dynamic> params = const {},
  ]) async {
    if (_unavailable case final error?) throw error;
    try {
      final raw = await _requestFn(
        method: method,
        paramsJson: jsonEncode(params),
      );
      final decoded = jsonDecode(raw);
      return decoded is Map<String, dynamic> ? decoded : {'value': decoded};
    } on AnyhowException catch (e) {
      throw DaemonException.fromErrorMessage(e.message);
    }
  }

  @override
  Future<void> replyCallback(
    int id, {
    Map<String, dynamic>? result,
    bool Function()? authorizeResult,
    String? errorCode,
    String? errorMessage,
  }) async {
    if (_unavailable case final error?) throw error;
    try {
      final epoch = _disconnectEpoch;
      final json = result == null
          ? null
          : result['imagePng'] is String
          ? await encodeDesktopPayload(result)
          : jsonEncode(result);
      if (epoch != _disconnectEpoch || _unavailable != null) {
        throw _disconnected;
      }
      final allowed = authorizeResult?.call() ?? true;
      await _replyCallbackFn(
        id: BigInt.from(id),
        resultJson: allowed ? json : null,
        errorCode: allowed ? errorCode : 'cancelled',
        errorMessage: allowed ? errorMessage : '桌面共享已停止',
      );
    } on AnyhowException catch (e) {
      throw DaemonException.fromErrorMessage(e.message);
    }
  }

  Future<void> _closeConnection() =>
      _closing ??= _performClose().whenComplete(() => _closing = null);

  void _notifyDisconnected() {
    if (!_events.isClosed) {
      _events.add(const DaemonEvent(event: 'daemon.disconnected', data: {}));
    }
  }

  Future<void> _performClose() async {
    if (_connection != null && _unavailable != _disconnected) {
      _notifyDisconnected();
    }
    _unavailable ??= _disconnected;
    final connection = _connection;
    _connection = null;
    if (connection != null && !connection.hello.isCompleted) {
      connection.hello.completeError(_disconnected);
    }
    try {
      await _disconnectFn();
    } on Object {
      // 底层连接可能已关闭，继续清理本地订阅。
    }
    if (connection != null) {
      try {
        await connection.frames.cancel().timeout(cancelTimeout);
      } on Object {
        // 未收到关闭帧时也要允许应用退出。
      }
    }
  }

  @override
  Future<void> disconnect() => _disconnect();

  Future<void> _disconnect() async {
    _disconnectEpoch++;
    _connecting = null;
    await _closeConnection();
  }

  @override
  Future<void> dispose() => _disposeFuture ??= _performDispose();

  Future<void> _performDispose() async {
    _unavailable = _released;
    await _disconnect();
    await _events.close();
    await _callbacks.close();
  }
}
