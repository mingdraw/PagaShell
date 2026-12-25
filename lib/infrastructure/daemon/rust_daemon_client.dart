import 'dart:async';
import 'dart:convert';
import 'dart:io' show pid;

import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show AnyhowException;

import '../../domain/daemon/daemon_client.dart';
import '../../src/rust/api/daemon.dart' as rust;

/// 解析后的本地服务下行帧类型。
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

/// 通过 FRB 访问主进程内的 Rust 服务。窗口隐藏时连接保持有效。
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
  Future<void>? _disposeFuture;
  int _disconnectEpoch = 0;
  bool _disconnected = false;
  bool _disposed = false;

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
    if (_disposed) {
      return Future.error(
        const DaemonException('daemon_disconnected', '本地服务连接已释放'),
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
      throw const DaemonException('daemon_disconnected', '本地服务连接已断开');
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
              const DaemonException('daemon_disconnected', '本地服务连接已断开'),
            );
          }
        },
      );
      // Only publish a cancellable handshake once listen() succeeded.
      _pendingHello = hello;
      final info = await hello.future.timeout(const Duration(seconds: 5));
      if (_disposed || _disconnected || _disconnectEpoch != entryEpoch) {
        throw const DaemonException('daemon_disconnected', '本地服务连接已断开');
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
    if (_disposed) {
      throw const DaemonException('daemon_disconnected', '本地服务连接已释放');
    }
    final epoch = _disconnectEpoch;
    final owner = await ensureStarted();
    if (_disposed || _disconnectEpoch != epoch) {
      throw const DaemonException('daemon_disconnected', '本地服务连接已断开');
    }
    if (owner != pid) return false;
    await connect();
    return true;
  }

  @override
  Future<Map<String, dynamic>> request(
    String method, [
    Map<String, dynamic> params = const {},
  ]) async {
    if (_disposed) {
      throw const DaemonException('daemon_disconnected', '本地服务连接已释放');
    }
    if (_disconnected) {
      throw const DaemonException('daemon_disconnected', '本地服务连接已断开');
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
      throw const DaemonException('daemon_disconnected', '本地服务连接已释放');
    }
    if (_disconnected) {
      throw const DaemonException('daemon_disconnected', '本地服务连接已断开');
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
        const DaemonException('daemon_disconnected', '本地服务连接已断开'),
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
        // 未收到关闭帧时也要允许应用退出。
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
    await _events.close();
    await _callbacks.close();
  }
}
