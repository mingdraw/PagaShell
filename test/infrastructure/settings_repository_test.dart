import 'dart:io';

import 'package:drift/drift.dart'
    show ApplyInterceptor, QueryExecutor, QueryInterceptor;
import 'package:drift/native.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'package:flutter_test/flutter_test.dart';
import 'package:pagashell/application/settings/app_shortcuts.dart';
import 'package:pagashell/application/settings/settings_controller.dart';
import 'package:pagashell/domain/entities/app_proxy_settings.dart';
import 'package:pagashell/domain/entities/app_theme_mode.dart';
import 'package:pagashell/domain/entities/glass_style.dart';
import 'package:pagashell/domain/entities/host.dart';
import 'package:pagashell/domain/entities/shortcut_chord.dart';
import 'package:pagashell/domain/entities/sidebar_state.dart';
import 'package:pagashell/domain/entities/terminal_appearance.dart';
import 'package:pagashell/domain/entities/workspace_preferences.dart';
import 'package:pagashell/domain/rdp/rdp_preferences.dart';
import 'package:pagashell/domain/ssh/host_key.dart';
import 'package:pagashell/domain/terminal/terminal_recording.dart';
import 'package:pagashell/domain/window/window_placement.dart';
import 'package:pagashell/infrastructure/db/app_database.dart';
import 'package:pagashell/infrastructure/db/drift_host_repository.dart';
import 'package:pagashell/infrastructure/db/drift_known_host_repository.dart';
import 'package:pagashell/infrastructure/db/drift_settings_repository.dart';

class _SettingsReads extends QueryInterceptor {
  final rowCounts = <int>[];

  @override
  Future<List<Map<String, Object?>>> runSelect(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) async {
    final rows = await super.runSelect(executor, statement, args);
    if (statement.contains('app_settings')) rowCounts.add(rows.length);
    return rows;
  }
}

void main() {
  test('首次启动与旧版升级均显示引导，确认时只写完成标记，重启后不再显示', () async {
    final reads = _SettingsReads();
    final db = AppDatabase.forTesting(
      NativeDatabase.memory().interceptWith(reads),
    );
    addTearDown(db.close);
    final repository = DriftSettingsRepository(db);
    final first = SettingsController(repository: repository);
    await first.ready;
    expect(first.needsInitialSetup, isTrue);
    expect(await db.select(db.appSettings).get(), isEmpty);

    const preferences = WorkspacePreferences(
      mode: WorkspaceMode.ai,
      aiSidebarVisible: false,
      aiSidebarWidth: 288,
      aiWorkspaceWidth: 540,
      lastConversationId: '187aabbcc00112233445566778899aab',
    );
    await repository.saveWorkspacePreferences(preferences);
    await repository.saveLanguageCode('zh_TW');
    await repository.saveThemeMode(AppThemeMode.glass);
    final upgraded = SettingsController(
      repository: DriftSettingsRepository(db),
    );
    await upgraded.ready;
    expect(upgraded.needsInitialSetup, isTrue);
    await upgraded.completeInitialSetup(language: 'zh_TW');
    expect(upgraded.needsInitialSetup, isFalse);
    reads.rowCounts.clear();
    final restored = SettingsController(
      repository: DriftSettingsRepository(db),
    );
    await restored.ready;
    expect(reads.rowCounts, [4]);
    expect(restored.needsInitialSetup, isFalse);
    expect(restored.themeMode.value, AppThemeMode.glass);
    expect(restored.languageCode.value, 'zh_TW');
    expect(restored.workspacePreferences.value.toJson(), preferences.toJson());
  });

  test('工作模式随启动快照读取，旧安装和损坏配置使用标准模式', () async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    final repository = DriftSettingsRepository(db);
    expect(
      (await repository.readWorkspacePreferences()).mode,
      WorkspaceMode.standard,
    );
    expect(await db.select(db.appSettings).get(), isEmpty);
    const preferences = WorkspacePreferences(
      mode: WorkspaceMode.ai,
      aiSidebarWidth: 305,
      aiWorkspaceWidth: 603,
      lastConversationId: '187aabbcc00112233445566778899aab',
    );
    await repository.saveWorkspacePreferences(preferences);
    await repository.runWithSnapshot((snapshot) async {
      await repository.saveWorkspacePreferences(const WorkspacePreferences());
      expect(
        (await snapshot.readWorkspacePreferences()).toJson(),
        preferences.toJson(),
      );
    });
    await repository.saveWorkspacePreferences(preferences);
    final restored = SettingsController(
      repository: DriftSettingsRepository(db),
    );
    await restored.ready;
    expect(restored.isAiMode, isTrue);
    expect(restored.workspacePreferences.value.toJson(), preferences.toJson());
    await db
        .into(db.appSettings)
        .insertOnConflictUpdate(
          AppSettingsCompanion.insert(key: 'workspace_preferences', value: '{'),
        );
    final damaged = await DriftSettingsRepository(db)
        .readWorkspacePreferences();
    expect(damaged.mode, WorkspaceMode.standard);
  });

  test('玻璃参数独立保存，快照恢复数值，损坏数据按字段回退', () async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    final repository = DriftSettingsRepository(db);
    expect(await repository.readGlassStyle(), const GlassStyle());
    expect(await db.select(db.appSettings).get(), isEmpty);
    const style = GlassStyle(opacityPercent: 76, blur: 26);
    await repository.saveGlassStyle(style);
    await repository.saveThemeMode(AppThemeMode.dark);
    await repository.runWithSnapshot((snapshot) async {
      await repository.saveGlassStyle(style.copyWith(blur: 11));
      expect(await snapshot.readGlassStyle(), style);
      expect(await snapshot.readThemeMode(), AppThemeMode.dark);
    });
    final restored = SettingsController(
      repository: DriftSettingsRepository(db),
    );
    await restored.ready;
    expect(restored.themeMode.value, AppThemeMode.dark);
    expect(restored.glassStyle.value, style.copyWith(blur: 11));
    Future<void> replace(String raw) => db
        .into(db.appSettings)
        .insertOnConflictUpdate(
          AppSettingsCompanion.insert(key: 'glass_style', value: raw),
        );
    await replace('{"opacityPercent":999,"blur":-1}');
    expect(
      await repository.readGlassStyle(),
      const GlassStyle(opacityPercent: 100, blur: 0),
    );
    await replace('{"opacityPercent":false,"blur":12}');
    expect(await repository.readGlassStyle(), const GlassStyle(blur: 12));
    await replace('{');
    expect(await repository.readGlassStyle(), const GlassStyle());
  });

  test('未设置时两个实验开关默认开启，启动快照优先使用各自保存的选择', () async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    final settings = SettingsController(
      repository: DriftSettingsRepository(db),
    );
    await settings.ready;
    expect(settings.experimentalMosh.value, isTrue);
    expect(settings.experimentalRemoteCode.value, isTrue);
    expect(await db.select(db.appSettings).get(), isEmpty);
    await settings.setExperimentalMosh(false);
    final restored = SettingsController(
      repository: DriftSettingsRepository(db),
    );
    await restored.ready;
    expect(restored.experimentalMosh.value, isFalse);
    expect(restored.experimentalRemoteCode.value, isTrue);
    await restored.setExperimentalRemoteCode(false);
    await restored.setExperimentalMosh(true);
    final reopened = SettingsController(
      repository: DriftSettingsRepository(db),
    );
    await reopened.ready;
    expect(reopened.experimentalMosh.value, isTrue);
    expect(reopened.experimentalRemoteCode.value, isFalse);
  });
  test('X11 只持久化有序服务 ID，快照隔离且损坏数据安全回退', () async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    final repo = DriftSettingsRepository(db);
    expect(await repo.readX11ServiceIds(), isEmpty);
    await repo.saveX11ServiceIds(['b', 'a']);
    final row = await db.select(db.appSettings).getSingle();
    expect(row.key, 'x11_service_ids');
    expect(row.value, '["b","a"]');
    await repo.runWithSnapshot((snapshot) async {
      await repo.saveX11ServiceIds(['c']);
      expect(await snapshot.readX11ServiceIds(), ['b', 'a']);
      expect(await DriftSettingsRepository(db).readX11ServiceIds(), ['c']);
    });
    Future<void> replace(String value) => db
        .into(db.appSettings)
        .insertOnConflictUpdate(
          AppSettingsCompanion.insert(key: row.key, value: value),
        );
    await replace('["a",null,"a","  ",42,"b"]');
    expect(await repo.readX11ServiceIds(), ['a', 'b']);
    await replace('{"enabled":true}');
    expect(await repo.readX11ServiceIds(), isEmpty);
    await replace('[');
    expect(await repo.readX11ServiceIds(), isEmpty);
  });

  test('损坏的全局配置允许迁移，代理设置和命令分组仍报告格式错误', () async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    for (final value in ['{', '42']) {
      for (final key in [
        'global_dynamic_proxy_config',
        'global_port_forward_config',
        'host_label_catalog',
        'proxy_settings',
        'custom_quick_commands',
      ]) {
        await db
            .into(db.appSettings)
            .insertOnConflictUpdate(
              AppSettingsCompanion.insert(key: key, value: value),
            );
      }
      final repo = DriftSettingsRepository(db);
      await repo.runWithSnapshot((settings) async {
        expect(await settings.readGlobalDynamicProxyConfig(), isNull);
        expect(await settings.readGlobalPortForwardConfig(), isNull);
        expect((await settings.readHostLabelCatalog()).tags, isEmpty);
        await expectLater(settings.readProxySettings(), throwsFormatException);
        await expectLater(
          settings.readCustomQuickCommandGroups(),
          throwsFormatException,
        );
      });
    }
  });

  test('启动设置的快照不把同表的对话正文和录像清单读入内存', () async {
    final reads = _SettingsReads();
    final db = AppDatabase.forTesting(
      NativeDatabase.memory().interceptWith(reads),
    );
    addTearDown(db.close);
    final repo = DriftSettingsRepository(db);
    await repo.saveThemeMode(AppThemeMode.dark);
    await repo.saveLanguageCode('zh_TW');
    await repo.saveRecordingDirectory('/before');
    await repo.saveRecordings(const []);
    await db.batch((batch) {
      batch.insertAll(db.appSettings, [
        for (var i = 0; i < 128; i++)
          AppSettingsCompanion.insert(
            key: 'agent.chat.v1.$i',
            value: 'x' * 4096,
          ),
      ]);
    });
    reads.rowCounts.clear();
    await repo.runWithSnapshot((snapshot) async {
      expect(await snapshot.readThemeMode(), AppThemeMode.dark);
      expect(await snapshot.readLanguageCode(), 'zh_TW');
      expect(await snapshot.readSidebarState(), isA<SidebarState>());
    });
    expect(reads.rowCounts, [2]);
  });

  test('设置快照隔离偏好，同时仍能按需读取最新录像目录和清单', () async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    final repo = DriftSettingsRepository(db);
    await repo.saveRecordingDirectory('/before');
    await repo.runWithSnapshot((snapshot) async {
      final recordings = snapshot as RecordingRepository;
      expect(await recordings.readRecordingDirectory(), '/before');
      await repo.saveRecordingDirectory('/after');
      final entry = (path: 'file.cast', added: DateTime(2026), external: true);
      await repo.saveRecordings([entry]);
      expect(await recordings.readRecordingDirectory(), '/after');
      expect(await recordings.readRecordings(), [entry]);
      await repo.saveRecordingDirectory(null);
      expect(await recordings.readRecordingDirectory(), isNull);
    });
  });

  test('设置快照读到同一版本，独立查询可看到并发保存', () async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    final repository = DriftSettingsRepository(db);
    await repository.saveThemeMode(AppThemeMode.dark);
    await repository.saveLanguageCode('zh');

    await repository.runWithSnapshot((snapshot) async {
      expect(await snapshot.readThemeMode(), AppThemeMode.dark);
      await repository.saveThemeMode(AppThemeMode.light);
      await repository.saveLanguageCode('en');
      expect(await snapshot.readThemeMode(), AppThemeMode.dark);
      expect(await snapshot.readLanguageCode(), 'zh');
      expect(await repository.readLanguageCode(), 'en');
    });

    expect(await repository.readThemeMode(), AppThemeMode.light);
  });

  test('保存窗口位置保留副屏负坐标和最大化状态，损坏记录回退', () async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    final repository = DriftSettingsRepository(db);
    expect(await repository.readWindowPlacement(), isNull);
    const placement = WindowPlacement(
      x: -1152,
      y: 68,
      width: 1000,
      height: 710,
      maximized: true,
    );
    await repository.saveWindowPlacement(placement);
    expect(
      (await DriftSettingsRepository(db).readWindowPlacement())?.toJson(),
      placement.toJson(),
    );
    await db
        .into(db.appSettings)
        .insertOnConflictUpdate(
          AppSettingsCompanion.insert(key: 'window_placement', value: '{bad'),
        );
    expect(await repository.readWindowPlacement(), isNull);
  });

  test('快捷键保存后可从数据库重载，损坏的单项不影响有效设置', () async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    final repository = DriftSettingsRepository(db);
    final settings = SettingsController(repository: repository);
    final chord = ShortcutChord(LogicalKeyboardKey.f8.keyId, 0);
    await settings.updateShortcut(AppShortcut.palette, chord);
    final restored = SettingsController(
      repository: DriftSettingsRepository(db),
    );
    await restored.ready;
    expect(
      restored
          .shortcutBindings(defaultTargetPlatform)
          .label(AppShortcut.palette),
      'F8',
    );

    await db
        .into(db.appSettings)
        .insertOnConflictUpdate(
          AppSettingsCompanion.insert(
            key: 'shortcut_overrides',
            value:
                '{"palette":{"key":${chord.keyId},"modifiers":0},"sftp-path":false}',
          ),
        );
    expect((await repository.readShortcutOverrides()).keys, ['palette']);
  });

  test('本地最近目录按记录顺序去重，关闭数据库后仍能读取', () async {
    final directory = await Directory.systemTemp.createTemp('pagashell-sftp-');
    addTearDown(() => directory.delete(recursive: true));
    final file = File('${directory.path}/test.sqlite');
    final database = AppDatabase.forTesting(NativeDatabase(file));
    final settings = SettingsController(
      repository: DriftSettingsRepository(database),
    );
    try {
      await Future.wait([
        for (var i = 0; i < 11; i++)
          settings.recordRecentLocalDirectory('/dir-$i'),
      ]);
      await settings.recordRecentLocalDirectory('/dir-5');
    } finally {
      settings.onClose();
      await database.close();
    }

    final reopened = AppDatabase.forTesting(NativeDatabase(file));
    addTearDown(reopened.close);
    final restored = SettingsController(
      repository: DriftSettingsRepository(reopened),
    );
    addTearDown(restored.onClose);
    await restored.ready;
    expect(restored.recentLocalDirectories, [
      '/dir-5',
      for (var i = 10; i >= 1; i--)
        if (i != 5) '/dir-$i',
    ]);
  });

  test('终端面板尺寸经旧 JSON 增量保存，其他侧栏设置保留', () async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    final repo = DriftSettingsRepository(db);
    await db
        .into(db.appSettings)
        .insert(
          AppSettingsCompanion.insert(
            key: 'sidebar_state',
            value: '{"visible":false,"width":302,"recentHosts":["host-1"]}',
          ),
        );
    final old = await repo.readSidebarState();
    expect(old.terminalSidePanelWidth, isNull);
    expect(old.terminalBottomPanelHeight, isNull);
    await repo.saveSidebarState(
      old
          .withTerminalSidePanelWidth(600)
          .withTerminalBottomPanelHeight(275)
          .withFolders(SidebarSection.services, {'opened'}),
    );
    final restored = await repo.readSidebarState();
    expect(restored.terminalSidePanelWidth, 520);
    expect(restored.terminalBottomPanelHeight, 275);
    expect(restored.visible, isFalse);
    expect(restored.width, 302);
    expect(restored.expandedFolders(SidebarSection.services), {'opened'});
    expect(restored.recentHostIds, ['host-1']);
  });
  test('RDP 默认接收声音，重开后保留已关闭的声音及其他独立偏好', () async {
    final directory = await Directory.systemTemp.createTemp('pagashell-rdp-');
    addTearDown(() => directory.delete(recursive: true));
    final file = File('${directory.path}/test.sqlite');
    final db = AppDatabase.forTesting(NativeDatabase(file));
    const defaults = RdpPreferences(hardwareAcceleration: true);
    final controller = SettingsController(
      repository: DriftSettingsRepository(db),
      rdpDefaults: defaults,
    );
    try {
      // Seed the key used before the dedicated RDP tab existed.
      await db
          .into(db.appSettings)
          .insert(
            AppSettingsCompanion.insert(
              key: 'rdp_performance_mode',
              value: 'true',
            ),
          );
      final initial = await controller.readRdpPreferences();
      expect(initial.performanceMode, isTrue);
      expect(initial.hardwareAcceleration, isTrue);
      expect(initial.audioPlayback, isTrue);
      expect(controller.rdpStartFullscreen.value, isFalse);
      await controller.setRdpHardwareAcceleration(false);
      await controller.setRdpAudioPlayback(false);
      await controller.setRdpStartFullscreen(true);
    } finally {
      controller.onClose();
      await db.close();
    }

    final reopened = AppDatabase.forTesting(NativeDatabase(file));
    addTearDown(reopened.close);
    final restored = SettingsController(
      repository: DriftSettingsRepository(reopened),
      rdpDefaults: defaults,
    );
    addTearDown(restored.onClose);
    final saved = await restored.readRdpPreferences();
    expect(saved.performanceMode, isTrue);
    expect(saved.hardwareAcceleration, isFalse);
    expect(saved.audioPlayback, isFalse);
    await restored.setRdpAudioPlayback(true);
    expect(
      await DriftSettingsRepository(reopened).readRdpAudioPlayback(),
      isTrue,
    );
    expect(restored.rdpStartFullscreen.value, isTrue);
  });

  test('RDP 硬件加速兼容读取旧版 GPU 加速与 H.264 硬解键，并在保存新键后优先新值', () async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    final repository = DriftSettingsRepository(db);

    expect(await repository.readRdpHardwareAcceleration(), isNull);

    await db
        .into(db.appSettings)
        .insertOnConflictUpdate(
          AppSettingsCompanion.insert(
            key: 'rdp_gpu_acceleration',
            value: 'false',
          ),
        );
    expect(await repository.readRdpHardwareAcceleration(), isFalse);

    await db
        .into(db.appSettings)
        .insertOnConflictUpdate(
          AppSettingsCompanion.insert(
            key: 'rdp_h264_hardware_decoding',
            value: 'true',
          ),
        );
    expect(await repository.readRdpHardwareAcceleration(), isTrue);

    await repository.saveRdpHardwareAcceleration(false);
    expect(await repository.readRdpHardwareAcceleration(), isFalse);
  });

  test('侧栏偏好缺失或损坏时使用默认布局，无效字段不影响其他分组', () async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    final repository = DriftSettingsRepository(db);
    Future<void> defaults() async {
      final state = await repository.readSidebarState();
      expect(state.visible, isTrue);
      for (final section in SidebarSection.values) {
        expect(state.isSectionExpanded(section), isTrue);
        expect(state.expandedFolders(section), isEmpty);
      }
    }

    await defaults();
    for (final value in ['broken', '[]', '{"sections":false,"folders":0}']) {
      await db
          .into(db.appSettings)
          .insertOnConflictUpdate(
            AppSettingsCompanion.insert(key: 'sidebar_state', value: value),
          );
      await defaults();
    }
    await db
        .into(db.appSettings)
        .insertOnConflictUpdate(
          AppSettingsCompanion.insert(
            key: 'sidebar_state',
            value: '{"sections":{"services":false,"identities":"invalid"},"folders":{"services":["valid",5,"valid"],"gateways":false}}',
          ),
        );
    final state = await repository.readSidebarState();
    expect(state.isSectionExpanded(SidebarSection.services), isFalse);
    expect(state.isSectionExpanded(SidebarSection.identities), isTrue);
    expect(state.expandedFolders(SidebarSection.services), {'valid'});
    expect(state.expandedFolders(SidebarSection.gateways), isEmpty);
  });

  test('侧栏布局关闭数据库再打开后恢复，各组同名目录 ID 独立且保留主题', () async {
    final directory = await Directory.systemTemp.createTemp(
      'pagashell-sidebar-',
    );
    addTearDown(() => directory.delete(recursive: true));
    final file = File('${directory.path}/test.sqlite');
    final db = AppDatabase.forTesting(NativeDatabase(file));
    final repository = DriftSettingsRepository(db);
    await repository.saveThemeMode(AppThemeMode.dark);
    await repository.saveSidebarState(
      SidebarState(
        visible: false,
        width: 320,
        sections: {
          SidebarSection.services: false,
          SidebarSection.identities: true,
          SidebarSection.gateways: false,
        },
        folders: {
          SidebarSection.services: {'same-id', 'nested-id'},
          SidebarSection.identities: {'same-id'},
          SidebarSection.gateways: {},
        },
        recentHostIds: const ['host-2', 'host-1'],
      ),
    );
    await db.close();
    final reopened = AppDatabase.forTesting(NativeDatabase(file));
    addTearDown(reopened.close);
    final settings = DriftSettingsRepository(reopened);
    final state = await settings.readSidebarState();
    expect(state.visible, isFalse);
    expect(state.width, 320);
    expect(state.isSectionExpanded(SidebarSection.services), isFalse);
    expect(state.isSectionExpanded(SidebarSection.identities), isTrue);
    expect(state.isSectionExpanded(SidebarSection.gateways), isFalse);
    expect(state.expandedFolders(SidebarSection.services), {
      'same-id',
      'nested-id',
    });
    expect(state.expandedFolders(SidebarSection.identities), {'same-id'});
    expect(state.expandedFolders(SidebarSection.gateways), isEmpty);
    expect(state.recentHostIds, ['host-2', 'host-1']);
    expect(await settings.readThemeMode(), AppThemeMode.dark);
  });

  test('缺失或无效偏好回退自动，四种模式均可覆盖保存', () async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    final repository = DriftSettingsRepository(db);
    expect(await repository.readThemeMode(), AppThemeMode.system);
    await db
        .into(db.appSettings)
        .insertOnConflictUpdate(
          AppSettingsCompanion.insert(key: 'theme_mode', value: 'unknown'),
        );
    expect(await repository.readThemeMode(), AppThemeMode.system);
    for (final mode in AppThemeMode.values) {
      await repository.saveThemeMode(mode);
      expect(await repository.readThemeMode(), mode);
    }
    expect(await db.select(db.appSettings).get(), hasLength(1));
  });

  test('终端断开行为默认保留窗格，保存的选择重开数据库后恢复', () async {
    final directory = await Directory.systemTemp.createTemp(
      'pagashell-terminal-settings-',
    );
    addTearDown(() => directory.delete(recursive: true));
    final file = File('${directory.path}/test.sqlite');
    final db = AppDatabase.forTesting(NativeDatabase(file));
    final repository = DriftSettingsRepository(db);
    try {
      expect(await repository.readCloseTerminalOnDisconnect(), isFalse);
      await repository.saveCloseTerminalOnDisconnect(true);
    } finally {
      await db.close();
    }

    final reopened = AppDatabase.forTesting(NativeDatabase(file));
    addTearDown(reopened.close);
    final settings = DriftSettingsRepository(reopened);
    expect(await settings.readCloseTerminalOnDisconnect(), isTrue);
    await settings.saveCloseTerminalOnDisconnect(false);
    expect(await settings.readCloseTerminalOnDisconnect(), isFalse);
  });

  test('关闭最小化到托盘默认关闭，保存的选择重开数据库后恢复', () async {
    final directory = await Directory.systemTemp.createTemp(
      'pagashell-tray-settings-',
    );
    addTearDown(() => directory.delete(recursive: true));
    final file = File('${directory.path}/test.sqlite');
    final db = AppDatabase.forTesting(NativeDatabase(file));
    final repository = DriftSettingsRepository(db);
    try {
      expect(await repository.readMinimizeToTrayOnClose(), isFalse);
      await repository.saveMinimizeToTrayOnClose(true);
    } finally {
      await db.close();
    }

    final reopened = AppDatabase.forTesting(NativeDatabase(file));
    addTearDown(reopened.close);
    final settings = DriftSettingsRepository(reopened);
    expect(await settings.readMinimizeToTrayOnClose(), isTrue);
    await settings.saveMinimizeToTrayOnClose(false);
    expect(await settings.readMinimizeToTrayOnClose(), isFalse);
  });

  test('版本 2 升级保留主机和指纹，主题选择关闭重开后恢复', () async {
    final directory = await Directory.systemTemp.createTemp(
      'pagashell-settings-',
    );
    addTearDown(() => directory.delete(recursive: true));
    final file = File('${directory.path}/test.sqlite');
    final old = AppDatabase.forTesting(NativeDatabase(file));
    await DriftHostRepository(old)
        .upsert(const Host(id: 'h1', name: 'saved', hostname: 'example.test'));
    const key = SshHostKey(
      hostname: 'example.test',
      port: 22,
      keyType: 'ssh-ed25519',
      fingerprint: 'SHA256:preserved',
    );
    await DriftKnownHostRepository(old).trustIfAbsent(key);
    await old.customStatement('DROP TABLE app_settings');
    await old.customStatement('DROP TABLE identity_folders');
    await old.customStatement('DROP INDEX identity_names');
    await old.customStatement('DROP INDEX identities_by_folder_order');
    await old.customStatement('ALTER TABLE identities DROP COLUMN folder_id');
    await old.customStatement('ALTER TABLE identities DROP COLUMN sort_order');
    await old.customStatement('DROP INDEX folders_by_group_parent_order');
    await old.customStatement('ALTER TABLE folders DROP COLUMN is_gateway');
    await old.customStatement('DROP INDEX hosts_by_gateway');
    await old.customStatement('DROP INDEX hosts_by_group_folder_order');
    await old.customStatement('ALTER TABLE hosts DROP COLUMN is_gateway');
    await old.customStatement('ALTER TABLE hosts DROP COLUMN gateway_id');
    await old.customStatement('DROP TABLE IF EXISTS forward_folders');
    await old.customStatement('ALTER TABLE hosts DROP COLUMN gateway_type');
    await old.customStatement('ALTER TABLE hosts DROP COLUMN rdp_domain');
    await old.customStatement('ALTER TABLE hosts DROP COLUMN page_client_id');
    await old.customStatement(
      'ALTER TABLE hosts DROP COLUMN page_server_fingerprint',
    );
    await old.customStatement(
      'ALTER TABLE identities DROP COLUMN service_type',
    );
    await old.customStatement(
      'ALTER TABLE hosts DROP COLUMN proxy_config_json',
    );
    await old.customStatement('ALTER TABLE identities DROP COLUMN rdp_domain');
    await old.customStatement('PRAGMA user_version = 2');
    await old.close();

    final upgraded = AppDatabase.forTesting(NativeDatabase(file));
    expect((await DriftHostRepository(upgraded).getAll()).single.name, 'saved');
    expect(
      (await DriftKnownHostRepository(
        upgraded,
      ).find('example.test', 22))?.fingerprint,
      key.fingerprint,
    );
    final repository = DriftSettingsRepository(upgraded);
    expect(await repository.readThemeMode(), AppThemeMode.system);
    await repository.saveThemeMode(AppThemeMode.dark);
    await upgraded.close();

    final reopened = AppDatabase.forTesting(NativeDatabase(file));
    addTearDown(reopened.close);
    expect(
      await DriftSettingsRepository(reopened).readThemeMode(),
      AppThemeMode.dark,
    );
  });

  test('代理设置默认自动，支持持久化且损坏配置抛出异常', () async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    final repository = DriftSettingsRepository(db);
    final initial = await repository.readProxySettings();
    expect(initial.mode, AppProxyMode.auto);
    expect(initial.protocol, AppProxyProtocol.http);

    const saved = AppProxySettings(
      mode: AppProxyMode.manual,
      protocol: AppProxyProtocol.socks5,
      address: '127.0.0.1:1080',
      username: 'alice',
      passwordSecretRef: 'proxy-auth-1',
      pendingSecretDeletes: ['old-ref'],
    );
    await repository.saveProxySettings(saved);
    final loaded = await repository.readProxySettings();
    expect(loaded.mode, AppProxyMode.manual);
    expect(loaded.protocol, AppProxyProtocol.socks5);
    expect(loaded.address, '127.0.0.1:1080');
    expect(loaded.username, 'alice');
    expect(loaded.passwordSecretRef, 'proxy-auth-1');
    expect(loaded.pendingSecretDeletes, ['old-ref']);

    await db
        .into(db.appSettings)
        .insertOnConflictUpdate(
          AppSettingsCompanion.insert(key: 'proxy_settings', value: 'broken'),
        );
    await expectLater(repository.readProxySettings(), throwsFormatException);
  });

  test('终端字号按 pt 持久化，旧版无单位配置按平台平滑迁移', () async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);

    // 旧版未写入 terminalFontSizeUnit（原为逻辑像素）：
    // macOS 1:1 保留；Windows/Linux 从 96 DPI 逻辑像素换算为最近的 pt。
    await db
        .into(db.appSettings)
        .insertOnConflictUpdate(
          AppSettingsCompanion.insert(
            key: 'sidebar_state',
            value: '{"terminalFontSize":16}',
          ),
        );
    final macLegacy = await DriftSettingsRepository(
      db,
      isMacOS: true,
    ).readSidebarState();
    final winLegacy = await DriftSettingsRepository(
      db,
      isMacOS: false,
    ).readSidebarState();
    expect(macLegacy.terminalFontSize, 16);
    expect(winLegacy.terminalFontSize, 12);

    // 新版写入带 unit='pt' 后，各平台原样读取 pt 值。
    final writer = DriftSettingsRepository(db, isMacOS: false);
    await writer.saveSidebarState(SidebarState(terminalFontSize: 14));
    expect(
      (await DriftSettingsRepository(
        db,
        isMacOS: true,
      ).readSidebarState()).terminalFontSize,
      14,
    );
    expect(
      (await DriftSettingsRepository(
        db,
        isMacOS: false,
      ).readSidebarState()).terminalFontSize,
      14,
    );
  });

  test('Windows 未选字号默认 12pt，写入侧栏偏好后仍只保留显式选择', () async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    final previous = debugDefaultTargetPlatformOverride;
    addTearDown(() => debugDefaultTargetPlatformOverride = previous);
    final repository = DriftSettingsRepository(db, isMacOS: false);

    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    final windows = SettingsController(repository: repository);
    await windows.ready;
    expect(windows.terminalFontSize.value, 12);
    expect(
      windows.terminalAppearance.value.fontFamily,
      TerminalAppearance.cascadiaMono,
    );
    await windows.setSidebarWidth(300);
    expect((await repository.readSidebarState()).savedTerminalFontSize, isNull);

    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    final mac = SettingsController(repository: repository);
    await mac.ready;
    expect(mac.terminalFontSize.value, 13);

    await windows.setTerminalFontSize(13.5);
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    final restarted = SettingsController(repository: repository);
    await restarted.ready;
    expect(restarted.terminalFontSize.value, 13.5);
  });

  test('终端外观按独立 JSON 键保存，坏值回退且不改已存字号', () async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    final repository = DriftSettingsRepository(db, isMacOS: false);
    expect(await repository.readTerminalAppearance(), isNull);
    await repository.saveSidebarState(SidebarState(terminalFontSize: 17));
    const appearance = TerminalAppearance(
      fontFamily: 'Consolas',
      fontWeight: TerminalFontWeight.semiBold,
      lineHeight: 1.35,
      colorSchemeId: TerminalColorSchemeId.tokyoNight,
      cursorStyle: TerminalCursorStyle.underline,
    );
    await repository.saveTerminalAppearance(appearance);
    final reopened = DriftSettingsRepository(db, isMacOS: false);
    expect(await reopened.readTerminalAppearance(), appearance);
    expect((await reopened.readSidebarState()).savedTerminalFontSize, 17);

    await db
        .into(db.appSettings)
        .insertOnConflictUpdate(
          AppSettingsCompanion.insert(
            key: 'terminal_appearance',
            value: '{"fontFamily":"Consolas","fontWeight":51,"lineHeight":-2,"colorSchemeId":"removed","cursorStyle":true}',
          ),
        );
    expect(
      await reopened.readTerminalAppearance(),
      const TerminalAppearance(fontFamily: 'Consolas'),
    );
  });
}
