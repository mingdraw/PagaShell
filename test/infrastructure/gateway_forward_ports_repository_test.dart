import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pagashell/domain/entities/forward_port.dart';
import 'package:pagashell/domain/entities/global_port_forward_config.dart';
import 'package:pagashell/domain/entities/host.dart';
import 'package:pagashell/infrastructure/db/app_database.dart';
import 'package:pagashell/infrastructure/db/drift_host_repository.dart';
import 'package:pagashell/infrastructure/db/drift_settings_repository.dart';

void main() {
  test('端口映射校验覆盖端口范围、重复本地/远程端口、目标地址、监听地址与备注长度', () {
    const valid = [
      ForwardPort.local(
        localPort: 13306,
        bindHost: ForwardPort.loopbackBindHost,
        targetHost: 'db.internal',
        targetPort: 3306,
        note: '主库',
      ),
      ForwardPort.local(
        localPort: 16379,
        bindHost: ForwardPort.anyBindHost,
        targetHost: 'redis.internal',
        targetPort: 6379,
        enabled: false,
      ),
      // 同一端口号可同时用于本地转发和远程转发。
      ForwardPort.remote(
        remotePort: 13306,
        bindHost: ForwardPort.anyBindHost,
        targetHost: '127.0.0.1',
        targetPort: 8080,
        note: '内网回调',
      ),
    ];
    ForwardPort.validateAll(valid, allowEmpty: false);

    // JSON 序列化与反序列化保持向后兼容（无 direction 字段默认解析为 local）。
    final localJson = valid.first.toJson();
    expect(localJson.containsKey('direction'), isFalse);
    expect(localJson['localPort'], 13306);
    expect(ForwardPort.fromJson(localJson), valid.first);

    final remoteJson = valid.last.toJson();
    expect(remoteJson['direction'], 'remote');
    expect(remoteJson['remotePort'], 13306);
    expect(remoteJson.containsKey('localPort'), isFalse);
    expect(ForwardPort.fromJson(remoteJson), valid.last);

    expect(
      () => ForwardPort.validateAll(const [], allowEmpty: false),
      throwsStateError,
    );
    expect(
      () => ForwardPort.validateAll(const [
        ForwardPort.local(localPort: 13306, targetPort: 3306, enabled: false),
      ], allowEmpty: false),
      throwsStateError,
    );
    for (final invalid in [
      const [ForwardPort.local(localPort: 0, targetPort: 3306)],
      const [ForwardPort.local(localPort: 13306, targetPort: 65536)],
      const [
        ForwardPort.local(localPort: 13306, targetPort: 3306),
        ForwardPort.local(localPort: 13306, targetPort: 5432),
      ],
      const [
        ForwardPort.remote(remotePort: 18080, targetPort: 8080),
        ForwardPort.remote(remotePort: 18080, targetPort: 8081),
      ],
      const [
        ForwardPort.local(localPort: 13306, targetHost: '', targetPort: 3306),
      ],
      const [
        ForwardPort.local(
          localPort: 13306,
          bindHost: '192.168.1.1',
          targetPort: 3306,
        ),
      ],
      const [
        ForwardPort.remote(
          remotePort: 18080,
          bindHost: '192.168.1.1',
          targetPort: 8080,
        ),
      ],
      [ForwardPort.local(localPort: 13306, targetPort: 3306, note: 'a' * 201)],
    ]) {
      expect(() => ForwardPort.validateAll(invalid), throwsStateError);
    }
  });

  test(
    'schema 17 升级至 18 自动清理旧 hosts.forward_ports_json 列并保留服务、网关与独立转发配置',
    () async {
      final dir = await Directory.systemTemp.createTemp(
        'pagashell-v18-upgrade-',
      );
      addTearDown(() => dir.delete(recursive: true));
      final file = File('${dir.path}/config.sqlite');

      final old = AppDatabase.forTesting(NativeDatabase(file));
      await DriftHostRepository(old, gateways: true).upsert(
        const Host(id: 'gw-1', name: '跳板网关', hostname: 'jump.example.test'),
      );
      await DriftHostRepository(old).upsert(
        const Host(
          id: 'svc-1',
          name: '生产数据库机',
          hostname: 'db.example.test',
          gatewayId: 'gw-1',
        ),
      );
      const centerConfig = GlobalPortForwardConfig(
        services: [
          GlobalPortForwardServiceEntry(
            hostId: 'svc-1',
            ports: [
              ForwardPort.local(localPort: 13306, targetPort: 3306),
              ForwardPort.remote(remotePort: 18080, targetPort: 8080),
            ],
          ),
        ],
      );
      await DriftSettingsRepository(old)
          .saveGlobalPortForwardConfig(centerConfig);
      await old.customStatement(
        "ALTER TABLE hosts ADD COLUMN forward_ports_json TEXT NOT NULL DEFAULT '[]'",
      );
      await old.customStatement(
        "UPDATE hosts SET forward_ports_json = '[{\"localPort\":9999,\"targetHost\":\"127.0.0.1\",\"targetPort\":80}]' WHERE id = 'gw-1'",
      );
      await old.customStatement('PRAGMA user_version = 17');
      await old.close();

      final upgraded = AppDatabase.forTesting(NativeDatabase(file));
      addTearDown(upgraded.close);

      final columns =
          (await upgraded.customSelect('PRAGMA table_info("hosts")').get())
              .map((row) => row.read<String>('name'))
              .toSet();
      expect(columns.contains('forward_ports_json'), isFalse);

      final gateways = await DriftHostRepository(
        upgraded,
        gateways: true,
      ).getAll();
      final services = await DriftHostRepository(upgraded).getAll();
      expect(gateways.single.id, 'gw-1');
      expect(services.single.id, 'svc-1');
      expect(services.single.gatewayId, 'gw-1');

      final restored = await DriftSettingsRepository(upgraded)
          .readGlobalPortForwardConfig();
      expect(restored?.portsFor('svc-1'), centerConfig.portsFor('svc-1'));
    },
  );
}
