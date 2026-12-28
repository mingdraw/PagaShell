import 'dart:convert';

import 'package:drift/drift.dart';

import '../../domain/entities/host.dart';
import '../../domain/entities/proxy_config.dart';
import '../../domain/entities/rdp_drive_mapping.dart';
import '../../domain/gateways/gateway_chain.dart';
import '../../domain/repositories/host_repository.dart';
import 'app_database.dart';
import 'drift_directory_watch.dart';
import 'drift_tree_save.dart';
import 'stored_tree_repository.dart';

/// 主机的 drift(SQLite) 持久化实现。tags 以换行符连接存储。
class DriftHostRepository(final AppDatabase _db, {final bool gateways = false})
    implements HostRepository, ServiceBatchWriter, HostSnapshotReader {
  final _published = DirectorySnapshot<Host>();

  @override
  Future<List<Host>> readHostSnapshot() async {
    try {
      final rows = await _published.read(_db, _db.hosts.actualTableName);
      if (rows != null) return rows;
    } on Exception {
      // 临时表无法验证时仍可查主表。主表的读取错误照常向上传递。
    }
    return getAll();
  }

  // 普通服务保存的也是完整默认配置。和旧库的空对象一样可直接复用。
  static const _defaultProxy = ProxyConfig();
  static final _defaultProxyJson = jsonEncode(_defaultProxy.toJson());

  static const _gatewayTypes = ['ssh', 'page'];

  Expression<bool> _gateway($HostsTable h) =>
      h.isGateway.equals(true) & h.gatewayType.isIn(_gatewayTypes);

  Expression<bool> _inGroup($HostsTable h) =>
      gateways ? _gateway(h) : h.isGateway.equals(false);

  SimpleSelectStatement<$HostsTable, HostRow> get _query =>
      _db.select(_db.hosts)..where(_inGroup);

  List<String> _tags(String stored) =>
      stored.isEmpty ? const [] : stored.split('\n');

  Host _toEntity(HostRow row) => Host(
    id: row.id,
    name: row.name,
    hostname: row.hostname,
    port: row.port,
    moshEnabled: row.moshEnabled,
    moshUdpPorts: row.moshUdpPorts,
    username: row.username,
    note: row.note,
    tags: row.tags.isEmpty ? const [] : List.unmodifiable(row.tags.split('\n')),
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
    rdpDriveMappings:
        !gateways &&
            row.gatewayType == 'rdp' &&
            row.rdpDriveMappingsJson != '[]'
        ? List.unmodifiable([
            for (final item
                in jsonDecode(row.rdpDriveMappingsJson) as List<Object?>)
              RdpDriveMapping.fromJson(item! as Map<String, Object?>),
          ])
        : const [],
    colorValue: row.colorValue,
    sortOrder: row.sortOrder,
    proxyConfig:
        row.proxyConfigJson == '{}' || row.proxyConfigJson == _defaultProxyJson
        ? _defaultProxy
        : ProxyConfig.fromJson(
            jsonDecode(row.proxyConfigJson) as Map<String, dynamic>,
          ),
  );

  @override
  Stream<List<Host>> watchAll() =>
      watchDirectory(_db, _db.hosts, getAll, (row) {
        if (row.isGateway != gateways ||
            (gateways && !_gatewayTypes.contains(row.gatewayType))) {
          return null;
        }
        return _toEntity(row);
      }, snapshot: gateways ? null : _published);

  @override
  Future<List<Host>> getAll({String? name, String query = ''}) async {
    final rows = _query;
    if (name != null) {
      // 同名记录可能分布在多个目录，维持全量读取的行序。
      rows
        ..where((h) => h.name.equals(name))
        ..orderBy([(h) => OrderingTerm.asc(h.rowId)]);
    }
    if (query.isNotEmpty) {
      // SQLite lower 只处理 ASCII。仅在查询包含非 ASCII 字符时交给
      // Host.searchText 做 Unicode 大小写兜底，避免 ASCII 搜索触发全表 BLOB 转换。
      const text =
          "(name || ' ' || hostname || ' ' || username || ' ' || replace(tags, char(10), ' '))";
      final contains = FunctionCallExpression<int>('instr', [
        const CustomExpression<String>('lower($text)'),
        Variable(query),
      ]).isBiggerThanValue(0);
      final nonAscii = query.codeUnits.any((c) => c > 127);
      rows.where(
        (_) =>
            (nonAscii
                ? const CustomExpression<bool>(
                    'length(CAST($text AS BLOB)) != length($text)',
                  )
                : const CustomExpression<bool>(
                    "instr(CAST($text AS BLOB), X'00') > 0",
                  )) |
            contains,
      );
    }
    final hosts = (await rows.get()).map(_toEntity);
    return query.isEmpty
        ? hosts.toList()
        : hosts.where((host) => host.searchText.contains(query)).toList();
  }

  Future<List<Host>> forTreeWrite(TreeRead read) async {
    // 网关链路可能跨越目录，重排时需要全部可见网关检查上级和子孙。
    if (gateways && read.saving == null) return getAll();
    final h = _db.hosts;
    final rows = _query
      ..where(
        (_) => treeWriteFilter(
          read,
          () => _db.selectOnly(h),
          id: h.id,
          name: h.name,
          folderId: h.folderId,
          sortOrder: h.sortOrder,
          group: _inGroup(h),
        ),
      );
    return (await rows.get()).map(_toEntity).toList();
  }

  @override
  Future<Host?> getById(String id) async {
    final row = await (_query..where((h) => h.id.equals(id))).getSingleOrNull();
    return row == null ? null : _toEntity(row);
  }

  Future<List<QueryRow>> _gatewayPath(String id, {String? editing}) {
    if (!gateways) throw StateError('需要网关仓库');
    // 每个子节点只有一个上级。排除原节点的入边后，旧环也不会重复计数。
    // 只传回最大深度。指定上级索引，防止 SQLite 对每个下级重复扫描整个分组。
    const children =
        '''
      , children(id, depth) AS (
        VALUES (?4, 0)
        UNION ALL
        SELECT h.id, c.depth + 1 FROM children c
        JOIN hosts h INDEXED BY hosts_by_gateway ON h.gateway_id = c.id
        WHERE h.is_gateway = 1 AND h.gateway_type IN (?1, ?2)
          AND h.gateway_id IS NOT NULL AND h.id <> ?4
          AND c.depth < $maxGatewayChainLength
      )
    ''';
    const depth = ', (SELECT max(depth) FROM children) AS child_depth';
    // 上级链按主键去重而不截断，保留缺失、循环、层级和 Page 位置的错误顺序。
    return _db
        .customSelect(
          '''
      WITH RECURSIVE visible AS NOT MATERIALIZED (
        SELECT * FROM hosts WHERE is_gateway = 1 AND gateway_type IN (?1, ?2)
      ), ancestors(id) AS (
        VALUES (?3)
        UNION
        SELECT h.gateway_id FROM ancestors a JOIN visible h ON h.id = a.id
        WHERE h.gateway_id IS NOT NULL
      )
      ${editing == null ? '' : children}
      SELECT * ${editing == null ? '' : depth} FROM visible WHERE id IN ancestors
    ''',
          variables: [
            for (final type in _gatewayTypes) Variable(type),
            Variable(id),
            if (editing != null) Variable(editing),
          ],
        )
        .get();
  }

  Host _gatewayNode(QueryRow row) => _toEntity(_db.hosts.map(row.data));

  @override
  Future<Map<String, Host>> gatewayNodes(String id) async => {
    for (final row in await _gatewayPath(id))
      row.read<String>('id'): _gatewayNode(row),
  };

  @override
  Future<void> checkGatewayParent(Host gateway) async {
    final parent = gateway.gatewayId;
    if (parent == null) return;
    final rows = await _gatewayPath(parent, editing: gateway.id);
    validateGatewayParent(
      gateway: gateway,
      allGateways: rows.map(_gatewayNode),
      descendantDepth: rows.firstOrNull?.read<int>('child_depth'),
    );
  }

  // 删除时服务引用优先，还要保护已停用的旧网关。
  Future<bool?> _firstReference(String id, {bool allGroups = false}) async {
    final h = _db.hosts;
    final query = _db.selectOnly(h)
      ..addColumns([h.isGateway])
      ..where(h.gatewayId.equals(id))
      ..orderBy([OrderingTerm.asc(h.isGateway)])
      ..limit(1);
    if (!allGroups) query.where(_inGroup(h));
    return (await query.getSingleOrNull())?.read(h.isGateway);
  }

  @override
  Future<bool> usesGateway(String id) async =>
      await _firstReference(id) != null;

  @override
  Future<int> updateLabels(HostLabelUpdate change) => _db.transaction(() async {
    final h = _db.hosts;
    final rows =
        await (_db.selectOnly(h)
              ..addColumns([h.id, h.tags, h.colorValue])
              ..where(_inGroup(h)))
            .get();
    var count = 0;
    await _db.batch((batch) {
      final updates = [TableUpdate.onTable(h, kind: UpdateKind.update)];
      for (final row in rows) {
        final tags = row.read(h.tags)!;
        final colorValue = row.read(h.colorValue);
        final labels = change((tags: _tags(tags), colorValue: colorValue));
        if (labels == null) continue;
        final nextTags = labels.tags.join('\n');
        final writeTags = tags != nextTags;
        final writeColor = colorValue != labels.colorValue;
        if (!writeTags && !writeColor) continue;
        final id = row.read(h.id)!;
        batch.customStatement(
          !writeTags
              ? 'UPDATE hosts SET color_value = ? WHERE id = ?'
              : !writeColor
              ? 'UPDATE hosts SET tags = ? WHERE id = ?'
              : 'UPDATE hosts SET tags = ?, color_value = ? WHERE id = ?',
          [if (writeTags) nextTags, if (writeColor) labels.colorValue, id],
          updates,
        );
        batch.directoryEdit(h, id, count++);
      }
    });
    return count;
  });

  void _validateMetadata(Host host) {
    host.proxyConfig.validate();
    if (!host.hasValidServiceAuth || (gateways && host.sshAuth != null)) {
      throw StateError('服务认证方式无效，请重新配置');
    }
  }

  Future<Set<String>> _gatewayIds(Set<String> requested) async {
    final h = _db.hosts;
    final query = _db.selectOnly(h)
      ..addColumns([h.id])
      ..where(_gateway(h));
    // 小批次按主键检查，大批次避免触及 SQLite 绑定参数上限。
    if (requested.length <= 500) query.where(h.id.isIn(requested));
    return {for (final row in await query.get()) row.read(h.id)!};
  }

  void _checkGateway(String id, Set<String> ids) {
    if (!ids.contains(id)) throw StateError('所选网关不可用，请检查服务的网关配置');
  }

  // 重排不改变上级。使用事务内同一份网关索引检查全部路径，覆盖子孙深度。
  // 旧库存在损坏链路时只对受影响项复用单项校验，保留原错误和无关分组的可用性。
  Future<void> validateReorder(
    Iterable<Host> current,
    List<Host> changes,
  ) async {
    late final byId = {for (final host in current) host.id: host};
    late final valid = byId.values.every((h) => isValidGatewayPath(h, byId));
    Set<String>? available;
    for (final host in changes) {
      _validateMetadata(host);
      final parent = host.gatewayId;
      if (parent == null) continue;
      if (gateways) {
        if (!valid) {
          validateGatewayParent(gateway: host, allGateways: byId.values);
        }
      } else {
        available ??= await _gatewayIds({
          for (final item in changes) ?item.gatewayId,
        });
        _checkGateway(parent, available);
      }
    }
  }

  @override
  Future<void> upsert(Host host) => _db.transaction(() async {
    _validateMetadata(host);
    final otherGroup =
        await (_db.selectOnly(_db.hosts)
              ..addColumns([_db.hosts.id])
              ..where(
                _db.hosts.id.equals(host.id) &
                    _db.hosts.isGateway.equals(!gateways),
              ))
            .getSingleOrNull();
    if (otherGroup != null) throw StateError('服务与网关不能使用相同标识');
    if (gateways && !host.supportsSshChannels) {
      throw StateError('网关支持 SSH 或 Page 类型');
    }
    final gatewayId = host.gatewayId;
    if (gateways) {
      await checkGatewayParent(host);
    } else if (gatewayId != null) {
      _checkGateway(gatewayId, await _gatewayIds({gatewayId}));
    }
    await _db.batch((batch) {
      batch.insertAllOnConflictUpdate(_db.hosts, [
        toRow(host, gateways: gateways),
      ]);
      batch.directoryEdit(_db.hosts, host.id);
    });
  });

  @override
  Future<void> appendDirectServices(List<Host> services) => _db.transaction(
    () async {
      if (gateways) throw StateError('网关不支持批量追加服务');
      if (services.isEmpty) return;
      final parent = services.first.folderId;
      final folders = await (_db.select(
        _db.folders,
      )..where((f) => f.isGateway.equals(false))).get();
      if (parent != null && !folders.any((f) => f.id == parent)) {
        throw ArgumentError('目标文件夹不存在');
      }
      // 与单条保存一致，在事务内复核同级名称并从文件夹和服务的最大顺序追加。
      var next = 0;
      for (final f in folders) {
        if (f.parentId == parent && f.sortOrder >= next) next = f.sortOrder + 1;
      }
      final names = <String>{};
      final existing =
          await (_query..where(
                (h) => parent == null
                    ? h.folderId.isNull()
                    : h.folderId.equals(parent),
              ))
              .get();
      for (final h in existing) {
        names.add(h.name.toLowerCase());
        if (h.sortOrder >= next) next = h.sortOrder + 1;
      }
      await _db.batch((batch) {
        for (final host in services) {
          if (host.folderId != parent ||
              host.gatewayId != null ||
              host.identityId != null ||
              !host.isSsh ||
              host.gatewayType != GatewayType.ssh ||
              host.sshAuth != null ||
              !host.hasValidServiceAuth ||
              !names.add(host.name.toLowerCase())) {
            throw ArgumentError('无效或重复的批量导入服务');
          }
          host.proxyConfig.validate();
          // 只插入：主键冲突时不能覆盖已有服务或网关。
          batch.insert(
            _db.hosts,
            toRow(host.copyWith(sortOrder: next++), gateways: false),
          );
        }
      });
    },
  );

  static HostsCompanion toRow(Host host, {required bool gateways}) =>
      HostsCompanion.insert(
        id: host.id,
        name: host.name,
        hostname: host.hostname,
        port: Value(host.port),
        moshEnabled: Value(host.moshEnabled),
        moshUdpPorts: Value(host.moshUdpPorts),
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
          !gateways && host.isRdp && host.rdpDriveMappings.isNotEmpty
              ? jsonEncode([
                  for (final mapping in host.rdpDriveMappings) mapping.toJson(),
                ])
              : '[]',
        ),
        pageClientId: Value(host.pageClientId),
        pageServerFingerprint: Value(host.pageServerFingerprint),
        isGateway: Value(gateways),
        colorValue: Value(host.colorValue),
        sortOrder: Value(host.sortOrder),
        proxyConfigJson: Value(
          identical(host.proxyConfig, _defaultProxy)
              ? _defaultProxyJson
              : jsonEncode(host.proxyConfig.toJson()),
        ),
      );

  @override
  Future<void> remove(String id) => _db.transaction(() async {
    if (gateways) {
      final reference = await _firstReference(id, allGroups: true);
      if (reference == false) {
        throw StateError('网关正在被服务使用，请先修改服务的网关配置');
      }
      if (reference == true) {
        throw StateError('网关正在被其他网关引用，请先修改对应网关的上级网关配置');
      }
    }
    await (_db.delete(
      _db.hosts,
    )..where((h) => h.id.equals(id) & h.isGateway.equals(gateways))).go();
  });
}
