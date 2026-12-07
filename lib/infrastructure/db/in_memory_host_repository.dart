import 'dart:async';

import '../../domain/entities/host.dart';
import '../../domain/gateways/gateway_chain.dart';
import '../../domain/repositories/host_repository.dart';

/// 内存版主机存储：M2 引入 drift(SQLite) 前的临时实现。
class InMemoryHostRepository implements HostRepository {
  InMemoryHostRepository({this.gateways = false});

  final bool gateways;
  final Map<String, Host> _hosts = {};
  final StreamController<List<Host>> _changes =
      StreamController<List<Host>>.broadcast();

  List<Host> get _snapshot => List.unmodifiable(_hosts.values);

  @override
  Stream<List<Host>> watchAll() async* {
    yield _snapshot;
    yield* _changes.stream;
  }

  @override
  Future<List<Host>> getAll() async => _snapshot;

  @override
  Future<void> upsert(Host host) async {
    if (gateways) {
      if (host.isDesktop) throw StateError('网关支持 SSH 或 Page 类型');
      validateGatewayParent(gateway: host, allGateways: _hosts.values);
    }
    _hosts[host.id] = host;
    _changes.add(_snapshot);
  }

  @override
  Future<void> remove(String id) async {
    if (gateways && _hosts.values.any((host) => host.gatewayId == id)) {
      throw StateError('网关正在被其他网关引用，请先修改对应网关的上级网关配置');
    }
    _hosts.remove(id);
    _changes.add(_snapshot);
  }

  void dispose() {
    _changes.close();
  }
}
