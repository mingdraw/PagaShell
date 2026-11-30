import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pagashell/domain/entities/host.dart';
import 'package:pagashell/infrastructure/db/app_database.dart';
import 'package:pagashell/infrastructure/db/drift_host_repository.dart';

void main() {
  for (final version in [14, 15, 16]) {
    test('schema $version 升级时移除旧图形设置，保留 RDP 服务和网关', () async {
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
      final legacy = AppDatabase.forTesting(NativeDatabase(file));
      try {
        await DriftHostRepository(legacy, gateways: true).upsert(gateway);
        await DriftHostRepository(legacy).upsert(service);
        if (version >= 15) {
          await legacy.customStatement(
            'ALTER TABLE hosts ADD COLUMN rdp_bitmap_compatibility INTEGER',
          );
          await legacy.customStatement(
            "UPDATE hosts SET rdp_bitmap_compatibility = 1 WHERE id = 'rdp'",
          );
        }
        if (version >= 16) {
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
      expect(saved.gatewayId, gateway.id);
      expect(saved.identityId, service.identityId);
      await services.upsert(saved.copyWith(name: 'Updated'));
      expect((await services.getAll()).single.name, 'Updated');
    });
  }
}
