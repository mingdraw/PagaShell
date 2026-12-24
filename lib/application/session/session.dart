import 'package:pagashell/terminal/core.dart';

import '../../domain/entities/host.dart';
import '../../domain/proxy/dynamic_proxy_engine.dart';
import '../../domain/proxy/system_proxy.dart';
import '../../domain/rdp/rdp_engine.dart';
import '../../domain/ssh/docker_manager.dart';
import '../../domain/ssh/host_key.dart';
import '../../domain/ssh/ssh_engine.dart';
import '../../domain/ssh/x11_forwarding.dart';

/// 会话生命周期状态机。
///
/// connecting → hostKeyPending → authenticating → ready
///      └───────────────┴──────────────┴────→ failed
/// ready → reconnecting → ready / failed
/// 端口转发 ready → stopping → closed
/// 任意状态 → closed
enum SessionPhase {
  connecting,
  authenticating,
  hostKeyPending,
  credentialsPending,
  ready,
  reconnecting,
  stopping,
  failed,
  closed;

  /// 会话是否仍占用连接资源。
  bool get isAlive => this != failed && this != closed;

  /// 是否处于过渡态（UI 显示加载指示）。
  bool get isBusy =>
      this == connecting ||
      this == hostKeyPending ||
      this == credentialsPending ||
      this == authenticating ||
      this == reconnecting ||
      this == stopping;
}

enum SessionKind {
  terminal,
  localTerminal,
  containerTerminal,
  containerLogs,
  fileTransfer,
  portForward,
  x11Forward,
  dynamicProxy,
  remoteDesktop,
  publicKeyDeploy,
  recordings,
  remoteCode,
  settings;

  bool get isToolPage =>
      this == settings ||
      this == recordings ||
      this == x11Forward ||
      this == remoteCode;

  bool get isInteractiveTerminal =>
      this == terminal || this == containerTerminal || this == localTerminal;

  bool get usesGatewayEndpoint => this == dynamicProxy;
}

/// 从顶栏新建的传输标签没有固定主机。左栏可选本机，空栏不建立连接。
typedef FileTransferEndpoints = ({Host? left, Host? right, bool local});

/// 工作区标签或窗格对应的会话快照（不可变）。
class Session {
  const Session({
    required this.id,
    required this.host,
    this.loginUsername,
    this.kind = SessionKind.terminal,
    this.phase = SessionPhase.connecting,
    this.error,
    this.engineSession,
    this.moshInterrupted = false,
    this.x11Status,
    this.proxySession,
    this.chainedUpstream,
    this.terminal,
    this.hostKeyReview,
    this.hostKeyFailure,
    this.desktopSession,
    this.passwordRequest,
    this.dockerTarget,
    this.fileTransferDirectory,
    this.fileEndpoints,
    this.connectedFilePeers = const {},
  });

  final String id;
  final Host host;
  final FileTransferEndpoints? fileEndpoints;

  /// 由传输标签独立持有的 SSH 连接，包含切换后仍为任务保留的服务。
  final Set<String> connectedFilePeers;
  bool get isFileWorkspace => fileEndpoints != null;
  bool get isLocalShell => kind == SessionKind.localTerminal;
  bool get isTelnet =>
      kind == SessionKind.terminal && host.serviceType == ServiceType.telnet;
  bool get usesLocalEngine => isLocalShell || isTelnet;
  final bool moshInterrupted;

  /// Mosh shares the local terminal frame API, but needs SSH authentication.
  bool get usesStandaloneTerminal =>
      usesLocalEngine || (kind == SessionKind.terminal && host.moshEnabled);

  /// 实际连接的目标用户名；与服务配置分开保留，不包含密码或密钥。
  final String? loginUsername;

  String get address {
    if (kind == SessionKind.localTerminal ||
        isFileWorkspace ||
        kind.isToolPage ||
        kind == SessionKind.publicKeyDeploy) {
      return '';
    }
    final username = loginUsername ?? host.username;
    final user = username.isEmpty ? '' : '$username@';
    final showPort = !host.isSsh || host.port != 22;
    final address = showPort && host.hostname.contains(':')
        ? '[${host.hostname}]'
        : host.hostname;
    return showPort ? '$user$address:${host.port}' : '$user$address';
  }

  final SessionKind kind;
  final DockerTerminalTarget? dockerTarget;
  String get title => switch (dockerTarget) {
    final container? => '${container.name} · ${host.name}',
    null => host.name,
  };
  final SessionPhase phase;

  /// [SessionPhase.failed] 时的原因描述。
  final String? error;

  final HostKeyReview? hostKeyReview;

  /// 失败连接中发生变化的 SSH 端点，可能属于目标服务器或网关。
  final HostKeyReview? hostKeyFailure;
  final RdpPasswordRequest? passwordRequest;

  /// ready 后持有的引擎会话句柄。
  final SshEngineSession? engineSession;

  /// Null for ordinary sessions. This permission belongs to a single shell.
  final X11Status? x11Status;
  bool get x11Active => phase.isAlive && x11Status?.isActive == true;

  /// SSH 已接受转发。即使本机显示暂时不可用，授权仍在，下一次打开窗口可以重试。
  bool get isX11Forwarding =>
      kind == SessionKind.terminal &&
      phase == SessionPhase.ready &&
      x11Status?.isForwarding == true;

  final DynamicProxySession? proxySession;
  final UpstreamProxyConfig? chainedUpstream;
  final RdpEngineSession? desktopSession;

  /// Flutter 终端视图/输入接口；真实 SSH 使用 Rust 内核的显示适配器。
  final Terminal? terminal;

  /// 从终端打开文件传输时的目录请求；新的一次点击会替换前一次请求。
  final Future<String?>? fileTransferDirectory;

  Session copyWith({
    Host? host,
    String? loginUsername,
    SessionPhase? phase,
    String? error,
    bool clearError = false,
    SshEngineSession? engineSession,
    bool? moshInterrupted,
    X11Status? x11Status,
    bool clearX11 = false,
    DynamicProxySession? proxySession,
    UpstreamProxyConfig? chainedUpstream,
    bool clearChainedUpstream = false,
    Terminal? terminal,
    HostKeyReview? hostKeyReview,
    HostKeyReview? hostKeyFailure,
    RdpEngineSession? desktopSession,
    RdpPasswordRequest? passwordRequest,
    Future<String?>? fileTransferDirectory,
    FileTransferEndpoints? fileEndpoints,
    Set<String>? connectedFilePeers,
  }) {
    final nextPhase = phase ?? this.phase;
    return Session(
      id: id,
      host: host ?? this.host,
      loginUsername: loginUsername ?? this.loginUsername,
      kind: kind,
      phase: nextPhase,
      error: clearError ? null : (error ?? this.error),
      engineSession: engineSession ?? this.engineSession,
      moshInterrupted:
          nextPhase == SessionPhase.ready &&
          (moshInterrupted ?? this.moshInterrupted),
      x11Status: clearX11 ? null : x11Status ?? this.x11Status,
      proxySession: proxySession ?? this.proxySession,
      chainedUpstream: clearChainedUpstream || nextPhase != SessionPhase.ready
          ? null
          : (chainedUpstream ?? this.chainedUpstream),
      desktopSession: desktopSession ?? this.desktopSession,
      terminal: terminal ?? this.terminal,
      hostKeyReview: nextPhase == SessionPhase.hostKeyPending
          ? hostKeyReview ?? this.hostKeyReview
          : null,
      hostKeyFailure: nextPhase == SessionPhase.failed
          ? hostKeyFailure ?? this.hostKeyFailure
          : null,
      passwordRequest: switch (nextPhase) {
        SessionPhase.credentialsPending ||
        SessionPhase.failed => passwordRequest ?? this.passwordRequest,
        _ => null,
      },
      dockerTarget: dockerTarget,
      fileTransferDirectory:
          fileTransferDirectory ?? this.fileTransferDirectory,
      fileEndpoints: fileEndpoints ?? this.fileEndpoints,
      connectedFilePeers: connectedFilePeers ?? this.connectedFilePeers,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is Session &&
      other.id == id &&
      identical(other.host, host) &&
      other.loginUsername == loginUsername &&
      other.kind == kind &&
      other.phase == phase &&
      other.moshInterrupted == moshInterrupted &&
      other.x11Status == x11Status &&
      other.error == error &&
      other.chainedUpstream == chainedUpstream &&
      other.dockerTarget == dockerTarget &&
      other.hostKeyReview == hostKeyReview &&
      other.hostKeyFailure == hostKeyFailure &&
      other.passwordRequest == passwordRequest &&
      other.fileEndpoints == fileEndpoints &&
      identical(other.connectedFilePeers, connectedFilePeers) &&
      identical(other.fileTransferDirectory, fileTransferDirectory);

  @override
  int get hashCode => Object.hash(
    id,
    identityHashCode(host),
    loginUsername,
    kind,
    phase,
    moshInterrupted,
    x11Status,
    error,
    chainedUpstream,
    hostKeyReview,
    hostKeyFailure,
    passwordRequest,
    fileEndpoints,
    identityHashCode(connectedFilePeers),
    identityHashCode(fileTransferDirectory),
    dockerTarget,
  );
}

/// 仅包含弹框所需的目标与错误信息，不含被拒绝的密码。
class RdpPasswordRequest {
  const RdpPasswordRequest({
    required this.host,
    required this.username,
    required this.domain,
    required this.error,
    this.requiresUsername = false,
  });

  final Host host;
  final String username;
  final String domain;
  final String error;
  final bool requiresUsername;
}
