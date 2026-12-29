/// 进程内服务的连接握手信息。
class const DaemonConnectInfo({
  required final int pid,
  required final int protocolVersion,
  required final bool uiAlreadyAttached,
});

/// 本地服务向 UI 推送的异步事件。
class const DaemonEvent({
  required final String event,
  required final Map<String, dynamic> data,
});

/// 本地服务在需要 UI 审批或交互时发起的反向回调请求。
class const DaemonCallback({
  required final int id,
  required final String method,
  required final Map<String, dynamic> params,
});

/// 本地服务调用失败错误（保留错误码便于业务映射）。
class const DaemonException(final String code, final String message)
    implements Exception {
  static final _codePattern = RegExp(r'^([a-z_0-9]+):(.*)$');

  factory DaemonException.fromErrorMessage(String raw) {
    final firstLine = raw.split('\n').first.trim();
    final match = _codePattern.firstMatch(firstLine);
    if (match != null) {
      final code = match.group(1)!;
      final message = match.group(2)!.trim();
      return DaemonException(code, message.isEmpty ? code : message);
    }
    return DaemonException(
      'daemon_error',
      firstLine.isEmpty ? '本地服务操作失败' : firstLine,
    );
  }

  @override
  String toString() => 'DaemonException($code): $message';
}

/// 可选的连接标识。断开时返回 null，每次重新握手必须更换标识。
abstract interface class DaemonConnectionIdentity {
  Object? get connectionIdentity;
}

/// 进程内 Rust 服务的客户端抽象。
abstract interface class DaemonClient {
  Future<int> ensureStarted();

  Future<DaemonConnectInfo> connect();

  Future<Map<String, dynamic>> request(
    String method, [
    Map<String, dynamic> params = const {},
  ]);

  Stream<DaemonEvent> get events;

  Stream<DaemonCallback> get callbacks;

  /// Recheck any sensitive result after serialization, immediately before
  /// sending it. A revoked result is replaced with a cancellation error.
  Future<void> replyCallback(
    int id, {
    Map<String, dynamic>? result,
    bool Function()? authorizeResult,
    String? errorCode,
    String? errorMessage,
  });

  Future<void> disconnect();

  Future<void> dispose();
}
