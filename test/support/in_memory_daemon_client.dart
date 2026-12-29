import 'dart:async';

import 'package:pagashell/domain/daemon/daemon_client.dart';

typedef InMemoryRequestHandler = Future<Map<String, dynamic>> Function(
  String method,
  Map<String, dynamic> params,
);

/// 供单测与组件测试使用的内存版 [DaemonClient] 替身。
class InMemoryDaemonClient implements DaemonClient, DaemonConnectionIdentity {
  InMemoryDaemonClient({
    this.pid = 4242,
    this.protocolVersion = 1,
    this.uiAlreadyAttached = false,
    this.onRequest,
  });

  final int pid;
  final int protocolVersion;
  final bool uiAlreadyAttached;
  final InMemoryRequestHandler? onRequest;

  final _events = StreamController<DaemonEvent>.broadcast();
  final _callbacks = StreamController<DaemonCallback>.broadcast();
  final requests = <({String method, Map<String, dynamic> params})>[];
  final callbackReplies =
      <
        ({
          int id,
          Map<String, dynamic>? result,
          String? errorCode,
          String? errorMessage,
        })
      >[];

  bool started = false;
  bool connected = false;
  @override
  Object? connectionIdentity;

  @override
  Stream<DaemonEvent> get events => _events.stream;

  @override
  Stream<DaemonCallback> get callbacks => _callbacks.stream;

  @override
  Future<int> ensureStarted() async {
    started = true;
    return pid;
  }

  @override
  Future<DaemonConnectInfo> connect() async {
    connected = true;
    connectionIdentity = Object();
    return DaemonConnectInfo(
      pid: pid,
      protocolVersion: protocolVersion,
      uiAlreadyAttached: uiAlreadyAttached,
    );
  }

  @override
  Future<Map<String, dynamic>> request(
    String method, [
    Map<String, dynamic> params = const {},
  ]) async {
    if (!connected) {
      throw const DaemonException('daemon_disconnected', '尚未连接本地服务');
    }
    final snapshot = Map<String, dynamic>.from(params);
    requests.add((method: method, params: snapshot));
    final handler = onRequest;
    if (handler != null) {
      return handler(method, snapshot);
    }
    return const {'ok': true};
  }

  void emitEvent(String event, [Map<String, dynamic> data = const {}]) {
    if (!_events.isClosed) {
      _events.add(DaemonEvent(event: event, data: data));
    }
  }

  Future<Map<String, dynamic>> sendCallback(
    int id,
    String method, [
    Map<String, dynamic> params = const {},
  ]) async {
    if (!_callbacks.isClosed) {
      _callbacks.add(DaemonCallback(id: id, method: method, params: params));
    }
    return const {};
  }

  @override
  Future<void> replyCallback(
    int id, {
    Map<String, dynamic>? result,
    bool Function()? authorizeResult,
    String? errorCode,
    String? errorMessage,
  }) async {
    final allowed = authorizeResult?.call() ?? true;
    callbackReplies.add((
      id: id,
      result: allowed ? result : null,
      errorCode: allowed ? errorCode : 'cancelled',
      errorMessage: allowed ? errorMessage : '桌面共享已停止',
    ));
  }

  @override
  Future<void> disconnect() async {
    connected = false;
    connectionIdentity = null;
  }

  @override
  Future<void> dispose() async {
    try {
      await disconnect();
    } finally {
      await _events.close();
      await _callbacks.close();
    }
  }
}
