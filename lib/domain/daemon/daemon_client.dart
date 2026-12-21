/// 守护进程本地 IPC 连接握手信息。
class DaemonConnectInfo {
  const DaemonConnectInfo({
    required this.pid,
    required this.protocolVersion,
    required this.uiAlreadyAttached,
  });

  final int pid;
  final int protocolVersion;
  final bool uiAlreadyAttached;
}

/// 守护进程向 UI 推送的异步事件。
class DaemonEvent {
  const DaemonEvent({required this.event, required this.data});

  final String event;
  final Map<String, dynamic> data;
}

/// 守护进程在需要 UI 审批或交互时发起的反向回调请求。
class DaemonCallback {
  const DaemonCallback({
    required this.id,
    required this.method,
    required this.params,
  });

  final int id;
  final String method;
  final Map<String, dynamic> params;
}

/// 守护进程调用失败错误（保留错误码便于业务映射）。
class DaemonException implements Exception {
  const DaemonException(this.code, this.message);

  final String code;
  final String message;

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
      firstLine.isEmpty ? '守护进程操作失败' : firstLine,
    );
  }

  @override
  String toString() => 'DaemonException($code): $message';
}

/// Rust 后台守护进程本机 IPC 客户端抽象（领域层接口，不依赖 Flutter）。
abstract interface class DaemonClient {
  Future<int> ensureStarted();

  Future<DaemonConnectInfo> connect();

  Future<Map<String, dynamic>> request(
    String method, [
    Map<String, dynamic> params = const {},
  ]);

  Stream<DaemonEvent> get events;

  Stream<DaemonCallback> get callbacks;

  Future<void> replyCallback(
    int id, {
    Map<String, dynamic>? result,
    String? errorCode,
    String? errorMessage,
  });

  Future<void> disconnect();

  Future<void> dispose();
}
