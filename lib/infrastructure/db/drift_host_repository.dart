import 'dart:convert';

import 'package:drift/drift.dart';

import '../../domain/entities/host.dart';
import '../../domain/entities/proxy_config.dart';
import '../../domain/entities/rdp_drive_mapping.dart';
import '../../domain/gateways/gateway_chain.dart';
import '../../domain/repositories/host_repository.dart';
import 'app_database.dart';

/// 主机的 drift(SQLite) 持久化实现。tags 以换行符连接存储。
class DriftHostRepository implements HostRepository {
  DriftHostRepository(this._db, {this.gateways = false});

  final AppDatabase _db;
  final bool gateways;

  SimpleSelectStatement<$HostsTable, HostRow> get _query =>
      _db.select(_db.hosts)..where(
        (h) =>
            h.isGateway.equals(gateways) &
            (gateways
                ? h.gatewayType.isIn(['ssh', 'page'])
                : const Constant(true)),
      );

  Host _toEntity(HostRow row) => Host(
    id: row.id,
    name: row.name,
    hostname: row.hostname,
    port: row.port,
    username: row.username,
    note: row.note,
    tags: row.tags.isEmpty ? const [] : row.tags.split('\n'),
    folderId: row.folderId,
    identityId: row.identityId,
    sshAuth: row.sshAuth == null
        ? null
        : SshServiceAuth.values.byName(row.sshAuth!),
    sshAgentFingerprint: row.sshAgentFingerprint,
    gatewayId: row.gatewayId,
    gatewayType: gateways
        ? GatewayType.values.byName(row.gatewayType)
        : GatewayType.ssh,
    pageClientId: row.pageClientId,
    pageServerFingerprint: row.pageServerFingerprint,
    serviceType: gateways
        ? ServiceType.ssh
        : ServiceType.values.byName(row.gatewayType),
    rdpDomain: gateways ? '' : row.rdpDomain,
    rdpDriveMappings: !gateways && row.gatewayType == 'rdp'
        ? List.unmodifiable([
            for (final item
                in jsonDecode(row.rdpDriveMappingsJson) as List<Object?>)
              RdpDriveMapping.fromJson(item! as Map<String, Object?>),
          ])
        : const [],
    colorValue: row.colorValue,
    sortOrder: row.sortOrder,
    proxyConfig: row.proxyConfigJson == '{}'
        ? const ProxyConfig()
        : ProxyConfig.fromJson(
            jsonDecode(row.proxyConfigJson) as Map<String, dynamic>,
          ),
  );

  @override
  Stream<List<Host>> watchAll() =>
      _query.watch().map((rows) => rows.map(_toEntity).toList());

  @override
  Future<List<Host>> getAll() async =>
      (await _query.get()).map(_toEntity).toList();

  @override
  Future<void> upsert(Host host) => _db.transaction(() async {
    host.proxyConfig.validate();
    if (!host.hasValidServiceAuth || (gateways && host.sshAuth != null)) {
      throw StateError('服务认证方式无效，请重新配置');
    }
    final otherGroup =
        await (_db.selectOnly(_db.hosts)
              ..addColumns([_db.hosts.id])
              ..where(
                _db.hosts.id.equals(host.id) &
                    _db.hosts.isGateway.equals(!gateways),
              ))
            .getSingleOrNull();
    if (otherGroup != null) throw StateError('服务与网关不能使用相同标识');
    if (gateways && host.isDesktop) throw StateError('网关支持 SSH 或 Page 类型');
    final gatewayId = host.gatewayId;
    if (gateways) {
      if (gatewayId != null) {
        final existingGateways = await getAll();
        validateGatewayParent(gateway: host, allGateways: existingGateways);
      }
    } else if (gatewayId != null) {
      final gateway =
          await (_db.select(_db.hosts)..where(
                (h) =>
                    h.id.equals(gatewayId) &
                    h.isGateway.equals(true) &
                    h.gatewayType.isIn(['ssh', 'page']),
              ))
              .getSingleOrNull();
      if (gateway == null) throw StateError('所选网关不可用，请检查服务的网关配置');
    }
    await _db
        .into(_db.hosts)
        .insertOnConflictUpdate(
          HostsCompanion.insert(
            id: host.id,
            name: host.name,
            hostname: host.hostname,
            port: Value(host.port),
            username: Value(host.username),
            note: Value(host.note),
            tags: Value(host.tags.join('\n')),
            folderId: Value(host.folderId),
            identityId: Value(host.identityId),
            sshAuth: Value(host.sshAuth?.name),
            sshAgentFingerprint: Value(host.sshAgentFingerprint),
            gatewayId: Value(host.gatewayId),
            // Keep the historical column name so existing RDP services survive.
            gatewayType: Value(
              gateways ? host.gatewayType.name : host.serviceType.name,
            ),
            rdpDomain: Value(gateways ? '' : host.rdpDomain),
            rdpDriveMappingsJson: Value(
              !gateways && host.isRdp
                  ? jsonEncode([
                      for (final mapping in host.rdpDriveMappings)
                        mapping.toJson(),
                    ])
                  : '[]',
            ),
            pageClientId: Value(host.pageClientId),
            pageServerFingerprint: Value(host.pageServerFingerprint),
            isGateway: Value(gateways),
            colorValue: Value(host.colorValue),
            sortOrder: Value(host.sortOrder),
            proxyConfigJson: Value(jsonEncode(host.proxyConfig.toJson())),
          ),
        );
  });

  @override
  Future<void> remove(String id) => _db.transaction(() async {
    if (gateways) {
      final references = await (_db.select(
        _db.hosts,
      )..where((h) => h.gatewayId.equals(id))).get();
      if (references.any((row) => !row.isGateway)) {
        throw StateError('网关正在被服务使用，请先修改服务的网关配置');
      }
      if (references.isNotEmpty) {
        throw StateError('网关正在被其他网关引用，请先修改对应网关的上级网关配置');
      }
    }
    await (_db.delete(
      _db.hosts,
    )..where((h) => h.id.equals(id) & h.isGateway.equals(gateways))).go();
  });
}
