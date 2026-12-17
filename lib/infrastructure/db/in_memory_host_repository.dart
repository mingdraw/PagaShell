import 'package:flutter/foundation.dart' show listEquals;

import '../../domain/entities/host.dart';
import '../../domain/gateways/gateway_chain.dart';
import '../../domain/repositories/host_repository.dart';
import 'in_memory_repository.dart';

class InMemoryHostRepository extends InMemoryRepository<Host>
    implements HostRepository {
  InMemoryHostRepository({this.gateways = false});

  final bool gateways;

  @override
  Future<Map<String, Host>> gatewayNodes(String id) async => {
    for (final host in values) host.id: host,
  };

  @override
  Future<void> checkGatewayParent(Host gateway) async =>
      validateGatewayParent(gateway: gateway, allGateways: values);

  @override
  Future<bool> usesGateway(String id) async =>
      values.any((host) => host.gatewayId == id);

  @override
  Future<List<Host>> getAll({String? name, String query = ''}) async =>
      name == null && query.isEmpty
      ? super.getAll()
      : [
          for (final host in values)
            if ((name == null || host.name == name) &&
                (query.isEmpty || host.searchText.contains(query)))
              host,
        ];

  @override
  Future<int> updateLabels(HostLabelUpdate change) async {
    final updates = <Host>[];
    for (final host in values) {
      final labels = change((
        tags: List.unmodifiable(host.tags),
        colorValue: host.colorValue,
      ));
      if (labels == null ||
          (labels.colorValue == host.colorValue &&
              listEquals(host.tags, labels.tags))) {
        continue;
      }
      updates.add(
        host.copyWith(
          tags: labels.tags,
          colorValue: labels.colorValue,
          clearColorValue: labels.colorValue == null,
        ),
      );
    }
    if (updates.isNotEmpty) storeAll(updates);
    return updates.length;
  }

  @override
  Future<void> upsert(Host host) async {
    if (gateways) {
      if (!host.supportsSshChannels) throw StateError('网关支持 SSH 或 Page 类型');
      validateGatewayParent(gateway: host, allGateways: values);
    }
    storeAll([host]);
  }

  @override
  Future<void> remove(String id) async {
    if (gateways && values.any((host) => host.gatewayId == id)) {
      throw StateError('网关正在被其他网关引用，请先修改对应网关的上级网关配置');
    }
    await super.remove(id);
  }
}
