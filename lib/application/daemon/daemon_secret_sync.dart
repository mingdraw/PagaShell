import 'dart:async';

import '../../domain/daemon/daemon_client.dart';
import '../../domain/entities/host.dart';
import '../../domain/entities/identity.dart';
import '../../domain/projects/code_node.dart';
import '../../domain/repositories/host_repository.dart';
import '../../domain/repositories/identity_repository.dart';
import '../../domain/vault/secret_store.dart';
import '../../src/serial_queue.dart';

/// 保险库适配层只跟踪本地服务需要的引用。密文不驻留在 Flutter 缓存中。
class DaemonSecretSync({
  required final DaemonClient _daemon,
  required final HostRepository _hostRepository,
  required final HostRepository _gatewayRepository,
  required final IdentityRepository _identityRepository,
  required final SecretStore _secretStore,
  final CodeNodeRepository? _nodeRepository,
}) {
  final _watched = <String>{};
  final _configuredNodes = <String, CodeNode>{};
  bool get hasWatchedSecrets => _watched.isNotEmpty;
  final _changed = <String>{};
  final _retryRefs = <String>{};
  Timer? _retryTimer;
  int _retryMs = 200;
  bool _queued = false;
  bool _closed = false;
  final _writes = SerialQueue();

  late final SecretStore observedStore = switch (_secretStore) {
    final BatchSecretStore store => _ObservedBatchStore(store, _onChanged),
    final store => _ObservedStore(store, _onChanged),
  };

  void dispose() {
    _closed = true;
    _watched.clear();
    _configuredNodes.clear();
    _changed.clear();
    _retryTimer?.cancel();
    _retryRefs.clear();
  }

  Future<void> _enqueue(Future<void> Function() task) => _writes.run(() async {
    if (!_closed) await task();
  });

  void _onChanged(Iterable<String> refs) {
    if (_closed) return;
    _changed.addAll(refs.where(_watched.contains));
    if (_queued || _changed.isEmpty) return;
    _queued = true;
    unawaited(
      _enqueue(() async {
        _queued = false;
        final pending = _changed.intersection(_watched);
        _changed.clear();
        await _push(pending);
      }),
    );
  }

  /// 从本次完整快照已有的记录构建引用集合，避免为每台主机重新查询数据库。
  Future<void> syncConfigured({
    required List<Host> hosts,
    required List<Host> gateways,
    required List<Identity> identities,
    required Set<String> hostIds,
    required Iterable<String> gatewayIds,
    Iterable<CodeNode> codeNodes = const [],
  }) => _enqueue(() async {
    _configuredNodes
      ..clear()
      ..addEntries(codeNodes.map((node) => MapEntry(node.id, node)));
    final refs = {for (final node in _configuredNodes.values) node.secretRef};
    if (hostIds.isNotEmpty ||
        gatewayIds.isNotEmpty ||
        _configuredNodes.isNotEmpty) {
      final identityById = {
        for (final identity in identities) identity.id: identity,
      };
      final gatewayById = {for (final gw in gateways) gw.id: gw};
      final visited = <String>{};
      void collect(Host host) {
        final ref = _secretRef(host, identityById[host.identityId]);
        if (ref != null && ref.isNotEmpty) refs.add(ref);
      }

      void collectGateways(String? id) {
        while (id != null && id.isNotEmpty && visited.add(id)) {
          final gateway = gatewayById[id];
          if (gateway == null) break;
          collect(gateway);
          id = gateway.gatewayId;
        }
      }

      for (final host in hosts) {
        if (hostIds.contains(host.id)) {
          collect(host);
          collectGateways(host.gatewayId);
        }
      }
      for (final id in gatewayIds) {
        collectGateways(id);
      }
      for (final node in _configuredNodes.values) {
        collectGateways(node.gatewayId);
      }
    }
    final removed = _watched.difference(refs);
    _watched
      ..clear()
      ..addAll(refs);
    await _push(refs, removed: removed);
  });

  Future<void> syncHostSecrets(String hostId) => _enqueue(() async {
    final host = await _hostRepository.getById(hostId);
    if (host != null) await _syncEndpoint(host, host.gatewayId);
  });

  Future<void> syncGatewaySecrets(String gatewayId) =>
      _enqueue(() => _syncEndpoint(null, gatewayId));

  Future<void> syncCodeNodeSecrets(String nodeId) => _enqueue(() async {
    final repository = _nodeRepository;
    final node = repository == null
        ? _configuredNodes[nodeId]
        : (await repository.read()).where((n) => n.id == nodeId).firstOrNull;
    if (node == null) {
      final ref = codeNodeTokenSecretRef(nodeId);
      if (_watched.remove(ref)) await _push({}, removed: {ref});
      return;
    }
    await _syncEndpoint(null, node.gatewayId, node: node);
  });

  Future<void> _syncEndpoint(
    Host? host,
    String? gatewayId, {
    CodeNode? node,
  }) async {
    final refs = <String>{if (node != null) node.secretRef};
    final visited = <String>{};
    Future<void> collect(Host endpoint) async {
      final id = endpoint.identityId;
      final ref = _secretRef(
        endpoint,
        id == null ? null : await _identityRepository.getById(id),
      );
      if (ref != null && ref.isNotEmpty) refs.add(ref);
    }

    if (host != null) await collect(host);
    while (gatewayId != null &&
        gatewayId.isNotEmpty &&
        visited.add(gatewayId)) {
      final gateway = await _gatewayRepository.getById(gatewayId);
      if (gateway == null) break;
      await collect(gateway);
      gatewayId = gateway.gatewayId;
    }
    _watched.addAll(refs);
    await _push(refs);
  }

  static String? _secretRef(Host host, Identity? identity) {
    if (host.gatewayType == GatewayType.page) {
      return hostPasswordSecretRef(host.id);
    }
    if (host.identityId != null) return identity?.secretRef;
    if (host.sshAuth == SshServiceAuth.privateKey) {
      return servicePrivateKeySecretRef(host.id);
    }
    return host.sshAuth == null ? hostPasswordSecretRef(host.id) : null;
  }

  void _scheduleRetry() {
    if (_closed || _retryRefs.isEmpty || _retryTimer != null) return;
    _retryTimer = Timer(Duration(milliseconds: _retryMs), () {
      _retryTimer = null;
      unawaited(
        _enqueue(() async {
          // 只保存失败的引用。重试时重新检查绑定和保险库，避免重放旧令牌。
          final pending = _retryRefs.toSet();
          await _push(
            pending.intersection(_watched),
            removed: pending.difference(_watched),
          );
        }),
      );
    });
    if (_retryMs < 5000) _retryMs *= 2;
  }

  Future<void> _push(Set<String> refs, {Set<String> removed = const {}}) async {
    if (_closed) return;
    final updates = <String, String?>{for (final ref in removed) ref: null};
    if (_secretStore case final BatchSecretStore vault when refs.isNotEmpty) {
      try {
        final values = await vault.readMany(refs);
        for (final ref in refs) {
          if (values.containsKey(ref)) updates[ref] = values[ref];
        }
      } on Object {
        // 整个保险库被锁定时保留已有值，避免为每个引用重复打开保险库。
      }
    } else {
      for (final ref in refs) {
        try {
          updates[ref] = await _secretStore.read(ref);
        } on Object {
          // 读取失败与明确删除要分开处理。
        }
      }
    }
    if (_closed) return;
    if (updates.isEmpty) {
      _scheduleRetry();
      return;
    }
    try {
      await _daemon.request('sync.secrets', {'entries': updates});
      _retryRefs.removeAll(updates.keys);
      if (_retryRefs.isEmpty) {
        _retryTimer?.cancel();
        _retryTimer = null;
        _retryMs = 200;
      }
    } on Object {
      if (!_closed) _retryRefs.addAll(updates.keys);
    }
    _scheduleRetry();
  }
}

class _ObservedStore(
  final SecretStore _store,
  final void Function(Iterable<String>) _notify,
) implements SecretStore {
  @override
  Future<String?> read(String ref) => _store.read(ref);

  @override
  Future<void> put(String ref, String secret) async {
    await _store.put(ref, secret);
    _notify([ref]);
  }

  @override
  Future<void> delete(String ref) async {
    await _store.delete(ref);
    _notify([ref]);
  }
}

class _ObservedBatchStore extends _ObservedStore implements BatchSecretStore {
  _ObservedBatchStore(this._batch, void Function(Iterable<String>) notify)
    : super(_batch, notify);
  final BatchSecretStore _batch;

  @override
  Future<Map<String, String?>> readMany(Iterable<String> refs) =>
      _batch.readMany(refs);

  @override
  Future<Map<String, String?>> replaceMany(Map<String, String?> changes) async {
    final previous = await _batch.replaceMany(changes);
    _notify(changes.keys);
    return previous;
  }
}
