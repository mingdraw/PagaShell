part of 'session_controller.dart';

typedef FilePeerLogin = ({
  Host host,
  SshCredentials credentials,
  SshGateway? gateway,
});
typedef FilePeerReview = Future<bool> Function(HostKeyReview review);

bool _sameFileService(Host a, Host b) =>
    a.supportsSshChannels &&
    b.supportsSshChannels &&
    a.id == b.id &&
    a.hostname == b.hostname &&
    a.port == b.port &&
    a.username == b.username &&
    a.identityId == b.identityId &&
    a.gatewayId == b.gatewayId &&
    a.gatewayType == b.gatewayType &&
    a.sshAuth == b.sshAuth &&
    a.sshAgentFingerprint == b.sshAgentFingerprint;

extension FileTransferPeers on SessionController {
  /// 后台恢复不能把原任务重定向到刚编辑的主机或凭据。
  Future<void> checkFileTransferService(String sessionId, Host host) async {
    final services = _savedServices;
    if (services == null || isTemporarySession(sessionId)) return;
    final saved = await services.getById(host.id);
    if (saved == null || !_sameFileService(host, connectionHost(saved))) {
      throw const SshEngineException('服务配置已变更，请重新打开文件传输标签');
    }
  }

  bool hasFileTransferFor(String hostId) => sessions.any(
    (s) =>
        s.kind == SessionKind.fileTransfer &&
        s.phase.isAlive &&
        ((!s.isFileWorkspace && s.host.id == hostId) ||
            _runtimes[s.id]?.filePeers.containsKey(hostId) == true),
  );

  /// A live login proves the route of this saved service only. Never infer
  /// ownership from a matching address, account name or the opposite pane.
  String? _activeFileProfile(Host host) {
    if (host.gatewayId != null || host.gatewayType != GatewayType.ssh) {
      return null;
    }
    String? profile;
    for (final session in sessions) {
      if (session.kind != SessionKind.fileTransfer ||
          session.phase != SessionPhase.ready ||
          _pendingCloses.containsKey(session.id) ||
          isTemporarySession(session.id)) {
        continue;
      }
      final peer = _runtimes[session.id]?.filePeers[host.id];
      final String? owner;
      if (!session.isFileWorkspace && _sameFileService(session.host, host)) {
        owner = fileProfile(session.engineSession);
      } else if (peer != null &&
          !peer._closed &&
          session.connectedFilePeers.contains(host.id) &&
          _sameFileService(peer.host, host)) {
        owner = fileProfile(peer._session);
      } else {
        continue;
      }
      if (owner == null) continue;
      if (profile != null && owner != profile) {
        throw const SshEngineException('多个 VPN 同时匹配此服务，PagaLink 无法确定唯一链路');
      }
      profile = owner;
    }
    return profile;
  }

  /// 每次点击都创建一个新标签，两端独立连接，不提前访问任何服务。
  String openFileTransferWorkspace() {
    final id = 'ssn-${_nextId++}';
    _runtimes[id] = _SessionRuntime();
    sessions.add(
      Session(
        id: id,
        host: Host(id: 'transfer:$id', name: '文件传输', hostname: ''),
        kind: SessionKind.fileTransfer,
        phase: SessionPhase.ready,
        fileEndpoints: (left: null, right: null, local: false),
      ),
    );
    _selectSession(id);
    return id;
  }

  void setFileTransferEndpoints(String id, FileTransferEndpoints endpoints) {
    if (_disposed || _pendingCloses.containsKey(id)) return;
    _update(
      id,
      (session) => session.isFileWorkspace
          ? session.copyWith(fileEndpoints: endpoints)
          : session,
    );
  }

  /// 可切换的连接由文件标签持有。复用登录信息，不借用终端的连接句柄。
  Future<FileTransferPeer?> openFileTransferPeer(
    String ownerId,
    Host host, {
    required Future<FilePeerLogin?> Function() prepare,
    required FilePeerReview review,
  }) async {
    final owner = _find(ownerId);
    final runtime = _runtimes[ownerId];
    if (_disposed ||
        owner == null ||
        runtime == null ||
        owner.kind != SessionKind.fileTransfer ||
        (!owner.isFileWorkspace && owner.host.id == host.id) ||
        !host.supportsSshChannels ||
        host.gatewayType != GatewayType.ssh) {
      return null;
    }
    bool current() =>
        !_disposed &&
        _find(ownerId) != null &&
        _runtimes[ownerId] == runtime &&
        !_pendingCloses.containsKey(ownerId);
    if (!current()) return null;
    if (runtime.filePeers[host.id] case final existing?) {
      existing.checkService(host);
      await existing.connect(review);
      return current() ? existing : null;
    }

    FilePeerLogin? login;
    for (final session in sessions) {
      if (session.phase != SessionPhase.ready ||
          (session.kind != SessionKind.terminal &&
              session.kind != SessionKind.fileTransfer) ||
          session.dockerTarget != null ||
          isTemporarySession(session.id) ||
          !session.host.supportsSshChannels ||
          !_sameFileService(session.host, host)) {
        continue;
      }
      final other = _runtimes[session.id];
      if (other == null || other.credentials == null) continue;
      login = (
        host: host,
        credentials: other.credentials!,
        gateway: other.gateway,
      );
      break;
    }
    login ??= await prepare();
    if (login == null || !current()) return null;
    if (login.host.id != host.id ||
        login.host.hostname != host.hostname ||
        login.host.port != host.port ||
        login.host.gatewayId != host.gatewayId ||
        login.host.gatewayType != host.gatewayType ||
        !login.host.supportsSshChannels) {
      throw const SshEngineException('服务配置已变更，请重新打开文件传输标签');
    }
    final peer = runtime.filePeers.putIfAbsent(
      host.id,
      () => FileTransferPeer._(this, ownerId, login!),
    );
    try {
      await peer.connect(review);
      if (!current()) return null;
      return peer;
    } on Object {
      if (runtime.filePeers[host.id] == peer && peer._session == null) {
        runtime.filePeers.remove(host.id);
        await peer.close();
      }
      rethrow;
    }
  }
}

/// 凭据与网关仅保留在本次标签的内存中。重连始终回到原服务和原登录用户。
class FileTransferPeer {
  FileTransferPeer._(this._controller, this._ownerId, this._login);

  final SessionController _controller;
  final String _ownerId;
  final FilePeerLogin _login;
  final _route = FileSshRoute();
  Host get host => _login.host;
  SshEngineSession? _session;
  SshEngineSession get session => _session!;
  Future<SshEngineSession>? _connecting;
  Completer<void>? _cancel;
  bool _closed = false;

  void reportConnected(bool connected) {
    if (_closed ||
        _controller._disposed ||
        _controller._runtimes[_ownerId]?.filePeers[host.id] != this) {
      return;
    }
    _controller._update(_ownerId, (owner) {
      if (owner.connectedFilePeers.contains(host.id) == connected) return owner;
      final ids = {...owner.connectedFilePeers};
      if (connected) {
        ids.add(host.id);
      } else {
        ids.remove(host.id);
      }
      return owner.copyWith(connectedFilePeers: Set.unmodifiable(ids));
    });
  }

  void checkService(Host? saved) {
    if (saved == null || !_sameFileService(host, saved)) {
      throw const SshEngineException('服务配置已变更，请重新打开文件传输标签');
    }
  }

  Future<SshEngineSession> connect(
    FilePeerReview review, {
    bool reconnect = false,
  }) {
    if (_closed) throw const SshEngineException('文件传输标签已关闭');
    if (!reconnect && _session != null) return Future.value(session);
    return _connecting ??= _dial(
      review,
      reconnect,
    ).whenComplete(() => _connecting = null);
  }

  Future<SshEngineSession> _dial(FilePeerReview review, bool reconnect) async {
    final cancel = _cancel = Completer<void>();
    final transfers = _controller._transfers;
    bool cancelled() => _closed || cancel.isCompleted || _controller._disposed;
    Future<bool> verify(SshHostKey key) async {
      final repo = _controller._knownHosts;
      if (repo == null || key.isRdp || cancelled()) return false;
      final trusted = await repo.find(
        key.hostname,
        key.port,
        protocol: key.protocol,
      );
      if (cancelled()) return false;
      if (trusted != null && trusted.matches(key)) return true;
      final check = HostKeyReview(presented: key, trusted: trusted);
      final accepted = await Future.any([
        review(check),
        cancel.future.then((_) => false),
      ]);
      if (cancelled() || check.hasChanged || !accepted) return false;
      return await repo.trustIfAbsent(key) && !cancelled();
    }

    try {
      if (_controller._savedServices case final repository?) {
        checkService(await repository.getById(host.id));
      }
      if (reconnect) {
        await transfers?.interruptPeer(_ownerId, host.id);
        await _releaseSession();
      }
      if (cancelled()) throw const SshEngineException('文件传输标签已关闭');
      final connected = await _route.connect(
        _controller._engine,
        host,
        _login.credentials,
        activeProfile: _controller._activeFileProfile(host),
        gateway: _login.gateway,
        verifyHostKey: verify,
        cancelled: cancel.future,
      );
      _session = connected;
      if (cancelled()) {
        await _releaseSession();
        throw const SshEngineException('文件传输标签已关闭');
      }
      reportConnected(true);
      if (reconnect) transfers?.bindPeer(_ownerId, host.id, connected);
      return connected;
    } finally {
      cancelConnecting();
      _cancel = null;
    }
  }

  void cancelConnecting() {
    final cancel = _cancel;
    if (cancel != null && !cancel.isCompleted) cancel.complete();
  }

  Future<void> _releaseSession() async {
    final previous = _session;
    _session = null;
    reportConnected(false);
    try {
      await previous?.close();
    } on Object {
      // 远程连接可能已经断开。
    }
  }

  Future<void> close() async {
    _closed = true;
    cancelConnecting();
    try {
      await _connecting;
    } on Object {
      // 已取消的连接不影响其他服务的释放。
    }
    await _releaseSession();
  }
}
