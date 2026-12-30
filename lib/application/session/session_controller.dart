import 'dart:async';
import 'dart:io' show Platform;

import 'package:get/get.dart';
import 'package:pagashell/terminal/core.dart';

import '../../domain/entities/host.dart';
import '../../domain/entities/proxy_config.dart';
import '../../domain/entities/settings_tab.dart';
import '../../domain/proxy/dynamic_proxy_engine.dart';
import '../../domain/proxy/proxy_tun.dart';
import '../../domain/proxy/system_proxy.dart';
import '../../domain/rdp/rdp_engine.dart';
import '../../domain/repositories/host_repository.dart';
import '../../domain/repositories/known_host_repository.dart';
import '../../domain/ssh/docker_manager.dart';
import '../../domain/ssh/firewall.dart';
import '../../domain/ssh/host_key.dart';
import '../../domain/ssh/network_ports.dart';
import '../../domain/ssh/pagalink.dart';
import '../../domain/ssh/process_manager.dart';
import '../../domain/ssh/server_status.dart';
import '../../domain/ssh/ssh_engine.dart';
import '../../domain/ssh/x11_forwarding.dart';
import '../../domain/terminal/local_terminal.dart';
import '../../domain/terminal/terminal_history.dart';
import '../../domain/terminal/terminal_recording.dart';
import '../../domain/vnc/vnc_engine.dart';
import '../transfer/transfer_controller.dart';
import 'recording_library.dart';
import 'server_status_connection.dart';
import 'session.dart';
import 'session_layout.dart';

part 'session_runtime.dart';
part 'session_file_peers.dart';
part 'session_background_ssh.dart';
part 'session_tabs.dart';

enum TerminalInsertResult {
  inserted,
  unavailable,
  requiresBracketedPaste,
  invalidText,
}

enum SessionCloseStep {
  systemProxy,
  dynamicProxy,
  portForward,
  fileTransfer,
  connection,
}

typedef HostSessionActivity = ({
  bool active,
  int count,
  bool ready,
  bool connecting,
});

/// 区分用户打开标签与关闭后的自动选中，供外层工作区恢复原视图。
typedef WorkspaceSelection = ({String? previousId, String? id, bool fromClose});

typedef _HostKey = (String, bool);
typedef _HostTotals = ({int count, int ready, int connecting});

/// 全局会话控制器：负责终端、文件传输与端口转发标签的创建、激活与关闭。
///
/// [SshEngine] 通过构造函数显式注入（装配见 AppBinding），
/// 测试中可直接 new 并传入假引擎，不依赖 Get 容器。
class SessionController extends GetxController {
  SessionController({
    required this._engine,
    this._localTerminalEngine,
    this._recordingsLibrary,
    this._knownHosts,
    this._transfers,
    this._rdpEngine,
    this._savedServices,
    this._vncEngine,
    this._systemProxy,
    this._proxyTun,
    this._moshAllowed,
    this._shouldCloseTerminalOnDisconnect,
  }) {
    _sessionsChanged = sessions.listen(
      (snapshot) => _updateHostActivity(activeSessionId.value, snapshot),
    );
    _activeChanged = activeSessionId.listen(_updateHostActivity);
  }

  final SshEngine _engine;
  final LocalTerminalEngine? _localTerminalEngine;
  final RecordingLibrary? _recordingsLibrary;
  final RdpEngine? _rdpEngine;
  final HostRepository? _savedServices;
  final VncEngine? _vncEngine;
  final SystemProxy? _systemProxy;
  final ProxyTun? _proxyTun;
  final RxBool? _moshAllowed;
  Host connectionHost(Host host) =>
      host.withMoshAllowed(_moshAllowed?.value == true);
  final KnownHostRepository? _knownHosts;
  final TransferController? _transfers;
  final bool Function()? _shouldCloseTerminalOnDisconnect;
  bool _disposed = false;

  /// 已打开的 SSH 窗格持有连接时的配置，新建通道时还需核对当前服务。
  bool Function(String hostId)? savedMoshEnabled;

  final RxList<Session> sessions = <Session>[].obs;
  final _backgroundSsh = <String, _BackgroundSsh>{};
  final RxnString activeSessionId = RxnString();
  // 重复打开同一标签时 activeSessionId 不变，仍需通知收起的工作区。
  final _workspaceRequests = StreamController<WorkspaceSelection>.broadcast(
    sync: true,
  );
  Stream<WorkspaceSelection> get workspaceRequests => _workspaceRequests.stream;
  final _desktopConnected = StreamController<Session>.broadcast();

  /// 每次成功建立的远程桌面连接，包括同一标签中的重连。
  Stream<Session> get desktopConnected => _desktopConnected.stream;

  final settingsTab = SettingsTab.general.obs;
  final RxList<String> recentHostIds = <String>[].obs;
  final _tabState = _SessionTabs();
  final _inputSync = Rxn<({String tabId, Map<String, Terminal> targets})>();
  late final StreamSubscription<List<Session>> _sessionsChanged;
  late final StreamSubscription<String?> _activeChanged;
  final _totals = <_HostKey, _HostTotals>{};
  List<Session> _previousSessions = const [];
  Set<_HostKey> _activeHosts = const {};

  static Object hostActivityUpdateId(String hostId, {required bool gateway}) =>
      ('session-host-activity', hostId, gateway);

  HostSessionActivity hostActivity(String hostId, {required bool gateway}) {
    final key = (hostId, gateway);
    final totals = _totals[key];
    return (
      active: _activeHosts.contains(key),
      count: totals?.count ?? 0,
      ready: (totals?.ready ?? 0) > 0,
      connecting: (totals?.connecting ?? 0) > 0,
    );
  }

  static _HostKey? _hostKey(Session? session) => switch (session?.kind) {
    null ||
    SessionKind.recordings ||
    SessionKind.x11Forward ||
    SessionKind.settings ||
    SessionKind.remoteCode ||
    SessionKind.localTerminal ||
    SessionKind.publicKeyDeploy => null,
    SessionKind.fileTransfer when session!.isFileWorkspace => null,
    _ => (session!.host.id, session.kind.usesGatewayEndpoint),
  };

  // 切换标签只更新关联服务的高亮。关闭的标签和容器终端仍可定位，但不计入连接数。
  void _updateHostActivity(String? active, [List<Session>? snapshot]) {
    final before = <_HostKey, HostSessionActivity>{};
    void track(_HostKey key) {
      before[key] ??= hostActivity(key.$1, gateway: key.$2);
    }

    void adjustHost(_HostKey key, SessionPhase phase, int delta) {
      track(key);
      final totals = _totals[key] ?? (count: 0, ready: 0, connecting: 0);
      if (totals.count + delta == 0) {
        _totals.remove(key);
      } else {
        _totals[key] = (
          count: totals.count + delta,
          ready: totals.ready + (phase == SessionPhase.ready ? delta : 0),
          connecting: totals.connecting + (phase.isBusy ? delta : 0),
        );
      }
    }

    void adjust(Session session, int delta) {
      if (session.kind == SessionKind.containerTerminal ||
          session.phase == SessionPhase.closed) {
        return;
      }
      if (_hostKey(session) case final key?) {
        adjustHost(key, session.phase, delta);
      }
      for (final id in session.connectedFilePeers) {
        adjustHost((id, false), SessionPhase.ready, delta);
      }
    }

    if (snapshot != null) {
      // RxList 支持原地替换。Session 本身不可变，只处理引用已变化的位置。
      final prior = _previousSessions;
      var reindex = prior.length != snapshot.length;
      for (var i = 0; i < prior.length || i < snapshot.length; i++) {
        final old = i < prior.length ? prior[i] : null;
        final next = i < snapshot.length ? snapshot[i] : null;
        if (identical(old, next)) continue;
        if (old?.id != next?.id) reindex = true;
        if (old != null) adjust(old, -1);
        if (next != null) adjust(next, 1);
      }
      _previousSessions = List.of(snapshot, growable: false);
      if (reindex) _tabState.indexSessions(snapshot);
    }
    final selected = active == null ? null : _find(active);
    final endpoints = selected?.fileEndpoints;
    final highlighted = <_HostKey>{
      if (endpoints?.right case final right?)
        (right.id, false)
      else
        ?_hostKey(selected),
      if (endpoints?.left case final left?) (left.id, false),
    };
    for (final key in {..._activeHosts, ...highlighted}) {
      if (_activeHosts.contains(key) != highlighted.contains(key)) track(key);
    }
    _activeHosts = highlighted;
    final changed = [
      for (final (id, gateway) in before.keys)
        if (before[(id, gateway)] != hostActivity(id, gateway: gateway))
          hostActivityUpdateId(id, gateway: gateway),
    ];
    if (changed.isNotEmpty) update(changed);
  }

  void _recordRecentHost(String hostId) {
    recentHostIds.remove(hostId);
    recentHostIds.insert(0, hostId);
    if (recentHostIds.length > 20) {
      recentHostIds.removeRange(20, recentHostIds.length);
    }
  }

  List<SessionTab> get tabs => _tabState.index.tabs;
  String? get activeTabId => tabForSession(activeSessionId.value)?.id;

  SessionTab? tabForSession(String? id) => _tabState.forSession(id);

  SessionTab? tabById(String id) => _tabState.index.byTab[id];

  Session? sessionById(String id) => _find(id);

  /// 只接受原连接。相同标签 ID 在重连或替换终端后不能沿用之前的请求。
  Session? boundSession(Session? target) {
    if (target == null) return null;
    final session = _find(target.id) ?? _backgroundSsh[target.id]?.session;
    if (session == null ||
        session.phase != SessionPhase.ready ||
        session.kind != target.kind ||
        !identical(session.engineSession, target.engineSession) ||
        !identical(session.terminal, target.terminal) ||
        !identical(session.desktopSession, target.desktopSession)) {
      return null;
    }
    return session;
  }

  bool _canReuseTerminalConnection(String id) =>
      !_disposed &&
      _runtimes[id]?.credentials != null &&
      switch (_find(id)) {
        Session(phase: .ready, :final kind) => kind.isInteractiveTerminal,
        _ => false,
      };

  bool canOpenLocalTerminal() => !_disposed && _localTerminalEngine != null;

  final _recordings =
      <String, ({TerminalRecorder recorder, String path})>{}.obs;
  final _recordingChanges = <String>{}.obs;
  bool isRecording(String id) => _recordings.containsKey(id);
  bool changingRecording(String id) => _recordingChanges.contains(id);

  TerminalRecorder? _recorder(Session target) {
    final session = boundSession(target);
    if (session == null || !session.kind.isInteractiveTerminal) return null;
    final source = session.engineSession ?? _runtimes[target.id]?.localTerminal;
    return source is TerminalRecorder ? source : null;
  }

  bool canRecord(Session session) => _recorder(session) != null;

  Future<bool> startRecording(Session target, String path) async {
    final id = target.id;
    final recorder = _recorder(target);
    final terminal = target.terminal;
    if (recorder == null ||
        terminal == null ||
        isRecording(id) ||
        !_recordingChanges.add(id)) {
      return false;
    }
    try {
      await recorder.startRecording(
        path,
        terminal.viewWidth,
        terminal.viewHeight,
      );
      if (!identical(recorder, _recorder(target))) {
        // A file already exists even if the pane closed during native startup.
        final indexed = _recordingsLibrary?.started(path);
        try {
          await recorder.stopRecording();
        } finally {
          _recordingsLibrary?.stopped(path);
          await indexed;
        }
        return false;
      }
      _recordings[id] = (recorder: recorder, path: path);
      await _recordingsLibrary?.started(path);
      return true;
    } finally {
      _recordingChanges.remove(id);
    }
  }

  Future<void> stopRecording(String id) async {
    final recording = _recordings.remove(id);
    if (recording == null) return;
    _recordingChanges.add(id);
    try {
      await recording.recorder.stopRecording();
    } finally {
      _recordingsLibrary?.stopped(recording.path);
      _recordingChanges.remove(id);
    }
  }

  bool canSplitTerminal(String id) => _find(id)?.usesLocalEngine == true
      ? canOpenLocalTerminal() && _find(id)?.phase == SessionPhase.ready
      : _canReuseTerminalConnection(id);

  /// 同页签的同主机窗格共用采集连接。混排时随当前主机切换数据源。
  ServerStatusSource? serverStatusSource(String tabId, {String? hostId}) =>
      _monitoringConnection<ServerStatusSource>(tabId, hostId);

  bool canShowServerStatus(String id) {
    final target = _find(id);
    return target != null &&
        target.kind == SessionKind.terminal &&
        target.host.supportsSshChannels &&
        target.engineSession is ServerStatusSource &&
        _canReuseTerminalConnection(id);
  }

  ProcessManagerSource? processManagerSource(String tabId, {String? hostId}) =>
      _monitoringConnection<ProcessManagerSource>(tabId, hostId);

  DockerManagerSource? dockerManagerSource(String tabId, {String? hostId}) =>
      _monitoringConnection<DockerManagerSource>(tabId, hostId);

  NetworkPortsSource? networkPortsSource(String tabId, {String? hostId}) =>
      _monitoringConnection<NetworkPortsSource>(tabId, hostId);

  FirewallSource? firewallSource(String tabId, {String? hostId}) =>
      _monitoringConnection<FirewallSource>(tabId, hostId);

  ServerStatusConnection? _monitoringConnection<S extends Object>(
    String tabId,
    String? hostId,
  ) {
    if (_disposed) return null;
    final tab = tabById(tabId);
    if (tab == null) return null;
    final target = hostId ?? _find(tab.selectedSessionId)?.host.id;
    if (target == null) return null;
    final key = (tabId, target);
    final existing = _serverStatusConnections[key];
    Session? source;
    for (final id in tab.sessionIds) {
      if (!_canReuseTerminalConnection(id)) continue;
      final session = _find(id)!;
      if (session.host.id != target || session.kind != SessionKind.terminal) {
        continue;
      }
      if (session.engineSession is! S) continue;
      source = session;
      if (id == tab.selectedSessionId) break;
    }
    if (source == null) return null;
    if (existing != null) return existing;
    final runtime = _runtimes[source.id]!;
    final host = source.host;
    final credentials = runtime.credentials!;
    final gateway = runtime.gateway;
    return _serverStatusConnections[key] = ServerStatusConnection(
      connect: (cancelled) => _engine.connect(
        host,
        credentials,
        gateway: gateway,
        cancelled: cancelled,
        verifyHostKey: (key) => _verifyTrustedHostKey(
          key,
          () => _disposed || tabById(tabId) == null,
        ),
      ),
    );
  }

  Future<bool> _verifyTrustedHostKey(
    SshHostKey key,
    bool Function() cancelled,
  ) async {
    final repository = _knownHosts;
    if (repository == null || cancelled()) return false;
    final trusted = await repository.find(
      key.hostname,
      key.port,
      protocol: key.protocol,
    );
    if (cancelled()) return false;
    if (trusted == null) return false;
    if (!trusted.matches(key)) {
      throw HostKeyChangedException(
        HostKeyReview(presented: key, trusted: trusted),
        '主机指纹已变更，已拒绝连接；请通过可信渠道核验服务器密钥',
      );
    }
    return true;
  }

  /// 使用当前连接的运行时凭据和网关，为同一主机建立独立连接。
  Future<String?> splitTerminal(
    String id,
    SessionSplitAxis axis, {
    bool before = false,
  }) async {
    if (!canSplitTerminal(id)) return null;
    final session = _find(id)!;
    if (session.usesLocalEngine) {
      return _openLocalTerminal(
        service: session.isTelnet ? session.host : null,
        temporary: isTemporarySession(id),
        splitFrom: id,
        axis: axis,
        before: before,
      );
    }
    final runtime = _runtimes[id]!;
    return _openSession(
      session.host,
      runtime.credentials!,
      kind: session.kind,
      gateway: runtime.gateway,
      splitFrom: id,
      splitAxis: axis,
      splitBefore: before,
      dockerTarget: session.dockerTarget,
      temporary: runtime.temporary,
    );
  }

  bool canSplitToHost(String id, Host host) {
    final current = _find(id);
    return current?.kind == SessionKind.terminal &&
        current!.host.isSsh &&
        host.isSsh &&
        current.host.moshEnabled == connectionHost(host).moshEnabled &&
        canSplitTerminal(id);
  }

  Future<String?> splitToHost(
    String id,
    Host host,
    SshCredentials credentials, {
    required SessionSplitEdge edge,
    SshGateway? gateway,
    bool temporary = false,
  }) async {
    if (!canSplitToHost(id, host)) return null;
    return _openSession(
      host,
      credentials,
      gateway: gateway,
      splitFrom: id,
      splitAxis: edge.axis,
      splitBefore: edge.before,
      temporary: temporary,
    );
  }

  bool canOpenDockerTerminal(String id) =>
      _find(id)?.kind == SessionKind.terminal &&
      _canReuseTerminalConnection(id) &&
      _find(id)?.engineSession is DockerTerminalSource;

  static final _dockerContainerId = RegExp(r'^[a-fA-F0-9]{12,64}$');

  Future<String?> openDockerTerminal(
    String id,
    DockerResource container,
  ) async {
    if (!canOpenDockerTerminal(id) ||
        container.kind != DockerResourceKind.container ||
        container.fields[DockerField.state] != 'running' ||
        !_dockerContainerId.hasMatch(container.id)) {
      return null;
    }
    final source = _find(id)!;
    final runtime = _runtimes[id]!;
    return _openSession(
      source.host,
      runtime.credentials!,
      kind: SessionKind.containerTerminal,
      gateway: runtime.gateway,
      dockerTarget: DockerTerminalTarget(
        id: container.id,
        name: container.name,
      ),
    );
  }

  bool canOpenDockerLogs(String id) =>
      _find(id)?.kind == SessionKind.terminal &&
      _canReuseTerminalConnection(id) &&
      _find(id)?.engineSession is DockerLogsSource;

  Future<String?> openDockerLogs(String id, DockerResource container) async {
    if (!canOpenDockerLogs(id) ||
        container.kind != DockerResourceKind.container ||
        !_dockerContainerId.hasMatch(container.id)) {
      return null;
    }
    final source = _find(id)!;
    final containerId = container.id.toLowerCase();
    final existing = sessions.firstWhereOrNull(
      (session) =>
          session.kind == SessionKind.containerLogs &&
          session.host.id == source.host.id &&
          session.dockerTarget?.id == containerId,
    );
    if (existing != null) {
      activate(existing.id);
      return existing.id;
    }
    final runtime = _runtimes[id]!;
    return _openSession(
      source.host,
      runtime.credentials!,
      kind: SessionKind.containerLogs,
      gateway: runtime.gateway,
      temporary: runtime.temporary,
      requireTrustedHostKey: runtime.requireTrustedHostKey,
      dockerTarget: DockerTerminalTarget(id: containerId, name: container.name),
    );
  }

  Stream<String>? dockerLogOutput(String id) =>
      _find(id)?.phase == SessionPhase.ready
      ? _runtimes[id]?.dockerLogs?.output
      : null;

  void dockerLogEnded(String id, Stream<String> output, {Object? error}) {
    final connection = _runtimes[id]?.dockerLogs;
    if (connection == null || !identical(dockerLogOutput(id), output)) return;
    _update(
      id,
      (session) => session.copyWith(
        phase: error == null ? SessionPhase.closed : SessionPhase.failed,
        error: error == null
            ? null
            : _displayFailure(error, '无法读取容器日志，请检查容器和权限'),
      ),
    );
    unawaited(connection.close());
  }

  bool _moshBlocksChannels(Host host, {required bool temporary}) =>
      host.moshEnabled ||
      (!temporary &&
          _moshAllowed?.value == true &&
          savedMoshEnabled?.call(host.id) == true);

  bool canOpenFileTransfer(String id) {
    final source = _find(id);
    if (_disposed ||
        source == null ||
        source.kind != SessionKind.terminal ||
        !source.host.isSsh ||
        _moshBlocksChannels(source.host, temporary: isTemporarySession(id)) ||
        source.dockerTarget != null) {
      return false;
    }
    return findByHost(source.host.id, kind: SessionKind.fileTransfer) != null ||
        _canReuseTerminalConnection(id);
  }

  /// 打开或聚焦同主机的文件传输标签，并尝试定位本终端的目录。
  Future<String?> openFileTransfer(String id) async {
    if (!canOpenFileTransfer(id)) return null;
    final source = _find(id)!;
    final directory = _readTerminalDirectory(source);
    final existing = findByHost(source.host.id, kind: SessionKind.fileTransfer);
    if (existing != null) {
      _update(existing.id, (s) => s.copyWith(fileTransferDirectory: directory));
      activate(existing.id);
      return existing.id;
    }
    final runtime = _runtimes[id]!;
    return _openSession(
      source.host,
      runtime.credentials!,
      kind: SessionKind.fileTransfer,
      gateway: runtime.gateway,
      temporary: runtime.temporary,
      fileTransferDirectory: directory,
    );
  }

  Future<String?> _readTerminalDirectory(Session source) async {
    final engine = source.engineSession;
    if (source.phase != SessionPhase.ready ||
        engine is! TerminalDirectorySource) {
      return null;
    }
    try {
      final path = await (engine as TerminalDirectorySource)
          .readTerminalDirectory();
      final current = _find(source.id);
      return !_disposed &&
              current?.phase == SessionPhase.ready &&
              identical(current?.engineSession, engine)
          ? path
          : null;
    } on Object {
      // 目录读取失败时仍能打开文件传输。
      return null;
    }
  }

  final Map<String, _SessionRuntime> _runtimes = {};
  final _pendingCloses = <String, _PendingSessionClose>{};

  Set<SessionCloseStep> get pendingCloseSteps => {
    for (final close in _pendingCloses.values) close.step,
    if (_runtimes.values.any((runtime) => runtime.hasNetworkProxy))
      SessionCloseStep.systemProxy,
  };

  String? get systemProxyRestoreError => sessions
      .firstWhereOrNull((session) => proxyNeedsCleanup(session.id))
      ?.error;
  final Map<(String, String), ServerStatusConnection> _serverStatusConnections =
      {};
  // 跨标签共享的网关清理队列；重新启动必须等旧监听端口释放。
  final Map<String, Future<void>> _proxyHostCleanup = {};
  Future<void>? _tabCloseConfirmation;

  bool proxyNeedsCleanup(String id) =>
      _runtimes[id]?.proxyRestoreFailed ?? false;

  final _tunInstallation = Rxn<ProxyTunInstallation>();
  final _tunInstallationAction = Rxn<TunInstallationAction>();
  Future<void>? _readingTunInstallation;
  final _tunOwner = RxnString();

  ProxyTunInstallation? get tunInstallation => _proxyTun == null
      ? ProxyTunInstallation.unavailable
      : _tunInstallation.value;

  TunInstallationAction? get tunInstallationAction =>
      _tunInstallationAction.value;
  bool get virtualAdapterInUse => _tunOwner.value != null;
  bool get hasSharedNetworkHelper => _proxyTun is SharedNetworkHelper;
  bool get networkHelperInUse =>
      virtualAdapterInUse ||
      (hasSharedNetworkHelper &&
          _runtimes.values.any((runtime) => runtime.systemProxyLease != null));

  void networkHelperChanged(ProxyTunInstallation state) {
    if (!_disposed) _tunInstallation.value = state;
  }

  void networkHelperActionChanged(TunInstallationAction? action) {
    if (!_disposed) _tunInstallationAction.value = action;
  }

  Future<void> refreshTunInstallation() {
    if (_proxyTun == null || tunInstallationAction != null) {
      return Future.value();
    }
    return _readingTunInstallation ??= _readTunInstallation().whenComplete(() {
      _readingTunInstallation = null;
    });
  }

  Future<void> _readTunInstallation() async {
    final state = await _proxyTun!.inspectInstallation();
    if (!_disposed) _tunInstallation.value = state;
  }

  Future<void> changeTunInstallation({required bool install}) async {
    final backend = _proxyTun;
    if (backend == null || tunInstallationAction != null || _disposed) return;
    if (virtualAdapterInUse) {
      throw const SystemProxyException('请先停止正在使用虚拟网卡的代理');
    }
    if (networkHelperInUse) {
      throw const SystemProxyException('请先关闭系统代理和虚拟网卡后再修改网络助手');
    }
    _tunInstallationAction.value = switch (install) {
      false => TunInstallationAction.uninstall,
      true when tunInstallation == ProxyTunInstallation.updateRequired =>
        TunInstallationAction.update,
      true => TunInstallationAction.install,
    };
    try {
      await _readingTunInstallation;
      if (install) {
        await backend.install();
      } else {
        await backend.uninstall();
      }
    } finally {
      try {
        await _readTunInstallation();
      } finally {
        _tunInstallationAction.value = null;
      }
    }
  }

  bool get hasProxyTunLease =>
      _runtimes.values.any((runtime) => runtime.tunLease != null);

  int _nextId = 1;

  /// 当前激活的会话（无则为 null）。在 Obx 中访问可响应变化。
  Session? get activeSession {
    final id = activeSessionId.value;
    return id == null ? null : _find(id);
  }

  static bool _canSendCommand(Session session) =>
      session.kind.isInteractiveTerminal &&
      session.phase == SessionPhase.ready &&
      session.engineSession != null &&
      session.terminal?.onOutput != null;

  static bool _canUseLocalInput(Session session) =>
      session.usesStandaloneTerminal &&
      session.phase == SessionPhase.ready &&
      session.terminal?.onOutput != null;

  Terminal? _commandTerminal(String id) {
    if (_disposed) return null;
    final session = _find(id);
    return session != null && _canSendCommand(session)
        ? session.terminal
        : null;
  }

  bool canSendCommandToSession(String id) => _commandTerminal(id) != null;

  TerminalHistorySource? terminalHistorySource(String id) {
    final session = _find(id);
    if (_disposed || session == null || session.phase != SessionPhase.ready) {
      return null;
    }
    final source = switch (session.kind) {
      SessionKind.terminal => session.engineSession,
      SessionKind.localTerminal => _runtimes[id]?.localTerminal,
      _ => null,
    };
    return source is TerminalHistorySource ? source : null;
  }

  bool isInputSyncEnabled(String tabId) => _inputSync.value?.tabId == tabId;

  Map<String, Terminal>? _inputTargets(String tabId) {
    if (_disposed || activeTabId != tabId) return null;
    final tab = tabById(tabId);
    if (tab == null || tab.layout is! SessionSplit) return null;
    final targets = <String, Terminal>{};
    final local = _find(tab.selectedSessionId)?.usesStandaloneTerminal == true;
    for (final id in tab.sessionIds) {
      final pane = _find(id);
      if (pane == null ||
          !(local ? _canUseLocalInput(pane) : _canSendCommand(pane))) {
        return null;
      }
      targets[id] = pane.terminal!;
    }
    return targets;
  }

  bool canSyncInput(String tabId) => _inputTargets(tabId) != null;

  void toggleInputSync(String tabId) {
    if (isInputSyncEnabled(tabId)) {
      _inputSync.value = null;
      return;
    }
    final targets = _inputTargets(tabId);
    if (targets != null) _inputSync.value = (tabId: tabId, targets: targets);
  }

  void stopInputSync(String tabId) {
    if (isInputSyncEnabled(tabId)) _inputSync.value = null;
  }

  List<String> inputSyncPaneNames(String sourceId) {
    final sync = _inputSync.value;
    if (sync == null || activeSessionId.value != sourceId) return const [];
    final live = _liveInputSyncTargets(sync);
    if (live == null) return const [];
    return [for (final id in live.keys) _find(id)!.title];
  }

  Map<String, Terminal>? _liveInputSyncTargets(
    ({String tabId, Map<String, Terminal> targets}) sync,
  ) {
    final live = _inputTargets(sync.tabId);
    if (live == null ||
        live.length != sync.targets.length ||
        !live.entries.every(
          (entry) => identical(entry.value, sync.targets[entry.key]),
        )) {
      return null;
    }
    return live;
  }

  /// Only keyboard, IME and accepted paste from the selected view use this path.
  /// Re-encode keys and bracketed paste for each terminal's own input modes.
  void syncUserInput(String sourceId, void Function(Terminal) send) {
    final sync = _inputSync.value;
    if (sync == null || activeSessionId.value != sourceId) return;
    final live = _liveInputSyncTargets(sync);
    if (live == null) {
      _inputSync.value = null;
      return;
    }
    for (final entry in live.entries) {
      if (entry.key == sourceId) continue;
      try {
        send(entry.value);
      } on Object {
        _inputSync.value = null;
        return;
      }
    }
  }

  void _setActiveSession(String? id) {
    final sync = _inputSync.value;
    if (sync != null && !sync.targets.containsKey(id)) _inputSync.value = null;
    activeSessionId.value = id;
  }

  void _selectSession(String? id, {bool fromClose = false}) {
    final previousId = activeSessionId.value;
    _setActiveSession(id);
    if (!_disposed && _workspaceRequests.hasListener) {
      _workspaceRequests.add((
        previousId: previousId,
        id: id,
        fromClose: fromClose,
      ));
    }
  }

  /// 从独立管理页返回时只恢复选择，不触发又一次展开工作区的请求。
  void restoreWorkspaceSelection(String? id) {
    if (_disposed || (id != null && _find(id) == null)) return;
    if (id != null) _tabState.activate(id);
    _setActiveSession(id);
  }

  /// 只将输入排入指定终端，不代表远端命令已执行成功。
  bool sendCommandToSession(String id, String command) {
    final terminal = _commandTerminal(id);
    if (terminal == null || command.trim().isEmpty) return false;
    final text = command.replaceAll('\r\n', '\n').replaceAll('\r', '\n');
    // 一次写入包含粘贴和最终回车，避免异步通道拆包导致回车先到达。
    final input = terminal.bracketedPasteMode
        ? '\x1b[200~$text\x1b[201~\r'
        : '${text.replaceAll('\n', '\r')}${text.endsWith('\n') ? '' : '\r'}';
    try {
      terminal.textInput(input);
      return true;
    } on Object {
      return false;
    }
  }

  /// 去除末尾换行；内部换行和 Tab 需要括号粘贴，避免被识别为按键。
  /// 用户通过历史面板填入时可跟随当前标签的同步输入开关。
  TerminalInsertResult insertTextToSession(
    String sessionId,
    String text, {
    bool allowLocal = false,
    bool syncInput = false,
    bool execute = false,
  }) {
    final selected = _find(sessionId);
    final terminal =
        !_disposed &&
            allowLocal &&
            selected != null &&
            _canUseLocalInput(selected)
        ? selected.terminal
        : _commandTerminal(sessionId);
    if (terminal == null) return TerminalInsertResult.unavailable;
    final cleaned = text
        .replaceAll('\r\n', '\n')
        .replaceAll('\r', '\n')
        .replaceFirst(RegExp(r'\n+$'), '');
    // 拒绝擦除、提交或提前退出括号粘贴的控制字符。
    if (cleaned.trim().isEmpty ||
        RegExp(r'[\x00-\x08\x0b-\x1f\x7f-\x9f]').hasMatch(cleaned)) {
      return TerminalInsertResult.invalidText;
    }
    final sync = syncInput && activeSessionId.value == sessionId
        ? _inputSync.value
        : null;
    final targets = [terminal];
    if (sync != null) {
      final live = _liveInputSyncTargets(sync);
      if (live == null) {
        stopInputSync(sync.tabId);
        return TerminalInsertResult.unavailable;
      }
      for (final entry in live.entries) {
        if (entry.key != sessionId) targets.add(entry.value);
      }
    }
    // Validate every target before writing to any of them.
    if ((cleaned.contains('\n') || cleaned.contains('\t')) &&
        targets.any((target) => !target.bracketedPasteMode)) {
      return TerminalInsertResult.requiresBracketedPaste;
    }
    try {
      for (final target in targets) {
        if (execute) {
          final payload = target.bracketedPasteMode
              ? '\x1b[200~$cleaned\x1b[201~\r'
              : '${cleaned.replaceAll('\n', '\r')}\r';
          target.textInput(payload);
        } else {
          target.paste(cleaned);
        }
      }
      return TerminalInsertResult.inserted;
    } on Object {
      if (sync != null) stopInputSync(sync.tabId);
      return TerminalInsertResult.unavailable;
    }
  }

  /// 为 [host] 打开一个新会话标签并发起连接。返回会话 id。
  Future<String> open(
    Host host,
    SshCredentials credentials, {
    SessionKind kind = SessionKind.terminal,
    SshGateway? gateway,
    bool temporary = false,
    bool requireTrustedHostKey = false,
    DesktopOpenRequest? desktopOpen,
  }) => _openSession(
    host,
    credentials,
    kind: kind,
    gateway: gateway,
    temporary: temporary,
    requireTrustedHostKey: requireTrustedHostKey,
    desktopOpen: desktopOpen,
  );

  DesktopOpenRequest? desktopOpening(String id) => _runtimes[id]?.desktopOpen;

  Future<String?> openLocalTerminal() => _openLocalTerminal();

  /// Only the X11 center opens an authorized terminal. A normal session, split,
  /// SFTP channel, container or jump host never inherits this permission.
  Future<String> openX11Terminal(
    Host host,
    SshCredentials credentials, {
    SshGateway? gateway,
  }) {
    host = connectionHost(host);
    if (!host.isSsh || _moshBlocksChannels(host, temporary: false)) {
      throw ArgumentError('X11 requires a regular SSH service');
    }
    for (final session in sessions.where((s) => s.host.id == host.id)) {
      if (session.x11Active) {
        activate(session.id);
        return Future.value(session.id);
      }
    }
    for (final old
        in sessions
            .where((s) => s.host.id == host.id && s.x11Status != null)
            .toList()) {
      _update(old.id, (s) => s.copyWith(clearX11: true));
    }
    return _openSession(host, credentials, gateway: gateway, x11: true);
  }

  Future<void> stopX11(String id) async {
    final target = _find(id);
    if (target == null || target.x11Status == null) return;
    final runtime = _runtimes[id];
    if (runtime?.x11Stop case final pending?) return pending;
    final source = target.engineSession;
    if (source is X11TerminalSource) {
      final stopping = (source as X11TerminalSource).stopX11();
      runtime?.x11Stop = stopping;
      try {
        await stopping;
      } finally {
        runtime?.x11Stop = null;
      }
    }
    // Late callbacks from this shell must not affect a replacement connection.
    if (identical(_find(id)?.engineSession, source)) {
      _update(id, (s) => s.copyWith(clearX11: true));
    }
  }

  Future<String?> openTerminalService(Host host, {bool temporary = false}) {
    if (!host.serviceType.usesTerminalLogin || !host.hasValidServiceAuth) {
      throw const SshEngineException('终端连接参数无效');
    }
    return _openLocalTerminal(service: host, temporary: temporary);
  }

  Future<String?> _openLocalTerminal({
    Host? service,
    bool temporary = true,
    String? splitFrom,
    SessionSplitAxis axis = SessionSplitAxis.horizontal,
    bool before = false,
  }) async {
    if (!canOpenLocalTerminal()) return null;
    final id = 'ssn-${_nextId++}';
    _runtimes[id] = _SessionRuntime(temporary: temporary);
    final host =
        service ??
        const Host(
          id: 'local-terminal',
          name: '本地终端',
          hostname: '',
          username: '',
        );
    _insertWorkspaceSession(
      Session(
        id: id,
        host: host,
        kind: service == null
            ? SessionKind.localTerminal
            : SessionKind.terminal,
      ),
      splitFrom: splitFrom,
      axis: axis,
      before: before,
    );
    _selectSession(id);
    await _startLocalTerminal(id);
    return id;
  }

  Future<void> _startLocalTerminal(String id) async {
    final runtime = _runtimes[id];
    final engine = _localTerminalEngine;
    final session = _find(id);
    if (_disposed || runtime == null || engine == null || session == null) {
      return;
    }
    await runtime.trackOpening(
      _connectStandaloneTerminal(
        id,
        runtime,
        session.isTelnet ? '无法连接 Telnet 服务，请检查地址和端口' : '无法启动本地终端',
        (cols, rows) => session.isTelnet
            ? engine.openTelnet(
                host: session.host.hostname,
                port: session.host.port,
                cols: cols,
                rows: rows,
              )
            : engine.open(cols: cols, rows: rows),
      ),
    );
  }

  static TerminalTargetPlatform _currentTerminalPlatform() {
    if (Platform.isWindows) return TerminalTargetPlatform.windows;
    if (Platform.isMacOS) return TerminalTargetPlatform.macos;
    if (Platform.isLinux) return TerminalTargetPlatform.linux;
    return TerminalTargetPlatform.unknown;
  }

  Future<void> _connectStandaloneTerminal(
    String id,
    _SessionRuntime runtime,
    String failure,
    Future<LocalTerminalProcess> Function(int cols, int rows) open,
  ) async {
    final display = Terminal(platform: _currentTerminalPlatform());
    LocalTerminalProcess? process;
    var attached = false;
    try {
      final opened = await open(display.viewWidth, display.viewHeight);
      process = opened;
      final current = _find(id);
      final phase = current?.phase;
      if (_disposed ||
          runtime.connectionCancel?.isCompleted == true ||
          (current?.host.moshEnabled == true && _moshAllowed?.value != true) ||
          (phase != SessionPhase.connecting &&
              phase != SessionPhase.authenticating)) {
        return;
      }
      final frames = opened.startTerminalShell(
        cols: display.viewWidth,
        rows: display.viewHeight,
      );
      display.onOutput = opened.write;
      display.onResize = (w, h, _, _) => opened.resizeTerminal(w, h);
      runtime.localTerminal = opened;
      attached = true;
      _update(
        id,
        (s) => s.copyWith(phase: SessionPhase.ready, terminal: display),
      );
      if (opened is MoshReachability) {
        runtime.moshReachability = (opened as MoshReachability).interruptions
            .listen(
              (interrupted) {
                if (!_disposed && identical(_find(id)?.terminal, display)) {
                  _update(id, (s) => s.copyWith(moshInterrupted: interrupted));
                }
              },
              // Terminal frames own the close/error path.
              onError: (Object _) {},
            );
      }
      _listenTerminalFrames(id, display, opened, frames, failure: failure);
    } on Object catch (error) {
      if (_disposed || _find(id) == null) return;
      if (attached) {
        _onTerminalFailed(id, display, error, failure);
      } else {
        _connectionFailed(id, error, failure);
      }
    } finally {
      if (!attached) {
        display.dispose();
        await _closeLocalTerminal(process);
      }
    }
  }

  static Future<void> _closeLocalTerminal(LocalTerminalProcess? process) async {
    try {
      await process?.close();
    } on Object {
      // The PTY may already have exited.
    }
  }

  /// 复制仍有会话凭据的连接，在独立标签中建立新的连接。
  Future<String?> duplicateSession(String id) async {
    final session = _find(id);
    final runtime = _runtimes[id];
    final credentials = runtime?.credentials;
    if (_disposed ||
        session == null ||
        (session.kind != SessionKind.terminal &&
            session.kind != SessionKind.remoteDesktop) ||
        (session.phase != SessionPhase.ready &&
            session.phase != SessionPhase.closed) ||
        credentials == null) {
      return null;
    }
    return open(
      session.host,
      credentials,
      kind: session.kind,
      gateway: runtime?.gateway,
      temporary: runtime?.temporary ?? false,
    );
  }

  bool isTemporarySession(String id) => _runtimes[id]?.temporary ?? false;

  Future<String> _openSession(
    Host host,
    SshCredentials credentials, {
    SessionKind kind = SessionKind.terminal,
    SshGateway? gateway,
    String? splitFrom,
    SessionSplitAxis splitAxis = SessionSplitAxis.horizontal,
    bool splitBefore = false,
    DockerTerminalTarget? dockerTarget,
    bool temporary = false,
    bool requireTrustedHostKey = false,
    DesktopOpenRequest? desktopOpen,
    bool x11 = false,
    Future<String?>? fileTransferDirectory,
  }) async {
    host = connectionHost(host);
    if (host.serviceType.usesTerminalLogin) {
      throw ArgumentError('请通过终端服务入口打开会话');
    }
    if ((kind == SessionKind.fileTransfer ||
            kind == SessionKind.portForward ||
            kind == SessionKind.x11Forward ||
            x11) &&
        _moshBlocksChannels(host, temporary: temporary)) {
      throw const SshEngineException(SshEngineException.moshChannelsMessage);
    }
    if (host.moshEnabled &&
        (kind != SessionKind.terminal ||
            gateway != null ||
            !host.hasValidServiceAuth)) {
      throw const SshEngineException('Mosh 仅支持直连终端，请检查服务配置');
    }
    if (kind.isToolPage) {
      throw ArgumentError('请通过工作区工具入口打开标签');
    }
    if (kind == SessionKind.localTerminal) {
      throw ArgumentError('请通过本地终端入口打开会话');
    }
    if (kind == SessionKind.portForward || kind == SessionKind.dynamicProxy) {
      throw ArgumentError('请通过端口转发页签手动启动');
    }
    if (kind == SessionKind.publicKeyDeploy) {
      throw ArgumentError('请通过免密部署入口打开标签');
    }
    if ((kind == SessionKind.containerTerminal ||
            kind == SessionKind.containerLogs) &&
        (dockerTarget == null || host.isDesktop)) {
      throw ArgumentError('Container terminal requires a container target');
    }
    if (host.isDesktop) {
      if (kind == SessionKind.fileTransfer) {
        throw SshEngineException.unsupportedChannels(host);
      }
      kind = SessionKind.remoteDesktop;
    }
    final id = 'ssn-${_nextId++}';
    _runtimes[id] = _SessionRuntime(
      temporary: temporary,
      requireTrustedHostKey: requireTrustedHostKey,
    );
    if (host.isDesktop && desktopOpen != null) {
      _runtimes[id]!.desktopOpen = desktopOpen;
      desktopOpen._id = id;
      desktopOpen._close = () async {
        if (identical(desktopOpening(id), desktopOpen) &&
            _find(id)?.phase.isBusy == true) {
          await close(id);
        }
      };
    }
    final session = Session(
      id: id,
      host: host,
      kind: kind,
      loginUsername: credentials.username ?? host.username,
      x11Status: x11 ? X11Status.requesting : null,
      dockerTarget: dockerTarget,
      fileTransferDirectory: fileTransferDirectory,
    );
    _insertWorkspaceSession(
      session,
      splitFrom: splitFrom,
      axis: splitAxis,
      before: splitBefore,
    );
    if (!temporary &&
        kind != SessionKind.containerTerminal &&
        kind != SessionKind.containerLogs) {
      _recordRecentHost(host.id);
    }
    _selectSession(id);
    _runtimes[id]?.credentials = credentials;
    if (gateway != null) _runtimes[id]?.gateway = gateway;

    try {
      await _connect(id, host, credentials);
    } finally {
      if (desktopOpen != null) {
        desktopOpen._close = null;
        if (identical(desktopOpening(id), desktopOpen)) {
          _runtimes[id]?.desktopOpen = null;
        }
      }
    }
    return id;
  }

  void _insertWorkspaceSession(
    Session session, {
    required String? splitFrom,
    required SessionSplitAxis axis,
    required bool before,
  }) {
    final targetTab = tabForSession(splitFrom);
    if (targetTab == null) {
      sessions.add(session);
      return;
    }
    _tabState.split(targetTab, splitFrom!, session.id, axis, before: before);
    final index = _tabState.indexOf(splitFrom)!;
    sessions.insertAll(before ? index : index + 1, [session]);
  }

  static const globalDynamicProxySessionId = 'global:dynamic-proxy';
  static const globalPortForwardSessionId = 'global:port-forward';
  static const globalX11SessionId = 'global:x11-forward';
  static const globalPublicKeyDeploySessionId = 'global:public-key-deploy';
  static const settingsSessionId = 'global:settings';
  static const remoteCodeSessionId = 'global:remote-code';
  static const recordingsSessionId = 'global:recordings';

  /// 首页是工作区未选中会话时的常驻视图，不占用标签序号或连接资源。
  void openWorkbench() => _selectSession(null);

  String openRecordings() =>
      _openTool(recordingsSessionId, .recordings, '会话回放');

  /// 关闭标签只销毁视图，连接和 MCP 授权由项目控制器管理。
  String openRemoteCode() =>
      _openTool(remoteCodeSessionId, .remoteCode, '远端代码开发');

  String openX11Center() =>
      _openTool(globalX11SessionId, .x11Forward, 'X11 转发');

  /// 打开或切换到应用唯一的设置标签。普通入口保留当前分类。
  String openSettings({SettingsTab? tab}) {
    if (tab != null || _find(settingsSessionId) == null) {
      selectSettingsTab(tab ?? SettingsTab.general);
    }
    return _openTool(settingsSessionId, .settings, '设置');
  }

  String _openTool(String id, SessionKind kind, String title) {
    if (_find(id) != null) {
      activate(id);
      return id;
    }
    final host = Host(
      id: id,
      name: title,
      hostname: switch (kind) {
        SessionKind.portForward || SessionKind.dynamicProxy => '127.0.0.1',
        _ => '',
      },
      username: kind.isToolPage ? ServiceType.ssh.defaultUsername : '',
    );
    return _addIdleTab(id, kind, host);
  }

  String _addIdleTab(String id, SessionKind kind, Host host) {
    // 工具页不占用运行时。全局任务的标签关闭后，后台任务仍由对应控制器管理。
    if (!kind.isToolPage) _runtimes[id] = _SessionRuntime();
    sessions.add(
      Session(id: id, host: host, kind: kind, phase: SessionPhase.closed),
    );
    _selectSession(id);
    return id;
  }

  void selectSettingsTab(SettingsTab tab) => settingsTab.value = tab;

  /// 复用全局端口转发标签，关闭标签后转发继续运行。
  String openGlobalPortForward() =>
      _openTool(globalPortForwardSessionId, .portForward, '端口转发');

  /// 复用全局免密部署标签，关闭标签后部署任务继续执行。
  String openGlobalPublicKeyDeploy() =>
      _openTool(globalPublicKeyDeploySessionId, .publicKeyDeploy, '免密部署');

  /// 复用全局动态代理标签，关闭标签后代理继续运行。
  String openGlobalDynamicProxy() =>
      _openTool(globalDynamicProxySessionId, .dynamicProxy, '动态代理');

  String openProxy(Host host) {
    final existing = findByHost(host.id, kind: SessionKind.dynamicProxy);
    if (existing != null) {
      activate(existing.id);
      return existing.id;
    }
    return _addIdleTab('ssn-${_nextId++}', SessionKind.dynamicProxy, host);
  }

  void updateProxyHost(Host host, {bool allowReady = false}) {
    final session = findByHost(host.id, kind: SessionKind.dynamicProxy);
    if (session != null &&
        (!session.phase.isAlive ||
            (allowReady && session.phase == SessionPhase.ready))) {
      _update(session.id, (s) => s.copyWith(host: host));
    }
  }

  DynamicProxyHotReload? _proxyReloader(String id) {
    final session = _find(id);
    if (_disposed ||
        session == null ||
        session.kind != SessionKind.dynamicProxy ||
        session.phase != SessionPhase.ready ||
        _runtimes[id]?.tunLease != null ||
        proxyNeedsCleanup(id)) {
      return null;
    }
    final Object? handle = _runtimes[id]?.proxyHandle ?? session.proxySession;
    return handle is DynamicProxyHotReload ? handle : null;
  }

  bool canHotReloadProxy(String id) => _proxyReloader(id) != null;

  /// 热更新运行中动态代理的模式与规则，不触碰本地监听端口和系统代理。
  Future<void> applyLiveProxyRouting(String id, ProxyConfig config) async {
    final reloader = _proxyReloader(id);
    if (reloader == null) throw StateError('请先停止动态代理再编辑配置');
    await reloader.updateRouting(config, upstream: _find(id)?.chainedUpstream);
  }

  Future<void> startProxy(String id, Host host, {SshGateway? gateway}) async {
    final session = _find(id);
    if (_disposed ||
        session == null ||
        session.kind != SessionKind.dynamicProxy ||
        session.host.id != host.id ||
        session.phase.isAlive) {
      return;
    }
    host.proxyConfig.validate(forStart: true);
    if (gateway?.host.id != host.id) {
      throw const SshEngineException('所选网关不可用');
    }
    _update(id, (s) => Session(id: id, host: host, kind: s.kind));
    final cancellation = Completer<void>();
    final completed = Completer<void>();
    _runtimes[id]?.opening = completed.future;
    _runtimes[id]?.connectionCancel = cancellation;
    bool cancelled() =>
        cancellation.isCompleted || _disposed || _find(id) == null;
    bool stopping() => cancelled() || _find(id)?.phase == SessionPhase.stopping;
    try {
      await _proxyHostCleanup[host.id];
      if (stopping()) return;
      final engine = _engine;
      if (engine is! DynamicProxyEngine) {
        throw const SshEngineException('当前引擎不支持动态代理');
      }
      ProxyTunLease? tun;
      if (host.proxyConfig.usesTun) {
        final backend = _proxyTun;
        if (backend == null) {
          throw const SystemProxyException('当前系统没有可用的虚拟网卡后端');
        }
        if (tunInstallationAction != null ||
            (virtualAdapterInUse && _tunOwner.value != id)) {
          throw const SystemProxyException('虚拟网卡正在使用，请稍后重试');
        }
        _tunOwner.value = id;
        tun = await backend.prepare(host.proxyConfig);
        if (cancelled()) return;
      }
      UpstreamProxyConfig? previewUpstream;
      if (host.proxyConfig.autoSystemProxy) {
        final systemProxy = _systemProxy;
        if (systemProxy == null) {
          throw const SystemProxyException('当前系统不支持自动设置网络代理，请手动设置');
        }
        // 启动网关与本地监听前先检查系统代理占用并探测可串联的上游代理。
        previewUpstream = await systemProxy.inspectUpstream(host.proxyConfig);
        if (stopping()) return;
      }
      final tunControlAddresses = await tun?.prepareControlHosts([
        gateway!.chain.first.host.hostname,
        if (previewUpstream?.http case final endpoint?) endpoint.host,
        if (previewUpstream?.https case final endpoint?) endpoint.host,
        if (previewUpstream?.socks5 case final endpoint?) endpoint.host,
      ]);
      if (cancelled()) return;
      final proxy = await (engine as DynamicProxyEngine).startProxy(
        host.proxyConfig,
        gateway: gateway,
        upstream: previewUpstream,
        tunControlAddresses: tunControlAddresses ?? const {},
        verifyHostKey: (key) => _verifyHostKey(id, key),
        cancelled: cancellation.future,
      );
      _runtimes[id]?.proxyHandle = proxy;
      Future<void> ended(String message) async {
        if (!identical(_runtimes[id]?.proxyHandle, proxy)) return;
        if (!completed.isCompleted && !cancellation.isCompleted) {
          cancellation.complete();
        }
        await _proxyFailed(id, message);
      }

      unawaited(
        proxy.done.then(
          (_) => ended('动态代理监听已断开'),
          onError: (Object error) =>
              ended(error is SshEngineException ? error.message : '动态代理监听已断开'),
        ),
      );
      UpstreamProxyConfig? chainedUpstream;
      if (!cancellation.isCompleted && host.proxyConfig.autoSystemProxy) {
        final systemProxy = _systemProxy!;
        final lease = systemProxy.createLease(host.proxyConfig);
        _runtimes[id]?.systemProxyLease = lease;
        await lease.enableBeforeTun(tun);
        chainedUpstream = lease.chainedUpstream;
        if (chainedUpstream != previewUpstream) {
          if (tun != null) {
            throw const SystemProxyException('原系统代理在启动期间发生变化，请重试启动代理');
          }
          if (proxy case final DynamicProxyHotReload reloader) {
            await reloader.updateRouting(
              host.proxyConfig,
              upstream: chainedUpstream,
            );
          }
        }
      }
      if (tun != null && !cancellation.isCompleted) {
        final lease = tun;
        _runtimes[id]?.tunLease = lease;
        await lease.enable(cancelled: cancellation.future);
        unawaited(
          lease.done.then((_) async {
            if (!identical(_runtimes[id]?.tunLease, lease)) return;
            await _proxyFailed(id, '虚拟网卡连接已中断');
          }),
        );
      }
      if (stopping()) {
        await _releaseProxyResources(id);
        return;
      }
      _update(
        id,
        (s) => s.copyWith(
          phase: SessionPhase.ready,
          proxySession: proxy,
          chainedUpstream: chainedUpstream,
        ),
      );
    } on Object catch (e) {
      Object failure = e;
      try {
        await _releaseProxyResources(id);
      } on SystemProxyException catch (restoreError) {
        failure = restoreError;
        _runtimes[id]?.proxyRestoreFailed = true;
      }
      final restoreFailed = _runtimes[id]?.proxyRestoreFailed ?? false;
      if ((restoreFailed || !cancellation.isCompleted) &&
          _find(id)?.phase != SessionPhase.stopping) {
        _update(
          id,
          (s) => Session(
            id: s.id,
            host: s.host,
            kind: s.kind,
            phase: restoreFailed ? SessionPhase.ready : SessionPhase.failed,
            error: _displayFailure(failure, '动态代理启动失败，请检查网关配置和网络'),
            proxySession: _runtimes[id]?.proxyHandle,
            hostKeyFailure: e is HostKeyChangedException ? e.review : null,
          ),
        );
      }
    } finally {
      if (_tunOwner.value == id && _runtimes[id]?.tunLease == null) {
        _tunOwner.value = null;
      }
      _runtimes[id]?.connectionCancel = null;
      if (!cancellation.isCompleted) cancellation.complete();
      _runtimes[id]?.opening = null;
      completed.complete();
    }
  }

  Future<void> _proxyFailed(String id, String message) async {
    final session = _find(id);
    if (session == null ||
        !session.phase.isAlive ||
        session.phase == SessionPhase.stopping) {
      return;
    }
    await _stopProxy(session, error: message);
  }

  Future<void> stopProxy(String id) async {
    final session = _find(id);
    if (session == null || !_hasRunningProxy(session)) return;
    await _stopProxy(session);
  }

  bool _hasRunningProxy(Session s) =>
      s.kind == SessionKind.dynamicProxy &&
      (s.phase.isAlive ||
          _runtimes[s.id]?.proxyHandle != null ||
          _runtimes[s.id]?.hasNetworkProxy == true);

  Future<void> _stopProxy(Session session, {String? error}) async {
    _update(
      session.id,
      (s) => Session(
        id: s.id,
        host: s.host,
        kind: s.kind,
        phase: error == null ? SessionPhase.stopping : SessionPhase.failed,
        error: error,
      ),
    );
    if (error == null) _runtimes[session.id]?.cancelConnection();
    try {
      await _cleanupProxy(session);
    } on SystemProxyException {
      // Keep the listener and tab available until settings can be restored.
    }
  }

  Future<void> _cleanupProxy(Session session) async {
    final existing = _runtimes[session.id]?.proxyCleanup;
    if (existing != null) return existing;
    final hostId = session.host.id;
    final previous = _proxyHostCleanup[hostId];
    final starting = _runtimes[session.id]?.opening;
    final cleanup = () async {
      await previous;
      await starting;
      try {
        await _releaseResources(session);
        if (_find(session.id)?.phase == SessionPhase.stopping) {
          _update(
            session.id,
            (s) => Session(
              id: s.id,
              host: s.host,
              kind: s.kind,
              phase: SessionPhase.closed,
            ),
          );
        }
      } on SystemProxyException catch (error) {
        _runtimes[session.id]?.proxyRestoreFailed = true;
        _update(
          session.id,
          (s) => s.copyWith(
            phase: SessionPhase.ready,
            error: error.message,
            proxySession: _runtimes[session.id]?.proxyHandle,
          ),
        );
        rethrow;
      }
    }();
    _runtimes[session.id]?.proxyCleanup = cleanup;
    _proxyHostCleanup[hostId] = cleanup;
    try {
      await cleanup;
    } finally {
      if (identical(_runtimes[session.id]?.proxyCleanup, cleanup)) {
        _runtimes[session.id]?.proxyCleanup = null;
      }
      if (identical(_proxyHostCleanup[hostId], cleanup)) {
        unawaited(_proxyHostCleanup.remove(hostId));
      }
    }
  }

  Future<void> closeProxyForHost(String hostId) async {
    await _closeSessions(
      sessions
          .where(
            (s) => s.host.id == hostId && s.kind == SessionKind.dynamicProxy,
          )
          .map((s) => s.id),
    );
    await _proxyHostCleanup[hostId];
    if (sessions.any(
      (s) => s.host.id == hostId && s.kind == SessionKind.dynamicProxy,
    )) {
      throw const SystemProxyException('恢复系统代理失败，请重试停止代理');
    }
  }

  /// The domain used for this login may come from a bound identity which
  /// has since changed. Match the live session without exposing credentials.
  String rdpLoginDomain(Session session) =>
      _runtimes[session.id]?.credentials?.rdpDomain ?? session.host.rdpDomain;

  SshCredentials? _retryCredentials(Session session) => switch (session.kind) {
    SessionKind.portForward ||
    SessionKind.dynamicProxy ||
    SessionKind.publicKeyDeploy => null,
    final kind when kind.isToolPage => null,
    _ => _runtimes[session.id]?.credentials,
  };

  bool canRetry(String id) {
    final session = _find(id);
    if (session == null) return false;
    if (session.usesLocalEngine) {
      return canOpenLocalTerminal() && !session.phase.isAlive;
    }
    if (_disposed || _retryCredentials(session) == null) return false;
    return !session.phase.isAlive ||
        (session.kind == SessionKind.fileTransfer &&
            session.engineSession != null &&
            !session.phase.isBusy);
  }

  bool canReconnect(String id) {
    if (canRetry(id)) return true;
    final session = _find(id);
    if (_disposed || session == null || session.phase != SessionPhase.ready) {
      return false;
    }
    return session.isTelnet ||
        (_runtimes[id]?.credentials != null &&
            (session.kind.isInteractiveTerminal ||
                session.kind == SessionKind.containerLogs ||
                session.kind == SessionKind.remoteDesktop));
  }

  /// 认证失败后先重新输入密码；其他失败或已断开会话沿用当前会话凭据。
  Future<void> retry(String id) => _reconnect(id, allowReady: false);

  /// 在原标签和窗格中重新连接，允许用户主动替换仍存活的连接。
  Future<void> reconnect(String id) => _reconnect(id, allowReady: true);

  /// Keep the negotiated audio choice local to this reconnect, including
  /// credential retries. A later ordinary connection reads the global default.
  Future<void> reconnectDesktopAudio(
    String id, {
    required RdpEngineSession source,
    required bool enabled,
  }) async {
    final session = _find(id);
    if (session == null ||
        !session.host.isRdp ||
        session.phase != SessionPhase.ready ||
        !identical(session.desktopSession, source)) {
      return;
    }
    await _reconnect(id, allowReady: true, audioPlaybackOverride: enabled);
  }

  Future<void> retryTerminalService(String id, Host host) async {
    final session = _find(id);
    if (session == null ||
        session.host.id != host.id ||
        !canRetry(id) ||
        isTemporarySession(id) ||
        !host.serviceType.usesTerminalLogin ||
        !host.hasValidServiceAuth) {
      return;
    }
    if (session.host.serviceType.usesTerminalLogin) {
      await _reconnect(id, allowReady: false, updatedHost: host);
    } else {
      await close(id);
      if (!_disposed) await openTerminalService(host);
    }
  }

  /// 用重新准备的凭据重试失败的服务。协议改变导致视图不兼容时另开标签。
  Future<void> retryWithLogin(
    String id,
    Host host,
    SshCredentials credentials, {
    SshGateway? gateway,
  }) async {
    host = connectionHost(host);
    final session = _find(id);
    if (session == null ||
        session.host.id != host.id ||
        !canRetry(id) ||
        session.kind == SessionKind.containerTerminal ||
        isTemporarySession(id)) {
      return;
    }
    if (session.kind == SessionKind.fileTransfer && !host.supportsSshChannels) {
      throw SshEngineException.unsupportedChannels(host);
    }
    if (session.host.serviceType.usesTerminalLogin ||
        host.isDesktop != (session.kind == SessionKind.remoteDesktop)) {
      await close(id);
      if (!_disposed) await open(host, credentials, gateway: gateway);
      return;
    }
    final runtime = _runtimes[id]!;
    runtime.credentials = credentials;
    runtime.gateway = gateway;
    await _reconnect(id, allowReady: false, updatedHost: host);
  }

  Future<void> _reconnect(
    String id, {
    required bool allowReady,
    Host? updatedHost,
    bool? audioPlaybackOverride,
  }) async {
    if (!(allowReady ? canReconnect(id) : canRetry(id))) return;
    final session = _find(id);
    if (session?.usesLocalEngine == true) {
      _update(
        id,
        (s) => Session(id: s.id, host: updatedHost ?? s.host, kind: s.kind),
      );
      await _releaseResources(session!);
      await _startLocalTerminal(id);
      return;
    }
    if (session?.kind == SessionKind.fileTransfer &&
        session?.engineSession != null) {
      try {
        await _startFileTransferReconnect(id, updatedHost: updatedHost);
      } on SshEngineException {
        // 失败状态已写入会话，继续使用既有失败界面。
      }
      return;
    }
    final credentials = _runtimes[id]?.credentials;
    if (session == null || credentials == null) return;
    final host = connectionHost(updatedHost ?? session.host);
    _update(
      id,
      (s) => Session(
        id: s.id,
        host: host,
        kind: s.kind,
        loginUsername: updatedHost == null
            ? s.loginUsername
            : credentials.username ?? host.username,
        x11Status:
            s.x11Status != null &&
                _runtimes[id]?.x11Stop == null &&
                host.supportsSshChannels &&
                (updatedHost == null ||
                    s.loginUsername ==
                        (credentials.username ?? host.username)) &&
                s.host.hostname == host.hostname &&
                s.host.port == host.port &&
                s.host.gatewayId == host.gatewayId
            ? X11Status.requesting
            : null,
        dockerTarget: s.dockerTarget,
        fileTransferDirectory: s.fileTransferDirectory,
      ),
    );
    if (session.kind == SessionKind.containerLogs ||
        session.phase == SessionPhase.closed ||
        session.phase == SessionPhase.ready) {
      await _releaseResources(session);
    } else {
      await _runtimes[id]?.shellCleanup;
    }
    if (_disposed || _find(id) == null) return;
    await _connect(
      id,
      host,
      credentials,
      passwordRequest: updatedHost == null ? session.passwordRequest : null,
      audioPlaybackOverride: audioPlaybackOverride,
    );
  }

  /// 文件传输独立重连：同一标签的重复请求共用一次连接尝试。
  Future<SshEngineSession> reconnectFileTransfer(String id) =>
      _startFileTransferReconnect(id);

  Future<SshEngineSession> _startFileTransferReconnect(
    String id, {
    Host? updatedHost,
  }) {
    final runtime = _runtimes[id];
    if (runtime?.fileTransferReconnect case final pending?) return pending;
    final session = _find(id);
    final credentials = runtime?.credentials;
    if (_disposed ||
        session == null ||
        session.kind != SessionKind.fileTransfer ||
        session.engineSession == null ||
        session.phase.isBusy ||
        credentials == null) {
      return Future.error(const SshEngineException('无法重新连接，请关闭文件传输标签后重试'));
    }
    return runtime!.fileTransferReconnect = _reconnectFileTransfer(
      session,
      updatedHost ?? session.host,
      credentials,
    ).whenComplete(() => runtime.fileTransferReconnect = null);
  }

  Future<SshEngineSession> _reconnectFileTransfer(
    Session previous,
    Host host,
    SshCredentials credentials,
  ) async {
    final id = previous.id;
    final username = credentials.username ?? host.username;
    final sameDestination =
        previous.host.hostname == host.hostname &&
        previous.host.port == host.port &&
        previous.host.gatewayId == host.gatewayId &&
        previous.host.gatewayType == host.gatewayType &&
        previous.loginUsername == username;
    _update(
      id,
      (s) => s.copyWith(
        host: host,
        loginUsername: username,
        phase: SessionPhase.reconnecting,
      ),
    );
    try {
      if (sameDestination) {
        await _transfers?.interruptSession(id);
      } else {
        await _transfers?.cancelSession(id);
      }
      try {
        await previous.engineSession!.close();
      } on Object {
        // 旧连接已经失效，仍继续通过正常认证流程建立新连接。
      }
      if (_disposed || _find(id) == null) {
        throw const SshEngineException('文件传输标签已关闭');
      }
      await _connect(id, host, credentials);
      final current = _find(id);
      if (current != null &&
          current.phase == SessionPhase.ready &&
          current.engineSession != null) {
        return current.engineSession!;
      }
      throw SshEngineException(current?.error ?? '重新连接失败，请刷新重试');
    } on Object catch (e) {
      final failure = e is SshEngineException
          ? e
          : const SshEngineException('重新连接失败，请刷新重试');
      if (!_disposed) {
        _update(
          id,
          (s) => s.copyWith(phase: SessionPhase.failed, error: failure.message),
        );
      }
      throw failure;
    }
  }

  /// 仅清除本次失败涉及的旧 SSH 指纹，重连后仍须明确确认新指纹。
  Future<void> clearHostKeyAndRetry(String id) async {
    await _clearFailedHostKey(id, gateway: false);
  }

  /// 清除失败网关的旧指纹后，由调用方按最新配置重新启动。
  Future<bool> clearGatewayHostKey(String id) =>
      _clearFailedHostKey(id, gateway: true);

  Future<bool> _clearFailedHostKey(String id, {required bool gateway}) async {
    final session = _find(id);
    final review = session?.hostKeyFailure;
    final trusted = review?.trusted;
    final repository = _knownHosts;
    if (_disposed ||
        session == null ||
        session.phase != SessionPhase.failed ||
        review == null ||
        !review.hasChanged ||
        review.presented.isRdp ||
        trusted == null ||
        repository == null) {
      return false;
    }
    final credentials = _retryCredentials(session);
    if (gateway ? !session.kind.usesGatewayEndpoint : credentials == null) {
      return false;
    }

    Session transition(Session s, SessionPhase phase) => Session(
      id: s.id,
      host: s.host,
      kind: s.kind,
      phase: phase,
      loginUsername: s.loginUsername,
      x11Status: gateway ? null : s.x11Status,
      dockerTarget: gateway ? null : s.dockerTarget,
      fileTransferDirectory: gateway ? null : s.fileTransferDirectory,
    );
    // 先进入过渡态，重复点击和普通重试不能与删除操作并发。
    _update(id, (s) => transition(s, SessionPhase.reconnecting));
    try {
      if (!await repository.removeIfMatches(trusted) &&
          await repository.find(
                trusted.hostname,
                trusted.port,
                protocol: trusted.protocol,
              ) !=
              null) {
        throw const SshEngineException('指纹记录已更新，请重试连接');
      }
    } on Object catch (e) {
      if (!_disposed) {
        _update(
          id,
          (s) => s.copyWith(
            phase: SessionPhase.failed,
            error: e is SshEngineException ? e.message : '无法清除主机指纹，请重试',
            hostKeyFailure: review,
          ),
        );
      }
      return false;
    }
    if (_disposed || _find(id) == null) return false;
    if (gateway) {
      _update(id, (s) => transition(s, SessionPhase.closed));
    } else {
      await _connect(
        id,
        session.host,
        credentials!,
        passwordRequest: session.passwordRequest,
      );
    }
    return true;
  }

  Future<void> _connect(
    String id,
    Host host,
    SshCredentials credentials, {
    RdpPasswordRequest? passwordRequest,
    bool? audioPlaybackOverride,
  }) async {
    if (passwordRequest != null &&
        !await _replaceRdpPassword(id, passwordRequest)) {
      return;
    }
    while (!_disposed && _find(id) != null) {
      final failure = await _connectOnce(
        id,
        host,
        _runtimes[id]?.credentials ?? credentials,
        audioPlaybackOverride: audioPlaybackOverride,
      );
      final session = _find(id);
      if (failure == null || _disposed || session == null) return;
      final login = _runtimes[id]?.credentials;
      if (login == null) {
        _update(
          id,
          (s) => s.copyWith(phase: SessionPhase.failed, error: failure.message),
        );
        return;
      }
      final request = RdpPasswordRequest(
        host: host,
        username: login.username ?? host.username,
        domain: login.rdpDomain ?? host.rdpDomain,
        error: failure.message,
        requiresUsername: failure.requiresUsername,
      );
      if (!await _replaceRdpPassword(id, request)) return;
    }
  }

  Future<bool> _replaceRdpPassword(
    String id,
    RdpPasswordRequest request,
  ) async {
    if (_disposed || _find(id) == null) return false;
    final decision = Completer<({String password, String? username})?>();
    _runtimes[id]?.passwordDecision = decision;
    _update(
      id,
      (s) => s.copyWith(
        phase: SessionPhase.credentialsPending,
        error: request.error,
        passwordRequest: request,
      ),
    );
    ({String password, String? username})? response;
    try {
      response = await decision.future;
    } finally {
      if (identical(_runtimes[id]?.passwordDecision, decision)) {
        _runtimes[id]?.passwordDecision = null;
      }
    }
    if (_disposed || _find(id) == null) return false;
    if (response == null) {
      _update(id, (s) => s.copyWith(phase: SessionPhase.failed));
      return false;
    }
    final nextUsername = response.username?.trim();
    final effectiveUsername = nextUsername != null && nextUsername.isNotEmpty
        ? nextUsername
        : _runtimes[id]?.credentials?.username;
    _runtimes[id]?.credentials = SshCredentials.password(
      response.password,
      username: effectiveUsername,
      rdpDomain: _runtimes[id]?.credentials?.rdpDomain,
    );
    _update(
      id,
      (s) => Session(
        id: s.id,
        host: s.host,
        kind: s.kind,
        loginUsername: effectiveUsername ?? s.loginUsername,
      ),
    );
    return true;
  }

  void confirmRdpPassword(
    String id, {
    required RdpPasswordRequest request,
    String? password,
    String? username,
  }) {
    final decision = _runtimes[id]?.passwordDecision;
    if (decision == null ||
        decision.isCompleted ||
        !identical(_find(id)?.passwordRequest, request) ||
        (password != null && password.isEmpty) ||
        (password != null &&
            request.requiresUsername &&
            (username ?? request.username).trim().isEmpty)) {
      return;
    }
    decision.complete(
      password == null ? null : (password: password, username: username),
    );
  }

  Future<DesktopAuthenticationException?> _connectOnce(
    String id,
    Host host,
    SshCredentials credentials, {
    bool? audioPlaybackOverride,
  }) async {
    final effective = connectionHost(host);
    if (!identical(effective, host)) {
      host = effective;
      _update(id, (s) => s.copyWith(host: effective));
    }
    final cancellation = Completer<void>();
    final runtime = _runtimes[id];
    runtime?.connectionCancel = cancellation;
    Future<bool> verify(SshHostKey key) => _verifyHostKey(
      id,
      key,
      connectionCancelled: () => cancellation.isCompleted,
    );
    try {
      // A disconnected SFTP or X11 tab can retry with its original host snapshot.
      final current = _find(id);
      if ((current?.kind == SessionKind.fileTransfer ||
              current?.x11Status == X11Status.requesting) &&
          _moshBlocksChannels(host, temporary: runtime?.temporary == true)) {
        throw const SshEngineException(SshEngineException.moshChannelsMessage);
      }
      if (host.gatewayId != null &&
          _runtimes[id]?.gateway?.host.id != host.gatewayId) {
        throw const SshEngineException('所选网关不可用，请检查服务的网关配置');
      }
      if (host.moshEnabled) {
        if (runtime == null ||
            runtime.gateway != null ||
            !host.hasValidServiceAuth ||
            _find(id)?.kind != SessionKind.terminal) {
          throw const SshEngineException('Mosh 仅支持直连终端，请检查服务配置');
        }
        final engine = _engine;
        if (engine is! MoshEngine) {
          throw const SshEngineException('当前引擎不支持 Mosh');
        }
        // Cancel only the pending bootstrap. Never tear down a running terminal
        // or retry authentication automatically when this preference changes.
        var disabled = false;
        final gate = _moshAllowed?.listen((allowed) {
          if (allowed ||
              cancellation.isCompleted ||
              _find(id)?.phase.isBusy != true) {
            return;
          }
          disabled = true;
          cancellation.complete();
          confirmHostKey(id, trust: false);
        });
        try {
          await runtime.trackOpening(
            _connectStandaloneTerminal(
              id,
              runtime,
              'Mosh 无法连接，请检查服务器 UDP 端口和防火墙',
              (cols, rows) => (engine as MoshEngine).connectMosh(
                host,
                credentials,
                verifyHostKey: verify,
                cancelled: cancellation.future,
                cols: cols,
                rows: rows,
              ),
            ),
          );
        } finally {
          await gate?.cancel();
        }
        if ((disabled || _moshAllowed?.value != true) &&
            !_disposed &&
            identical(runtime.connectionCancel, cancellation) &&
            _find(id)?.phase != SessionPhase.ready) {
          _update(
            id,
            (s) => s.copyWith(
              host: host.withMoshAllowed(false),
              phase: SessionPhase.failed,
              error: 'Mosh 已关闭，请重新连接以使用 SSH',
            ),
          );
        }
        return null;
      }
      if (host.isDesktop) {
        final engine = host.isVnc ? _vncEngine : _rdpEngine;
        if (engine == null) throw const SshEngineException('当前引擎不支持远程桌面');
        var desktopHost = host;
        if (host.isRdp && _savedServices != null) {
          // Reconnect and duplicate may use an older host snapshot. A folder
          // can be shared only while it is still selected for this endpoint.
          final saved = isTemporarySession(id)
              ? null
              : (await _savedServices.getAll()).firstWhereOrNull(
                  (item) => item.id == host.id,
                );
          if (_disposed || _find(id) == null || cancellation.isCompleted) {
            return null;
          }
          desktopHost = host.copyWith(
            rdpDriveMappings: saved != null && saved.hasSameRdpEndpoint(host)
                ? saved.rdpDriveMappings
                : const [],
          );
        }
        final desktop = await engine.connectDesktop(
          desktopHost,
          credentials,
          audioPlaybackOverride: audioPlaybackOverride,
          verifyHostKey: verify,
          cancelled: cancellation.future,
          gateway: _runtimes[id]?.gateway,
        );
        final session = _find(id);
        if (_disposed || session == null || cancellation.isCompleted) {
          await desktop.close();
          return null;
        }
        final connected = session.copyWith(
          phase: SessionPhase.ready,
          desktopSession: desktop,
        );
        _update(id, (_) => connected);
        if (!_disposed) _desktopConnected.add(connected);
        return null;
      }

      final engineSession =
          current?.kind == SessionKind.fileTransfer && runtime != null
          ? await runtime.fileRoute.connect(
              _engine,
              host,
              credentials,
              activeProfile: runtime.temporary
                  ? null
                  : _activeFileProfile(host),
              verifyHostKey: verify,
              cancelled: cancellation.future,
              gateway: runtime.gateway,
            )
          : await _engine.connect(
              host,
              credentials,
              verifyHostKey: verify,
              cancelled: cancellation.future,
              gateway: runtime?.gateway,
            );
      // 会话可能在 connect 期间被用户关闭。
      final session = _find(id);
      if (_disposed || session == null || cancellation.isCompleted) {
        await engineSession.close();
        return null;
      }
      if (session.kind == SessionKind.containerLogs) {
        await runtime!.trackOpening(
          _startDockerLogConnection(
            session,
            runtime,
            engineSession,
            cancellation,
          ),
        );
        return null;
      }

      // 文件传输标签持有独立连接，不启动 shell，也不依赖终端退出事件。
      if (!session.kind.isInteractiveTerminal) {
        if (session.kind == SessionKind.fileTransfer) {
          _transfers?.registerService(id, host.id);
          _transfers?.bindSession(id, engineSession);
        }
        _update(
          id,
          (s) => s.copyWith(
            phase: SessionPhase.ready,
            engineSession: engineSession,
          ),
        );
      } else {
        if (engineSession is! TerminalScreenSource) {
          await engineSession.close();
          throw SshEngineException('终端引擎不支持屏幕帧'.tr);
        }
        final display = Terminal(platform: _currentTerminalPlatform());
        final source = engineSession as TerminalScreenSource;
        final dockerTarget = session.dockerTarget;
        if (dockerTarget != null && engineSession is! DockerTerminalSource) {
          display.dispose();
          await engineSession.close();
          throw const SshEngineException('此连接不支持容器终端');
        }
        display.onOutput = engineSession.write;
        display.onResize = (w, h, _, _) => engineSession.resizeTerminal(w, h);
        _update(
          id,
          (s) => s.copyWith(
            phase: SessionPhase.ready,
            engineSession: engineSession,
            terminal: display,
          ),
        );
        final requestX11 =
            session.kind == SessionKind.terminal &&
            host.supportsSshChannels &&
            session.x11Status == X11Status.requesting;
        final Stream<TerminalFrame> frames;
        if (dockerTarget != null) {
          frames = (engineSession as DockerTerminalSource)
              .startDockerTerminalShell(
                target: dockerTarget,
                cols: display.viewWidth,
                rows: display.viewHeight,
              );
        } else if (requestX11 && engineSession is X11TerminalSource) {
          frames = (engineSession as X11TerminalSource).startX11Terminal(
            cols: display.viewWidth,
            rows: display.viewHeight,
            onStatus: (status) {
              final current = _find(id);
              if (!_disposed &&
                  current?.phase == SessionPhase.ready &&
                  current?.x11Status != null &&
                  identical(current?.terminal, display)) {
                _update(id, (s) => s.copyWith(x11Status: status));
              }
            },
          );
        } else {
          if (requestX11) {
            _update(id, (s) => s.copyWith(x11Status: X11Status.unavailable));
          }
          frames = source.startTerminalShell(
            cols: display.viewWidth,
            rows: display.viewHeight,
          );
        }
        _listenTerminalFrames(
          id,
          display,
          source,
          frames,
          failure: dockerTarget != null
              ? '无法打开容器终端，请重试'
              : requestX11
              ? '连接失败，请检查连接配置和网络后重试'
              : null,
        );
      }
    } on DesktopAuthenticationException catch (e) {
      return e;
    } on Object catch (e) {
      if (_find(id) case final session?
          when (session.dockerTarget != null || session.x11Status != null) &&
              session.terminal != null) {
        _onTerminalFailed(
          id,
          session.terminal!,
          e,
          session.dockerTarget != null ? '无法打开容器终端，请重试' : '连接失败，请检查连接配置和网络后重试',
        );
      } else {
        _connectionFailed(id, e, '连接失败，请检查连接配置和网络后重试');
      }
    } finally {
      if (runtime != null &&
          identical(runtime.connectionCancel, cancellation)) {
        runtime.connectionCancel = null;
      }
      if (!cancellation.isCompleted) cancellation.complete();
    }
    return null;
  }

  void _connectionFailed(String id, Object error, String fallback) {
    _update(
      id,
      (s) => s.copyWith(
        phase: SessionPhase.failed,
        error: _displayFailure(error, fallback),
        hostKeyFailure: error is HostKeyChangedException ? error.review : null,
      ),
    );
  }

  void _listenTerminalFrames(
    String id,
    Terminal display,
    TerminalScreenSource source,
    Stream<TerminalFrame> frames, {
    String? failure,
  }) {
    bool current() =>
        !_disposed &&
        !display.isDisposed &&
        identical(_find(id)?.terminal, display);
    _runtimes[id]?.outputSubscription = frames
        .asyncMap((frame) async {
          if (!current()) return;
          display.applyFrame(frame);
          if (current()) await source.acknowledgeTerminalFrame(frame.frameId);
        })
        .listen(
          (_) {},
          onDone: () {
            if (current()) _onShellEnded(id);
          },
          onError: (Object error) {
            if (!current()) return;
            if (failure == null) {
              _onShellEnded(id);
            } else {
              _onTerminalFailed(id, display, error, failure);
            }
          },
        );
  }

  Future<void> _startDockerLogConnection(
    Session session,
    _SessionRuntime runtime,
    SshEngineSession ssh,
    Completer<void> cancellation,
  ) async {
    DockerLogSession? logs;
    try {
      if (ssh is! DockerLogsSource) {
        throw const SshEngineException('此连接不支持容器日志');
      }
      final target = session.dockerTarget!;
      logs = await (ssh as DockerLogsSource).openDockerLogs(
        DockerResource(
          kind: DockerResourceKind.container,
          id: target.id,
          name: target.name,
        ),
      );
      final connection = _DockerLogsConnection(ssh, logs);
      if (_disposed || _find(session.id) == null || cancellation.isCompleted) {
        await connection.close();
        return;
      }
      runtime.dockerLogs = connection;
      _update(session.id, (s) => s.copyWith(phase: SessionPhase.ready));
    } finally {
      if (logs == null) await _closeDockerLogSsh(ssh);
    }
  }

  Future<bool> _verifyHostKey(
    String id,
    SshHostKey key, {
    bool Function()? connectionCancelled,
  }) async {
    final repository = _knownHosts;
    final opening = desktopOpening(id);
    bool cancelled() =>
        _disposed ||
        opening?.current == false ||
        connectionCancelled?.call() == true ||
        _find(id) == null ||
        _find(id)?.phase == SessionPhase.stopping;
    if (repository == null || cancelled()) return false;
    final trusted = await repository.find(
      key.hostname,
      key.port,
      protocol: key.protocol,
    );
    if (cancelled()) return false;
    if (trusted != null &&
        trusted.matches(key) &&
        (!key.isRdp || key.certificateError == null)) {
      if (opening != null && (!await opening.check() || cancelled())) {
        return false;
      }
      _update(id, (s) => s.copyWith(phase: SessionPhase.authenticating));
      return true;
    }
    if (_runtimes[id]?.requireTrustedHostKey == true) {
      if (trusted != null) {
        throw HostKeyChangedException(
          HostKeyReview(presented: key, trusted: trusted),
          '主机指纹已变更，已拒绝连接；请通过可信渠道核验服务器密钥',
        );
      }
      throw const SshEngineException('主机指纹尚未信任，请先在 PagaShell 中手动连接并确认主机指纹');
    }

    final review = HostKeyReview(presented: key, trusted: trusted);
    final decision = Completer<bool>();
    _runtimes[id]?.hostKeyDecision = decision;
    _update(
      id,
      (s) =>
          s.copyWith(phase: SessionPhase.hostKeyPending, hostKeyReview: review),
    );
    bool accepted;
    try {
      if (key.isRdp) opening?.onCertificate?.call(_find(id));
      accepted = await decision.future.timeout(
        const Duration(minutes: 2),
        onTimeout: () => false,
      );
    } finally {
      if (key.isRdp) opening?.onCertificate?.call(null);
      if (identical(_runtimes[id]?.hostKeyDecision, decision)) {
        _runtimes[id]?.hostKeyDecision = null;
      }
    }
    if (cancelled()) return false;
    if (review.hasChanged && !key.isRdp) {
      throw HostKeyChangedException(review, '主机指纹已变更，已拒绝连接；请通过可信渠道核验服务器密钥');
    }
    if (!accepted) {
      if (key.isRdp) opening?.certificateDenied = true;
      return false;
    }
    // Revalidate the originating tool request before persisting trust or
    // allowing authentication. A late click cannot re-open a cancelled call.
    if (opening != null && (!await opening.check() || cancelled())) {
      return false;
    }
    if (key.isRdp && (review.hasChanged || key.certificateError != null)) {
      // This exception only applies to the current TLS connection.
      _update(id, (s) => s.copyWith(phase: SessionPhase.authenticating));
      return true;
    }
    // 原子保存：并发首次连接不能覆盖另一条已确认的指纹。
    if (!await repository.trustIfAbsent(key)) {
      if (key.isRdp) {
        return _verifyHostKey(
          id,
          key,
          connectionCancelled: connectionCancelled,
        );
      }
      throw HostKeyChangedException(
        HostKeyReview(
          presented: key,
          trusted: await repository.find(
            key.hostname,
            key.port,
            protocol: key.protocol,
          ),
        ),
        '可信主机指纹已发生变化，已拒绝连接',
      );
    }
    if (cancelled()) return false;
    _update(id, (s) => s.copyWith(phase: SessionPhase.authenticating));
    return true;
  }

  /// RDP 可确认本次证书例外；SSH 已变更密钥始终拒绝。
  void confirmHostKey(
    String id, {
    required bool trust,
    HostKeyReview? expected,
  }) {
    final decision = _runtimes[id]?.hostKeyDecision;
    final review = _find(id)?.hostKeyReview;
    if (decision == null || decision.isCompleted || review == null) return;
    if (expected != null && !identical(expected, review)) return;
    decision.complete(trust && (review.presented.isRdp || !review.hasChanged));
  }

  /// SSH 输出结束后，按设置关闭窗格或保留历史供查看和重连。
  void _onShellEnded(String id) {
    final session = _find(id);
    if (_disposed || session == null || session.phase != SessionPhase.ready) {
      return;
    }
    if (session.kind == SessionKind.containerTerminal ||
        _shouldCloseTerminalOnDisconnect?.call() == true) {
      unawaited(close(id));
      return;
    }
    final terminal = session.terminal;
    terminal?.onOutput = null;
    terminal?.onResize = null;
    _releaseEndedShell(session, keepTerminal: true);
    _update(
      id,
      (s) => Session(
        id: s.id,
        host: s.host,
        kind: s.kind,
        loginUsername: s.loginUsername,
        terminal: terminal,
        phase: SessionPhase.closed,
      ),
    );
  }

  void _onTerminalFailed(
    String id,
    Terminal terminal,
    Object error,
    String fallback,
  ) {
    final session = _find(id);
    if (_disposed ||
        session == null ||
        session.phase == SessionPhase.failed ||
        !identical(session.terminal, terminal)) {
      return;
    }
    _update(
      id,
      (current) => current.copyWith(
        phase: SessionPhase.failed,
        error: _displayFailure(error, fallback),
      ),
    );
    _releaseEndedShell(session);
  }

  void _releaseEndedShell(Session session, {bool keepTerminal = false}) {
    final id = session.id;
    final cleanup = _releaseResources(
      session,
      keepTerminal: keepTerminal,
    ).catchError((Object _) {});
    _runtimes[id]?.shellCleanup = cleanup;
    unawaited(
      cleanup.whenComplete(() {
        if (identical(_runtimes[id]?.shellCleanup, cleanup)) {
          _runtimes[id]?.shellCleanup = null;
        }
      }),
    );
  }

  Future<void> desktopFailed(
    String id,
    String message, {
    RdpEngineSession? source,
  }) async {
    final session = _find(id);
    if (session == null ||
        session.kind != SessionKind.remoteDesktop ||
        session.phase != SessionPhase.ready ||
        (source != null && !identical(session.desktopSession, source))) {
      return;
    }
    _update(
      id,
      (s) => Session(
        id: s.id,
        host: s.host,
        kind: s.kind,
        phase: SessionPhase.failed,
        error: message,
        loginUsername: s.loginUsername,
      ),
    );
    await _releaseResources(session);
  }

  void activate(String id) {
    if (_find(id) == null) return;
    _tabState.activate(id);
    _selectSession(id);
  }

  void activateTab(String id) {
    final tab = tabById(id);
    if (tab != null) activate(tab.selectedSessionId);
  }

  /// 把现有窗格移到原标签右侧的独立标签，沿用会话和运行时连接。
  void movePaneToNewTab(String id) {
    final session = _find(id);
    if (_disposed ||
        session == null ||
        !session.kind.isInteractiveTerminal ||
        _runtimes[id]?.tabCloseRequest != null) {
      return;
    }
    final currentTabs = tabs;
    final index = currentTabs.indexWhere((tab) => tab.sessionIds.contains(id));
    if (index < 0) return;
    final source = currentTabs[index];
    if (source.layout is! SessionSplit) return;
    stopInputSync(source.id);
    final newId = _tabState.detach(source, id);
    reorder(
      currentTabs.map((tab) => tab.id).toList()..insert(index + 1, newId),
    );
    _selectSession(id);
    unawaited(_closeUnusedMonitoring(source.id, session.host.id));
  }

  /// 按标签 ID 调整顺序，保留最新会话快照和当前激活项。
  /// 拖动期间关闭的标签不再插回，新增的标签保留在末尾。
  void reorder(Iterable<String> ids) {
    final remaining = {for (final session in sessions) session.id: session};
    final reordered = <Session>[];
    final currentTabs = _tabState.index.byTab;
    for (final id in ids) {
      for (final sessionId in currentTabs[id]?.sessionIds ?? [id]) {
        final session = remaining.remove(sessionId);
        if (session != null) reordered.add(session);
      }
    }
    reordered.addAll(remaining.values);
    // assignAll 会先通知空列表，导致监听者误判所有终端都已关闭。
    sessions(reordered);
  }

  /// 该主机的首个同类型会话（按标签顺序），无则返回 null。
  Session? findByHost(
    String hostId, {
    SessionKind kind = SessionKind.terminal,
    bool? moshEnabled,
  }) {
    for (final s in sessions) {
      if (!s.isFileWorkspace &&
          s.host.id == hostId &&
          s.kind == kind &&
          (moshEnabled == null || s.host.moshEnabled == moshEnabled)) {
        return s;
      }
    }
    return null;
  }

  /// 若该主机已有会话标签则激活之并返回 true；无则返回 false。
  ///
  /// 配合「默认每台主机一个标签」的策略：双击主机走此方法，
  /// 强制新开会话（右键「新建会话」）直接调用 [open]。
  bool focusExisting(
    String hostId, {
    SessionKind kind = SessionKind.terminal,
    bool? moshEnabled,
  }) {
    final session = findByHost(hostId, kind: kind, moshEnabled: moshEnabled);
    if (session == null) return false;
    activateTab(tabForSession(session.id)!.id);
    return true;
  }

  /// 用户关闭标签前确认运行中的转发和代理；批量操作取消时保留所有标签。
  Future<void> requestTabClose(
    Iterable<String> sessionIds, {
    required Future<bool> Function(List<Session> running) confirm,
    String? keepSessionId,
  }) {
    final pending = <Future<void>>{};
    final ids = <String>{};
    Iterable<String> panes(String id) =>
        (tabById(id) ?? tabForSession(id))?.sessionIds ?? [id];
    final kept = keepSessionId == null
        ? <String>{}
        : panes(keepSessionId).toSet();
    final expandedIds = sessionIds.expand(panes).toSet();
    for (final id in expandedIds) {
      if (kept.contains(id)) continue;
      final existing = _runtimes[id]?.tabCloseRequest;
      if (existing != null) {
        pending.add(existing);
      } else {
        ids.add(id);
      }
    }
    if (ids.isNotEmpty) {
      // 确认框逐个展示；连接清理只阻止同一标签的重复请求。
      final previousConfirmation = _tabCloseConfirmation;
      final confirmationDone = Completer<void>();
      _tabCloseConfirmation = confirmationDone.future;
      late final Future<void> request;
      request =
          (() async {
            try {
              if (previousConfirmation != null) await previousConfirmation;
              if (keepSessionId != null &&
                  !sessions.any((s) => kept.contains(s.id))) {
                return;
              }
              final running = sessions
                  .where(
                    (s) => ids.contains(s.id) && _needsTabCloseConfirmation(s),
                  )
                  .toList(growable: false);
              if (running.isNotEmpty && !await confirm(running)) return;
              if (keepSessionId != null) {
                final keptTab =
                    tabById(keepSessionId) ?? tabForSession(keepSessionId);
                if (keptTab == null) return;
                activate(keptTab.selectedSessionId);
              }
            } finally {
              confirmationDone.complete();
              if (identical(_tabCloseConfirmation, confirmationDone.future)) {
                _tabCloseConfirmation = null;
              }
            }
            await _closeSessions(ids);
          })().whenComplete(() {
            for (final id in ids) {
              if (identical(_runtimes[id]?.tabCloseRequest, request)) {
                _runtimes[id]?.tabCloseRequest = null;
                _forgetClosedRuntime(id);
              }
            }
          });
      for (final id in ids) {
        _runtimes[id]?.tabCloseRequest = request;
      }
      pending.add(request);
    }
    if (pending.length == 1) return pending.single;
    return Future.wait(pending).then((_) {});
  }

  bool _needsTabCloseConfirmation(Session session) =>
      session.kind == SessionKind.dynamicProxy &&
      (_hasRunningProxy(session) ||
          _runtimes[session.id]?.opening != null ||
          _runtimes[session.id]?.proxyCleanup != null);

  Future<void> close(String id) => _closeSessions([id]);

  Future<void> _closeSessions(Iterable<String> ids) {
    final closing = <Session>[];
    final immediate = <String, String>{};
    final waits = <Future<void>>[];
    for (final id in ids) {
      final session = _find(id);
      if (session == null) continue;
      if (_pendingCloses[id] case final pending?) {
        waits.add(pending.result.future);
        continue;
      }
      final hasProxy = _runtimes[id]?.hasNetworkProxy == true;
      final step = switch (session.kind) {
        SessionKind.dynamicProxy =>
          hasProxy
              ? SessionCloseStep.systemProxy
              : SessionCloseStep.dynamicProxy,
        SessionKind.portForward => SessionCloseStep.portForward,
        SessionKind.fileTransfer => SessionCloseStep.fileTransfer,
        _ => SessionCloseStep.connection,
      };
      final result = Completer<void>();
      _pendingCloses[id] = (step: step, result: result);
      waits.add(result.future);
      closing.add(session);
      if (session.kind != SessionKind.dynamicProxy ||
          (!session.host.proxyConfig.autoSystemProxy && !hasProxy)) {
        immediate[id] = tabForSession(id)!.id;
      }
    }

    // 先登记所有清理任务，列表监听者在收到关闭通知时即可等待它们退出。
    if (immediate.isNotEmpty) _removeSessions(immediate);
    for (final session in closing) {
      final id = session.id;
      _pendingCloses[id]!.result.complete(
        _close(session, immediate[id]).whenComplete(() {
          _pendingCloses.remove(id);
        }),
      );
    }
    if (waits.length == 1) return waits.single;
    return Future.wait(waits).then((_) {});
  }

  void _markCloseStep(String id, SessionCloseStep step) {
    if (_pendingCloses[id] case final pending?) {
      _pendingCloses[id] = (step: step, result: pending.result);
    }
  }

  void _removeSessions(Map<String, String> tabIds) {
    final previous = tabs;
    final active = activeSessionId.value;
    final activeTab = tabIds[active];
    final sync = _inputSync.value;
    if (sync != null && sync.targets.keys.any(tabIds.containsKey)) {
      _inputSync.value = null;
    }
    _tabState.remove(tabIds);
    // RxList.removeAt 逐项移动时会发布重复 ID 和过期下标。仅发布最终列表。
    sessions.removeWhere((session) => tabIds.containsKey(session.id));
    // onClose 已解绑列表监听，随后完成的关闭仍需更新剩余窗格和会话下标。
    if (_disposed) _tabState.indexSessions(sessions());
    if (activeTab != null && activeSessionId.value == active) {
      // 优先保留同标签的窗格，随后选右侧第一个剩余标签，最右侧则向左回退。
      final next = previous
          .skipWhile((tab) => tab.id != activeTab)
          .map((tab) => tabById(tab.id))
          .nonNulls
          .firstOrNull;
      _selectSession(
        (next ?? tabs.lastOrNull)?.selectedSessionId,
        fromClose: true,
      );
    }
  }

  Future<void> _close(Session session, String? tabId) async {
    final id = session.id;
    if (tabId == null) {
      // 系统代理恢复失败时必须保留标签和监听器，成功后重新获取最新快照。
      await stopProxy(id);
      final current = _find(id);
      if (current == null ||
          _runtimes[id]?.proxyHandle != null ||
          _runtimes[id]?.hasNetworkProxy == true) {
        return;
      }
      session = current;
      tabId = tabForSession(id)!.id;
      _removeSessions({id: tabId});
    }
    _runtimes[id]?.cancelPending();
    if (session.kind.isToolPage ||
        session.kind == SessionKind.publicKeyDeploy) {
      _forgetClosedRuntime(id);
      return;
    }
    final statusClose = _closeUnusedMonitoring(tabId, session.host.id);

    try {
      if (session.kind == SessionKind.dynamicProxy) {
        await _cleanupProxy(session);
      } else if (session.kind != SessionKind.portForward) {
        await _releaseResources(session);
        // 标签已关闭，其传输记录不会再显示；连接失败重连时保留，因此只在这里清理。
        _transfers?.clearFinished(sessionId: id);
      }
    } finally {
      if (statusClose != null) {
        _markCloseStep(id, SessionCloseStep.connection);
        await statusClose;
      }
      _forgetClosedRuntime(id);
    }
  }

  Future<void>? _closeUnusedMonitoring(String tabId, String hostId) {
    if (_serverStatusConnections.isEmpty) return null;
    final stillMonitored = tabById(tabId)?.sessionIds
        .any((id) => _find(id)?.host.id == hostId);
    return stillMonitored == true
        ? null
        : _serverStatusConnections.remove((tabId, hostId))?.close();
  }

  void _forgetClosedRuntime(String id) {
    final runtime = _runtimes[id];
    if (_find(id) == null &&
        runtime?.tabCloseRequest == null &&
        runtime?.hasNetworkProxy != true) {
      _runtimes.remove(id);
    }
  }

  Future<void> _releaseResources(
    Session session, {
    bool keepTerminal = false,
  }) async {
    if (session.kind.isToolPage ||
        session.kind == SessionKind.publicKeyDeploy) {
      return;
    }
    if (session.kind == SessionKind.containerLogs) {
      final runtime = _runtimes[session.id];
      try {
        await runtime?.opening;
      } on Object {
        // Failed openings close their own SSH connections.
      }
      final connection = runtime?.dockerLogs;
      runtime?.dockerLogs = null;
      await connection?.close();
      return;
    }
    final terminal = session.terminal;
    if (!keepTerminal) terminal?.dispose();
    if (isRecording(session.id)) {
      try {
        await stopRecording(session.id);
      } on Object {
        // A failed disk write must never prevent session cleanup.
      }
    }
    final shellCleanup = _runtimes[session.id]?.shellCleanup;
    if (shellCleanup != null) {
      await shellCleanup;
      return;
    }
    if (session.usesStandaloneTerminal) {
      final runtime = _runtimes[session.id];
      await runtime?.opening;
      final process = runtime?.localTerminal;
      runtime?.localTerminal = null;
      final outputCancellation = runtime?.cancelOutputSubscription();
      await Future.wait([?outputCancellation, _closeLocalTerminal(process)]);
      return;
    }
    if (session.kind == SessionKind.dynamicProxy) {
      await _releaseProxyResources(session.id);
    }
    // 先停止传输并释放文件句柄，再断开连接；保留目标端已写入文件。
    if (_transfers case final transfers?) {
      _markCloseStep(session.id, SessionCloseStep.fileTransfer);
      await transfers.cancelSession(session.id);
    }
    _markCloseStep(session.id, SessionCloseStep.connection);
    // 原生输出或 async* 转发流可能需要断开连接后才结束；先发起取消，
    // 同时断开连接，再一起等待，避免取消与断开互相等待。
    final outputCancellation = _runtimes[session.id]
        ?.cancelOutputSubscription();
    await Future.wait([
      ?outputCancellation,
      for (final peer
          in _runtimes[session.id]?.filePeers.values ??
              const <FileTransferPeer>[])
        peer.close(),
      () async {
        try {
          if (session.engineSession case final engine?) await engine.close();
          if (session.desktopSession case final desktop?) await desktop.close();
        } on Object catch (_) {
          // 引擎侧可能已自行断开（shell 退出/网络中断），重复关闭报错可忽略。
        }
      }(),
    ]);
  }

  Future<void> _releaseProxyResources(String id) async {
    // Restore first: a failed restore must not leave the system pointing at a dead listener.
    if (_runtimes[id]?.tunLease case final lease?) {
      _markCloseStep(id, SessionCloseStep.systemProxy);
      await lease.restore();
      _runtimes[id]?.tunLease = null;
      if (_tunOwner.value == id) _tunOwner.value = null;
    }
    if (_runtimes[id]?.systemProxyLease case final lease?) {
      _markCloseStep(id, SessionCloseStep.systemProxy);
      await lease.restore();
    }
    _runtimes[id]?.systemProxyLease = null;
    _runtimes[id]?.proxyRestoreFailed = false;
    _markCloseStep(id, SessionCloseStep.dynamicProxy);
    final proxy = _runtimes[id]?.proxyHandle;
    if (proxy != null) {
      // 先解除句柄绑定再关闭监听，避免 proxy.close() 内部提前触发 proxy.done 时被误判为意外断开并覆盖真实错误。
      _runtimes[id]?.proxyHandle = null;
      try {
        await proxy.close();
      } on Object {
        // An unexpectedly terminated listener can already be closed.
      }
    }
  }

  Future<void> closeActive() async {
    final id = activeSessionId.value;
    if (id == null) return;
    await _closeSessions(tabForSession(id)?.sessionIds ?? [id]);
  }

  /// 保留并激活指定标签，关闭操作发生时的其他标签。
  Future<void> closeOthers(String id) async {
    final tab = tabById(id) ?? tabForSession(id);
    if (tab == null) return;
    activate(tab.selectedSessionId);
    final kept = tab.sessionIds.toSet();
    await _closeSessions(
      sessions.map((s) => s.id).where((id) => !kept.contains(id)),
    );
  }

  /// 按快照关闭所有标签，沿用单个会话的取消和资源释放流程。
  Future<void> closeAll() async {
    await Future.wait([
      _closeSessions(sessions.map((session) => session.id)),
      if (_backgroundSsh.isNotEmpty) closeBackgroundSsh(),
    ]);
    if (_runtimes.values.any((runtime) => runtime.hasNetworkProxy)) {
      throw SystemProxyException(systemProxyRestoreError ?? '恢复系统代理失败，请重试停止代理');
    }
  }

  /// 退出时也等待已移除页签的清理，包括取消上一次退出后仍在进行的任务。
  Future<void> closeForExit() async {
    await Future.wait([
      for (final pending in _pendingCloses.values) pending.result.future,
      closeAll(),
    ]);
  }

  @override
  void onClose() {
    _disposed = true;
    unawaited(closeBackgroundSsh());
    unawaited(_sessionsChanged.cancel());
    _previousSessions = const [];
    unawaited(_activeChanged.cancel());
    unawaited(_desktopConnected.close());
    unawaited(_workspaceRequests.close());
    for (final connection in _serverStatusConnections.values) {
      unawaited(connection.close());
    }
    _serverStatusConnections.clear();
    for (final runtime in _runtimes.values) {
      runtime.cancelPending();
    }
    for (final session in sessions.toList()) {
      unawaited(
        _releaseResources(session).catchError((Object _) {}).whenComplete(() {
          _runtimes.remove(session.id);
        }),
      );
      if (session.phase == SessionPhase.credentialsPending) {
        _update(session.id, (s) => s.copyWith(phase: SessionPhase.closed));
      }
    }
    super.onClose();
  }

  static String _displayFailure(Object error, String fallback) =>
      switch (error) {
        SshEngineException(:final message) => message,
        SystemProxyException(:final message) => message,
        _ => fallback,
      };

  Session? _find(String id) {
    // 即使当前 ID 不存在，Obx 也要订阅后续新增或替换的快照。
    final snapshot = sessions();
    final index = _tabState.indexOf(id);
    return index == null ? null : snapshot[index];
  }

  void _update(String id, Session Function(Session) transform) {
    final index = _tabState.indexOf(id);
    if (index == null) return;
    final current = sessions[index];
    final next = transform(current);
    // 内容不变时不写回：RxList 的下标赋值总会通知全部监听者，
    // 端口转发错误等高频事件会让所有标签与工作区跟着重建。
    if (_sameSnapshot(current, next)) return;
    final syncedTerminal = _inputSync.value?.targets[id];
    if (syncedTerminal != null &&
        ((!_canSendCommand(next) && !_canUseLocalInput(next)) ||
            !identical(syncedTerminal, next.terminal))) {
      _inputSync.value = null;
    }
    sessions[index] = next;
  }

  /// [Session.==] 不比较引擎句柄与终端，这里额外按实例比较它们。
  static bool _sameSnapshot(Session a, Session b) =>
      identical(a, b) ||
      (a == b &&
          identical(a.engineSession, b.engineSession) &&
          identical(a.proxySession, b.proxySession) &&
          identical(a.desktopSession, b.desktopSession) &&
          identical(a.terminal, b.terminal));
}
