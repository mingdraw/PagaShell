part of 'session_controller.dart';

/// A tools-only SSH transport. Never opens a PTY or joins the workspace tabs.
class _BackgroundSsh(final Object owner) {
  final cancelled = Completer<void>();
  Session? session;

  Future<void> close() async {
    if (!cancelled.isCompleted) cancelled.complete();
    try {
      await session?.engineSession?.close();
    } on Object {
      // The transport may already have disconnected.
    }
  }
}

class BackgroundHostKeyRejected implements Exception {}

extension BackgroundSsh on SessionController {
  Iterable<Session> backgroundSshSessions(Object owner) sync* {
    for (final entry in _backgroundSsh.values) {
      if (!identical(entry.owner, owner)) continue;
      if (entry.session case final session?) yield session;
    }
  }

  Future<Session> openBackgroundSsh(
    Object owner,
    Host host,
    SshCredentials credentials, {
    required SshGateway? gateway,
    required Duration timeout,
    bool Function()? cancelled,
  }) async {
    if (_disposed || !host.supportsSshChannels) {
      throw const SshEngineException(
        SshEngineException.connectionClosedMessage,
      );
    }
    final id = 'ssh-tool-${_nextId++}';
    final entry = _backgroundSsh[id] = _BackgroundSsh(owner);
    bool stopped() =>
        _disposed || entry.cancelled.isCompleted || cancelled?.call() == true;
    var rejected = false;
    Future<bool> verify(SshHostKey key) async {
      rejected = true;
      final trusted = await _verifyTrustedHostKey(key, stopped);
      rejected = !trusted;
      return trusted;
    }

    Future<Session> connect() async {
      final transport = await _engine.connect(
        host,
        credentials,
        gateway: gateway,
        verifyHostKey: verify,
        cancelled: entry.cancelled.future,
      );
      entry.session = Session(
        id: id,
        host: host,
        loginUsername: credentials.username ?? host.username,
        phase: SessionPhase.ready,
        engineSession: transport,
      );
      // Some engines can complete after timeout or cancellation.
      if (stopped() || rejected) {
        await entry.close();
        throw const SshEngineException(
          SshEngineException.connectionClosedMessage,
        );
      }
      return entry.session!;
    }

    try {
      return await Future.any([
        connect(),
        entry.cancelled.future.then<Session>(
          (_) => throw const SshEngineException(
            SshEngineException.connectionClosedMessage,
          ),
        ),
      ]).timeout(timeout);
    } on Object {
      _backgroundSsh.remove(id);
      if (!entry.cancelled.isCompleted) await entry.close();
      if (rejected) throw BackgroundHostKeyRejected();
      rethrow;
    }
  }

  Future<void> closeBackgroundSsh({Object? owner, Set<String>? keep}) async {
    final ids = [
      for (final MapEntry(:key, :value) in _backgroundSsh.entries)
        if ((owner == null || identical(value.owner, owner)) &&
            (keep == null || (value.session != null && !keep.contains(key))))
          key,
    ];
    await Future.wait([
      for (final id in ids) _backgroundSsh.remove(id)!.close(),
    ]);
  }
}
