import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pagashell/domain/entities/host.dart';
import 'package:pagashell/domain/entities/rdp_drive_mapping.dart';
import 'package:pagashell/infrastructure/db/app_database.dart';
import 'package:pagashell/infrastructure/db/drift_host_repository.dart';

void main() {
  test('schema 20 只移除自动添加的前缀，保留已有编号和路径', () async {
    final directory = await Directory.systemTemp.createTemp('rdp-drive-names-');
    addTearDown(() => directory.delete(recursive: true));
    final file = File('${directory.path}/db.sqlite');
    const mappings = [
      RdpDriveMapping(name: 'Paga-交换(2)', localPath: '/one/交换'),
      RdpDriveMapping(name: 'Paga-交换(3)', localPath: '/two/交换'),
      RdpDriveMapping(name: 'Paga-Paga-样本', localPath: '/local/Paga-样本'),
    ];
    final legacy = AppDatabase.forTesting(NativeDatabase(file));
    try {
      await DriftHostRepository(legacy).upsert(
        const Host(
          id: 'rdp',
          name: 'Windows',
          hostname: 'windows.test',
          serviceType: ServiceType.rdp,
          rdpDriveMappings: mappings,
        ),
      );
      await legacy.customStatement('PRAGMA user_version = 20');
    } finally {
      await legacy.close();
    }

    final migrated = AppDatabase.forTesting(NativeDatabase(file));
    addTearDown(migrated.close);
    final updated = (await DriftHostRepository(migrated).getAll()).single;
    expect(
      updated.rdpDriveMappings.map((item) => (item.name, item.localPath)),
      [
        ('交换(2)', mappings[0].localPath),
        ('交换(3)', mappings[1].localPath),
        ('Paga-样本', mappings[2].localPath),
      ],
    );
  });

  for (final version in [14, 15, 16, 18, 19]) {
    test('schema $version 升级保留 RDP 服务和已有文件夹映射', () async {
      final directory = await Directory.systemTemp.createTemp('rdp-migration-');
      addTearDown(() => directory.delete(recursive: true));
      final file = File('${directory.path}/db.sqlite');
      const gateway = Host(
        id: 'gateway',
        name: 'SSH gateway',
        hostname: 'gateway.test',
      );
      const service = Host(
        id: 'rdp',
        name: 'Windows',
        hostname: 'windows.test',
        port: 3389,
        serviceType: ServiceType.rdp,
        username: 'user',
        rdpDomain: 'CORP',
        gatewayId: 'gateway',
        identityId: 'rdp-login',
      );
      const path = '/local/交换文件';
      const mapping = RdpDriveMapping(name: '交换文件', localPath: path);
      final legacy = AppDatabase.forTesting(NativeDatabase(file));
      try {
        await DriftHostRepository(legacy, gateways: true).upsert(gateway);
        await DriftHostRepository(legacy).upsert(service);
        await legacy.customStatement(
          'ALTER TABLE hosts DROP COLUMN rdp_drive_mappings_json',
        );
        if (version == 19) {
          await legacy.customStatement(
            'ALTER TABLE hosts ADD COLUMN rdp_drive_path TEXT',
          );
          await legacy.customStatement(
            "UPDATE hosts SET rdp_drive_path = ? WHERE id = 'rdp'",
            [path],
          );
        }
        if (version >= 15 && version < 17) {
          await legacy.customStatement(
            'ALTER TABLE hosts ADD COLUMN rdp_bitmap_compatibility INTEGER',
          );
          await legacy.customStatement(
            "UPDATE hosts SET rdp_bitmap_compatibility = 1 WHERE id = 'rdp'",
          );
        }
        if (version == 16) {
          await legacy.customStatement(
            'ALTER TABLE hosts ADD COLUMN rdp_graphics_mode TEXT',
          );
          await legacy.customStatement(
            "UPDATE hosts SET rdp_graphics_mode = 'avc420' WHERE id = 'rdp'",
          );
        }
        await legacy.customStatement('PRAGMA user_version = $version');
      } finally {
        await legacy.close();
      }

      final migrated = AppDatabase.forTesting(NativeDatabase(file));
      addTearDown(migrated.close);
      final columns = await migrated
          .customSelect('PRAGMA table_info(hosts)')
          .get();
      expect(
        columns.map((column) => column.read<String>('name')),
        isNot(
          anyOf(
            contains('rdp_graphics_mode'),
            contains('rdp_bitmap_compatibility'),
            contains('rdp_drive_path'),
          ),
        ),
      );
      final gateways = DriftHostRepository(migrated, gateways: true);
      final savedGateway = (await gateways.getAll()).single;
      expect(savedGateway.id, gateway.id);
      expect(savedGateway.hostname, gateway.hostname);
      final services = DriftHostRepository(migrated);
      final saved = (await services.getAll()).single;
      expect(saved.id, service.id);
      expect(saved.serviceType, ServiceType.rdp);
      expect(saved.address, service.address);
      expect(saved.rdpDomain, service.rdpDomain);
      expect(
        saved.rdpDriveMappings.map((item) => item.toJson()),
        version == 19 ? [mapping.toJson()] : isEmpty,
      );
      expect(saved.gatewayId, gateway.id);
      expect(saved.identityId, service.identityId);
      const second = RdpDriveMapping(
        name: '交换文件(2)',
        localPath: '/another/交换文件',
      );
      await services.upsert(
        saved.copyWith(name: 'Updated', rdpDriveMappings: [mapping, second]),
      );
      final updated = (await services.getAll()).single;
      expect(updated.name, 'Updated');
      expect(updated.rdpDriveMappings.map((item) => item.toJson()), [
        mapping.toJson(),
        second.toJson(),
      ]);
    });
  }
}
