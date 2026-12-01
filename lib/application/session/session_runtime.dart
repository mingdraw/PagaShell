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
  Future<void>? shellCleanup;
  Future<SshEngineSession>? fileTransferReconnect;
  StreamSubscription<PortForwardEvent>? forwardSubscription;
  Completer<void>? forwardStarting;
  Future<void>? forwardCleanup;
  int? forwardErrorPort;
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
    return cancellation;
  }

  Future<void>? cancelForwardSubscription() {
    final cancellation = forwardSubscription?.cancel();
    forwardSubscription = null;
    return cancellation;
  }
}
