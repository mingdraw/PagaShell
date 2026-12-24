import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:pagashell/app.dart';
import 'package:pagashell/application/session/recording_library.dart';
import 'package:pagashell/application/session/session.dart';
import 'package:pagashell/application/session/session_controller.dart';
import 'package:pagashell/application/settings/settings_controller.dart';
import 'package:pagashell/domain/entities/connection_configuration.dart';
import 'package:pagashell/domain/entities/host.dart';
import 'package:pagashell/domain/entities/settings_tab.dart';
import 'package:pagashell/domain/terminal/terminal_recording.dart';
import 'package:pagashell/infrastructure/db/app_database.dart';
import 'package:pagashell/infrastructure/db/drift_host_repository.dart';
import 'package:pagashell/infrastructure/db/drift_settings_repository.dart';
import 'package:pagashell/infrastructure/storage/application_directories.dart';
import 'package:pagashell/presentation/settings/settings_page_layout.dart';
import 'package:pagashell/presentation/shell/workspace_visibility.dart';
import 'package:pagashell/presentation/terminal/terminal_recording.dart';
import 'package:pagashell/presentation/theme/app_theme.dart';
import 'package:path/path.dart' as p;

import 'support/fake_terminal_tools.dart';
import 'support/fixture_terminal.dart';
import 'support/in_memory_binding.dart';
import 'support/shadcn_test_app.dart';

class _Player implements TerminalPlayback {
  final times = <double>[];
  bool disposed = false;
  @override
  void dispose() => disposed = true;
  @override
  double get duration => 2;
  @override
  Future<TerminalFrame?> render(double seconds, {required bool restart}) async {
    times.add(seconds);
    return TerminalFrameFixture().writeText('Demo');
  }
}

class _Engine implements TerminalPlaybackEngine {
  final players = <_Player>[];

  @override
  Future<TerminalPlayback> openRecording(String path) async {
    if (path.endsWith('invalid.cast')) throw const FormatException();
    final player = _Player();
    players.add(player);
    return player;
  }
}

class _Library extends RecordingLibrary {
  _Library(RecordingRepository repo, _Engine engine)
    : super(
        repo,
        engine,
        () async => p.join(Directory.systemTemp.path, 'recordings'),
      );

  @override
  Future<bool> exists(String path) async => !path.endsWith('missing.cast');

  final folders = <String, Uri>{};
  @override
  Future<Uri?> containingFolder(String path) async => folders[path];
}

void main() {
  tearDown(Get.reset);
  test('录制目录和列表持久化，外部文件打开成功后才加入，移除与删除分离', () async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    final dir = await Directory.systemTemp.createTemp('paga-recordings-');
    addTearDown(() => dir.delete(recursive: true));
    final defaultFolder = p.join(dir.path, 'PagaShell', 'Recordings');
    final custom = p.join(dir.path, '回放 # 100%');
    RecordingLibrary create() => RecordingLibrary(
      DriftSettingsRepository(db),
      _Engine(),
      () => ApplicationDirectories.recordings(userHomeDirectory: dir.path),
    );
    final library = create();
    final first = await library.newPath();
    expect(p.dirname(first), defaultFolder);
    expect(p.basename(first), startsWith('PagaShell-'));
    expect(p.extension(first), '.cast');
    await File(first).writeAsString('a');
    await library.setDirectory(custom);
    final second = await library.newPath();
    expect(p.dirname(second), custom);
    await File(second).writeAsString('b');
    await Future.wait([library.started(first), library.started(second)]);
    expect(library.entries, hasLength(2));
    await library.remove(library.entries.first, deleteFile: true);
    expect(File(second).existsSync(), isTrue);
    await expectLater(library.open(first), throwsStateError);
    library.stopped(first);
    library.stopped(second);
    (await library.open(first)).dispose();
    expect(library.entries.last.external, isFalse);
    final invalid = await File(p.join(dir.path, 'invalid.cast')).create();
    await expectLater(library.open(invalid.path), throwsFormatException);
    expect(library.entries, hasLength(2));
    final external = await File(p.join(dir.path, 'third-party.cast')).create();
    (await library.open(external.path)).dispose();
    (await library.open(external.path)).dispose();
    final restored = create();
    await restored.load();
    expect(restored.directory.value, custom);
    expect(restored.entries.map((e) => e.path), [external.path, second, first]);
    expect(restored.entries.first.external, isTrue);
    expect(await restored.containingFolder(external.path), dir.uri);
    expect(await restored.containingFolder(second), Uri.directory(custom));
    expect(
      await restored.containingFolder(first),
      Uri.directory(defaultFolder),
    );
    expect(
      await restored.containingFolder(p.join(invalid.path, 'lost.cast')),
      isNull,
    );
    await expectLater(
      restored.remove(restored.entries.first, deleteFile: true),
      throwsStateError,
    );
    await restored.remove(restored.entries.first);
    expect(external.existsSync(), isTrue);
    await restored.remove(restored.entries.first, deleteFile: true);
    expect(File(second).existsSync(), isFalse);
    await File(first).delete();
    await expectLater(
      restored.open(first),
      throwsA(isA<PathNotFoundException>()),
    );
    expect(restored.entries.single.path, first);
    expect(
      await restored.containingFolder(first),
      Uri.directory(defaultFolder),
    );
    await Directory(defaultFolder).delete();
    expect(await restored.containingFolder(first), isNull);
    await restored.remove(restored.entries.single);
    await restored.setDirectory(null);
    final reset = create();
    await reset.load();
    expect(reset.directory.value, defaultFolder);
    expect(reset.entries, isEmpty);
  });

  testWidgets('回放菜单打开各记录的实际目录，录制中禁止移除，打开失败保留原记录', (tester) async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    final engine = _Engine();
    final library = _Library(DriftSettingsRepository(db), engine);
    final local = p.join(Directory.systemTemp.path, 'active.cast');
    final saved = p.join(Directory.systemTemp.path, 'saved.cast');
    final external = p.join(Directory.systemTemp.path, 'external.cast');
    library.folders[local] = Uri.directory(r'C:\用户\录制 # 100%', windows: true);
    library.folders[saved] = Uri.directory(
      '/Users/test/Recordings',
      windows: false,
    );
    library.folders[external] = Uri.directory(
      '/home/user/外部录制',
      windows: false,
    );
    await library.started(saved);
    library.stopped(saved);
    await library.started(local);
    (await library.open(external)).dispose();
    final entries = library.entries.toList();
    const channel = MethodChannel('plugins.flutter.io/url_launcher');
    final messenger = tester.binding.defaultBinaryMessenger;
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    await tester.pumpWidget(
      ShadcnTestApp(home: RecordingPage(library: library, active: true)),
    );
    await tester.pumpAndSettle();

    Future<void> openFolder(String path, {required bool success}) async {
      final calls = <MethodCall>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        return success;
      });
      await tester.tap(find.byKey(ValueKey('manage-$path')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('删除文件'), path == saved ? findsOneWidget : findsNothing);
      expect(find.text('从列表移除'), path == local ? findsNothing : findsOneWidget);
      if (path == saved) {
        expect(
          tester.getTopLeft(find.text('打开文件所在目录')).dy,
          lessThan(tester.getTopLeft(find.text('从列表移除')).dy),
        );
      }
      await tester.tap(find.text('打开文件所在目录'));
      await tester.pumpAndSettle();
      expect(calls.single.method, 'launch');
      expect(
        (calls.single.arguments as Map)['url'],
        library.folders[path].toString(),
      );
      expect(library.entries, entries);
      expect(library.isActive(local), isTrue);
      expect(engine.players, hasLength(1));
    }

    await openFolder(saved, success: true);
    await openFolder(local, success: true);
    expect(find.text('无法打开文件所在目录，请检查目录是否存在及访问权限'), findsNothing);
    await openFolder(external, success: false);
    expect(find.text('无法打开文件所在目录，请检查目录是否存在及访问权限'), findsOneWidget);
    await tester.pump(const Duration(seconds: 6));
    await tester.pumpAndSettle();
  });

  testWidgets('顶栏左右分流固定排布且不随侧栏宽度溢出，回放与免密部署一键直达并复用同一页签', (tester) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    final engine = _Engine();
    final library = _Library(DriftSettingsRepository(db), engine);
    await library.started('/local.cast');
    library.stopped('/local.cast');
    await library.started('/missing.cast');
    library.stopped('/missing.cast');
    await tester.pumpWidget(
      PagaShellApp(
        binding: InMemoryBinding(
          localTerminalEngine: FakeTerminalTools(),
          recordingsLibrary: library,
        ),
        platform: TargetPlatform.macOS,
      ),
    );
    await tester.pumpAndSettle();
    final sessions = Get.find<SessionController>();
    final settings = Get.find<SettingsController>();
    final toggle = find.byKey(const ValueKey('sidebar-toggle'));
    final forward = find.byKey(const ValueKey('global-forward-header-button'));
    final x11 = find.byKey(const ValueKey('global-x11-header-button'));
    final proxy = find.byKey(const ValueKey('global-proxy-header-button'));
    final deploy = find.byKey(
      const ValueKey('global-public-key-deploy-header-button'),
    );
    final agent = find.byKey(const ValueKey('agent-toggle'));
    final code = find.byKey(const ValueKey('open-code-projects'));
    final local = find.byKey(const ValueKey('open-local-terminal'));
    final transfer = find.byKey(const ValueKey('open-file-transfer'));
    final playback = find.byKey(const ValueKey('open-playback'));
    final appSettings = find.byKey(const ValueKey('app-settings-button'));
    final menu = find.byKey(const ValueKey('workspace-header-overflow'));

    void checkHeaderFixed() {
      expect(menu, findsNothing);
      final leftRects = [
        toggle,
        forward,
        x11,
        proxy,
        deploy,
      ].map(tester.getRect).toList();
      final rightRects = [
        agent,
        code,
        local,
        transfer,
        playback,
        appSettings,
      ].map(tester.getRect).toList();
      for (final rect in [...leftRects, ...rightRects]) {
        expect(rect.top, 4);
        expect(rect.size, const Size.square(28));
      }
      expect(leftRects.first.left, AppTheme.macWindowControlsWidth);
      for (var i = 1; i < leftRects.length; i++) {
        expect(leftRects[i].left, leftRects[i - 1].right);
      }
      final workbench = find.byKey(const ValueKey('open-workbench'));
      expect(
        leftRects.last.right,
        lessThanOrEqualTo(tester.getRect(workbench).left),
      );
      expect(x11.hitTestable(), findsOneWidget);
      for (var i = 1; i < rightRects.length; i++) {
        expect(rightRects[i].left, rightRects[i - 1].right);
      }
      expect(rightRects.last.right, 1280 - AppTheme.macWindowToolbarRightInset);
    }

    settings.sidebarWidth.value = 248;
    await tester.pumpAndSettle();
    checkHeaderFixed();
    settings.sidebarWidth.value = 220;
    await tester.pumpAndSettle();
    checkHeaderFixed();
    await tester.tap(playback);
    await tester.pumpAndSettle();
    expect(sessions.activeSession?.kind, SessionKind.recordings);
    expect(Get.isDialogOpen, isFalse);
    final state = tester.state(find.byType(RecordingPage));
    expect(find.text('录制文件已不存在'), findsOneWidget);
    expect(find.text('local.cast'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('play-/local.cast')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text('暂停回放'), findsOneWidget);
    sessions.openSettings();
    settings.sidebarWidth.value = 248;
    await tester.pumpAndSettle();
    await tester.tap(playback);
    await tester.pumpAndSettle();
    expect(tester.state(find.byType(RecordingPage)), same(state));
    expect(find.text('继续播放'), findsOneWidget);
    expect(sessions.sessions, hasLength(2));
    await tester.tap(findAppIconButton('返回列表'));
    await tester.pumpAndSettle();
    expect(engine.players.single.disposed, isTrue);
    await tester.tap(find.byKey(const ValueKey('manage-/missing.cast')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('打开文件所在目录'), findsOneWidget);
    expect(find.text('删除文件'), findsNothing);
    await tester.tap(find.text('从列表移除'));
    await tester.pumpAndSettle();
    expect(library.entries.single.path, '/local.cast');
    settings.sidebarWidth.value = 200;
    await tester.pumpAndSettle();
    checkHeaderFixed();
    await tester.tap(deploy);
    await tester.pumpAndSettle();
    expect(sessions.activeSession?.kind, SessionKind.publicKeyDeploy);
    await sessions.closeAll();
    await tester.pumpAndSettle();
    expect(sessions.sessions, isEmpty);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('终端预览、断开行为和录制目录分卡显示，恢复默认目录不影响历史列表', (tester) async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    final library = _Library(DriftSettingsRepository(db), _Engine());
    final custom = p.join(Directory.systemTemp.path, 'my-recordings');
    await library.setDirectory(custom);
    await library.started(p.join(custom, 'previous.cast'));
    library.stopped(p.join(custom, 'previous.cast'));
    await tester.pumpWidget(
      PagaShellApp(binding: InMemoryBinding(recordingsLibrary: library)),
    );
    await tester.pumpAndSettle();
    Get.find<SessionController>().openSettings(tab: SettingsTab.terminal);
    await tester.pumpAndSettle();
    Rect cardFor(Finder child) => tester.getRect(
      find.ancestor(of: child, matching: find.byType(SettingsSectionCard)),
    );
    final appearance = cardFor(find.text('终端配色'));
    final disconnect = cardFor(
      find.byKey(const ValueKey('close-terminal-on-disconnect')),
    );
    final recording = cardFor(find.text(custom));
    expect(disconnect.top - appearance.bottom, closeTo(16, 0.01));
    expect(recording.top - disconnect.bottom, closeTo(16, 0.01));
    expect(disconnect.width, appearance.width);
    expect(recording.width, appearance.width);
    expect(find.text(custom), findsOneWidget);
    expect(
      find.byKey(const ValueKey('recording-directory-choose')),
      findsOneWidget,
    );
    final reset = find.byKey(const ValueKey('recording-directory-reset'));
    await tester.ensureVisible(reset);
    await tester.pumpAndSettle();
    await tester.tap(reset);
    await tester.pumpAndSettle();
    expect(
      find.text(p.join(Directory.systemTemp.path, 'recordings')),
      findsOneWidget,
    );
    expect(await DriftSettingsRepository(db).readRecordingDirectory(), isNull);
    expect(library.entries.single.path, p.join(custom, 'previous.cast'));
    await tester.pumpWidget(const SizedBox());
  });

  test('Telnet 随服务入库和导出，不接受身份、密码或网关', () async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    final repo = DriftHostRepository(db);
    const type = ServiceType.telnet;
    final host = Host(
      id: type.name,
      name: type.label,
      hostname: '::1',
      serviceType: type,
      port: type.defaultPort,
      username: '',
    );
    await repo.upsert(host);
    expect(host.isDesktop || host.isSsh, isFalse);
    expect(
      host.copyWith(hostname: 'user:pass@host').hasValidServiceAuth,
      isFalse,
    );
    expect(host.copyWith(port: 0).hasValidServiceAuth, isFalse);
    expect(host.copyWith(port: 65536).hasValidServiceAuth, isFalse);
    expect(host.copyWith(identityId: 'identity').hasValidServiceAuth, isFalse);
    expect(host.copyWith(gatewayId: 'gateway').hasValidServiceAuth, isFalse);
    expect(
      ConnectionConfiguration(
        services: [host],
        hostSecrets: {host.id: 'secret'},
      ).validate,
      throwsA(isA<ConfigurationException>()),
    );
    final data = ConnectionConfiguration(services: await repo.getAll())
        .toJson();
    expect(data['version'], 7);
    final roundTrip = ConnectionConfiguration.fromJson(data);
    expect(
      {for (final h in roundTrip.services) h.serviceType: h.address},
      {ServiceType.telnet: '[::1]:23'},
    );
  });

  testWidgets('playback is read only and pauses when hidden', (tester) async {
    final player = _Player();
    final visible = ValueNotifier(true);
    addTearDown(visible.dispose);
    Widget playback({required bool active}) => ShadcnTestApp(
      home: WorkspaceVisibility(
        notifier: visible,
        child: PlaybackView(player: player, active: active),
      ),
    );
    await tester.pumpWidget(playback(active: true));
    await tester.pump(const Duration(milliseconds: 120));
    final view = tester.widget<TerminalView>(find.byType(TerminalView));
    expect(view.readOnly, isTrue);
    expect(view.autoResize, isFalse);
    expect(view.terminal.onOutput, isNull);
    await tester.tap(find.text('暂停回放'));
    await tester.pump();
    final paused = player.times.length;
    await tester.pump(const Duration(milliseconds: 150));
    expect(player.times, hasLength(paused));
    await tester.tap(find.text('继续播放'));
    await tester.pump(const Duration(milliseconds: 80));
    expect(player.times.length, greaterThan(paused));
    visible.value = false;
    final minimized = player.times.length;
    await tester.pump(const Duration(milliseconds: 150));
    expect(player.times, hasLength(minimized));
    visible.value = true;
    await tester.pump();
    await tester.tap(find.text('继续播放'));
    await tester.pump(const Duration(milliseconds: 80));
    expect(player.times.length, greaterThan(minimized));
    await tester.pumpWidget(playback(active: false));
    final hidden = player.times.length;
    await tester.pump(const Duration(milliseconds: 150));
    expect(player.times, hasLength(hidden));
    await tester.pumpWidget(const SizedBox());
  });
}
