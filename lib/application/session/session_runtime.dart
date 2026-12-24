part of 'session_controller.dart';

class _PendingSessionClose {
  _PendingSessionClose(this.step);

  SessionCloseStep step;
  final result = Completer<void>();
}

/// 仅在当前进程保存的会话资源；UI 继续使用不可变的 Session 快照。
class _SessionRuntime {
  _SessionRuntime({this.temporary = false, this.requireTrustedHostKey = false});

  final bool temporary;
  final bool requireTrustedHostKey;
  SshCredentials? credentials;
  SshGateway? gateway;
  Completer<void>? connectionCancel;
  Completer<bool>? hostKeyDecision;
  Completer<({String password, String? username})?>? passwordDecision;
  StreamSubscription<Object?>? outputSubscription;
  StreamSubscription<bool>? moshReachability;
  Future<void>? x11Stop;
  Future<void>? shellCleanup;
  Future<void>? localOpening;
  LocalTerminalProcess? localTerminal;
  Future<SshEngineSession>? fileTransferReconnect;
  late final filePeers = <String, FileTransferPeer>{};
  Future<void>? dockerLogsOpening;
  _DockerLogsConnection? dockerLogs;
  Future<void>? proxyCleanup;
  Completer<void>? proxyStarting;
  DynamicProxySession? proxyHandle;
  SystemProxyLease? systemProxyLease;
  ProxyTunLease? tunLease;
  UpstreamProxyConfig? chainedUpstream;
  bool proxyRestoreFailed = false;
  Future<void>? tabCloseRequest;

  bool get hasNetworkProxy => systemProxyLease != null || tunLease != null;

  void cancelPending() {
    for (final peer in filePeers.values) {
      peer.cancelConnecting();
    }
    final cancellation = connectionCancel;
    connectionCancel = null;
    if (cancellation != null && !cancellation.isCompleted) {
      cancellation.complete();
    }
    final hostKey = takeHostKeyDecision();
    if (hostKey != null && !hostKey.isCompleted) hostKey.complete(false);
    final password = passwordDecision;
    passwordDecision = null;
    if (password != null && !password.isCompleted) password.complete(null);
    credentials = null;
    gateway = null;
  }

  Completer<bool>? takeHostKeyDecision() {
    final decision = hostKeyDecision;
    hostKeyDecision = null;
    return decision;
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
