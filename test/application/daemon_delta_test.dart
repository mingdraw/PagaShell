import 'dart:async';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:pagashell/application/ai/ai_settings_controller.dart';
import 'package:pagashell/application/daemon/daemon_sync_service.dart';
import 'package:pagashell/application/hosts/host_controller.dart';
import 'package:pagashell/application/session/session_controller.dart';
import 'package:pagashell/application/settings/settings_controller.dart';
import 'package:pagashell/application/tray/system_tray_controller.dart';
import 'package:pagashell/domain/entities/host.dart';
import 'package:pagashell/domain/ssh/host_key.dart';
import 'package:pagashell/domain/tray/system_tray.dart';
import 'package:pagashell/domain/vault/secret_store.dart';
import 'package:pagashell/infrastructure/db/app_database.dart';
import 'package:pagashell/infrastructure/db/drift_host_repository.dart';
import 'package:pagashell/infrastructure/db/drift_host_tree_repository.dart';
import 'package:pagashell/infrastructure/db/drift_known_host_repository.dart';
import 'package:pagashell/infrastructure/db/in_memory_host_repository.dart';
import 'package:pagashell/infrastructure/vault/in_memory_secret_store.dart';

import '../support/fake_system_tray.dart';
import '../support/in_memory_binding.dart';
import '../support/in_memory_daemon_client.dart';
import '../support/in_memory_settings_repository.dart';

class _ExternalTray extends FakeSystemTray implements ExternallyManagedTray {}

class _Hosts extends InMemoryHostRepository {
  int individualReads = 0;
  int reads = 0;

  @override
  Future<Host?> getById(String id) {
    individualReads++;
    return super.getById(id);
  }

  @override
  Future<List<Host>> getAll({String? name, String query = ''}) {
    reads++;
    return super.getAll(name: name, query: query);
  }
}

class _BatchVault extends InMemorySecretStore implements BatchSecretStore {
  final batches = <Set<String>>[];
  bool locked = false;

  @override
  Future<Map<String, String?>> readMany(Iterable<String> refs) async {
    batches.add(refs.toSet());
    if (locked) throw const SecretStoreException('locked');
    return {for (final ref in refs) ref: await super.read(ref)};
  }

  @override
  Future<Map<String, String?>> replaceMany(Map<String, String?> changes) async {
    final old = {for (final ref in changes.keys) ref: await super.read(ref)};
    for (final entry in changes.entries) {
      if (entry.value == null) {
        await super.delete(entry.key);
      } else {
        await super.put(entry.key, entry.value!);
      }
    }
    return old;
  }
}

Future<void> _settle() =>
    Future<void>.delayed(const Duration(milliseconds: 135));

Future<InMemoryDaemonClient> _connected({
  InMemoryRequestHandler? request,
}) async {
  final daemon = InMemoryDaemonClient(onRequest: request);
  await daemon.ensureStarted();
  await daemon.connect();
  return daemon;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  tearDown(Get.reset);

  test(
    'committed notes refresh the directory without resending configuration',
    () async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final hosts = DriftHostRepository(db);
      final tree = DriftHostTreeRepository(db);
      final host = Host(
        id: 'a',
        name: 'A',
        hostname: 'example.test',
        username: 'u',
        tags: ['a'],
      );
      await tree.saveHost(host);
      final gateways = DriftHostRepository(db, gateways: true);
      final gateway = Host(
        id: 'gw',
        name: 'Gateway',
        hostname: 'gw.test',
        username: 'u',
      );
      await gateways.upsert(gateway);
      final daemon = await _connected();
      InMemoryBinding(
        daemon: daemon,
        hostRepository: hosts,
        gatewayRepository: gateways,
      ).dependencies();
      final sync = Get.find<DaemonSyncService>();
      await sync.markUiReady();
      await _settle();
      daemon.requests.clear();
      final controller = Get.find<HostController>();
      expect(controller.byId('a')!.name, 'A');
      await tree.saveHost(host.copyWith(note: 'local'));
      await _settle();
      expect((await hosts.getById('a'))!.note, 'local');
      expect(controller.byId('a')!.note, 'local');
      expect(daemon.requests, isEmpty);

      await tree.saveHost(host.copyWith(note: 'also local', tags: ['b']));
      await _settle();
      final sent = daemon.requests.single;
      expect(sent.method, 'sync.snapshot');
      expect(
        (sent.params['hosts'] as List).single,
        containsPair('tags', ['b']),
      );
      daemon.requests.clear();
      await gateways.upsert(gateway.copyWith(name: 'new gateway'));
      await _settle();
      expect(
        (daemon.requests.single.params['gateways'] as List).single,
        containsPair('name', 'new gateway'),
      );
      daemon.requests.clear();
      await hosts.remove('a');
      await _settle();
      expect(daemon.requests.single.params['hosts'], isEmpty);
    },
  );

  test('notes never suppress a pending change, a failed snapshot or a new connection', () async {
    var ok = true;
    final daemon = await _connected(request: (_, _) async => {'ok': ok});
    final hosts = _Hosts();
    final host = Host(
      id: 'a',
      name: 'A',
      hostname: 'example.test',
      username: 'u',
    );
    await hosts.upsert(host);
    InMemoryBinding(daemon: daemon, hostRepository: hosts).dependencies();
    final sync = Get.find<DaemonSyncService>();
    await sync.markUiReady();
    await _settle();
    hosts.reads = 0;
    daemon.requests.clear();
    final renamed = host.copyWith(name: 'renamed');
    await hosts.upsert(renamed);
    await Future<void>.delayed(Duration.zero);
    await hosts.upsert(renamed.copyWith(note: '1'));
    await _settle();
    expect(hosts.reads, 1);
    expect(
      (daemon.requests.single.params['hosts'] as List).single,
      containsPair('name', 'renamed'),
    );
    ok = false;
    await sync.syncSnapshotNow();
    ok = true;
    await hosts.upsert(renamed.copyWith(note: '2'));
    await _settle();
    expect(hosts.reads, 3);
    await daemon.disconnect();
    await daemon.connect();
    await hosts.upsert(renamed.copyWith(note: '3'));
    await _settle();
    expect(hosts.reads, 4);
    await hosts.upsert(renamed.copyWith(note: '4'));
    await _settle();
    expect(hosts.reads, 4);

    Get.find<SettingsController>().experimentalMosh.value = false;
    await hosts.upsert(renamed.copyWith(note: '5', moshEnabled: true));
    await _settle();
    expect(Get.find<HostController>().byId('a')!.moshEnabled, isFalse);
    expect(
      (daemon.requests.last.params['hosts'] as List).single,
      containsPair('moshEnabled', true),
    );
  });

  test(
    'runtime events and menu repaint do not echo a configuration snapshot',
    () async {
      final daemon = await _connected();
      final tray = _ExternalTray();
      final hosts = _Hosts();
      InMemoryBinding(
        daemon: daemon,
        systemTray: tray,
        hostRepository: hosts,
      ).dependencies();
      await Get.find<DaemonSyncService>().markUiReady();
      await _settle();
      daemon.requests.clear();
      hosts.reads = 0;
      daemon.emitEvent('x11.state', {'tunnels': <String, Object?>{}});
      daemon.emitEvent('x11.state', {'tunnels': <String, Object?>{}});
      Get.find<AiSettingsController>().state.refresh();
      final controller = Get.find<SystemTrayController>();
      controller.refreshMenu();
      controller.setWindowHiddenInTray(true);
      await _settle();
      expect(
        daemon.requests.where((r) => r.method.startsWith('sync.')),
        isEmpty,
      );
      expect(hosts.reads, 0);
      expect(tray.initialized, isTrue);
      expect(tray.backgroundModes, [true]);
      expect(tray.states, isEmpty);
    },
  );

  test(
    'coalesces preferences and focus including null behind a slow IPC call',
    () async {
      final pending = Completer<void>();
      final started = Completer<void>();
      final daemon = await _connected(
        request: (method, params) async {
          if (method == 'ui.attach') return {'uiDelta': true};
          if (method == 'sync.ui_delta' && !started.isCompleted) {
            started.complete();
            await pending.future;
          }
          return {'ok': true};
        },
      );
      final hosts = _Hosts();
      InMemoryBinding(daemon: daemon, hostRepository: hosts).dependencies();
      final settings = Get.find<SettingsController>();
      final focus = Get.find<SessionController>().activeSessionId;
      await Get.find<DaemonSyncService>().markUiReady();
      await _settle();
      hosts.reads = 0;
      daemon.requests.clear();
      settings.languageCode.value = 'en_US';
      focus.value = 'first';
      await started.future.timeout(const Duration(seconds: 1));
      for (var i = 0; i < 100; i++) {
        focus.value = 'tab-$i';
      }
      focus.value = null;
      settings.languageCode.value = 'zh_TW';
      pending.complete();
      await _settle();
      final sent = daemon.requests
          .where((r) => r.method.startsWith('sync.'))
          .toList();
      expect(sent.map((r) => r.method), ['sync.ui_delta', 'sync.ui_delta']);
      expect(sent.first.params['activeSessionId'], 'first');
      expect(sent.last.params, {
        'activeSessionId': null,
        'preferences': {
          'languageCode': 'zh_TW',
          'minimizeToTrayOnClose': settings.minimizeToTrayOnClose.value,
          'savingMinimizeToTrayOnClose': false,
        },
      });
      expect(hosts.reads, 0);
    },
  );

  test(
    'explicit sync shares queued work, preserves order and supersedes timers',
    () async {
      final blocked = Completer<void>();
      final entered = Completer<void>();
      var hold = false;
      final daemon = await _connected(
        request: (method, params) async {
          if (hold && method == 'sync.snapshot' && !entered.isCompleted) {
            entered.complete();
            await blocked.future;
          }
          return {'ok': true};
        },
      );
      InMemoryBinding(daemon: daemon).dependencies();
      final sync = Get.find<DaemonSyncService>();
      await sync.markUiReady();
      await _settle();
      daemon.requests.clear();
      hold = true;
      final initial = sync.syncSnapshotNow();
      await entered.future.timeout(const Duration(seconds: 2));
      Get.find<SettingsController>().languageCode.value = 'en_US';
      Get.find<SessionController>().activeSessionId.value = 'latest';
      final sessions = sync.syncUiSessionsNow();
      final snapshot = sync.syncSnapshotNow();
      expect(sync.syncUiSessionsNow(), same(sessions));
      expect(sync.syncSnapshotNow(), same(snapshot));
      expect(snapshot, isNot(same(initial)));
      await _settle();
      expect(daemon.requests.map((r) => r.method), ['sync.snapshot']);
      blocked.complete();
      await Future.wait([initial, sessions, snapshot]);
      await _settle();
      expect(daemon.requests.map((r) => r.method), [
        'sync.snapshot',
        'sync.ui_sessions',
        'sync.snapshot',
      ]);
      expect(
        (daemon.requests.last.params['settings'] as Map)['languageCode'],
        'en_US',
      );
    },
  );

  test(
    'older daemon without the capability receives complete v1 updates',
    () async {
      final daemon = await _connected();
      InMemoryBinding(daemon: daemon).dependencies();
      await Get.find<DaemonSyncService>().markUiReady();
      daemon.requests.clear();
      Get.find<SettingsController>().languageCode.value = 'zh_TW';
      Get.find<SessionController>().activeSessionId.value = 'active';
      await _settle();
      final methods = daemon.requests.map((r) => r.method);
      expect(methods, containsAll(['sync.snapshot', 'sync.ui_sessions']));
      expect(methods, isNot(contains('sync.ui_delta')));
    },
  );

  test(
    'trust commits, removals and agent endpoint saves trigger snapshot updates',
    () async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final known = DriftKnownHostRepository(db);
      final daemon = await _connected();
      InMemoryBinding(daemon: daemon, knownHosts: known).dependencies();
      await Get.find<DaemonSyncService>().markUiReady();
      daemon.requests.clear();
      const key = SshHostKey(
        hostname: 'edge.test',
        port: 22,
        keyType: 'ssh-ed25519',
        fingerprint: 'test-key',
      );
      await known.trustIfAbsent(key);
      await _settle();
      final snapshots = daemon.requests.where(
        (r) => r.method == 'sync.snapshot',
      );
      expect(snapshots.single.params['knownHosts'], hasLength(1));
      await known.removeIfMatches(key);
      await _settle();
      expect(snapshots.last.params['knownHosts'], isEmpty);
      await Get.find<SettingsController>().saveSshAgentEndpoint(
        '  agent.sock  ',
      );
      await _settle();
      expect(snapshots, hasLength(3));
      expect(
        (snapshots.last.params['settings'] as Map)['sshAgentEndpoint'],
        'agent.sock',
      );
    },
  );

  test('batch reads only configured references, updates passwords and respects vault failures', () async {
    const count = 128;
    final hosts = _Hosts()
      ..storeAll([
        for (var i = 0; i <= count; i++)
          Host(id: 'h$i', name: 'H$i', hostname: 'h$i.test', username: 'test'),
      ]);
    final settings = InMemorySettingsRepository()
      ..x11ServiceIds = [for (var i = 0; i < count; i++) 'h$i'];
    final daemon = await _connected();
    final vault = _BatchVault();
    InMemoryBinding(
      daemon: daemon,
      settingsRepository: settings,
      hostRepository: hosts,
      secretStore: vault,
    ).dependencies();
    final sync = Get.find<DaemonSyncService>();
    await sync.markUiReady();
    await _settle();
    vault.batches.clear();
    hosts.individualReads = hosts.reads = 0;
    await sync.syncSnapshotNow();
    expect(hosts.individualReads, 0);
    expect(hosts.reads, 1);
    expect(vault.batches.single, {
      for (var i = 0; i < count; i++) hostPasswordSecretRef('h$i'),
    });
    final ref = hostPasswordSecretRef('h0');
    final store = Get.find<SecretStore>() as BatchSecretStore;
    final updates = daemon.requests.where((r) => r.method == 'sync.secrets');
    daemon.requests.clear();
    await store.put('unrelated', 'other');
    await store.put(hostPasswordSecretRef('h$count'), 'unused');
    await store.put(ref, 'changed');
    await Future<void>.delayed(Duration.zero);
    expect(updates.single.params['entries'], {ref: 'changed'});
    await store.replaceMany({ref: 'rotated', 'unrelated': 'other2'});
    await Future<void>.delayed(Duration.zero);
    expect(updates.last.params['entries'], {ref: 'rotated'});
    await store.delete(ref);
    await Future<void>.delayed(Duration.zero);
    expect(updates.last.params['entries'], {ref: null});
    expect(updates, hasLength(3));
    expect(hosts.reads, 1);
    vault.locked = true;
    await sync.syncSnapshotNow();
    expect(updates, hasLength(3));
    vault.locked = false;
    await hosts.upsert((await hosts.getById('h0'))!.copyWith(note: 'recover'));
    await _settle();
    expect(updates, hasLength(4));
  });
}
