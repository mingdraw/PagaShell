import 'dart:async';

import '../../domain/ssh/docker_manager.dart';
import '../../domain/ssh/firewall.dart';
import '../../domain/ssh/network_ports.dart';
import '../../domain/ssh/process_manager.dart';
import '../../domain/ssh/server_status.dart';
import '../../domain/ssh/ssh_engine.dart';

/// 页签独占的采集连接：首次采样时连接，不启动交互 shell，失败后重新连接。
class ServerStatusConnection
    implements
        ServerStatusSource,
        ProcessManagerSource,
        NetworkPortsSource,
        FirewallSource,
        DockerManagerSource,
        DockerLogsSource,
        DockerContainerActions,
        DockerImageActions,
        DockerComposeActions {
  ServerStatusConnection({
    required Future<SshEngineSession> Function(Future<void> cancelled)
    this._connect,
    this.dockerTimeout = dockerQueryTimeout,
    this.networkPortsTimeout = networkPortsQueryTimeout,
    this.firewallTimeout = firewallQueryTimeout,
    this.firewallMutateTimeoutDuration = firewallMutateTimeout,
  });

  Future<SshEngineSession> Function(Future<void> cancelled)? _connect;
  final Duration dockerTimeout;
  final Duration networkPortsTimeout;
  final Duration firewallTimeout;
  final Duration firewallMutateTimeoutDuration;
  // 在途 Future 成功后原位替换为句柄，关闭时不会等待未完成的握手。
  FutureOr<SshEngineSession>? _connection;
  Completer<void>? _cancellation;
  Future<void>? _closing;
  bool get _closed => _connect == null;
  int _generation = 0;
  final _logConnections = <_DockerLogConnection>{};

  FutureOr<SshEngineSession> _getSession() {
    if (_closed) throw const SshEngineException('连接已取消');
    final existing = _connection;
    if (existing != null) return existing;
    final cancel = _cancellation = Completer<void>();
    final pending = _open(cancel);
    if (!cancel.isCompleted) _connection = pending;
    return pending;
  }

  Future<SshEngineSession> _open(Completer<void> cancel) async {
    try {
      final session = await _connect!(cancel.future);
      if (cancel.isCompleted) {
        await _close(session.close);
        throw const SshEngineException('连接已取消');
      }
      _connection = session;
      return session;
    } finally {
      if (!cancel.isCompleted) {
        cancel.complete();
        _cancellation = null;
        if (_connection is! SshEngineSession) _connection = null;
      }
    }
  }

  @override
  Future<ServerStatusSample> readServerStatus({ServerStatusSample? previous}) =>
      _sample<ServerStatusSource, ServerStatusSample>(
        '此连接不支持服务状态采集',
        (source) => source.readServerStatus(previous: previous),
      );

  @override
  Future<ProcessSnapshot> readProcesses({ProcessSnapshot? previous}) =>
      _sample<ProcessManagerSource, ProcessSnapshot>(
        '此连接不支持进程管理',
        (source) => source.readProcesses(previous: previous),
      );

  Future<T> _sample<S, T>(
    String unsupported,
    Future<T> Function(S) read, {
    bool reconnectOnFailure = true,
  }) async {
    final session = await _getSession();
    if (_closed) throw const SshEngineException('连接已取消');
    try {
      if (session is! S) throw SshEngineException(unsupported);
      return await read(session as S);
    } on Object {
      if (reconnectOnFailure && identical(_connection, session)) {
        await _resetConnection(_generation);
      }
      rethrow;
    }
  }

  // 从建立连接到读取结束共用一个限时。过期请求只清理自己那一代连接，
  // 权限、服务和业务错误保留健康连接，清理本身不能延迟超时反馈。
  Future<T> _timedCall<S, T>(
    Future<T> Function(S) run, {
    required Duration timeout,
    required String timeoutMessage,
    required String closed,
    required String unsupported,
    required Set<String> connectionErrors,
  }) {
    final generation = _generation;
    void checkOpen() {
      if (_closed || generation != _generation) {
        throw SshEngineException(closed);
      }
    }

    Never timedOut() {
      unawaited(_resetConnection(generation));
      throw SshEngineException(timeoutMessage);
    }

    Future<T> request() async {
      try {
        final session = await _getSession();
        checkOpen();
        if (session is! S) throw SshEngineException(unsupported);
        final result = await run(session as S);
        checkOpen();
        return result;
      } on TimeoutException {
        timedOut();
      } on SshEngineException catch (e) {
        if (e.message == closed ||
            e.message == timeoutMessage ||
            connectionErrors.contains(e.message)) {
          unawaited(_resetConnection(generation));
        }
        rethrow;
      }
    }

    return request().timeout(timeout, onTimeout: timedOut);
  }

  @override
  Future<NetworkPortsSnapshot> readNetworkPorts() =>
      _timedCall<NetworkPortsSource, NetworkPortsSnapshot>(
        (source) => source.readNetworkPorts(),
        timeout: networkPortsTimeout,
        timeoutMessage: '网络端口查询超时，请重试',
        closed: '网络端口连接已关闭',
        unsupported: '此连接不支持网络端口查询',
        connectionErrors: const {'无法查询网络端口，请检查连接'},
      );

  Future<T> _firewallCall<T>(
    Future<T> Function(FirewallSource) run, {
    bool mutate = false,
  }) => _timedCall(
    run,
    timeout: mutate ? firewallMutateTimeoutDuration : firewallTimeout,
    timeoutMessage: mutate ? '防火墙操作超时，请刷新规则列表确认状态' : '防火墙查询超时，请重试',
    closed: '防火墙管理连接已关闭',
    unsupported: '此连接不支持防火墙管理',
    connectionErrors: const {
      '无法查询防火墙，请检查连接',
      '无法执行防火墙操作，请检查连接',
      '防火墙查询超时，请重试',
      '防火墙操作超时，请刷新规则列表确认状态',
    },
  );

  @override
  Future<FirewallSnapshot> readFirewall() =>
      _firewallCall((source) => source.readFirewall());

  @override
  Future<void> addFirewallRules(
    FirewallBackend backend,
    List<FirewallRuleInput> rules,
  ) => _firewallCall(
    (source) => source.addFirewallRules(backend, rules),
    mutate: true,
  );

  @override
  Future<void> deleteFirewallRule(FirewallRule rule) =>
      _firewallCall((source) => source.deleteFirewallRule(rule), mutate: true);

  @override
  Future<void> runFirewallServiceAction(
    FirewallBackend backend,
    FirewallServiceAction action,
  ) => _firewallCall(
    (source) => source.runFirewallServiceAction(backend, action),
    mutate: true,
  );

  // 目标退出或权限不足不重连，也不重发 TERM。
  @override
  Future<ProcessDetails> readProcessDetails(RemoteProcess process) =>
      _sample<ProcessManagerSource, ProcessDetails>(
        '此连接不支持进程管理',
        (source) => source.readProcessDetails(process),
        reconnectOnFailure: false,
      );

  @override
  Future<void> terminateProcess(RemoteProcess process) =>
      _sample<ProcessManagerSource, void>(
        '此连接不支持进程管理',
        (source) => source.terminateProcess(process),
        reconnectOnFailure: false,
      );

  Future<T> _dockerQuery<T>(Future<T> Function(DockerManagerSource) read) =>
      _timedCall(
        read,
        timeout: dockerTimeout,
        timeoutMessage: 'Docker 查询超时，请重试',
        closed: 'Docker 管理连接已关闭',
        unsupported: '此连接不支持 Docker 管理',
        connectionErrors: const {'无法查询 Docker，请检查连接'},
      );

  Future<void> _resetConnection(int generation) {
    if (generation != _generation) return Future<void>.value();
    _generation++;
    _cancellation?.complete();
    _cancellation = null;
    final previous = _connection;
    _connection = null;
    return _close(previous is SshEngineSession ? previous.close : null);
  }

  @override
  Future<List<DockerResource>> readDockerResources(DockerResourceKind kind) =>
      _dockerQuery((source) => source.readDockerResources(kind));

  @override
  Future<DockerDetails> readDockerDetails(DockerResource resource) =>
      _dockerQuery((source) => source.readDockerDetails(resource));

  @override
  Future<DockerLogSession> openDockerLogs(DockerResource container) async {
    final connect = _connect;
    if (connect == null) {
      throw const SshEngineException('Docker 管理连接已关闭');
    }
    // 查询超时会重置采集连接；流式日志拥有自己的 SSH 生命周期。
    final logs = _DockerLogConnection(_logConnections.remove);
    _logConnections.add(logs);
    try {
      await logs
          .open(connect, container)
          .timeout(
            dockerTimeout,
            onTimeout: () => throw const SshEngineException('容器日志连接超时，请重试'),
          );
      return logs;
    } on Object {
      unawaited(logs.close());
      rethrow;
    }
  }

  @override
  Future<DockerActionResult> runDockerContainerAction(
    DockerResource container,
    DockerContainerAction action, {
    String? targetImage,
    bool forcePull = false,
  }) => _dockerAction<DockerContainerActions>(
    '此连接不支持 Docker 容器操作',
    (source) => source.runDockerContainerAction(
      container,
      action,
      targetImage: targetImage,
      forcePull: forcePull,
    ),
  );

  @override
  Future<DockerActionResult> runDockerImageAction(
    DockerImageAction action, {
    DockerResource? image,
  }) => _dockerAction<DockerImageActions>(
    '此连接不支持 Docker 镜像操作',
    (source) => source.runDockerImageAction(action, image: image),
  );

  @override
  Future<DockerActionResult> runDockerComposeAction(
    DockerResource project,
    DockerComposeAction action,
  ) => _dockerAction<DockerComposeActions>(
    '此连接不支持 Docker 编排操作',
    (source) => source.runDockerComposeAction(project, action),
  );

  Future<DockerActionResult> _dockerAction<S>(
    String unsupported,
    Future<DockerActionResult> Function(S) run,
  ) async {
    final connect = _connect;
    if (connect == null) {
      throw const SshEngineException('Docker 管理连接已关闭');
    }
    final cancellation = Completer<void>();
    SshEngineSession? owned;
    try {
      final pending = connect(cancellation.future).then((session) async {
        if (cancellation.isCompleted || _closed) {
          await _close(session.close);
          throw const SshEngineException('连接已取消');
        }
        return session;
      });
      owned = await pending.timeout(
        dockerTimeout,
        onTimeout: () {
          cancellation.complete();
          throw const SshEngineException('Docker 操作连接超时，请重试');
        },
      );
      // 变更操作由 Rust 限时；面板/采集连接关闭不打断已提交的操作。
      if (owned is! S) throw SshEngineException(unsupported);
      return await run(owned as S);
    } finally {
      if (!cancellation.isCompleted) cancellation.complete();
      await _close(owned?.close);
    }
  }

  Future<void> close() {
    if (_closing case final closing?) return closing;
    _connect = null;
    return _closing = Future.wait<void>([
      _resetConnection(_generation),
      for (final logs in _logConnections.toList()) logs.close(),
    ]).then((_) {});
  }

  static Future<void> _close(Future<void> Function()? close) async {
    try {
      await close?.call();
    } on Object {
      // 采集连接可能已因远端断开而关闭。
    }
  }
}

class _DockerLogConnection(final void Function(_DockerLogConnection) _onClose)
    implements DockerLogSession {
  final _cancel = Completer<void>();
  SshEngineSession? _session;
  DockerLogSession? _logs;
  Future<void>? _closing;

  Future<void> open(
    Future<SshEngineSession> Function(Future<void>) connect,
    DockerResource container,
  ) async {
    final session = await connect(_cancel.future);
    if (_cancel.isCompleted) {
      await ServerStatusConnection._close(session.close);
      throw const SshEngineException('连接已取消');
    }
    _session = session;
    if (session is! DockerLogsSource) {
      throw const SshEngineException('此连接不支持查看容器日志');
    }
    final logs = await (session as DockerLogsSource).openDockerLogs(container);
    if (_cancel.isCompleted) {
      await ServerStatusConnection._close(logs.close);
      throw const SshEngineException('连接已取消');
    }
    _logs = logs;
  }

  @override
  Stream<String> get output => _logs?.output ?? const Stream.empty();

  @override
  Future<void> close() {
    if (_closing case final closing?) return closing;
    _cancel.complete();
    _onClose(this);
    final logs = _logs;
    final session = _session;
    _logs = null;
    _session = null;
    return _closing = () async {
      await ServerStatusConnection._close(logs?.close);
      await ServerStatusConnection._close(session?.close);
    }();
  }
}
