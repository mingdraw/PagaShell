import 'dart:async';
import 'dart:convert';

import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show AnyhowException;

import '../../domain/daemon/daemon_client.dart';
import '../../src/rust/api/daemon.dart' as rust;

/// 解析后的守护进程下行帧类型。
sealed class DaemonIncomingFrame {
  const DaemonIncomingFrame();
}

final class DaemonHelloFrame extends DaemonIncomingFrame {
  const DaemonHelloFrame(this.info);
  final DaemonConnectInfo info;
}

final class DaemonEventFrame extends DaemonIncomingFrame {
  const DaemonEventFrame(this.event);
  final DaemonEvent event;
}

final class DaemonCallbackFrame extends DaemonIncomingFrame {
  const DaemonCallbackFrame(this.callback);
  final DaemonCallback callback;
}

/// 基于 FRB 本地管道/Unix 套接字通道的 [DaemonClient] 实现。
class RustDaemonClient implements DaemonClient {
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

  final _events = StreamController<DaemonEvent>.broadcast();
  final _callbacks = StreamController<DaemonCallback>.broadcast();
  // disconnect 先通知 Rust 释放 StreamSink 再限时取消，不直接对字段调用 cancel()。
  // ignore: cancel_subscriptions
  StreamSubscription<String>? _subscription;
  Completer<DaemonConnectInfo>? _pendingHello;
  Future<DaemonConnectInfo>? _connecting;
  Future<void>? _closing;
  Future<void>? _pendingStartup;
  Future<void>? _disposeFuture;
  int _disconnectEpoch = 0;
  bool _disconnected = false;
  bool _disposed = false;

  @override
  Stream<DaemonEvent> get events => _events.stream;

  @override
  Stream<DaemonCallback> get callbacks => _callbacks.stream;

  /// 解析一条守护进程发送的 JSON 帧（供客户端接收与单测共用）。
  static DaemonIncomingFrame? parseIncomingFrame(String raw) {
    final decoded = jsonDecode(raw);
    if (decoded is! Map<String, dynamic>) {
      throw const FormatException('守护进程帧格式无效');
    }
    switch (decoded['type']) {
      case 'hello_ok':
        final pid = decoded['pid'];
        final version = decoded['version'];
        final already = decoded['ui_already_attached'];
        if (pid is! int || version is! int || already is! bool) {
          throw const FormatException('守护进程握手信息无效');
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
    if (_disposed) {
      return Future.error(
        const DaemonException('daemon_disconnected', '守护进程连接已释放'),
      );
    }
    if (_connecting case final pending?) return pending;
    late final Future<DaemonConnectInfo> opening;
    opening = _openConnection(_disconnectEpoch).whenComplete(() {
      if (identical(_connecting, opening)) _connecting = null;
    });
    return _connecting = opening;
  }

  Future<DaemonConnectInfo> _openConnection(int entryEpoch) async {
    if (_subscription != null || _closing != null) {
      await _closeConnection();
    }
    if (_disposed || _disconnectEpoch != entryEpoch) {
      throw const DaemonException('daemon_disconnected', '守护进程连接已断开');
    }
    _disconnected = false;
    final hello = Completer<DaemonConnectInfo>();
    try {
      _subscription = _connectStreamFn().listen(
        (raw) {
          if (_disposed || _disconnected || entryEpoch != _disconnectEpoch) {
            return;
          }
          try {
            final frame = parseIncomingFrame(raw);
            switch (frame) {
              case DaemonHelloFrame(:final info):
                if (!hello.isCompleted) hello.complete(info);
              case DaemonEventFrame(:final event):
                if (!_events.isClosed) _events.add(event);
              case DaemonCallbackFrame(:final callback):
                if (!_callbacks.isClosed) _callbacks.add(callback);
              case null:
                break;
            }
          } on Object catch (error, stackTrace) {
            if (!hello.isCompleted) {
              hello.completeError(error, stackTrace);
            }
          }
        },
        onError: (Object error, StackTrace stackTrace) {
          final mapped = error is AnyhowException
              ? DaemonException.fromErrorMessage(error.message)
              : error;
          if (!hello.isCompleted) {
            hello.completeError(mapped, stackTrace);
          }
        },
        onDone: () {
          if (entryEpoch == _disconnectEpoch) _disconnected = true;
          if (!hello.isCompleted) {
            hello.completeError(
              const DaemonException('daemon_disconnected', '守护进程连接已断开'),
            );
          }
        },
      );
      // Only publish a cancellable handshake once listen() succeeded.
      _pendingHello = hello;
      final info = await hello.future.timeout(const Duration(seconds: 5));
      if (_disposed || _disconnected || _disconnectEpoch != entryEpoch) {
        throw const DaemonException('daemon_disconnected', '守护进程连接已断开');
      }
      return info;
    } on Object {
      if (_disconnectEpoch == entryEpoch && !_disposed) {
        await disconnect();
      }
      rethrow;
    } finally {
      if (identical(_pendingHello, hello)) {
        _pendingHello = null;
      }
    }
  }

  /// Attempts to connect to an already-running daemon without spawning one.
  /// Returns `null` when no daemon is listening yet.
  Future<DaemonConnectInfo?> tryConnectExisting() async {
    if (_disposed) return null;
    try {
      return await connect();
    } on Object {
      return null;
    }
  }

  /// Spawns (if needed) and connects to the background daemon without blocking
  /// initial UI rendering. Pending requests await this startup automatically.
  void startAndConnectInBackground({
    Future<void> Function()? onAlreadyAttached,
  }) {
    if (_disposed || _pendingStartup != null) return;
    _disconnected = false;
    _pendingStartup = _bootAndConnect(onAlreadyAttached: onAlreadyAttached);
  }

  Future<void> _bootAndConnect({
    Future<void> Function()? onAlreadyAttached,
  }) async {
    final epoch = _disconnectEpoch;
    var alreadyAttached = false;
    try {
      if (_disconnected || _disposed) return;
      await ensureStarted();
      if (_disconnected || _disposed || _disconnectEpoch != epoch) return;
      final info = await connect();
      if (_disconnected || _disposed || _disconnectEpoch != epoch) return;
      alreadyAttached = info.uiAlreadyAttached;
    } on Object {
      // Background startup failures keep the UI running in degraded mode.
      if (_disconnectEpoch == epoch) _disconnected = true;
    } finally {
      _pendingStartup = null;
    }
    if (alreadyAttached && !_disposed && !_disconnected) {
      await onAlreadyAttached?.call();
    }
  }

  @override
  Future<Map<String, dynamic>> request(
    String method, [
    Map<String, dynamic> params = const {},
  ]) async {
    if (_disposed) {
      throw const DaemonException('daemon_disconnected', '守护进程连接已释放');
    }
    if (_pendingStartup case final pending?) {
      await pending;
    }
    if (_disposed || _disconnected) {
      throw const DaemonException('daemon_disconnected', '守护进程连接已断开');
    }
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
    String? errorCode,
    String? errorMessage,
  }) async {
    if (_disposed) {
      throw const DaemonException('daemon_disconnected', '守护进程连接已释放');
    }
    if (_pendingStartup case final pending?) {
      await pending;
    }
    if (_disposed || _disconnected) {
      throw const DaemonException('daemon_disconnected', '守护进程连接已断开');
    }
    try {
      await _replyCallbackFn(
        id: BigInt.from(id),
        resultJson: result == null ? null : jsonEncode(result),
        errorCode: errorCode,
        errorMessage: errorMessage,
      );
    } on AnyhowException catch (e) {
      throw DaemonException.fromErrorMessage(e.message);
    }
  }

  Future<void> _closeConnection() =>
      _closing ??= _performClose().whenComplete(() => _closing = null);

  Future<void> _performClose() async {
    _disconnected = true;
    final pendingHello = _pendingHello;
    _pendingHello = null;
    if (pendingHello != null && !pendingHello.isCompleted) {
      pendingHello.completeError(
        const DaemonException('daemon_disconnected', '守护进程连接已断开'),
      );
    }
    final sub = _subscription;
    _subscription = null;
    try {
      await _disconnectFn();
    } on Object {
      // 底层连接可能已关闭，继续清理本地订阅。
    }
    if (sub != null) {
      try {
        await sub.cancel().timeout(cancelTimeout);
      } on Object {
        // 防御性超时兜底：防止未收到关闭帧的 StreamSink 阻断退入托盘或退出。
      }
    }
  }

  @override
  Future<void> disconnect() async {
    _disconnectEpoch++;
    _connecting = null;
    _disconnected = true;
    await _closeConnection();
  }

  @override
  Future<void> dispose() => _disposeFuture ??= _performDispose();

  Future<void> _performDispose() async {
    _disconnectEpoch++;
    _connecting = null;
    _disposed = true;
    _disconnected = true;
    await _closeConnection();
    if (_pendingStartup case final pending?) {
      await pending;
    }
    if (_subscription != null || _pendingHello != null) {
      await _closeConnection();
    }
    await _events.close();
    await _callbacks.close();
  }
}
