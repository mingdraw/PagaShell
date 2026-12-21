import 'dart:async';

import '../../domain/daemon/daemon_client.dart';
import '../../domain/entities/host.dart';
import '../../domain/entities/identity.dart';
import '../../domain/repositories/host_repository.dart';
import '../../domain/repositories/identity_repository.dart';
import '../../domain/vault/secret_store.dart';

/// 保险库适配层只跟踪守护进程需要的引用。密文不驻留在 Flutter 缓存中。
class DaemonSecretSync {
  DaemonSecretSync({
    required this._daemon,
    required this._hostRepository,
    required this._gatewayRepository,
    required this._identityRepository,
    required this._secretStore,
  });

  static const mcpTokenSecretKey = '__daemon.mcp.ops.token';

  final DaemonClient _daemon;
  final HostRepository _hostRepository;
  final HostRepository _gatewayRepository;
  final IdentityRepository _identityRepository;
  final SecretStore _secretStore;
  final _watched = <String>{};
  final _changed = <String>{};
  String? _tokenRef;
  bool _queued = false;
  bool _closed = false;
  Future<void> _pending = Future<void>.value();

  late final SecretStore observedStore = switch (_secretStore) {
    final BatchSecretStore store => _ObservedBatchStore(store, _onChanged),
    final store => _ObservedStore(store, _onChanged),
  };

  void dispose() {
    _closed = true;
    _watched.clear();
    _changed.clear();
    _tokenRef = null;
  }

  Future<void> _enqueue(Future<void> Function() task) {
    final next = _pending.then((_) async {
      if (!_closed) await task();
    });
    _pending = next.catchError((Object _) {});
    return next;
  }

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
    required bool includeSshHosts,
    required String? tokenRef,
  }) => _enqueue(() async {
    final refs = <String>{};
    if (includeSshHosts || hostIds.isNotEmpty || gatewayIds.isNotEmpty) {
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
        if (hostIds.contains(host.id) ||
            (includeSshHosts && host.supportsSshChannels)) {
          collect(host);
          collectGateways(host.gatewayId);
        }
      }
      for (final id in gatewayIds) {
        collectGateways(id);
      }
    }
    final previousToken = _tokenRef;
    _tokenRef = tokenRef?.isNotEmpty == true ? tokenRef : null;
    if (_tokenRef case final ref?) refs.add(ref);
    final removed = _watched.difference(refs);
    if (previousToken != null) {
      removed.remove(previousToken);
      if (_tokenRef == null) removed.add(mcpTokenSecretKey);
    }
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

  Future<void> _syncEndpoint(Host? host, String? gatewayId) async {
    final refs = <String>{};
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

  Future<void> _push(Set<String> refs, {Set<String> removed = const {}}) async {
    if (_closed) return;
    final updates = <String, String?>{for (final ref in removed) ref: null};
    void add(String ref, String? value) {
      if (ref == _tokenRef) {
        final token = value?.trim();
        updates[mcpTokenSecretKey] = token?.isNotEmpty == true ? token : null;
      } else {
        updates[ref] = value;
      }
    }

    if (_secretStore case final BatchSecretStore vault when refs.isNotEmpty) {
      try {
        final values = await vault.readMany(refs);
        for (final ref in refs) {
          if (values.containsKey(ref)) add(ref, values[ref]);
        }
      } on Object {
        // 整个保险库被锁定时保留已有值，避免为每个引用重复打开保险库。
      }
    } else {
      for (final ref in refs) {
        try {
          add(ref, await _secretStore.read(ref));
        } on Object {
          // 读取失败与明确删除要分开处理。
        }
      }
    }
    if (updates.isEmpty || _closed) return;
    try {
      await _daemon.request('sync.secrets', {'entries': updates});
    } on Object {
      // 重连后由完整同步或按需请求恢复。
    }
  }
}

class _ObservedStore implements SecretStore {
  _ObservedStore(this._store, this._notify);
  final SecretStore _store;
  final void Function(Iterable<String>) _notify;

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
