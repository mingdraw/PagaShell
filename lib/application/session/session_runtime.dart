part of 'session_controller.dart';

typedef _PendingSessionClose = ({
  SessionCloseStep step,
  Completer<void> result,
});

/// Correlates one saved desktop open with its originating UI turn or MCP
/// request. A caller can cancel its own pending connection, never accept a
/// certificate or re-use a previous connection's review.
class DesktopOpenRequest({
  required final bool mcp,
  required final bool Function() active,
  final Future<bool> Function()? verify,
  final void Function(Session?)? onCertificate,
}) {
  String? _id;
  final _cancelled = Completer<void>();
  bool certificateDenied = false;
  Future<void> Function()? _close;

  bool get current => !_cancelled.isCompleted && active();
  Future<void> get cancelled => _cancelled.future;
  String? get sessionId => _id;

  Future<bool> check() async {
    if (!current) return false;
    try {
      return (verify == null || await verify!()) && current;
    } on Object {
      return false;
    }
  }

  Future<void> cancel() async {
    if (_cancelled.isCompleted) return;
    _cancelled.complete();
    await _close?.call();
  }
}

/// 仅在当前进程保存的会话资源；UI 继续使用不可变的 Session 快照。
class _SessionRuntime({
  final bool temporary = false,
  final bool requireTrustedHostKey = false,
}) {
  SshCredentials? credentials;
  SshGateway? gateway;
  Completer<void>? connectionCancel;
  Completer<bool>? hostKeyDecision;
  DesktopOpenRequest? desktopOpen;
  Completer<({String password, String? username})?>? passwordDecision;
  StreamSubscription<Object?>? outputSubscription;
  StreamSubscription<bool>? moshReachability;
  Future<void>? x11Stop;
  Future<void>? shellCleanup;
  // 一个会话只会启动本地终端、容器日志和代理中的一种。
  Future<void>? opening;
  LocalTerminalProcess? localTerminal;
  Future<SshEngineSession>? fileTransferReconnect;
  late final fileRoute = FileSshRoute();
  late final filePeers = <String, FileTransferPeer>{};
  _DockerLogsConnection? dockerLogs;
  Future<void>? proxyCleanup;
  DynamicProxySession? proxyHandle;
  SystemProxyLease? systemProxyLease;
  ProxyTunLease? tunLease;
  bool proxyRestoreFailed = false;
  Future<void>? tabCloseRequest;

  bool get hasNetworkProxy => systemProxyLease != null || tunLease != null;

  Future<void> trackOpening(Future<void> task) async {
    opening = task;
    try {
      await task;
    } finally {
      if (identical(opening, task)) opening = null;
    }
  }

  void cancelConnection() {
    final cancellation = connectionCancel;
    connectionCancel = null;
    if (cancellation != null && !cancellation.isCompleted) {
      cancellation.complete();
    }
    final decision = hostKeyDecision;
    hostKeyDecision = null;
    if (decision != null && !decision.isCompleted) decision.complete(false);
  }

  void cancelPending() {
    for (final peer in filePeers.values) {
      peer.cancelConnecting();
    }
    cancelConnection();
    final password = passwordDecision;
    passwordDecision = null;
    if (password != null && !password.isCompleted) password.complete(null);
    credentials = null;
    gateway = null;
  }

  Future<void>? cancelOutputSubscription() {
    final cancellation = outputSubscription?.cancel();
    outputSubscription = null;
    final statusCancellation = moshReachability?.cancel();
    moshReachability = null;
    if (statusCancellation != null) {
      return Future.wait<void>([?cancellation, statusCancellation])
          .then((_) {});
    }
    return cancellation;
  }
}

/// A log tab owns both handles. A stop, a stream ending and a tab close
/// can race, so all three share one cleanup.
class _DockerLogsConnection {
  _DockerLogsConnection(this.ssh, this.logs) : output = logs.output;

  final SshEngineSession ssh;
  final DockerLogSession logs;
  final Stream<String> output;
  Future<void>? _closing;

  Future<void> close() => _closing ??= _close();

  Future<void> _close() async {
    try {
      await logs.close();
    } on Object {
      // The remote log channel may have already ended.
    } finally {
      await _closeDockerLogSsh(ssh);
    }
  }
}

Future<void> _closeDockerLogSsh(SshEngineSession ssh) async {
  try {
    await ssh.close();
  } on Object {
    // The underlying connection may have already closed.
  }
}
