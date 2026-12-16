import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:pagashell/app.dart';
import 'package:pagashell/application/hosts/host_controller.dart';
import 'package:pagashell/application/identities/identity_controller.dart';
import 'package:pagashell/application/session/recording_library.dart';
import 'package:pagashell/application/session/session.dart';
import 'package:pagashell/application/session/session_controller.dart';
import 'package:pagashell/application/session/session_layout.dart';
import 'package:pagashell/application/settings/app_shortcuts.dart';
import 'package:pagashell/application/settings/settings_controller.dart';
import 'package:pagashell/domain/entities/app_theme_mode.dart';
import 'package:pagashell/domain/entities/host.dart';
import 'package:pagashell/domain/entities/shortcut_chord.dart';
import 'package:pagashell/domain/entities/terminal_appearance.dart';
import 'package:pagashell/domain/ssh/crontab.dart';
import 'package:pagashell/domain/ssh/docker_manager.dart';
import 'package:pagashell/domain/ssh/firewall.dart';
import 'package:pagashell/domain/ssh/host_key.dart';
import 'package:pagashell/domain/ssh/network_ports.dart';
import 'package:pagashell/domain/ssh/process_manager.dart';
import 'package:pagashell/domain/ssh/server_status.dart';
import 'package:pagashell/domain/ssh/ssh_engine.dart';
import 'package:pagashell/domain/terminal/terminal_history.dart';
import 'package:pagashell/domain/terminal/terminal_recording.dart';
import 'package:pagashell/presentation/components/app_icon_button.dart';
import 'package:pagashell/presentation/components/app_text_form_field.dart';
import 'package:pagashell/presentation/sftp/file_browser_pane.dart';
import 'package:pagashell/presentation/shell/command_palette.dart';
import 'package:pagashell/presentation/terminal/docker_manager_panel.dart';
import 'package:pagashell/presentation/terminal/terminal_appearance_style.dart';
import 'package:pagashell/presentation/theme/app_theme.dart';
import 'package:pagashell/terminal/src/ui/render.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import 'support/docker_fixture.dart';
import 'support/fake_sftp_session.dart';
import 'support/fake_terminal_tools.dart';
import 'support/fixture_terminal.dart';
import 'support/in_memory_binding.dart';
import 'support/network_ports_fixture.dart';
import 'support/process_fixture.dart';
import 'support/server_status_fixture.dart';
import 'support/shadcn_test_app.dart';

class _DockerLogs implements DockerLogSession {
  final chunks = StreamController<String>();

  @override
  Stream<String> get output => chunks.stream;

  @override
  Future<void> close() => chunks.close();
}

class _Session extends FakeSftpSession
    implements
        CrontabSource,
        FirewallSource,
        ServerStatusSource,
        ProcessManagerSource,
        NetworkPortsSource,
        DockerManagerSource,
        DockerLogsSource,
        DockerContainerActions,
        DockerImageActions,
        TerminalDirectorySource,
        TerminalHistorySource {
  Future<String?>? terminalDirectory;
  List<String> history = const [];
  Completer<TerminalHistorySnapshot>? historyGate;
  int historyReads = 0;

  @override
  Future<FirewallSnapshot> readFirewall() async => const FirewallSnapshot(
    backend: FirewallBackend.ufw,
    state: FirewallServiceState.active,
  );

  @override
  Future<void> addFirewallRules(
    FirewallBackend backend,
    List<FirewallRuleInput> rules,
  ) => throw UnimplementedError();
  @override
  Future<void> deleteFirewallRule(FirewallRule rule) =>
      throw UnimplementedError();
  @override
  Future<void> runFirewallServiceAction(
    FirewallBackend backend,
    FirewallServiceAction action,
  ) => throw UnimplementedError();

  String crontab = '';
  int cronReads = 0;
  int cronWrites = 0;
  Completer<CrontabSnapshot>? cronGate;

  CrontabSnapshot get table => CrontabSnapshot(
    content: crontab,
    login: 'rocky',
    serverTime: DateTime.utc(2026, 12, 16, 11, 30),
    zone: 'CST +0800',
  );

  @override
  Future<CrontabSnapshot> readCrontab() async {
    cronReads++;
    return cronGate?.future ?? Future.value(table);
  }

  @override
  Future<CrontabSnapshot> writeCrontab({
    required String expected,
    required String content,
  }) async {
    if (expected != crontab) {
      throw const SshEngineException('远端定时任务已变更，请刷新后重新编辑');
    }
    cronWrites++;
    crontab = content;
    return table;
  }

  @override
  Future<String?> readTerminalDirectory() async => await terminalDirectory;

  @override
  Future<TerminalHistorySnapshot> readTerminalHistory() async {
    historyReads++;
    if (historyGate case final gate?) return gate.future;
    return TerminalHistorySnapshot(
      shell: 'bash',
      entries: [
        for (final command in history) TerminalHistoryEntry(command: command),
      ],
    );
  }

  int portReads = 0;
  Object? portsFailure;
  bool portsLimited = false;

  @override
  Future<NetworkPortsSnapshot> readNetworkPorts() async {
    portReads++;
    if (portsFailure case final failure?) throw failure;
    return networkPortsFixture(limited: portsLimited);
  }

  Future<DockerActionResult> Function(DockerImageAction, DockerResource?)?
  imageActionHandler;
  List<DockerResource>? imageResources;

  @override
  Future<DockerActionResult> runDockerImageAction(
    DockerImageAction action, {
    DockerResource? image,
  }) async => imageActionHandler == null
      ? const DockerActionResult()
      : imageActionHandler!(action, image);

  Future<DockerActionResult> Function(
    DockerResource,
    DockerContainerAction,
    String?,
    bool,
  )?
  actionHandler;

  @override
  Future<DockerActionResult> runDockerContainerAction(
    DockerResource resource,
    DockerContainerAction action, {
    String? targetImage,
    bool forcePull = false,
  }) async => actionHandler == null
      ? const DockerActionResult()
      : actionHandler!(resource, action, targetImage, forcePull);
  final dockerReads = <DockerResourceKind>[];
  final dockerDetailReads = <DockerResource>[];
  Object? dockerFailure;
  Object? dockerDetailFailure;
  Completer<List<DockerResource>>? dockerGate;
  Completer<DockerDetails>? dockerDetailsGate;
  List<DockerResource>? containerResources;
  Future<DockerDetails> Function(DockerResource)? dockerDetailsReader;
  final dockerLogs = <(DockerResource, _DockerLogs)>[];

  @override
  Future<DockerLogSession> openDockerLogs(DockerResource container) async {
    final logs = _DockerLogs();
    dockerLogs.add((container, logs));
    return logs;
  }

  @override
  Future<List<DockerResource>> readDockerResources(
    DockerResourceKind kind,
  ) async {
    dockerReads.add(kind);
    if (dockerFailure case final failure?) throw failure;
    if (dockerGate case final gate?) return gate.future;
    if (kind == DockerResourceKind.image && imageResources != null) {
      return imageResources!;
    }
    if (kind == DockerResourceKind.container && containerResources != null) {
      return containerResources!;
    }
    return [
      dockerResource(kind: kind),
      if (kind == DockerResourceKind.container)
        dockerResource(
          id: 'b'.padRight(64, 'b'),
          name: 'stopped-worker',
          fields: {
            DockerField.image: 'worker:v1',
            DockerField.state: 'exited',
            DockerField.status: 'Exited (0) 1 hour ago',
          },
        ),
    ];
  }

  @override
  Future<DockerDetails> readDockerDetails(DockerResource resource) async {
    dockerDetailReads.add(resource);
    if (dockerDetailFailure case final failure?) throw failure;
    if (dockerDetailsGate case final gate?) return gate.future;
    if (dockerDetailsReader case final reader?) return reader(resource);
    return dockerDetails(resource);
  }

  final output = StreamController<String>();
  final written = <String>[];
  final sizes = <(int, int)>[];
  TerminalFrameFixture? fixture;
  int samples = 0;
  int processReads = 0;
  final terminated = <RemoteProcess>[];
  Object? terminationFailure;
  List<RemoteProcess>? processList;
  final detailsRead = <RemoteProcess>[];
  Completer<ProcessDetails>? detailsGate;
  Object? detailsFailure;

  @override
  Future<ProcessDetails> readProcessDetails(RemoteProcess process) async {
    detailsRead.add(process);
    if (detailsFailure case final failure?) throw failure;
    if (detailsGate case final gate?) return gate.future;
    return processDetails(process: process);
  }

  @override
  Future<ProcessSnapshot> readProcesses() async {
    processReads++;
    return processSnapshot(
      time: 1000 + processReads * 3,
      processes: processList,
    );
  }

  @override
  Future<void> terminateProcess(RemoteProcess process) async {
    terminated.add(process);
    if (terminationFailure case final failure?) throw failure;
  }

  @override
  Stream<TerminalFrame> startTerminalShell({
    required int cols,
    required int rows,
    int scrollback = 10000,
  }) {
    shellStarts++;
    fixture = TerminalFrameFixture(
      columns: cols,
      rows: rows,
      scrollback: scrollback,
    );
    return fixture!.decode(output.stream);
  }

  @override
  void resizeTerminal(int width, int height) {
    sizes.add((width, height));
    fixture?.resize(width, height);
    if (!output.isClosed) output.add('');
  }

  @override
  void write(String data) => written.add(data);

  Completer<void>? statusGate;

  @override
  Future<ServerStatusSample> readServerStatus() async {
    samples++;
    if (statusGate case final gate?) await gate.future;
    return statusSample(
      systemRelease: 'Ubuntu 24.04 LTS',
      uptime: 1000 + samples * 3,
      cpu: 1000 + samples * 100,
      idle: 800 + samples * 40,
    );
  }

  @override
  Future<void> close() async {
    unawaited(output.close());
    for (final (_, logs) in dockerLogs) {
      unawaited(logs.close());
    }
    await super.close();
  }
}

class _RecordingLibrary extends RecordingLibrary {
  _RecordingLibrary(FakeTerminalTools tools)
    : super(tools, tools, () async => '/recordings');

  @override
  Future<String> newPath() async => '/recordings/test.cast';
}

class _RecordableSession extends _Session implements TerminalRecorder {
  int starts = 0;
  int stops = 0;

  @override
  Future<void> startRecording(String path, int columns, int rows) async {
    starts++;
  }

  @override
  Future<void> stopRecording() async {
    stops++;
  }
}

class _Engine implements SshEngine {
  _Session? nextSession;
  final sessions = <_Session>[];
  final logins = <(Host, SshCredentials)>[];
  Completer<void>? nextConnection;
  Object? nextDockerShellFailure;
  final actions = <(DockerResource, DockerContainerAction, String?, bool)>[];
  final imageActions = <(DockerImageAction, DockerResource?)>[];
  Completer<DockerActionResult>? actionGate;
  Object? actionFailure;

  @override
  Future<SshEngineSession> connect(
    Host host,
    SshCredentials credentials, {
    HostKeyVerifier? verifyHostKey,
    Future<void>? cancelled,
    SshGateway? gateway,
  }) async {
    logins.add((host, credentials));
    final gate = nextConnection;
    nextConnection = null;
    if (gate != null) await gate.future;
    final session = nextSession ?? _Session();
    nextSession = null;
    session.imageActionHandler = (action, image) async {
      imageActions.add((action, image));
      if (actionFailure case final failure?) throw failure;
      if (actionGate case final gate?) await gate.future;
      final existing =
          sessions
              .map((session) => session.imageResources)
              .whereType<List<DockerResource>>()
              .firstOrNull ??
          [dockerResource(kind: DockerResourceKind.image)];
      final updated = existing
          .where(
            (item) => switch (action) {
              DockerImageAction.delete => item.id != image!.id,
              DockerImageAction.pruneUntagged =>
                !item.isUntaggedImage || item.imageInUse != false,
              DockerImageAction.pruneUnused => item.imageInUse != false,
            },
          )
          .toList();
      for (final target in sessions) {
        target.imageResources = updated;
      }
      return const DockerActionResult();
    };
    session.actionHandler = (resource, action, image, force) async {
      actions.add((resource, action, image, force));
      if (actionFailure case final failure?) throw failure;
      if (actionGate case final gate?) await gate.future;
      final existing =
          sessions
              .map((session) => session.containerResources)
              .whereType<List<DockerResource>>()
              .firstOrNull ??
          [
            dockerResource(),
            dockerResource(
              id: 'b'.padRight(64, 'b'),
              name: 'stopped-worker',
              fields: {
                DockerField.image: 'worker:v1',
                DockerField.state: 'exited',
                DockerField.status: 'Exited (0)',
              },
            ),
          ];
      final updated = <DockerResource>[
        for (final item in existing)
          if (item.id != resource.id)
            item
          else if (action != DockerContainerAction.delete)
            dockerResource(
              id: action == DockerContainerAction.upgrade
                  ? 'c'.padRight(64, 'c')
                  : item.id,
              name: item.name,
              fields: {
                ...item.fields,
                DockerField.state: action == DockerContainerAction.stop
                    ? 'exited'
                    : 'running',
                DockerField.status: action == DockerContainerAction.stop
                    ? 'Exited (0)'
                    : 'Up',
                DockerField.image: ?image,
              },
            ),
      ];
      for (final target in sessions) {
        target.containerResources = updated;
      }
      return const DockerActionResult();
    };
    session.dockerShellFailure = nextDockerShellFailure;
    nextDockerShellFailure = null;
    sessions.add(session);
    return session;
  }
}

const _host = Host(id: 'one', name: 'Linux server', hostname: 'example.test');
const _credentials = SshCredentials.password('test-only', username: 'rocky');
const _captureDir = String.fromEnvironment('PAGASHELL_CAPTURE_DIR');

Future<void> _capture(WidgetTester tester, GlobalKey key, String name) async {
  if (_captureDir.isEmpty) return;
  final boundary =
      key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
  await tester.runAsync(() async {
    final image = await boundary.toImage();
    try {
      final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
      await Directory(_captureDir).create(recursive: true);
      await File('$_captureDir/$name.png')
          .writeAsBytes(bytes!.buffer.asUint8List());
    } finally {
      image.dispose();
    }
  });
}

Finder _button(String name) => find.byKey(ValueKey('terminal-$name'));

Future<void> _toolKey(
  WidgetTester tester,
  AppShortcut command,
  TargetPlatform platform, {
  bool repeat = false,
}) async {
  final bindings = Get.find<SettingsController>().shortcutBindings(platform);
  final chord = bindings.effective(command).single;
  final modifiers = [
    if (chord.has(ShortcutChord.meta)) LogicalKeyboardKey.metaLeft,
    if (chord.has(ShortcutChord.control)) LogicalKeyboardKey.controlLeft,
    if (chord.has(ShortcutChord.alt)) LogicalKeyboardKey.altLeft,
    if (chord.has(ShortcutChord.shift)) LogicalKeyboardKey.shiftLeft,
  ];
  for (final mod in modifiers) {
    await tester.sendKeyDownEvent(mod);
  }
  final key = LogicalKeyboardKey(chord.keyId);
  await tester.sendKeyDownEvent(key);
  if (repeat) {
    await tester.pump();
    await tester.sendKeyRepeatEvent(key);
  }
  await tester.sendKeyUpEvent(key);
  for (final mod in modifiers.reversed) {
    await tester.sendKeyUpEvent(mod);
  }
  await tester.pumpAndSettle();
}

Finder _pane(String id) => find.byKey(ValueKey('terminal-pane-$id'));

AppIcons _refreshIcon(WidgetTester tester, Finder button) => tester
    .widget<AppIcon>(
      find.descendant(of: button, matching: find.byType(AppIcon)),
    )
    .icon;

Future<void> _dockerMenu(WidgetTester tester, DockerResource resource) async {
  await tester.tap(find.byKey(ValueKey('docker-more-${resource.identity}')));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 400));
}

Future<void> _dockerTerminal(
  WidgetTester tester,
  DockerResource resource,
) async {
  await _dockerMenu(tester, resource);
  await tester.tap(find.widgetWithText(shadcn.MenuButton, '终端'.tr));
  await tester.pumpAndSettle();
}

Finder _terminal(SessionController controller, String id) =>
    find.byWidgetPredicate(
      (widget) =>
          widget is TerminalView &&
          identical(
            widget.terminal,
            controller.sessions
                .firstWhere((session) => session.id == id)
                .terminal,
          ),
    );

Future<(SessionController, _Engine, GlobalKey)> _mount(
  WidgetTester tester, {
  TargetPlatform platform = TargetPlatform.windows,
}) async {
  tester.view.physicalSize = const Size(1440, 900);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  final engine = _Engine();
  final captureKey = GlobalKey();
  await tester.pumpWidget(
    RepaintBoundary(
      key: captureKey,
      child: PagaShellApp(
        binding: InMemoryBinding(sshEngine: engine),
        platform: platform,
      ),
    ),
  );
  await tester.pumpAndSettle();
  Get.find<SettingsController>().sidebarVisible.value = false;
  await tester.pumpAndSettle();
  return (Get.find<SessionController>(), engine, captureKey);
}

void main() {
  setUpAll(() async {
    if (_captureDir.isEmpty) return;
    for (final entry in {
      'packages/shadcn_flutter/GeistSans':
          'packages/shadcn_flutter/lib/fonts/Geist-Regular.otf',
      'packages/shadcn_flutter/LucideIcons':
          'packages/shadcn_flutter/lib/icons/LucideIcons.ttf',
      'packages/shadcn_flutter/RadixIcons':
          'packages/shadcn_flutter/lib/icons/RadixIcons.otf',
      'Cascadia Mono': 'assets/fonts/CascadiaMono-Regular.ttf',
      'JetBrains Mono': 'assets/fonts/JetBrainsMono-Regular.ttf',
    }.entries) {
      await (FontLoader(
        entry.key,
      )..addFont(rootBundle.load(entry.value))).load();
    }
    final cjk = File('/System/Library/Fonts/STHeiti Light.ttc');
    if (cjk.existsSync()) {
      await (FontLoader(
        'PingFang SC',
      )..addFont(cjk.readAsBytes().then(ByteData.sublistView))).load();
    }
  });

  tearDown(() {
    Get.reset();
    Get.locale = null;
    Get.fallbackLocale = null;
    Get.clearTranslations();
  });

  for (final platform in [
    TargetPlatform.macOS,
    TargetPlatform.windows,
    TargetPlatform.linux,
  ]) {
    testWidgets('SSH 工具快捷键在当前窗格切换、聚焦、关闭，不向远端发送按键 $platform', (tester) async {
      final (controller, engine, captureKey) = await _mount(
        tester,
        platform: platform,
      );
      final id = await controller.open(_host, _credentials);
      await tester.pumpAndSettle();
      final session = engine.sessions.single;
      final terminal = tester
          .widget<TerminalView>(_terminal(controller, id))
          .focusNode!;
      terminal.requestFocus();
      await tester.pumpAndSettle();
      final history = session.historyGate =
          Completer<TerminalHistorySnapshot>();
      final cron = session.cronGate = Completer<CrontabSnapshot>();
      Finder field(String key) => find.descendant(
        of: find.byKey(ValueKey(key)),
        matching: find.byType(EditableText),
      );
      for (final (command, key) in [
        (AppShortcut.terminalHistory, 'terminal-history-search'),
        (AppShortcut.processes, 'process-manager-search'),
        (AppShortcut.terminalHistory, 'terminal-history-search'),
        (AppShortcut.docker, 'docker-search-container'),
        (AppShortcut.networkPorts, 'network-ports-search'),
        (AppShortcut.firewall, 'firewall-search'),
        (AppShortcut.crontab, 'crontab-search'),
      ]) {
        await _toolKey(tester, command, platform, repeat: true);
        expect(field(key), findsOneWidget, reason: command.name);
        expect(
          tester.widget<EditableText>(field(key)).focusNode.hasPrimaryFocus,
          isTrue,
          reason: command.name,
        );
      }
      expect(session.historyReads, 1);
      history.complete(
        const TerminalHistorySnapshot(shell: 'bash', entries: []),
      );
      expect(session.cronReads, 1);
      await tester.enterText(field('crontab-search'), 'backup');
      session.crontab = '@daily /opt/backup\n0 * * * * echo test\n';
      cron.complete(session.table);
      await tester.pumpAndSettle();
      expect(find.text('/opt/backup'), findsOneWidget);
      expect(find.text('echo test'), findsNothing);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.text('echo test'), findsOneWidget);
      expect(
        tester
            .widget<EditableText>(field('crontab-search'))
            .focusNode
            .hasPrimaryFocus,
        isTrue,
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(terminal.hasPrimaryFocus, isTrue);
      await tester.tap(find.byKey(const ValueKey('crontab-close')));
      await tester.pumpAndSettle();
      expect(field('crontab-search'), findsNothing);
      expect(terminal.hasPrimaryFocus, isTrue);
      await _toolKey(tester, AppShortcut.serverStatus, platform);
      expect(find.byKey(const ValueKey('server-status-close')), findsOneWidget);
      await _toolKey(tester, AppShortcut.quickCommands, platform);
      expect(
        tester
            .widget<EditableText>(field('quick-commands-search'))
            .focusNode
            .hasPrimaryFocus,
        isTrue,
      );
      if (platform == TargetPlatform.macOS) {
        await _capture(tester, captureKey, 'ssh-tools-status-quick');
      }
      await _toolKey(tester, AppShortcut.quickCommands, platform);
      expect(field('quick-commands-search'), findsNothing);
      await _toolKey(tester, AppShortcut.serverStatus, platform);
      expect(find.byKey(const ValueKey('server-status-close')), findsNothing);
      expect(terminal.hasPrimaryFocus, isTrue);
      expect(session.written, isEmpty);
      // 五个运维面板共用一条独立采集连接，不计入交互窗格。
      expect(engine.sessions.where((s) => s.shellStarts == 0), hasLength(1));
      await _toolKey(
        tester,
        AppShortcut.splitHorizontal,
        platform,
        repeat: true,
      );
      expect(controller.tabs.single.sessionIds, hasLength(2));
      await _toolKey(tester, AppShortcut.splitVertical, platform);
      expect(controller.tabs.single.sessionIds, hasLength(3));
      await Get.find<SettingsController>().updateShortcut(
        AppShortcut.inputSync,
        ShortcutChord(LogicalKeyboardKey.f8.keyId, 0),
      );
      final tabId = controller.tabs.single.id;
      expect(controller.isInputSyncEnabled(tabId), isFalse);
      await _toolKey(tester, AppShortcut.inputSync, platform, repeat: true);
      expect(controller.isInputSyncEnabled(tabId), isTrue);
      await _toolKey(tester, AppShortcut.inputSync, platform);
      expect(controller.isInputSyncEnabled(tabId), isFalse);
      await _toolKey(tester, AppShortcut.fileTransfer, platform);
      expect(controller.activeSession!.kind, SessionKind.fileTransfer);
      expect(engine.sessions.every((s) => s.written.isEmpty), isTrue);
      await tester.runAsync(controller.closeAll);
      await tester.pumpAndSettle();
    }, variant: TargetPlatformVariant.only(platform));

    testWidgets('SSH 工具录制默认快捷键确认后开始，再按一次停止，不发送远端输入 $platform', (tester) async {
      final (controller, engine, _) = await _mount(tester, platform: platform);
      Get.put<RecordingLibrary>(_RecordingLibrary(FakeTerminalTools()));
      final source = _RecordableSession();
      engine.nextSession = source;
      final id = await controller.open(_host, _credentials);
      await tester.pumpAndSettle();
      await tester.tap(_terminal(controller, id));
      await tester.pumpAndSettle();
      final shortcut = platform == TargetPlatform.macOS
          ? '⇧⌘M'
          : 'Ctrl + Shift + M';
      AppIconButton button() => tester.widget<AppIconButton>(_button('record'));
      expect(button().shortcutLabel, shortcut);
      expect(button().tooltip, '录制当前窗格'.tr);

      await _toolKey(tester, AppShortcut.recording, platform, repeat: true);
      expect(source.starts, 0);
      await tester.tap(find.text('开始录制'.tr));
      await tester.pumpAndSettle();
      expect(controller.isRecording(id), isTrue);
      expect(source.starts, 1);
      expect(button().tooltip, '停止录制'.tr);
      expect(button().shortcutLabel, shortcut);

      await _toolKey(tester, AppShortcut.recording, platform, repeat: true);
      expect(controller.isRecording(id), isFalse);
      expect(source.stops, 1);
      expect(find.text('开始录制'.tr), findsNothing);
      expect(find.text('录制已保存'.tr), findsOneWidget);
      expect(button().tooltip, '录制当前窗格'.tr);
      expect(source.written, isEmpty);
      await tester.pump(const Duration(seconds: 6));
      await tester.pumpAndSettle();
      await tester.runAsync(controller.closeAll);
      await tester.pumpAndSettle();
    }, variant: TargetPlatformVariant.only(platform));
  }

  testWidgets('SSH 工具录制快捷键保留确认步骤，取消后没有录制或远端输入', (tester) async {
    final (controller, engine, _) = await _mount(tester);
    Get.put<RecordingLibrary>(_RecordingLibrary(FakeTerminalTools()));
    final source = _RecordableSession();
    engine.nextSession = source;
    final id = await controller.open(_host, _credentials);
    await tester.pumpAndSettle();
    final button = _button('record');
    await Get.find<SettingsController>().updateShortcut(
      AppShortcut.recording,
      ShortcutChord(LogicalKeyboardKey.f8.keyId, 0),
    );
    await tester.tap(_terminal(controller, id));
    await tester.pumpAndSettle();
    expect(tester.widget<AppIconButton>(button).shortcutLabel, 'F8');
    await _toolKey(
      tester,
      AppShortcut.recording,
      TargetPlatform.windows,
      repeat: true,
    );
    expect(find.text('开始录制'.tr), findsOneWidget);
    expect(source.starts, 0);
    await tester.tap(find.text('取消'.tr));
    await tester.pumpAndSettle();
    expect(find.text('开始录制'.tr), findsNothing);
    expect(source.starts, 0);
    expect(source.written, isEmpty);
    await tester.runAsync(controller.closeAll);
    await tester.pumpAndSettle();
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  testWidgets('SSH 工具改键即时更新提示，避开侧栏及弹窗，窄窗口可从更多工具打开', (tester) async {
    final (controller, engine, captureKey) = await _mount(tester);
    final id = await controller.open(_host, _credentials);
    await tester.pumpAndSettle();
    final settings = Get.find<SettingsController>();
    final button = _button('toolbar-crontab');
    expect(
      tester.widget<AppIconButton>(button).shortcutLabel,
      'Ctrl + Shift + Y',
    );
    await settings.updateShortcut(
      AppShortcut.crontab,
      ShortcutChord(LogicalKeyboardKey.f8.keyId, 0),
    );
    settings.sidebarVisible.value = true;
    await tester.pumpAndSettle();
    expect(tester.widget<AppIconButton>(button).shortcutLabel, 'F8');
    await tester.enterText(find.byKey(const ValueKey('sidebar-search')), 'ssh');
    await tester.sendKeyEvent(LogicalKeyboardKey.f8);
    await tester.pumpAndSettle();
    expect(engine.sessions.single.cronReads, 0);
    settings.sidebarVisible.value = false;
    await tester.pumpAndSettle();
    await tester.tap(_terminal(controller, id));
    await _toolKey(
      tester,
      AppShortcut.crontab,
      TargetPlatform.windows,
      repeat: true,
    );
    expect(engine.sessions.single.cronReads, 1);
    await tester.tap(find.byKey(const ValueKey('crontab-create')));
    await tester.pumpAndSettle();
    await _toolKey(tester, AppShortcut.processes, TargetPlatform.windows);
    expect(find.byKey(const ValueKey('cron-command')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('cron-cancel')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('crontab-close')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('crontab-close')));
    await tester.pumpAndSettle();
    await settings.updateShortcut(AppShortcut.crontab, ShortcutChord.unbound);
    await tester.pumpAndSettle();
    expect(tester.widget<AppIconButton>(button).shortcutLabel, isEmpty);
    await _toolKey(tester, AppShortcut.splitHorizontal, TargetPlatform.windows);
    tester.view.physicalSize = const Size(535, 720);
    await tester.pumpAndSettle();
    await tester.tap(_button('toolbar-more'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await _capture(tester, captureKey, 'ssh-tools-more');
    await tester.tap(find.widgetWithText(shadcn.MenuButton, '定时任务'.tr));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('crontab-close')), findsOneWidget);
    await tester.runAsync(controller.closeAll);
    await tester.pumpAndSettle();
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  testWidgets('调整窗口大小只改变前台标签，切回时原终端跟随新尺寸', (tester) async {
    final (controller, _, _) = await _mount(tester);
    final first = await controller.open(_host, _credentials);
    await tester.pumpAndSettle();
    final firstView = tester.state<TerminalViewState>(
      _terminal(controller, first),
    );
    final oldSize = firstView.renderTerminal.size;

    final second = await controller.open(_host, _credentials);
    await tester.pumpAndSettle();
    final secondView = tester.state<TerminalViewState>(
      _terminal(controller, second),
    );
    tester.view.physicalSize = const Size(1120, 760);
    await tester.pumpAndSettle();
    final resized = secondView.renderTerminal.size;
    expect(resized.width, lessThan(oldSize.width));
    expect(firstView.renderTerminal.size, oldSize);

    controller.activate(first);
    await tester.pumpAndSettle();
    expect(
      tester.state<TerminalViewState>(_terminal(controller, first)),
      same(firstView),
    );
    expect(firstView.renderTerminal.size, resized);
  });

  testWidgets('定时任务只读取当前窗格，切换窗格后不能向旧目标写入', (tester) async {
    final (controller, engine, _) = await _mount(tester);
    final first = await controller.open(_host, _credentials);
    await tester.pumpAndSettle();
    final source = engine.sessions.single..crontab = '@daily echo original\n';
    final gate = source.cronGate = Completer<CrontabSnapshot>();
    await tester.tap(_button('toolbar-crontab'));
    await tester.pumpAndSettle();
    final refresh = find.byKey(const ValueKey('crontab-refresh'));
    expect(_refreshIcon(tester, refresh), AppIcons.hourglass);
    expect(source.cronReads, 1);
    source.cronGate = null;
    gate.complete(source.table);
    await tester.pumpAndSettle();
    expect(_refreshIcon(tester, refresh), AppIcons.refreshCw);
    await tester.tap(_button('split-horizontal'));
    await tester.pumpAndSettle();
    expect(engine.sessions, hasLength(2));
    final second = engine.sessions.last;
    final secondId = controller.activeSessionId.value!;
    expect(second.cronReads, 1);
    expect(find.text('echo original'), findsNothing);
    await tester.tap(find.byKey(const ValueKey('crontab-create')));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey('cron-command')),
      'echo second',
    );
    controller.activate(first);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('cron-save')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('cron-save-error')), findsOneWidget);
    expect(second.cronWrites, 0);
    expect(source.cronWrites, 0);
    await tester.tap(find.byKey(const ValueKey('cron-cancel')));
    await tester.pumpAndSettle();
    expect(find.text('echo original'), findsOneWidget);
    await tester.tap(_button('toolbar-status'));
    await tester.pumpAndSettle();
    controller.activate(secondId);
    await tester.pumpAndSettle();
    expect(second.cronReads, 1);
    expect(tester.takeException(), isNull);
    await tester.tap(_button('toolbar-crontab'));
    await tester.pumpAndSettle();
    expect(second.cronReads, 2);
    expect(find.text('echo original'), findsNothing);
    await tester.runAsync(controller.closeAll);
    await tester.pumpAndSettle();
  });

  for (final locale in [
    const Locale('zh', 'CN'),
    const Locale('zh', 'TW'),
    const Locale('en', 'US'),
  ]) {
    testWidgets('定时任务筛选、可视化周计划、编辑校验、删除及并发冲突 $locale', (tester) async {
      final (controller, engine, captureKey) = await _mount(
        tester,
        platform: TargetPlatform.macOS,
      );
      tester.view.physicalSize = const Size(1080, 720);
      unawaited(Get.updateLocale(locale));
      await tester.pumpAndSettle();
      await controller.open(_host, _credentials);
      await tester.pumpAndSettle();
      const original =
          '# maintenance\nSHELL=/bin/sh\n'
          '0 3 * * * /opt/scripts/backup.sh\n'
          '*/15 * * * * /usr/local/bin/health-check\n'
          '30 8 * * 1-5 /opt/scripts/report.sh --daily\n'
          '@reboot /opt/scripts/warmup.sh\n';
      final source = engine.sessions.single..crontab = original;
      source.output.add('rocky@example:~\$ ');
      expect(source.cronReads, 0);
      expect(
        tester.widget<AppIconButton>(_button('toolbar-crontab')).tooltip,
        '定时任务'.tr,
      );
      Finder key(String id) => find.byKey(ValueKey(id));
      Future<void> tap(String id) async {
        await tester.tap(key(id));
        await tester.pumpAndSettle();
      }

      Future<void> enter(String id, String value) async {
        await tester.enterText(key(id), value);
        await tester.pumpAndSettle();
      }

      await tap('terminal-toolbar-crontab');
      expect(source.cronReads, 1);
      expect(engine.sessions, hasLength(1));
      expect(find.text('/opt/scripts/backup.sh'), findsOneWidget);
      await _capture(tester, captureKey, 'crontab-panel-$locale');
      await enter('crontab-search', 'BACKUP');
      expect(find.text('/usr/local/bin/health-check'), findsNothing);
      await enter('crontab-search', '');
      await tap('crontab-create');
      await enter('cron-command', '/opt/scripts/sync.sh');
      await tap('cron-frequency');
      await tester.tap(find.text('每周'.tr).last);
      await tester.pumpAndSettle();
      await tap('cron-weekday-3');
      await tap('cron-weekday-5');
      expect(
        tester.widget<AppTextFormField>(key('cron-expression')).controller.text,
        '0 9 * * 1,3,5',
      );
      expect(find.text('2026-12-18 09:00'), findsOneWidget);
      await _capture(tester, captureKey, 'crontab-weekly-$locale');
      await tap('cron-save');
      expect(source.crontab, '${original}0 9 * * 1,3,5 /opt/scripts/sync.sh\n');
      await tap('crontab-edit-7');
      await enter('cron-expression', '65 0 * * *');
      await tap('cron-save');
      expect(find.text('分钟范围为 0–59'.tr), findsOneWidget);
      await enter('cron-command', 'echo test\n@daily echo extra');
      await enter('cron-expression', '30 10 * * 1-5');
      await tap('cron-save');
      expect(source.cronWrites, 1);
      await enter('cron-command', '/usr/bin/report --today');
      await tap('cron-save');
      expect(
        source.crontab,
        '${original}30 10 * * 1-5 /usr/bin/report --today\n',
      );
      await tap('crontab-delete-7');
      await tap('cron-cancel');
      expect(source.cronWrites, 2);
      await tap('crontab-delete-7');
      await tap('cron-confirm-delete');
      expect(source.crontab, original);
      await tap('crontab-edit-3');
      await enter('cron-command', 'echo change');
      source.crontab += '# another writer\n';
      await tap('cron-save');
      expect(find.byKey(const ValueKey('cron-save-error')), findsOneWidget);
      expect(source.cronWrites, 3);
      await tap('cron-cancel');
      await tap('crontab-refresh');
      expect(source.cronReads, 2);
      tester.view.physicalSize = const Size(800, 600);
      await Get.find<SettingsController>().setThemeMode(AppThemeMode.dark);
      await tester.pumpAndSettle();
      await tap('crontab-create');
      await enter('cron-command', '/opt/scripts/health-check');
      await enter('cron-expression', '*/15 9-17 * * 1-5');
      expect(key('cron-save').hitTestable(), findsOneWidget);
      expect(find.textContaining('09:00–17:45'), findsOneWidget);
      expect(find.text('2026-12-16 11:45'), findsOneWidget);
      await _capture(tester, captureKey, 'crontab-custom-$locale');
      await tap('cron-cancel');
      expect(source.cronWrites, 3);
      expect(source.written, isEmpty);
      expect(tester.takeException(), isNull);
      await tester.runAsync(controller.closeAll);
      await tester.pumpAndSettle();
    });
  }

  for (final locale in [const Locale('zh', 'CN'), const Locale('en', 'US')]) {
    testWidgets('网络端口工具栏、双栈卡片、端口进程检索和协议过滤，隐藏停止采集 ${locale.languageCode}', (
      tester,
    ) async {
      final (controller, engine, captureKey) = await _mount(tester);
      unawaited(Get.updateLocale(locale));
      await tester.pumpAndSettle();
      final first = await controller.open(_host, _credentials);
      await tester.pumpAndSettle();
      expect(engine.sessions.single.portReads, 0);
      expect(
        tester.widget<AppIconButton>(_button('toolbar-network-ports')).tooltip,
        '网络端口'.tr,
      );
      await tester.tap(_button('toolbar-network-ports'));
      await tester.pumpAndSettle();
      var source = engine.sessions.last;
      expect(engine.sessions, hasLength(2));
      expect(source.shellStarts, 0);
      expect(source.portReads, 1);
      expect(find.text('0.0.0.0:22'), findsOneWidget);
      expect(find.text('[::]:22'), findsOneWidget);
      expect(find.text('sshd (7)'), findsOneWidget);
      expect(find.text('dns server (80)'), findsOneWidget);
      source.portsLimited = true;
      await tester.tap(find.byKey(const ValueKey('network-ports-refresh')));
      await tester.pumpAndSettle();
      expect(find.text('当前权限可能无法显示全部端口及进程信息'.tr), findsOneWidget);
      source.portsFailure = const SshEngineException('网络端口查询超时，请重试');
      await tester.tap(find.byKey(const ValueKey('network-ports-refresh')));
      await tester.pumpAndSettle();
      expect(find.textContaining('网络端口查询超时，请重试'.tr), findsOneWidget);
      expect(find.text('sshd (7)'), findsOneWidget);
      source.portsFailure = null;
      source.portsLimited = false;
      await tester.tap(find.byKey(const ValueKey('network-ports-refresh')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('network-ports-message')), findsNothing);
      expect(source.closes, 1);
      source = engine.sessions.last;
      expect(engine.sessions, hasLength(3));
      expect(source.shellStarts, 0);
      final search = tester
          .widget<AppTextFormField>(
            find.byKey(const ValueKey('network-ports-search')),
          )
          .controller;
      search.text = 'WEB';
      await tester.pumpAndSettle();
      expect(find.text('8080'), findsOneWidget);
      expect(find.text('22'), findsNothing);
      search.text = '22';
      await tester.pumpAndSettle();
      expect(find.text('sshd (7)'), findsOneWidget);
      search.clear();
      await tester.tap(find.byKey(const ValueKey('network-ports-filter-udp')));
      await tester.pumpAndSettle();
      expect(find.text('53'), findsOneWidget);
      expect(find.text('8080'), findsNothing);
      await tester.tap(find.byKey(const ValueKey('network-ports-filter-tcp')));
      await tester.pumpAndSettle();
      expect(find.text('53'), findsNothing);
      await tester.tap(find.byKey(const ValueKey('network-ports-filter-all')));
      await tester.pumpAndSettle();
      await _capture(
        tester,
        captureKey,
        'network-ports-${locale.languageCode}',
      );
      final reads = source.portReads;
      await tester.pump(const Duration(seconds: 3));
      await tester.pumpAndSettle();
      expect(source.portReads, greaterThan(reads));
      final split = await controller.splitTerminal(
        first,
        SessionSplitAxis.horizontal,
      );
      await tester.pumpAndSettle();
      controller.activate(first);
      await tester.pumpAndSettle();
      controller.activate(split!);
      await tester.pumpAndSettle();
      expect(engine.sessions, hasLength(4));
      expect(find.text('sshd (7)'), findsOneWidget);
      await tester.tap(_button('toolbar-processes'));
      await tester.pumpAndSettle();
      final hiddenReads = source.portReads;
      await tester.pump(const Duration(seconds: 10));
      await tester.pumpAndSettle();
      expect(source.portReads, hiddenReads);
      await tester.tap(_button('toolbar-network-ports'));
      await tester.pumpAndSettle();
      expect(engine.sessions, hasLength(4));
      final divider = find.byKey(const ValueKey('terminal-side-panel-dragger'));
      final panel = find.byKey(const ValueKey('network-ports-panel'));
      final width = tester.getSize(panel).width;
      await tester.dragFrom(tester.getCenter(divider), const Offset(600, 0));
      await tester.pumpAndSettle();
      expect(tester.getSize(panel).width, lessThan(width));
      expect(tester.takeException(), isNull);
      await _capture(
        tester,
        captureKey,
        'network-ports-narrow-${locale.languageCode}',
      );
      await tester.tap(_button('toolbar-network-ports'));
      await tester.pumpAndSettle();
      final collapsedReads = source.portReads;
      await tester.pump(const Duration(seconds: 10));
      expect(source.portReads, collapsedReads);
      await tester.runAsync(controller.closeAll);
      await tester.pumpAndSettle();
    });

    testWidgets('Docker 四类 TabList、搜索、按需详情和窄面板 ${locale.languageCode}', (
      tester,
    ) async {
      final (controller, engine, captureKey) = await _mount(tester);
      unawaited(Get.updateLocale(locale));
      await tester.pumpAndSettle();
      await controller.open(_host, _credentials);
      await tester.pumpAndSettle();
      expect(engine.sessions.single.dockerReads, isEmpty);
      expect(
        tester.widget<AppIconButton>(_button('toolbar-docker')).tooltip,
        'Docker 管理'.tr,
      );
      await tester.tap(_button('toolbar-docker'));
      await tester.pumpAndSettle();
      final source = engine.sessions.last;
      final panel = find.byKey(const ValueKey('docker-manager-panel'));
      expect(find.byType(shadcn.TabList), findsOneWidget);
      expect(source.dockerReads, [DockerResourceKind.container]);
      expect(source.shellStarts, 0);
      expect(find.text('stopped-worker'), findsOneWidget);
      expect(source.dockerDetailReads, isEmpty);
      expect(find.textContaining('0.0.0.0:8080'), findsNothing);
      final running = dockerResource();
      final stopped = dockerResource(id: 'b'.padRight(64, 'b'));
      expect(
        find.byKey(ValueKey('docker-terminal-${running.identity}')),
        findsNothing,
      );
      await _dockerMenu(tester, running);
      expect(
        tester
            .widget<shadcn.MenuButton>(
              find.widgetWithText(shadcn.MenuButton, '终端'.tr),
            )
            .onPressed,
        isNotNull,
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      await _dockerMenu(tester, stopped);
      expect(
        tester
            .widget<shadcn.MenuButton>(
              find.widgetWithText(shadcn.MenuButton, '终端'.tr),
            )
            .onPressed,
        isNull,
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      final search = find.byKey(const ValueKey('docker-search-container'));
      tester.widget<AppTextFormField>(search).controller.text = 'WEB';
      await tester.pumpAndSettle();
      expect(find.text('stopped-worker'), findsNothing);
      expect(find.text('web-api'), findsOneWidget);
      for (final kind in DockerResourceKind.values) {
        await tester.tap(find.byKey(ValueKey('docker-tab-${kind.name}')));
        await tester.pumpAndSettle();
        final resource = dockerResource(kind: kind);
        expect(
          find.byKey(ValueKey('docker-card-${resource.identity}')),
          findsOneWidget,
        );
        await tester.tap(
          find.byKey(ValueKey('docker-details-${resource.identity}')),
        );
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey('docker-details-view')),
          findsOneWidget,
        );
        if (kind == DockerResourceKind.container) {
          expect(
            find.byKey(const ValueKey('docker-detail-ports')),
            findsOneWidget,
          );
          expect(find.text('0.0.0.0:8080->80/tcp'), findsOneWidget);
        }
        final detailReads = source.dockerDetailReads.length;
        await tester.pump(const Duration(seconds: 5));
        await tester.pumpAndSettle();
        expect(source.dockerDetailReads, hasLength(detailReads));
        await tester.tap(find.byKey(const ValueKey('docker-details-refresh')));
        await tester.pumpAndSettle();
        expect(source.dockerDetailReads, hasLength(detailReads + 1));
        await _capture(
          tester,
          captureKey,
          'docker-${kind.name}-details-${locale.languageCode}',
        );
        await tester.tap(find.byKey(const ValueKey('docker-details-close')));
        await tester.pumpAndSettle();
        await _capture(
          tester,
          captureKey,
          'docker-${kind.name}-${locale.languageCode}',
        );
      }
      await tester.tap(find.byKey(const ValueKey('docker-tab-container')));
      await tester.pumpAndSettle();
      expect(tester.widget<AppTextFormField>(search).controller.text, 'WEB');
      await tester.dragFrom(
        tester.getCenter(
          find.byKey(const ValueKey('terminal-side-panel-dragger')),
        ),
        const Offset(200, 0),
      );
      await tester.pumpAndSettle();
      expect(tester.getSize(panel).width, closeTo(220, 1));
      for (final kind in DockerResourceKind.values) {
        await tester.tap(find.byKey(ValueKey('docker-tab-${kind.name}')));
        await tester.pumpAndSettle();
      }
      await _capture(
        tester,
        captureKey,
        'docker-narrow-${locale.languageCode}',
      );
      expect(tester.takeException(), isNull);
      await tester.runAsync(controller.closeAll);
      await tester.pumpAndSettle();
    });
  }

  testWidgets('容器终端按钮打开独立新标签，原 SSH 与 Docker 面板保持可用', (tester) async {
    final (controller, engine, captureKey) = await _mount(tester);
    final hostId = await controller.open(_host, _credentials);
    await tester.pumpAndSettle();
    await tester.tap(_button('toolbar-docker'));
    await tester.pumpAndSettle();
    final resource = dockerResource();
    final background = engine.sessions.last;
    await _dockerTerminal(tester, resource);
    final container = controller.activeSession!;
    expect(container.id, isNot(hostId));
    expect(container.kind, SessionKind.containerTerminal);
    final title = 'web-api · ${_host.name}';
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('terminal-toolbar-context')),
        matching: find.text(title),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: find.widgetWithText(shadcn.Label, title),
        matching: find.byKey(ValueKey('session-tab-close-${container.id}')),
      ),
      findsOneWidget,
    );
    expect(
      container.dockerTarget,
      DockerTerminalTarget(id: resource.id, name: resource.name),
    );
    expect(controller.tabs.map((tab) => tab.sessionIds), [
      [hostId],
      [container.id],
    ]);
    expect(engine.sessions.last.dockerShellStarts, [container.dockerTarget]);
    expect(engine.sessions.first.closes, 0);
    expect(background.closes, 0);
    expect(_terminal(controller, container.id), findsOneWidget);
    expect(_button('toolbar-status'), findsNothing);
    expect(_button('toolbar-docker'), findsNothing);
    expect(find.byKey(const ValueKey('server-status-panel')), findsNothing);
    expect(find.byKey(const ValueKey('docker-manager-panel')), findsNothing);
    expect(controller.serverStatusSource(container.id), isNull);
    expect(controller.dockerManagerSource(container.id), isNull);
    await _capture(tester, captureKey, 'docker-container-terminal-tab');
    final connections = engine.sessions.length;
    await tester.tap(_button('split-horizontal'));
    await tester.pumpAndSettle();
    expect(engine.sessions, hasLength(connections + 1));
    expect(controller.activeSession!.kind, SessionKind.containerTerminal);
    expect(controller.activeSession!.dockerTarget, container.dockerTarget);
    expect(engine.sessions.last.dockerShellStarts, [container.dockerTarget]);
    expect(_button('toolbar-status'), findsNothing);
    expect(_button('toolbar-docker'), findsNothing);
    await _capture(tester, captureKey, 'docker-container-terminal-split');
    await tester.runAsync(controller.closeActive);
    await tester.pumpAndSettle();
    expect(controller.activeSessionId.value, hostId);
    expect(find.byKey(const ValueKey('docker-manager-panel')), findsOneWidget);
    expect(background.closes, 0);
    expect(find.text('web-api'), findsOneWidget);
    await tester.runAsync(controller.closeAll);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  for (final locale in [const Locale('zh', 'CN'), const Locale('en', 'US')]) {
    testWidgets('容器终端失败保留页签及具体原因，重试不弹 Toast ${locale.languageCode}', (
      tester,
    ) async {
      final (controller, engine, captureKey) = await _mount(tester);
      unawaited(Get.updateLocale(locale));
      await tester.pumpAndSettle();
      final hostId = await controller.open(_host, _credentials);
      await tester.pumpAndSettle();
      await tester.tap(_button('toolbar-docker'));
      await tester.pumpAndSettle();
      const error = '容器中未找到可用的 bash 或 sh';
      engine.nextDockerShellFailure = const SshEngineException(error);
      await _dockerTerminal(tester, dockerResource());
      final failed = controller.activeSession!;
      expect(failed.phase, SessionPhase.failed);
      expect(failed.error, error);
      expect(
        find.text('无法打开容器 @name 的终端'.trParams({'name': 'web-api'})),
        findsOneWidget,
      );
      final toast = find.ancestor(
        of: find.text(error.tr),
        matching: find.byType(shadcn.SurfaceCard),
      );
      expect(find.text(error.tr), findsOneWidget);
      expect(toast, findsNothing);
      expect(engine.sessions.last.closes, 1);
      // 流取消可能使用测试时钟之外已完成的 Future，让其完成清理回调。
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      controller.sessions.refresh();
      await tester.pumpAndSettle();
      expect(find.text(error.tr), findsOneWidget);
      expect(toast, findsNothing);
      await _capture(
        tester,
        captureKey,
        'docker-terminal-failure-${locale.languageCode}',
      );
      await tester.pump(const Duration(seconds: 6));
      await tester.pumpAndSettle();
      expect(controller.activeSession!.id, failed.id);
      expect(find.text(error.tr), findsOneWidget);
      expect(toast, findsNothing);
      engine.nextDockerShellFailure = const SshEngineException(error);
      await tester.tap(find.widgetWithText(shadcn.PrimaryButton, '重试'.tr));
      await tester.pumpAndSettle();
      expect(controller.activeSession!.id, failed.id);
      expect(controller.activeSession!.phase, SessionPhase.failed);
      expect(controller.activeSession!.error, error);
      expect(find.text(error.tr), findsOneWidget);
      expect(toast, findsNothing);
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      expect(
        controller.sessions.firstWhere((session) => session.id == hostId).phase,
        SessionPhase.ready,
      );
      await tester.pump(const Duration(seconds: 6));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(shadcn.PrimaryButton, '重试'.tr));
      await tester.pumpAndSettle();
      expect(controller.activeSession!.phase, SessionPhase.ready);
      expect(controller.activeSession!.id, failed.id);
      expect(find.text(error.tr), findsNothing);
      expect(toast, findsNothing);
      await tester.runAsync(controller.closeAll);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });
  }

  for (final locale in [const Locale('zh', 'CN'), const Locale('en', 'US')]) {
    testWidgets('容器终端失败页签显示执行原因和退出码 ${locale.languageCode}', (tester) async {
      final (controller, engine, captureKey) = await _mount(tester);
      unawaited(Get.updateLocale(locale));
      await tester.pumpAndSettle();
      await controller.open(_host, _credentials);
      await tester.pumpAndSettle();
      await tester.tap(_button('toolbar-docker'));
      await tester.pumpAndSettle();
      for (final (reason, chinese, english) in [
        (
          '容器中的 bash 或 sh 没有执行权限',
          '容器中的 bash 或 sh 没有执行权限',
          'The container does not have permission to execute bash or sh',
        ),
        (
          '容器内的 bash 或 sh 无法执行（退出码 126）',
          '容器内的 bash 或 sh 无法执行（退出码 126）',
          'The container cannot execute bash or sh (exit code 126)',
        ),
        (
          '容器内命令未找到，无法启动 bash 或 sh（退出码 127）',
          '容器内命令未找到，无法启动 bash 或 sh（退出码 127）',
          'A command was not found in the container, so bash or sh could not start (exit code 127)',
        ),
        (
          'Docker 执行容器终端失败（退出码 127）',
          '容器内命令未找到，无法启动 bash 或 sh（退出码 127）',
          'A command was not found in the container, so bash or sh could not start (exit code 127)',
        ),
        (
          'Docker 执行容器终端失败（退出码 126）',
          '容器内的 bash 或 sh 无法执行（退出码 126）',
          'The container cannot execute bash or sh (exit code 126)',
        ),
        (
          'Docker 执行容器终端失败（退出码 125）',
          'Docker 执行容器终端失败（退出码 125）',
          'Docker could not execute the container terminal (exit code 125)',
        ),
      ]) {
        engine.nextDockerShellFailure = SshEngineException(reason);
        await _dockerTerminal(tester, dockerResource());
        final failed = controller.activeSession!;
        expect(failed.phase, SessionPhase.failed);
        expect(failed.error, reason);
        final message = find.text(
          locale.languageCode == 'en' ? english : chinese,
        );
        expect(message, findsOneWidget);
        expect(
          find.ancestor(of: message, matching: find.byType(shadcn.SurfaceCard)),
          findsNothing,
        );
        expect(
          find.widgetWithText(shadcn.PrimaryButton, '重试'.tr),
          findsOneWidget,
        );
        if (reason.contains('127')) {
          await _capture(
            tester,
            captureKey,
            'docker-terminal-exit-127-${locale.languageCode}',
          );
          expect(find.text('Docker 执行容器终端失败（退出码 127）'.tr), findsNothing);
        }
        await tester.runAsync(() => controller.close(failed.id));
        await tester.pumpAndSettle();
      }
      await tester.runAsync(controller.closeAll);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });
  }

  for (final locale in [const Locale('zh', 'CN'), const Locale('en', 'US')]) {
    testWidgets('镜像展示无标签与使用状态，删除及清理均需确认且清理不受搜索影响 ${locale.languageCode}', (
      tester,
    ) async {
      final (controller, engine, captureKey) = await _mount(tester);
      unawaited(Get.updateLocale(locale));
      await tester.pumpAndSettle();
      await controller.open(_host, _credentials);
      await tester.pumpAndSettle();
      await tester.tap(_button('toolbar-docker'));
      await tester.pumpAndSettle();
      final background = engine.sessions.last;
      final used = dockerImage(hex: 'a', tags: ['nginx:stable'], inUse: true);
      final unused = dockerImage(hex: 'b', tags: ['cache:old']);
      final dangling = dockerImage(hex: 'c');
      final referenced = dockerImage(hex: 'd', inUse: true);
      final removable = dockerImage(hex: 'e');
      background.imageResources = [
        used,
        unused,
        dangling,
        referenced,
        removable,
      ];
      await tester.tap(find.byKey(const ValueKey('docker-tab-image')));
      await tester.pumpAndSettle();
      Finder card(DockerResource image) =>
          find.byKey(ValueKey('docker-card-${image.identity}'));
      Finder remove(DockerResource image) =>
          find.byKey(ValueKey('docker-delete-image-${image.identity}'));
      expect(remove(used), findsNothing);
      expect(remove(referenced), findsNothing);
      expect(remove(unused), findsOneWidget);
      expect(
        find.descendant(
          of: card(dangling),
          matching: find.textContaining('无标签'.tr),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(of: card(used), matching: find.text('使用中'.tr)),
        findsOneWidget,
      );
      expect(
        find.descendant(of: card(unused), matching: find.text('未使用'.tr)),
        findsOneWidget,
      );
      await _capture(
        tester,
        captureKey,
        'docker-images-${locale.languageCode}',
      );
      await tester.tap(remove(removable));
      await tester.pumpAndSettle();
      expect(engine.imageActions, isEmpty);
      expect(find.text('仅允许删除未被任何容器使用的镜像。'.tr), findsNothing);
      expect(find.text('删除镜像后，再次使用时需要重新拉取或构建。'.tr), findsOneWidget);
      await _capture(
        tester,
        captureKey,
        'docker-image-delete-${locale.languageCode}',
      );
      await tester.tap(
        find.byKey(const ValueKey('docker-confirm-image-delete')),
      );
      await tester.pumpAndSettle();
      expect(engine.imageActions.single, (DockerImageAction.delete, removable));
      expect(card(removable), findsNothing);
      final search = find.byKey(const ValueKey('docker-search-image'));
      tester.widget<AppTextFormField>(search).controller.text = 'nginx';
      await tester.pumpAndSettle();
      expect(card(dangling), findsNothing);
      await tester.tap(find.byKey(const ValueKey('docker-image-cleanup')));
      await tester.pumpAndSettle();
      expect(find.text('默认清理没有标签且未被容器使用的镜像。'.tr), findsOneWidget);
      final allUnused = find.byKey(const ValueKey('docker-prune-all-unused'));
      expect(
        tester.widget<shadcn.Checkbox>(allUnused).state,
        shadcn.CheckboxState.unchecked,
      );
      expect(find.text('清理镜像'.tr), findsOneWidget);
      expect(find.text('清理范围为当前 Docker 服务，不受搜索条件影响。'.tr), findsOneWidget);
      expect(engine.imageActions, hasLength(1));
      await _capture(
        tester,
        captureKey,
        'docker-image-cleanup-${locale.languageCode}',
      );
      final gate = engine.actionGate = Completer<DockerActionResult>();
      final confirm = find.byKey(
        const ValueKey('docker-confirm-image-pruneUntagged'),
      );
      await tester.tap(confirm);
      await tester.pump();
      expect(
        tester.widget<shadcn.DestructiveButton>(confirm).onPressed,
        isNull,
      );
      expect(tester.widget<shadcn.Checkbox>(allUnused).onChanged, isNull);
      final refresh = find.byKey(const ValueKey('docker-manager-refresh'));
      expect(tester.widget<AppIconButton>(refresh).onPressed, isNull);
      expect(_refreshIcon(tester, refresh), AppIcons.refreshCw);
      final reads = background.dockerReads.length;
      await tester.pump(const Duration(seconds: 15));
      expect(background.dockerReads, hasLength(reads));
      gate.complete(const DockerActionResult());
      await tester.pumpAndSettle();
      expect(engine.imageActions.last, (DockerImageAction.pruneUntagged, null));
      tester.widget<AppTextFormField>(search).controller.clear();
      await tester.pumpAndSettle();
      expect(card(dangling), findsNothing);
      for (final retained in [used, unused, referenced]) {
        expect(card(retained), findsOneWidget);
      }
      await tester.tap(find.byKey(const ValueKey('docker-image-cleanup')));
      await tester.pumpAndSettle();
      expect(
        tester.widget<shadcn.Checkbox>(allUnused).state,
        shadcn.CheckboxState.unchecked,
      );
      await tester.tap(allUnused);
      await tester.pumpAndSettle();
      expect(
        tester.widget<shadcn.Checkbox>(allUnused).state,
        shadcn.CheckboxState.checked,
      );
      expect(find.text('将清理所有未被容器使用的镜像，包括有标签的镜像。'.tr), findsOneWidget);
      expect(find.text('清理镜像'.tr), findsOneWidget);
      expect(
        find.widgetWithText(shadcn.DestructiveButton, '清理'.tr),
        findsOneWidget,
      );
      expect(engine.imageActions, hasLength(2));
      await _capture(
        tester,
        captureKey,
        'docker-image-cleanup-all-${locale.languageCode}',
      );
      final allGate = engine.actionGate = Completer<DockerActionResult>();
      await tester.tap(confirm);
      await tester.pump();
      expect(engine.imageActions.last, (DockerImageAction.pruneUnused, null));
      expect(tester.widget<shadcn.Checkbox>(allUnused).onChanged, isNull);
      allGate.complete(const DockerActionResult());
      await tester.pumpAndSettle();
      expect(card(unused), findsNothing);
      expect(card(used), findsOneWidget);
      expect(card(referenced), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('docker-image-cleanup')));
      await tester.pumpAndSettle();
      expect(
        tester.widget<shadcn.Checkbox>(allUnused).state,
        shadcn.CheckboxState.unchecked,
      );
      await tester.tap(find.widgetWithText(shadcn.OutlineButton, '取消'.tr));
      await tester.pumpAndSettle();
      expect(engine.imageActions, hasLength(3));
      expect(background.closes, 0);
      expect(engine.sessions.last.closes, 1);
      await tester.pump(const Duration(seconds: 6));
      await tester.pumpAndSettle();
      await tester.runAsync(controller.closeAll);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('容器按状态显示单个启停按钮和信息，删除需精确输入名称且保留采集连接', (tester) async {
    final (controller, engine, captureKey) = await _mount(tester);
    await controller.open(_host, _credentials);
    await tester.pumpAndSettle();
    await tester.tap(_button('toolbar-docker'));
    await tester.pumpAndSettle();
    final source = engine.sessions.last;
    final resource = dockerResource();
    Finder action(String name) =>
        find.byKey(ValueKey('docker-$name-${resource.identity}'));
    expect(action('start'), findsNothing);
    expect(tester.widget<AppIconButton>(action('stop')).onPressed, isNotNull);
    final stopped = dockerResource(
      id: 'b'.padRight(64, 'b'),
      name: 'stopped-worker',
    );
    expect(
      find.byKey(ValueKey('docker-start-${stopped.identity}')),
      findsOneWidget,
    );
    expect(
      find.byKey(ValueKey('docker-stop-${stopped.identity}')),
      findsNothing,
    );
    await tester.tap(action('stop'));
    await tester.pumpAndSettle();
    expect(engine.actions, isEmpty);
    await tester.tap(find.byKey(const ValueKey('docker-confirm-stop')));
    await tester.pumpAndSettle();
    expect(engine.actions.single.$2, DockerContainerAction.stop);
    expect(tester.widget<AppIconButton>(action('start')).onPressed, isNotNull);
    expect(action('stop'), findsNothing);
    await tester.tap(action('start'));
    await tester.pumpAndSettle();
    expect(engine.actions.last.$2, DockerContainerAction.start);
    expect(action('start'), findsNothing);
    expect(tester.widget<AppIconButton>(action('stop')).onPressed, isNotNull);
    await tester.tap(action('details'));
    await tester.pumpAndSettle();
    expect(source.dockerDetailReads, hasLength(1));
    await tester.tap(find.byKey(const ValueKey('docker-details-close')));
    await tester.pumpAndSettle();
    await _dockerMenu(tester, resource);
    await tester.tap(find.widgetWithText(shadcn.MenuButton, '删除'.tr));
    await tester.pumpAndSettle();
    final confirm = find.byKey(const ValueKey('docker-confirm-delete'));
    final input = find.byKey(const ValueKey('docker-delete-name'));
    expect(tester.widget<shadcn.DestructiveButton>(confirm).onPressed, isNull);
    tester.widget<AppTextFormField>(input).controller.text = 'WEB-API';
    await tester.pump();
    expect(tester.widget<shadcn.DestructiveButton>(confirm).onPressed, isNull);
    expect(engine.actions, hasLength(2));
    tester.widget<AppTextFormField>(input).controller.text = resource.name;
    await tester.pumpAndSettle();
    await _capture(tester, captureKey, 'docker-delete-confirmation');
    await tester.tap(confirm);
    await tester.pumpAndSettle();
    expect(engine.actions.last.$2, DockerContainerAction.delete);
    expect(
      find.byKey(ValueKey('docker-card-${resource.identity}')),
      findsNothing,
    );
    expect(source.closes, 0);
    expect(
      engine.sessions.skip(2).every((session) => session.closes == 1),
      isTrue,
    );
    await tester.pump(const Duration(seconds: 6));
    await tester.pumpAndSettle();
    await tester.runAsync(controller.closeAll);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  for (final locale in [const Locale('zh', 'CN'), const Locale('en', 'US')]) {
    testWidgets('升级弹框默认当前镜像、可强制拉取，执行期间禁用重复提交 ${locale.languageCode}', (
      tester,
    ) async {
      final (controller, engine, captureKey) = await _mount(tester);
      unawaited(Get.updateLocale(locale));
      await tester.pumpAndSettle();
      await controller.open(_host, _credentials);
      await tester.pumpAndSettle();
      await tester.tap(_button('toolbar-docker'));
      await tester.pumpAndSettle();
      final source = engine.sessions.last;
      final resource = dockerResource();
      await _dockerMenu(tester, resource);
      final upgrade = find.widgetWithText(shadcn.MenuButton, '升级'.tr);
      expect(
        tester.widget<shadcn.MenuButton>(upgrade).leading,
        isA<AppIcon>().having(
          (icon) => icon.icon,
          'icon',
          AppIcons.circleArrowUp,
        ),
      );
      await tester.tap(upgrade);
      await tester.pumpAndSettle();
      final input = find.byKey(const ValueKey('docker-upgrade-image'));
      expect(
        tester.widget<AppTextFormField>(input).controller.text,
        resource.fields[DockerField.image],
      );
      final force = find.byKey(const ValueKey('docker-force-pull'));
      expect(
        tester.widget<shadcn.Checkbox>(force).state,
        shadcn.CheckboxState.unchecked,
      );
      tester.widget<AppTextFormField>(input).controller.text = '';
      final confirm = find.byKey(const ValueKey('docker-confirm-upgrade'));
      await tester.tap(confirm);
      await tester.pumpAndSettle();
      expect(find.text('请输入目标镜像'.tr), findsOneWidget);
      expect(engine.actions, isEmpty);
      tester.widget<AppTextFormField>(input).controller.text =
          'ghcr.io/tale/headplane:latest';
      await tester.tap(force);
      await tester.pumpAndSettle();
      await _capture(
        tester,
        captureKey,
        'docker-upgrade-${locale.languageCode}',
      );
      final gate = engine.actionGate = Completer<DockerActionResult>();
      await tester.tap(confirm);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(engine.actions, hasLength(1));
      expect(engine.actions.single.$3, 'ghcr.io/tale/headplane:latest');
      expect(engine.actions.single.$4, isTrue);
      expect(tester.widget<shadcn.PrimaryButton>(confirm).onPressed, isNull);
      expect(tester.widget<AppTextFormField>(input).enabled, isFalse);
      expect(tester.widget<shadcn.Checkbox>(force).onChanged, isNull);
      final reads = source.dockerReads.length;
      await tester.pump(const Duration(seconds: 15));
      expect(source.dockerReads, hasLength(reads));
      gate.complete(const DockerActionResult());
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('docker-upgrade-dialog')), findsNothing);
      expect(
        find.byKey(
          ValueKey(
            'docker-card-${dockerResource(id: 'c'.padRight(64, 'c')).identity}',
          ),
        ),
        findsOneWidget,
      );
      expect(source.closes, 0);
      expect(engine.sessions.last.closes, 1);
      expect(source.dockerReads.length, greaterThan(reads));
      await tester.pump(const Duration(seconds: 6));
      await tester.pumpAndSettle();
      await tester.runAsync(controller.closeAll);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('容器操作失败显示 Toast 并停止自动刷新，确认弹框可重试或取消', (tester) async {
    final (controller, engine, _) = await _mount(tester);
    await controller.open(_host, _credentials);
    await tester.pumpAndSettle();
    await tester.tap(_button('toolbar-docker'));
    await tester.pumpAndSettle();
    final source = engine.sessions.last;
    engine.actionFailure = const SshEngineException('没有权限操作 Docker 容器');
    await tester.tap(
      find.byKey(ValueKey('docker-stop-${dockerResource().identity}')),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('docker-confirm-stop')));
    await tester.pumpAndSettle();
    expect(find.text('没有权限操作 Docker 容器'.tr), findsNWidgets(2));
    expect(find.byKey(const ValueKey('docker-stop-dialog')), findsOneWidget);
    await tester.tap(find.widgetWithText(shadcn.OutlineButton, '取消'.tr));
    await tester.pumpAndSettle();
    final reads = source.dockerReads.length;
    await tester.pump(const Duration(seconds: 15));
    await tester.pumpAndSettle();
    expect(source.dockerReads, hasLength(reads));
    await tester.tap(find.byKey(const ValueKey('docker-manager-refresh')));
    await tester.pumpAndSettle();
    expect(source.dockerReads.length, greaterThan(reads));
    expect(source.closes, 0);
    expect(engine.sessions.last.closes, 1);
    await tester.runAsync(controller.closeAll);
    await tester.pumpAndSettle();
  });

  testWidgets('更多菜单终端回调异常不弹 Toast，不产生未处理异步错误并解除打开状态', (tester) async {
    final source = _Session();
    var attempts = 0;
    await tester.pumpWidget(
      shadcn.ShadcnApp(
        navigatorKey: Get.key,
        theme: AppTheme.shadcnLight.copyWith(
          platform: () => TargetPlatform.windows,
        ),
        scaling: shadcn.AdaptiveScaling.desktop,
        home: DockerManagerPanel(
          source: source,
          active: true,
          onOpenTerminal: (_) async {
            attempts++;
            throw StateError('/private/native/diagnostic');
          },
        ),
      ),
    );
    await tester.pumpAndSettle();
    await _dockerTerminal(tester, dockerResource());
    expect(attempts, 1);
    expect(find.text('无法打开容器终端，请重试'.tr), findsNothing);
    expect(find.textContaining('/private/native'), findsNothing);
    expect(tester.takeException(), isNull);
    await _dockerTerminal(tester, dockerResource());
    expect(attempts, 2);
    expect(find.text('无法打开容器终端，请重试'.tr), findsNothing);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.runAsync(source.close);
  });

  testWidgets('容器更新重建后详情使用同名新 ID，并同步列表供下次打开', (tester) async {
    final (controller, engine, _) = await _mount(tester);
    await controller.open(_host, _credentials);
    await tester.pumpAndSettle();
    await tester.tap(_button('toolbar-docker'));
    await tester.pumpAndSettle();
    final source = engine.sessions.last;
    final stale = dockerResource();
    final fresh = dockerResource(id: 'b'.padRight(64, 'b'));
    source.containerResources = [fresh];
    source.dockerDetailsReader = (resource) async {
      if (resource.id == stale.id) {
        throw const SshEngineException('Docker 资源可能已移除，请刷新后重试');
      }
      return dockerDetails(resource);
    };
    await tester.tap(find.byKey(ValueKey('docker-details-${stale.identity}')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('docker-details-error')), findsNothing);
    expect(find.text(fresh.id), findsOneWidget);
    expect(source.dockerDetailReads.map((resource) => resource.id), [
      stale.id,
      fresh.id,
    ]);
    expect(source.dockerReads, hasLength(2));
    await tester.tap(find.byKey(const ValueKey('docker-details-close')));
    await tester.pumpAndSettle();
    expect(find.byKey(ValueKey('docker-card-${stale.identity}')), findsNothing);
    expect(
      find.byKey(ValueKey('docker-card-${fresh.identity}')),
      findsOneWidget,
    );
    await tester.tap(find.byKey(ValueKey('docker-details-${fresh.identity}')));
    await tester.pumpAndSettle();
    expect(source.dockerDetailReads.last.id, fresh.id);
    expect(source.dockerReads, hasLength(2));
    await tester.tap(find.byKey(const ValueKey('docker-details-close')));
    await tester.pumpAndSettle();
    await tester.runAsync(controller.closeAll);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('服务状态自动刷新时显示沙漏，完成后恢复原图标', (tester) async {
    final (controller, engine, _) = await _mount(tester);
    await controller.open(_host, _credentials);
    await tester.pumpAndSettle();
    await tester.tap(_button('toolbar-status'));
    await tester.pumpAndSettle();
    final refresh = find.byKey(const ValueKey('server-status-refresh'));
    expect(_refreshIcon(tester, refresh), AppIcons.statusRefresh);
    final gate = engine.sessions.last.statusGate = Completer<void>();
    await tester.pump(const Duration(seconds: 3));
    await tester.pump();
    expect(_refreshIcon(tester, refresh), AppIcons.hourglass);
    expect(tester.widget<AppIconButton>(refresh).onPressed, isNull);
    gate.complete();
    await tester.pumpAndSettle();
    expect(_refreshIcon(tester, refresh), AppIcons.statusRefresh);
    expect(tester.widget<AppIconButton>(refresh).onPressed, isNotNull);
    await tester.runAsync(controller.closeAll);
    await tester.pumpAndSettle();
  });

  testWidgets('Docker 列表卡住十秒后显示超时，结束加载并可刷新重连', (tester) async {
    final (controller, engine, _) = await _mount(tester);
    await controller.open(_host, _credentials);
    await tester.pumpAndSettle();
    await tester.tap(_button('toolbar-docker'));
    await tester.pumpAndSettle();
    final source = engine.sessions.last;
    final gate = source.dockerGate = Completer<List<DockerResource>>();
    final refresh = find.byKey(const ValueKey('docker-manager-refresh'));
    await tester.tap(refresh);
    await tester.pump();
    expect(_refreshIcon(tester, refresh), AppIcons.hourglass);
    expect(tester.widget<AppIconButton>(refresh).onPressed, isNull);
    await tester.pump(dockerQueryTimeout);
    await tester.pumpAndSettle();
    final error = find.byKey(const ValueKey('docker-manager-error'));
    expect(tester.widget<Text>(error).data, contains('Docker 查询超时，请重试'.tr));
    expect(_refreshIcon(tester, refresh), AppIcons.refreshCw);
    expect(tester.widget<AppIconButton>(refresh).onPressed, isNotNull);
    expect(find.text('web-api'), findsOneWidget);
    expect(source.closes, 1);
    expect(engine.sessions.first.closes, 0);
    await tester.tap(refresh);
    await tester.pumpAndSettle();
    expect(error, findsNothing);
    gate.complete([dockerResource(name: 'stale-resource')]);
    await tester.pumpAndSettle();
    expect(find.text('stale-resource'), findsNothing);
    expect(engine.sessions, hasLength(3));
    expect(engine.sessions.last.closes, 0);
    await tester.runAsync(controller.closeAll);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('Docker 详情卡住后显示超时，重试按钮可重新获取详情', (tester) async {
    final (controller, engine, _) = await _mount(tester);
    await controller.open(_host, _credentials);
    await tester.pumpAndSettle();
    await tester.tap(_button('toolbar-docker'));
    await tester.pumpAndSettle();
    final source = engine.sessions.last;
    final gate = source.dockerDetailsGate = Completer<DockerDetails>();
    final resource = dockerResource();
    await tester.tap(
      find.byKey(ValueKey('docker-details-${resource.identity}')),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('正在获取 Docker 详情…'.tr), findsOneWidget);
    final refresh = find.byKey(const ValueKey('docker-details-refresh'));
    expect(_refreshIcon(tester, refresh), AppIcons.hourglass);
    await tester.pump(dockerQueryTimeout);
    await tester.pumpAndSettle();
    expect(find.text('Docker 查询超时，请重试'.tr), findsOneWidget);
    expect(source.closes, 1);
    expect(_refreshIcon(tester, refresh), AppIcons.refreshCw);
    await tester.tap(refresh);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('docker-details-error')), findsNothing);
    expect(find.byKey(const ValueKey('docker-detail-id')), findsOneWidget);
    gate.completeError(const SshEngineException('Docker 管理连接已关闭'));
    await tester.pumpAndSettle();
    expect(engine.sessions.last.closes, 0);
    await tester.tap(find.byKey(const ValueKey('docker-details-close')));
    await tester.pumpAndSettle();
    await tester.runAsync(controller.closeAll);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('Docker 折叠及切换其他面板暂停刷新，分屏保留面板和后台连接，失败保留列表并可重试', (tester) async {
    final (controller, engine, _) = await _mount(tester);
    final first = await controller.open(_host, _credentials);
    await tester.pumpAndSettle();
    await tester.tap(_button('toolbar-docker'));
    await tester.pumpAndSettle();
    final source = engine.sessions.last;
    final panel = find.byKey(const ValueKey('docker-manager-panel'));
    final element = tester.element(panel);
    final bounds = tester.getRect(panel);
    final reads = source.dockerReads.length;
    await tester.tap(_button('split-horizontal'));
    await tester.pumpAndSettle();
    final second = controller.activeSessionId.value!;
    await tester.tap(_terminal(controller, first));
    await tester.pumpAndSettle();
    expect(tester.element(panel), same(element));
    expect(tester.getRect(panel), bounds);
    expect(source.dockerReads, hasLength(reads));
    expect(engine.sessions, hasLength(3));
    await tester.tap(_button('toolbar-status'));
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 6));
    await tester.pumpAndSettle();
    expect(source.dockerReads, hasLength(reads));
    await tester.tap(_button('toolbar-docker'));
    await tester.pumpAndSettle();
    expect(source.dockerReads, hasLength(reads + 1));
    for (final message in ['Docker 未运行', '没有权限获取 Docker 信息']) {
      source.dockerFailure = SshEngineException(message);
      await tester.tap(find.byKey(const ValueKey('docker-manager-refresh')));
      await tester.pumpAndSettle();
      final error = find.byKey(const ValueKey('docker-manager-error'));
      expect(tester.widget<Text>(error).data, contains(message.tr));
      expect(find.text('web-api'), findsOneWidget);
      expect(source.closes, 0);
      final readsAfterError = source.dockerReads.length;
      await tester.pump(const Duration(seconds: 30));
      await tester.pumpAndSettle();
      await tester.tap(_button('toolbar-docker'));
      await tester.pumpAndSettle();
      await tester.tap(_button('toolbar-docker'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('docker-tab-image')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('docker-tab-container')));
      await tester.pumpAndSettle();
      expect(source.dockerReads, hasLength(readsAfterError));
    }
    source.dockerFailure = null;
    await tester.tap(find.byKey(const ValueKey('docker-manager-refresh')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('docker-manager-error')), findsNothing);
    final paused = source.dockerReads.length;
    await tester.tap(_button('toolbar-docker'));
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 12));
    expect(source.dockerReads, hasLength(paused));
    await tester.tap(_button('toolbar-docker'));
    await tester.pumpAndSettle();
    final other = await controller.open(_host, _credentials);
    await tester.pumpAndSettle();
    final hiddenReads = source.dockerReads.length;
    await tester.pump(const Duration(seconds: 12));
    expect(source.dockerReads, hasLength(hiddenReads));
    await tester.runAsync(() => controller.close(other));
    controller.activate(second);
    await tester.pumpAndSettle();
    expect(tester.element(panel), same(element));
    await tester.runAsync(controller.closeAll);
    await tester.pumpAndSettle();
    expect(source.closes, 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets('工具栏创建左右、上下嵌套会话，文字、中文输入法和 Enter 只发送到当前窗格', (tester) async {
    final (controller, engine, captureKey) = await _mount(tester);
    final first = await controller.open(_host, _credentials);
    await tester.pumpAndSettle();
    final originalState = tester.state<TerminalViewState>(
      _terminal(controller, first),
    );
    final fullWidth = originalState.widget.terminal.viewWidth;
    expect(find.byKey(const ValueKey('terminal-toolbar')), findsOneWidget);
    expect(
      find.byKey(const ValueKey('server-status-floating-toggle')),
      findsNothing,
    );
    expect(
      tester.widget<AppIconButton>(_button('toolbar-status')).tooltip,
      '服务状态'.tr,
    );
    await tester.tap(_button('split-horizontal'));
    await tester.pumpAndSettle();
    await tester.pump(const Duration(milliseconds: 200));
    await tester.pumpAndSettle();
    final second = controller.activeSessionId.value!;
    final firstBounds = tester.getRect(_pane(first));
    final secondBounds = tester.getRect(_pane(second));
    expect(firstBounds.right, lessThan(secondBounds.left));
    expect(firstBounds.top, secondBounds.top);
    expect(firstBounds.height, secondBounds.height);
    final leftRightGrip = find.descendant(
      of: find.byType(shadcn.HorizontalResizableDragger),
      matching: find.byType(Container),
    );
    final leftRightGripSize = tester.getSize(leftRightGrip);
    expect(leftRightGripSize.height, greaterThan(leftRightGripSize.width));
    expect(engine.sessions.map((session) => session.shellStarts), [1, 1]);
    final leftTerminal = controller.sessions.first.terminal!;
    final rightTerminal = controller.sessions.last.terminal!;
    expect(leftTerminal.viewWidth, lessThan(fullWidth));
    expect(leftTerminal.viewWidth, closeTo(rightTerminal.viewWidth, 1));

    await tester.tap(_button('split-vertical'));
    await tester.pumpAndSettle();
    await tester.pump(const Duration(milliseconds: 200));
    await tester.pumpAndSettle();
    final third = controller.activeSessionId.value!;
    final upper = tester.getRect(_pane(second));
    final lower = tester.getRect(_pane(third));
    expect(upper.bottom, lessThan(lower.top));
    expect(upper.left, lower.left);
    expect(upper.width, lower.width);
    final topBottomGrip = find.descendant(
      of: find.byType(shadcn.VerticalResizableDragger),
      matching: find.byType(Container),
    );
    final topBottomGripSize = tester.getSize(topBottomGrip);
    expect(topBottomGripSize.width, greaterThan(topBottomGripSize.height));
    expect(tester.getRect(_pane(first)).height, greaterThan(upper.height));
    expect(rightTerminal.viewHeight, lessThan(leftTerminal.viewHeight));
    expect(
      rightTerminal.viewHeight,
      closeTo(controller.activeSession!.terminal!.viewHeight, 1),
    );
    expect(controller.tabs, hasLength(1));
    expect(
      tester.state<TerminalViewState>(_terminal(controller, first)),
      same(originalState),
    );
    expect(
      tester
          .widget<TerminalView>(_terminal(controller, third))
          .focusNode!
          .hasPrimaryFocus,
      isTrue,
    );
    tester.testTextInput.enterText('echo ');
    tester.testTextInput.updateEditingValue(
      const TextEditingValue(
        text: 'zhong',
        selection: TextSelection.collapsed(offset: 5),
        composing: TextRange(start: 0, end: 5),
      ),
    );
    expect(engine.sessions.last.written.join(), 'echo ');
    tester.testTextInput.updateEditingValue(
      const TextEditingValue(
        text: '中文',
        selection: TextSelection.collapsed(offset: 2),
      ),
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    expect(engine.sessions.map((session) => session.written.join()), [
      '',
      '',
      'echo 中文\r',
    ]);
    await tester.tap(_terminal(controller, first));
    await tester.pumpAndSettle();
    expect(controller.activeSessionId.value, first);
    tester.testTextInput.enterText('pwd');
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    expect(engine.sessions.first.written.join(), 'pwd\r');
    expect(engine.sessions[1].written, isEmpty);
    expect(engine.sessions.last.written.join(), 'echo 中文\r');
    for (var i = 0; i < engine.sessions.length; i++) {
      engine.sessions[i].output.add('rocky@example:~\$ session ${i + 1}\r\n');
    }
    await tester.pumpAndSettle();
    await _capture(tester, captureKey, 'terminal-nested-split');
    expect(tester.takeException(), isNull);
    await tester.runAsync(controller.closeAll);
    await tester.pumpAndSettle();
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  testWidgets('命令历史从右侧展开，跟随当前窗格和同步输入开关', (tester) async {
    final (controller, engine, captureKey) = await _mount(tester);
    final first = await controller.open(_host, _credentials);
    await tester.pumpAndSettle();
    await tester.tap(_button('split-horizontal'));
    await tester.pumpAndSettle();
    final second = controller.activeSessionId.value!;
    engine.sessions.first.history = ['git status --short', 'pwd'];
    engine.sessions.last.history = ['git branch'];
    await tester.tap(_terminal(controller, first));
    await tester.pumpAndSettle();
    await tester.tap(_button('input-sync'));
    await tester.pumpAndSettle();
    expect(controller.isInputSyncEnabled(controller.tabs.single.id), isTrue);

    final panel = find.byKey(const ValueKey('terminal-history-panel'));
    final rightEdge = tester.getRect(_pane(second)).right;
    await tester.tap(_button('toolbar-history'));
    await tester.pumpAndSettle();
    expect(Get.isDialogOpen, isNot(true));
    const syncHint = '同步输入已开启。点击填入本页签的所有窗格，按回车执行。';
    expect(find.text(syncHint.tr), findsOneWidget);
    final panelBounds = tester.getRect(panel);
    expect(panelBounds.left, greaterThan(tester.getRect(_pane(second)).right));
    expect(panelBounds.right, closeTo(rightEdge, 1));
    expect(
      find.byKey(const ValueKey('terminal-side-panel-dragger')),
      findsOneWidget,
    );
    expect(engine.sessions.map((session) => session.historyReads), [1, 0]);
    expect(engine.sessions.every((session) => session.written.isEmpty), isTrue);
    expect(find.text('git branch'), findsNothing);
    final search = find.descendant(
      of: find.byKey(const ValueKey('terminal-history-search')),
      matching: find.byType(EditableText),
    );
    expect(
      tester.widget<EditableText>(search).focusNode.hasPrimaryFocus,
      isTrue,
    );
    await _capture(tester, captureKey, 'terminal-command-history');
    await tester.enterText(search, 'GIT');
    await tester.pumpAndSettle();
    expect(find.text('pwd'), findsNothing);
    await tester.tap(find.text('git status --short'));
    await tester.pumpAndSettle();
    expect(panel, findsOneWidget);
    expect(engine.sessions.first.written, ['git status --short']);
    expect(engine.sessions.last.written, ['git status --short']);
    expect(
      tester
          .widget<TerminalView>(_terminal(controller, first))
          .focusNode!
          .hasPrimaryFocus,
      isTrue,
    );

    final lateHistory = Completer<TerminalHistorySnapshot>();
    engine.sessions.first.historyGate = lateHistory;
    final refresh = find.byKey(const ValueKey('terminal-history-refresh'));
    await tester.tap(refresh);
    await tester.pump();
    // 非破坏性刷新：刷新过程中保留当前列表，同时刷新按钮禁用。
    expect(find.text('git status --short'), findsOneWidget);
    expect(_refreshIcon(tester, refresh), AppIcons.hourglass);
    expect(tester.widget<AppIconButton>(refresh).onPressed, isNull);
    await tester.tap(_terminal(controller, second));
    await tester.pumpAndSettle();
    expect(controller.activeSessionId.value, second);
    lateHistory.complete(
      const TerminalHistorySnapshot(
        shell: 'bash',
        entries: [TerminalHistoryEntry(command: 'git log')],
      ),
    );
    await tester.pumpAndSettle();
    expect(engine.sessions.map((session) => session.historyReads), [2, 1]);
    expect(find.text('git log'), findsNothing);
    await tester.tap(_button('input-sync'));
    await tester.pumpAndSettle();
    expect(find.text(syncHint.tr), findsNothing);
    await tester.tap(find.text('git branch'));
    await tester.pumpAndSettle();
    expect(engine.sessions.first.written, ['git status --short']);
    expect(engine.sessions.last.written, ['git status --short', 'git branch']);

    await tester.tap(_button('toolbar-status'));
    await tester.pumpAndSettle();
    final statusPanel = find.byKey(const ValueKey('server-status-details'));
    expect(panel, findsNothing);
    expect(tester.getRect(statusPanel), panelBounds);
    await tester.tap(_button('toolbar-history'));
    await tester.pumpAndSettle();
    expect(statusPanel, findsNothing);
    expect(tester.getRect(panel), panelBounds);
    await tester.tap(_button('toolbar-history'));
    await tester.pumpAndSettle();
    expect(panel, findsNothing);
    expect(tester.getRect(_pane(second)).right, closeTo(rightEdge, 1));

    await tester.runAsync(controller.closeAll);
    await tester.pumpAndSettle();
  });

  testWidgets('拖动分隔条通知远端尺寸，嵌套、切换和关闭窗格保留比例及终端状态', (tester) async {
    final (controller, engine, _) = await _mount(tester);
    final first = await controller.open(_host, _credentials);
    await tester.pumpAndSettle();
    engine.sessions.first.output.add(
      List.generate(180, (index) => 'line $index\r\n').join(),
    );
    await tester.pumpAndSettle();
    final original = tester.widget<TerminalView>(_terminal(controller, first));
    final scroll = original.scrollController!;
    scroll.jumpTo(scroll.position.maxScrollExtent - 200);
    await tester.pumpAndSettle();
    await tester.tap(_button('split-horizontal'));
    await tester.pumpAndSettle();
    final second = controller.activeSessionId.value!;
    expect(
      tester
          .widget<TerminalView>(_terminal(controller, first))
          .scrollController,
      same(scroll),
    );
    final before = tester.getRect(_pane(first));
    final other = tester.getRect(_pane(second));
    final beforeColumns = controller.sessions.first.terminal!.viewWidth;
    expect(other.left, greaterThan(before.right));
    await tester.dragFrom(
      tester.getCenter(find.byType(shadcn.HorizontalResizableDragger)),
      const Offset(100, 0),
    );
    await tester.pumpAndSettle();
    await tester.pump(const Duration(milliseconds: 200));
    await tester.pumpAndSettle();
    final resized = tester.getRect(_pane(first));
    expect(resized.width, greaterThan(before.width + 70));
    final terminal = controller.sessions.first.terminal!;
    expect(terminal.viewWidth, greaterThan(beforeColumns));
    expect(engine.sessions.first.sizes.last, (
      terminal.viewWidth,
      terminal.viewHeight,
    ));
    await tester.tap(_button('split-vertical'));
    await tester.pumpAndSettle();
    final third = controller.activeSessionId.value!;
    expect(tester.getRect(_pane(first)).width, closeTo(resized.width, 1));
    final offset = scroll.offset;
    await controller.open(_host, _credentials);
    await tester.pumpAndSettle();
    controller.activateTab(first);
    await tester.pumpAndSettle();
    expect(tester.getRect(_pane(first)).width, closeTo(resized.width, 1));
    expect(scroll.offset, closeTo(offset, 1));
    await tester.tap(find.byKey(ValueKey('terminal-pane-close-$third')));
    await tester.pumpAndSettle();
    expect(engine.sessions[2].closes, 1);
    expect(controller.tabs.first.sessionIds, [first, second]);
    expect(tester.getRect(_pane(first)).width, closeTo(resized.width, 1));
    final divider = tester.getCenter(
      find.byType(shadcn.HorizontalResizableDragger),
    );
    await tester.tapAt(divider, kind: PointerDeviceKind.mouse);
    await tester.pump(const Duration(milliseconds: 50));
    await tester.tapAt(divider, kind: PointerDeviceKind.mouse);
    await tester.pumpAndSettle();
    expect(tester.getRect(_pane(first)).width, closeTo(before.width, 1));
    expect(tester.getRect(_pane(second)).width, closeTo(other.width, 1));
    await tester.tap(find.byKey(ValueKey('terminal-pane-close-$first')));
    await tester.pumpAndSettle();
    expect(controller.tabs.first.id, first);
    expect(controller.tabs.first.sessionIds, [second]);
    expect(engine.sessions[1].closes, 0);
    await tester.tap(find.byKey(ValueKey('session-tab-close-$first')));
    await tester.pumpAndSettle();
    expect(engine.sessions[1].closes, 1);
    expect(controller.tabs, hasLength(1));
    expect(tester.takeException(), isNull);
    await tester.runAsync(controller.closeAll);
    await tester.pumpAndSettle();
  });

  testWidgets('后台连接失败等标签可见时显示，未选中的分屏和已访问的错误页正常保留', (tester) async {
    final (controller, engine, _) = await _mount(tester);
    final first = await controller.open(_host, _credentials);
    await tester.pumpAndSettle();
    final original = tester.state<TerminalViewState>(
      _terminal(controller, first),
    );
    final gate = Completer<void>();
    engine.nextConnection = gate;
    final opening = controller.splitTerminal(
      first,
      SessionSplitAxis.horizontal,
    );
    await tester.pump();
    final split = controller.activeSessionId.value!;
    expect(_pane(split), findsOneWidget);
    controller.activate(first);
    final other = await controller.open(_host, _credentials);
    await tester.pumpAndSettle();
    gate.completeError(const SshEngineException('分屏连接失败'));
    expect(await opening, split);
    await tester.pumpAndSettle();
    expect(controller.sessionById(split)?.phase, SessionPhase.failed);
    final error = find.text('分屏连接失败', skipOffstage: false);
    expect(error, findsNothing);

    controller.activate(first);
    await tester.pumpAndSettle();
    expect(controller.activeSessionId.value, first);
    expect(
      find.descendant(of: _pane(split), matching: find.text('分屏连接失败')),
      findsOneWidget,
    );
    expect(
      tester.state<TerminalViewState>(_terminal(controller, first)),
      same(original),
    );
    final displayed = tester.element(error);
    controller.activate(other);
    await tester.pumpAndSettle();
    expect(tester.element(error), same(displayed));
    controller.activate(split);
    await tester.pumpAndSettle();
    expect(tester.element(error), same(displayed));
    await tester.tap(find.text('重试'.tr));
    await tester.pumpAndSettle();
    expect(error, findsNothing);
    expect(_terminal(controller, split), findsOneWidget);
    await tester.runAsync(controller.closeAll);
    await tester.pumpAndSettle();
  });

  testWidgets('最大化窗格和快捷键还原保留终端状态及分屏比例', (tester) async {
    final (controller, engine, _) = await _mount(tester);
    final first = await controller.open(_host, _credentials);
    await tester.pumpAndSettle();

    Future<void> zoomChord() async {
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.enter);
      await tester.sendKeyRepeatEvent(LogicalKeyboardKey.enter);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.enter);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pumpAndSettle();
    }

    await zoomChord();
    expect(engine.sessions.single.written, isEmpty);
    final second = (await controller.splitTerminal(
      first,
      SessionSplitAxis.horizontal,
    ))!;
    await tester.pumpAndSettle();
    await tester.dragFrom(
      tester.getCenter(find.byType(shadcn.HorizontalResizableDragger)),
      const Offset(100, 0),
    );
    await tester.pumpAndSettle();
    final firstSize = tester.getSize(_pane(first));
    final secondSize = tester.getSize(_pane(second));
    final terminal = tester.state<TerminalViewState>(
      _terminal(controller, second),
    );
    final focus = tester
        .widget<TerminalView>(_terminal(controller, second))
        .focusNode!;

    await tester.tap(_button('input-sync'));
    await tester.tap(find.byKey(ValueKey('terminal-pane-zoom-$second')));
    await tester.pumpAndSettle();
    expect(tester.getSize(_pane(second)).width, greaterThan(secondSize.width));
    expect(_pane(first), findsNothing);
    expect(controller.isInputSyncEnabled(first), isFalse);
    expect(focus.hasPrimaryFocus, isTrue);
    expect(
      tester.state<TerminalViewState>(_terminal(controller, second)),
      same(terminal),
    );
    final hidden = find.byWidgetPredicate(
      (widget) =>
          widget is TerminalView &&
          identical(
            widget.terminal,
            controller.sessions
                .firstWhere((session) => session.id == first)
                .terminal,
          ),
      skipOffstage: false,
    );
    expect(
      tester.widget<TerminalView>(hidden).focusNode!.canRequestFocus,
      isFalse,
    );

    await zoomChord();
    expect(tester.getSize(_pane(first)), firstSize);
    expect(tester.getSize(_pane(second)), secondSize);
    expect(
      tester.state<TerminalViewState>(_terminal(controller, second)),
      same(terminal),
    );
    expect(engine.sessions.every((session) => session.written.isEmpty), isTrue);
    expect(focus.hasPrimaryFocus, isTrue);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    expect(engine.sessions.map((session) => session.written.join()), [
      '',
      '\r',
    ]);
    await tester.runAsync(controller.closeAll);
    await tester.pumpAndSettle();
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  testWidgets('Windows 字号快捷键只在终端生效，Ctrl+- 发送撤销', (tester) async {
    final (controller, engine, _) = await _mount(tester);
    final id = await controller.open(_host, _credentials);
    final settings = Get.find<SettingsController>();
    settings.sidebarVisible.value = true;
    await tester.pumpAndSettle();

    Future<void> minus({required bool shift}) async {
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      if (shift) await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.minus);
      if (shift) await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pumpAndSettle();
    }

    final initialSize = settings.terminalFontSize.value;
    await tester.enterText(find.byKey(const ValueKey('sidebar-search')), 'ssh');
    await minus(shift: true);
    expect(settings.terminalFontSize.value, initialSize);
    expect(engine.sessions.single.written, isEmpty);

    await tester.tap(_terminal(controller, id));
    await tester.pumpAndSettle();
    await minus(shift: false);
    expect(engine.sessions.single.written, ['\x1f']);
    expect(settings.terminalFontSize.value, initialSize);
    await minus(shift: true);
    expect(settings.terminalFontSize.value, initialSize - 1);
    expect(engine.sessions.single.written, ['\x1f']);
    await tester.runAsync(controller.closeAll);
    await tester.pumpAndSettle();
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  testWidgets('从侧栏拖入不同服务到左侧，键盘同步只影响当前标签', (tester) async {
    final (controller, engine, _) = await _mount(tester);
    final hosts = Get.find<HostController>();
    const other = Host(id: 'two', name: 'Worker', hostname: 'worker.test');
    await hosts.save(other);
    await hosts.savePassword(other.id, 'fixture-worker-password');
    Get.find<SettingsController>().sidebarVisible.value = true;
    final outside = await controller.open(_host, _credentials);
    final first = await controller.open(_host, _credentials);
    await tester.pumpAndSettle();

    final row = find.byKey(const ValueKey('sidebar-host-row-two'));
    final left = find.byKey(ValueKey('terminal-drop-$first-left'));
    final start = tester.getCenter(row);
    final drag = await tester.startGesture(
      start,
      kind: PointerDeviceKind.mouse,
    );
    await drag.moveBy(const Offset(18, 0));
    await tester.pump();
    await drag.moveTo(tester.getCenter(left));
    await tester.pump();
    await drag.up();
    await tester.pumpAndSettle();

    final second = controller.activeSessionId.value!;
    expect(controller.tabs, hasLength(2));
    expect(controller.tabForSession(first)!.sessionIds, [second, first]);
    expect(
      tester.getRect(_pane(second)).right,
      lessThan(tester.getRect(_pane(first)).left),
    );
    expect(engine.logins.last.$1.id, other.id);
    expect(engine.logins.last.$2.password, 'fixture-worker-password');

    await tester.tap(_button('input-sync'));
    await tester.tap(_terminal(controller, second));
    await tester.pumpAndSettle();
    tester.testTextInput.enterText('中文');
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    expect(engine.sessions.map((session) => session.written.join()), [
      '',
      '中文\r',
      '中文\r',
    ]);

    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async =>
          call.method == 'Clipboard.getData' ? {'text': 'one\ntwo\n'} : null,
    );
    await tester.tap(
      _terminal(controller, second),
      buttons: kSecondaryMouseButton,
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('粘贴'.tr));
    await tester.pumpAndSettle();
    expect(find.textContaining('将粘贴到 2 个窗格'), findsOneWidget);
    expect(
      find.textContaining('${other.name} · ${_host.name}'),
      findsOneWidget,
    );
    await tester.tap(find.byKey(const ValueKey('terminal-paste-cancel')));
    await tester.pumpAndSettle();
    expect(engine.sessions.map((session) => session.written.join()), [
      '',
      '中文\r',
      '中文\r',
    ]);

    controller.activateTab(outside);
    await tester.pumpAndSettle();
    controller.activateTab(first);
    await tester.pumpAndSettle();
    expect(controller.isInputSyncEnabled(first), isFalse);
    tester.testTextInput.enterText('pwd');
    await tester.pump();
    expect(engine.sessions.map((session) => session.written.join()), [
      '',
      '中文\r',
      '中文\rpwd',
    ]);
    await tester.runAsync(controller.closeAll);
    await tester.pumpAndSettle();
  });

  testWidgets('快捷键和下拉切换不同服务的窗格，保留各自的运维状态', (tester) async {
    final (controller, engine, _) = await _mount(tester);
    final first = await controller.open(_host, _credentials);
    const other = Host(
      id: 'monitor-two',
      name: 'Worker',
      hostname: 'worker.test',
      port: 2207,
    );
    final second = (await controller.splitToHost(
      first,
      other,
      _credentials,
      edge: SessionSplitEdge.right,
    ))!;
    await tester.pumpAndSettle();
    controller.activate(first);
    await tester.pumpAndSettle();
    await tester.tap(_button('toolbar-processes'));
    await tester.pumpAndSettle();
    final search = find.byKey(const ValueKey('process-manager-search'));
    final firstTarget = '运维目标：@name'.trParams({'name': _host.name});
    expect(find.text(firstTarget), findsOneWidget);
    await tester.enterText(search, 'mem-worker');
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('process-manager-pause')));
    await tester.pumpAndSettle();
    final firstSource = engine.sessions.last;
    final reads = firstSource.processReads;
    await tester.tap(_terminal(controller, first));
    await tester.pumpAndSettle();
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.bracketRight);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pumpAndSettle();
    expect(controller.activeSessionId.value, second);
    expect(find.text('运维目标：Worker'), findsOneWidget);
    expect(find.text('mem-worker'), findsNothing);
    expect(engine.logins.last.$1.id, other.id);
    expect(find.text('rocky@worker.test:2207'), findsOneWidget);
    expect(find.text('${other.name} / ${_host.name}'), findsOneWidget);
    await tester.tap(_button('pane-picker'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    final worker = find.widgetWithText(shadcn.MenuButton, '2. ${other.name}');
    expect(
      tester.widget<shadcn.MenuButton>(worker).leading,
      isA<AppIcon>().having((icon) => icon.icon, 'icon', AppIcons.check),
    );
    await tester.tap(
      find.widgetWithText(shadcn.MenuButton, '1. ${_host.name}'),
    );
    await tester.pumpAndSettle();
    expect(controller.activeSessionId.value, first);
    expect(find.text('rocky@example.test'), findsOneWidget);
    expect(find.text('rocky@worker.test:2207'), findsNothing);
    expect(find.text('${_host.name} / ${other.name}'), findsOneWidget);
    expect(
      tester
          .widget<TerminalView>(_terminal(controller, first))
          .focusNode!
          .hasPrimaryFocus,
      isTrue,
    );
    expect(find.text('mem-worker'), findsOneWidget);
    expect(find.text(firstTarget), findsOneWidget);
    await tester.pump(const Duration(seconds: 4));
    expect(firstSource.processReads, reads);
    expect(
      engine.sessions.take(2).every((session) => session.written.isEmpty),
      isTrue,
    );
    await tester.runAsync(controller.closeAll);
    await tester.pumpAndSettle();
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  testWidgets('将首个窗格移到新标签时保留终端、滚动位置和连接，原标签保留其他窗格', (tester) async {
    final (controller, engine, _) = await _mount(tester);
    final first = await controller.open(_host, _credentials);
    final outside = await controller.open(_host, _credentials);
    final second = (await controller.splitTerminal(
      first,
      SessionSplitAxis.horizontal,
    ))!;
    await tester.pumpAndSettle();
    controller.activate(first);
    await tester.pumpAndSettle();
    final originalState = tester.state<TerminalViewState>(
      _terminal(controller, first),
    );
    final originalView = tester.widget<TerminalView>(
      _terminal(controller, first),
    );
    final scroll = originalView.scrollController!;
    final connection = engine.sessions.first;
    connection.output.add(
      List.generate(160, (i) => 'detach-line-$i\r\n').join(),
    );
    await tester.pumpAndSettle();
    scroll.jumpTo(120);
    await tester.pumpAndSettle();
    await tester.tap(_button('input-sync'));
    await tester.pumpAndSettle();
    expect(controller.isInputSyncEnabled(first), isTrue);
    await tester.tap(find.byKey(ValueKey('terminal-pane-detach-$first')));
    await tester.pumpAndSettle();

    final detached = controller.tabForSession(first)!;
    expect(detached.id, isNot(first));
    expect(controller.tabs.map((tab) => tab.id), [first, detached.id, outside]);
    expect(controller.tabById(first)!.sessionIds, [second]);
    expect(detached.sessionIds, [first]);
    expect(controller.activeTabId, detached.id);
    expect(controller.isInputSyncEnabled(first), isFalse);
    expect(_button('pane-picker'), findsNothing);
    expect(
      tester.state<TerminalViewState>(_terminal(controller, first)),
      same(originalState),
    );
    expect(scroll.offset, closeTo(120, 1));
    expect(originalView.focusNode!.hasPrimaryFocus, isTrue);
    expect(engine.sessions.map((session) => session.shellStarts), [1, 1, 1]);
    expect(connection.closes, 0);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    expect(connection.written, ['\r']);
    expect(
      engine.sessions.skip(1).every((session) => session.written.isEmpty),
      isTrue,
    );
    await tester.tap(find.byKey(ValueKey('session-tab-close-${detached.id}')));
    await tester.pumpAndSettle();
    expect(connection.closes, 1);
    expect(controller.tabById(first)!.sessionIds, [second]);
    await tester.runAsync(controller.closeAll);
    await tester.pumpAndSettle();
  });

  testWidgets('Docker 实时日志使用独立连接，支持暂停、筛选、重连和释放', (tester) async {
    String? copied;
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        copied = (call.arguments as Map<Object?, Object?>)['text'] as String;
      }
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );
    final (controller, engine, _) = await _mount(tester);
    final id = await controller.open(_host, _credentials);
    await tester.pumpAndSettle();
    await tester.tap(_button('toolbar-docker'));
    await tester.pumpAndSettle();
    final container = dockerResource();
    await _dockerMenu(tester, container);
    final logsItem = find.widgetWithText(shadcn.MenuButton, '查看实时日志'.tr);
    expect(
      tester.widget<shadcn.MenuButton>(logsItem).leading,
      isA<AppIcon>().having((icon) => icon.icon, 'icon', AppIcons.fileText),
    );
    await tester.tap(logsItem);
    await tester.pumpAndSettle();

    final (opened, logs) = engine.sessions.last.dockerLogs.single;
    expect(opened.id, container.id);
    final logId = controller.activeSession!.id;
    expect(controller.activeSession!.kind, SessionKind.containerLogs);
    expect(controller.tabs.map((tab) => tab.id), [id, logId]);
    expect(Get.isDialogOpen, isFalse);
    final output = find.byKey(const ValueKey('docker-live-log-output'));
    expect(output, findsOneWidget);
    logs.chunks.add('\x1b]8;;private');
    logs.chunks.add('-uri\x1b\\first line\n');
    await tester.pump();
    await tester.pumpAndSettle(const Duration(milliseconds: 110));
    expect(find.text('first line'), findsOneWidget);
    expect(find.textContaining('private-uri'), findsNothing);
    final polling = engine.sessions.firstWhere(
      (session) => session.dockerReads.isNotEmpty,
    );
    expect(polling, isNot(same(engine.sessions.last)));
    expect(await controller.openDockerLogs(id, container), logId);
    expect(controller.tabs, hasLength(2));
    controller.activate(id);
    await tester.pumpAndSettle();
    expect(output, findsNothing);
    logs.chunks.add('received in background\n');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 110));
    controller.activate(logId);
    await tester.pumpAndSettle();
    expect(find.text('received in background'), findsOneWidget);
    await tester.runAsync(() => controller.close(id));
    await tester.pumpAndSettle();
    expect(polling.closes, 1);
    expect(logs.chunks.isClosed, isFalse);
    expect(controller.activeSession!.id, logId);
    await tester.tap(find.byKey(const ValueKey('docker-log-follow')));
    logs.chunks.add('second line\n');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 110));
    expect(find.text('second line'), findsNothing);
    await tester.tap(find.byKey(const ValueKey('docker-log-follow')));
    await tester.pumpAndSettle();
    expect(find.text('second line'), findsOneWidget);
    final selectable = tester.state<SelectableRegionState>(
      find.descendant(of: output, matching: find.byType(SelectableRegion)),
    );
    selectable.selectAll(SelectionChangedCause.keyboard);
    selectable.contextMenuButtonItems
        .singleWhere((item) => item.type == ContextMenuButtonType.copy)
        .onPressed!();
    await tester.pump();
    expect(copied, 'first line\nreceived in background\nsecond line');
    await tester.enterText(
      find.byKey(const ValueKey('docker-log-filter')),
      'second',
    );
    await tester.pumpAndSettle();
    expect(find.text('first line'), findsNothing);
    expect(find.text('second line'), findsOneWidget);
    final wrap = find.byKey(const ValueKey('docker-log-wrap'));
    await tester.tap(wrap);
    await tester.pumpAndSettle();
    expect(tester.widget<Text>(find.text('second line')).softWrap, isFalse);
    await tester.tap(wrap);
    await tester.pumpAndSettle();
    logs.chunks.add('prefix sec');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 110));
    expect(find.text('prefix sec'), findsNothing);
    logs.chunks.add('ond');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 110));
    expect(find.text('prefix second'), findsOneWidget);
    logs.chunks.add(' complete\n');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 110));
    expect(find.text('prefix second'), findsNothing);
    expect(find.text('prefix second complete'), findsOneWidget);
    logs.chunks.add(
      '${List.filled(4096, 'discard gap').join('\n')}\nsecond tail\n',
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 110));
    expect(find.text('prefix second complete'), findsNothing);
    expect(find.text('second line'), findsNothing);
    expect(find.text('second tail'), findsOneWidget);
    unawaited(logs.chunks.close());
    await tester.pumpAndSettle();
    final retry = find.byKey(const ValueKey('docker-log-retry'));
    expect(retry, findsOneWidget);
    await tester.tap(retry);
    await tester.pumpAndSettle();
    final (_, newLogs) = engine.sessions.last.dockerLogs.single;
    expect(newLogs, isNot(same(logs)));

    await tester.tap(find.byKey(ValueKey('session-tab-close-$logId')));
    await tester.pumpAndSettle();
    expect(output, findsNothing);
    expect(logs.chunks.isClosed, isTrue);
    expect(newLogs.chunks.isClosed, isTrue);
    expect(controller.tabs, isEmpty);
    await tester.runAsync(controller.closeAll);
    await tester.pumpAndSettle();
  });

  testWidgets('命令面板临时 SSH 使用解析所得地址和即时凭据，不进入已保存服务或最近记录', (tester) async {
    final (controller, engine, _) = await _mount(tester);
    final hosts = Get.find<HostController>();
    final settings = Get.find<SettingsController>();
    unawaited(showCommandPalette(tester.element(find.byType(PagaShellApp))));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byType(shadcn.TextField).last,
      'ssh -p 2224 deploy@[::1]',
    );
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('palette-action-temporary-ssh')),
      findsOneWidget,
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(find.text('保存为凭证，供其他服务复用'.tr), findsNothing);
    await tester.enterText(
      find.byType(AppTextFormField).last,
      'fixture-password',
    );
    await tester.tap(find.widgetWithText(shadcn.PrimaryButton, '连接'.tr));
    await tester.pumpAndSettle();

    final (host, credentials) = engine.logins.single;
    expect((host.hostname, host.username, host.port), ('::1', 'deploy', 2224));
    expect(credentials.password, 'fixture-password');
    expect(controller.activeSession!.host.id, host.id);
    expect(controller.recentHostIds, isEmpty);
    expect(settings.sidebarState.value.recentHostIds, isEmpty);
    expect(hosts.hosts, isEmpty);
    expect(await hosts.passwordOf(host.id), isNull);
    expect(Get.find<IdentityController>().sorted, isEmpty);
    await tester.runAsync(controller.closeAll);
    await tester.pumpAndSettle();
  });

  testWidgets('上下分屏通过 Dragger 连续调高时两侧终端保持完整行并同步最终尺寸', (tester) async {
    final (controller, engine, captureKey) = await _mount(tester);
    final first = await controller.open(_host, _credentials);
    await tester.pumpAndSettle();
    await tester.tap(_button('split-vertical'));
    await tester.pumpAndSettle();
    final second = controller.activeSessionId.value!;
    for (var index = 0; index < engine.sessions.length; index++) {
      engine.sessions[index].output.add(
        List.generate(
          100,
          (line) => 'session ${index + 1} line $line\r\n',
        ).join(),
      );
    }
    await tester.pumpAndSettle();
    await _capture(tester, captureKey, 'terminal-resize-before');
    final before = tester.getRect(_pane(first));
    final dragger = find.byType(shadcn.VerticalResizableDragger);
    expect(dragger, findsOneWidget);
    final gesture = await tester.startGesture(tester.getCenter(dragger));
    for (final dy in [11.0, 19.0, -7.0, 25.0, 32.0]) {
      await gesture.moveBy(Offset(0, dy));
      await tester.pump(const Duration(milliseconds: 40));
      for (final id in [first, second]) {
        final state = tester.state<TerminalViewState>(
          _terminal(controller, id),
        );
        final render = state.renderTerminal;
        final scroll = state.widget.scrollController!;
        final top = render.getCellOffset(Offset.zero);
        expect(
          render.getOffset(CellOffset(0, top.y)).dy,
          closeTo(0, .001),
          reason:
              'dy=$dy height=${render.size.height} line=${render.lineHeight} '
              'scroll=${scroll.offset}/${scroll.position.maxScrollExtent} '
              'rows=${state.widget.terminal.viewHeight}',
        );
      }
    }
    await _capture(tester, captureKey, 'terminal-resize-dragging');
    await gesture.up();
    await tester.pumpAndSettle();
    await tester.pump(const Duration(milliseconds: 200));
    await tester.pumpAndSettle();
    expect(
      tester.getRect(_pane(first)).height,
      greaterThan(before.height + 60),
    );
    for (var index = 0; index < controller.sessions.length; index++) {
      final session = controller.sessions[index];
      final state = tester.state<TerminalViewState>(
        _terminal(controller, session.id),
      );
      final render = state.renderTerminal;
      final terminal = session.terminal!;
      expect(terminal.viewHeight, render.size.height ~/ render.lineHeight);
      expect(engine.sessions[index].sizes.last, (
        terminal.viewWidth,
        terminal.viewHeight,
      ));
      expect(
        render.getOffset(CellOffset(0, terminal.buffer.scrollBack)).dy,
        closeTo(0, .001),
      );
      expect(
        render.cursorOffset.dy + render.lineHeight,
        lessThanOrEqualTo(render.size.height),
      );
    }
    expect(tester.takeException(), isNull);
    await _capture(tester, captureKey, 'terminal-resize-after');
    await tester.runAsync(controller.closeAll);
    await tester.pumpAndSettle();
  });

  testWidgets('嵌套分屏短提示符在两个方向拖动及等待尺寸帧时保持可见', (tester) async {
    final (controller, engine, captureKey) = await _mount(tester);
    await controller.open(_host, _credentials);
    await tester.pumpAndSettle();
    await tester.tap(_button('split-vertical'));
    await tester.pumpAndSettle();
    await tester.tap(_button('split-horizontal'));
    await tester.pumpAndSettle();
    for (var i = 0; i < engine.sessions.length; i++) {
      engine.sessions[i].output.add(
        'Last login: session ${i + 1}\r\nrocky@host:~\$ ',
      );
    }
    await tester.pumpAndSettle();

    void expectPromptsVisible() {
      for (final session in controller.sessions) {
        final render = tester
            .state<TerminalViewState>(_terminal(controller, session.id))
            .renderTerminal;
        expect(render.getOffset(const CellOffset(0, 0)).dy, closeTo(0, .001));
        expect(render.cursorOffset.dy, closeTo(render.lineHeight, .001));
      }
    }

    for (final (dragger, direction) in [
      (find.byType(shadcn.VerticalResizableDragger), const Offset(0, 1)),
      (find.byType(shadcn.HorizontalResizableDragger), const Offset(1, 0)),
    ]) {
      final gesture = await tester.startGesture(tester.getCenter(dragger));
      for (final distance in [30.0, -11.0, 21.0, -45.0]) {
        await gesture.moveBy(direction * distance);
        await tester.pump(const Duration(milliseconds: 40));
        expectPromptsVisible();
      }
      await gesture.up();
      await tester.pumpAndSettle();
      await tester.pump(const Duration(milliseconds: 200));
      await tester.pumpAndSettle();
      expectPromptsVisible();
    }
    await _capture(tester, captureKey, 'terminal-short-nested-resize');
    expect(tester.takeException(), isNull);
    await tester.runAsync(controller.closeAll);
    await tester.pumpAndSettle();
  });

  testWidgets('终端工具栏新建和复用 SFTP 页签时跟随选中的分屏目录', (tester) async {
    final (controller, engine, _) = await _mount(tester);
    final first = await controller.open(_host, _credentials);
    await tester.pumpAndSettle();
    await tester.tap(_button('split-vertical'));
    await tester.pumpAndSettle();
    final split = controller.activeSessionId.value!;
    engine.sessions[0].terminalDirectory = Future.value('/home/test');
    engine.sessions[1].terminalDirectory = Future.value('/home/test/logs');
    expect(
      tester.widget<AppIconButton>(_button('open-sftp')).tooltip,
      '文件传输'.tr,
    );
    await tester.tap(_button('open-sftp'));
    await tester.pumpAndSettle();
    final transfer = controller.activeSessionId.value!;
    expect(controller.activeSession!.kind, SessionKind.fileTransfer);
    expect(controller.activeSession!.loginUsername, 'rocky');
    expect(controller.tabs, hasLength(2));
    expect(controller.tabs.first.sessionIds, [first, split]);
    expect(engine.sessions.map((session) => session.shellStarts), [1, 1, 0]);
    expect(find.text('本地文件'), findsOneWidget);
    expect(find.text('远程文件'), findsOneWidget);
    final remote = find.byWidgetPredicate(
      (widget) =>
          widget is FileBrowserPane && widget.side == FileBrowserSide.remote,
    );
    expect(tester.widget<FileBrowserPane>(remote).cwd, '/home/test/logs');
    expect(find.text('app.log'), findsOneWidget);

    controller.activate(first);
    await tester.pumpAndSettle();
    expect(controller.activeSessionId.value, first);
    await tester.tap(_button('open-sftp'));
    await tester.pumpAndSettle();
    expect(controller.activeSessionId.value, transfer);
    expect(tester.widget<FileBrowserPane>(remote).cwd, '/home/test');
    expect(find.text('readme.txt'), findsOneWidget);
    expect(controller.tabs, hasLength(2));
    expect(engine.sessions, hasLength(3));
    expect(
      engine.sessions.take(2).expand((session) => session.written),
      isEmpty,
    );
    expect(tester.takeException(), isNull);
    await tester.runAsync(controller.closeAll);
    await tester.pumpAndSettle();
  });

  testWidgets('传输标签连接中再次打开，使用最新的终端目录', (tester) async {
    final (controller, engine, _) = await _mount(tester);
    final terminal = await controller.open(_host, _credentials);
    await tester.pumpAndSettle();
    final oldDirectory = Completer<String?>();
    engine.sessions.single.terminalDirectory = oldDirectory.future;
    final connecting = engine.nextConnection = Completer<void>();

    await tester.tap(_button('open-sftp'));
    await tester.pump();
    final transfer = controller.activeSessionId.value!;
    expect(controller.activeSession!.phase, SessionPhase.connecting);

    engine.sessions.single.terminalDirectory = Future.value('/home/test/logs');
    controller.activate(terminal);
    await tester.pump();
    await tester.tap(_button('open-sftp'));
    connecting.complete();
    await tester.pumpAndSettle();
    oldDirectory.complete('/home/test');
    await tester.pumpAndSettle();

    expect(controller.activeSessionId.value, transfer);
    expect(controller.sessions, hasLength(2));
    expect(engine.sessions, hasLength(2));
    expect(find.text('app.log'), findsOneWidget);
    expect(find.text('readme.txt'), findsNothing);
    await tester.runAsync(controller.closeAll);
    await tester.pumpAndSettle();
  });

  testWidgets('工具栏按上下文排列，悬浮窗格按钮不挡搜索，运维面板保持终端配色', (tester) async {
    final (controller, engine, captureKey) = await _mount(tester);
    final first = await controller.open(_host, _credentials);
    await tester.pumpAndSettle();
    final toolbar = find.byKey(const ValueKey('terminal-toolbar'));
    final contextBar = find.byKey(const ValueKey('terminal-toolbar-context'));
    final toolbarBounds = tester.getRect(toolbar);
    final buttonBounds = [
      tester.getRect(_button('split-horizontal')),
      tester.getRect(_button('split-vertical')),
      tester.getRect(_button('open-sftp')),
      tester.getRect(_button('toolbar-docker')),
      tester.getRect(_button('toolbar-processes')),
      tester.getRect(_button('toolbar-network-ports')),
      tester.getRect(_button('toolbar-firewall')),
      tester.getRect(_button('toolbar-crontab')),
      tester.getRect(_button('toolbar-status')),
    ];
    expect(
      find.descendant(of: contextBar, matching: find.text(_host.name)),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: contextBar,
        matching: find.text('rocky@example.test'),
      ),
      findsNothing,
    );
    expect(tester.getRect(contextBar).right, lessThan(buttonBounds.first.left));
    expect(buttonBounds.first.left, greaterThan(toolbarBounds.center.dx));
    expect(buttonBounds.last.right, closeTo(toolbarBounds.right - 6, 1));
    for (final bounds in buttonBounds) {
      expect(bounds.size, buttonBounds.first.size);
      expect(bounds.center.dy, buttonBounds.first.center.dy);
    }
    expect(buttonBounds[0].right, lessThan(buttonBounds[1].left));
    expect(buttonBounds[1].right, lessThan(buttonBounds[2].left));
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: Offset.zero);
    await mouse.moveTo(buttonBounds.last.center);
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('服务状态'.tr), findsOneWidget);
    await mouse.moveTo(Offset.zero);
    await tester.pump(const Duration(seconds: 1));
    await mouse.removePointer();
    await tester.pumpAndSettle();

    await tester.tap(_button('split-horizontal'));
    await tester.pumpAndSettle();
    final second = controller.activeSessionId.value!;
    expect(
      find.descendant(
        of: contextBar,
        matching: find.text('rocky@example.test'),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: contextBar,
        matching: find.text(
          '窗格 @index/@total'.trParams({'index': '2', 'total': '2'}),
        ),
      ),
      findsOneWidget,
    );
    for (final id in [first, second]) {
      final paneBounds = tester.getRect(_pane(id));
      final terminalBounds = tester.getRect(
        find.ancestor(
          of: _terminal(controller, id),
          matching: find.byType(TerminalPane),
        ),
      );
      expect(terminalBounds.top, closeTo(paneBounds.top + 1, 1));
      for (final action in ['detach', 'zoom', 'close']) {
        final control = tester.getRect(
          find.byKey(ValueKey('terminal-pane-$action-$id')),
        );
        expect(terminalBounds.contains(control.center), isTrue);
        expect(
          control.top,
          closeTo(terminalBounds.top + AppTheme.terminalPaneControlsInset, 1),
        );
      }
    }
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyF);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pumpAndSettle();
    final search = tester.getRect(
      find.byKey(const ValueKey('terminal-find-input')),
    );
    final floating = tester.getRect(
      find.byKey(ValueKey('terminal-pane-detach-$second')),
    );
    expect(search.right, lessThan(floating.left));
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    await tester.tap(_button('toolbar-status'));
    await tester.pumpAndSettle();
    final statusButtonWrapper = tester.widget<Container>(
      find
          .ancestor(
            of: _button('toolbar-status'),
            matching: find.byType(Container),
          )
          .first,
    );
    final statusDecoration = statusButtonWrapper.decoration! as BoxDecoration;
    expect(statusDecoration.color, AppTheme.terminalControlBackground);
    await tester.pump(const Duration(seconds: 3));
    await tester.pumpAndSettle();
    final state = tester.state<TerminalViewState>(
      _terminal(controller, second),
    );
    final settings = Get.find<SettingsController>();
    for (final mode in [AppThemeMode.light, AppThemeMode.dark]) {
      await settings.setThemeMode(mode);
      await tester.pumpAndSettle();
      final toolbarDecoration =
          tester.widget<Container>(toolbar).decoration! as BoxDecoration;
      expect(
        toolbarDecoration.color,
        TerminalColorSchemeId.pagaDark.toolbarBackground,
      );
      final statusDecoration =
          tester
                  .widget<Container>(
                    find.byKey(const ValueKey('server-status-details')),
                  )
                  .decoration!
              as BoxDecoration;
      expect(statusDecoration.color, AppTheme.terminalBackground);
      final colors = shadcn.Theme.of(tester.element(_button('toolbar-status')))
          .colorScheme;
      expect(colors.brightness, Brightness.dark);
      expect(colors.foreground, AppTheme.terminalForeground);
      expect(
        tester
            .widget<ColoredBox>(find.byKey(const ValueKey('terminal-surface')))
            .color,
        TerminalThemes.pagaDark.background,
      );
      final progressColors = find
          .byType(shadcn.LinearProgressIndicator)
          .evaluate()
          .map(
            (element) =>
                shadcn.ComponentTheme.maybeOf<
                      shadcn.LinearProgressIndicatorTheme
                    >(element)!
                    .color,
          );
      expect(progressColors, [
        AppTheme.terminalMutedForeground,
        AppTheme.serverStatusCpuColor,
        AppTheme.serverStatusMemoryColor,
        AppTheme.serverStatusDiskColor,
      ]);
      expect(
        DefaultTextStyle.of(tester.element(find.text('服务状态'.tr))).style.color,
        AppTheme.terminalForeground,
      );
      expect(
        tester.state<TerminalViewState>(_terminal(controller, second)),
        same(state),
      );
      expect(
        tester.widget<AppIconButton>(_button('toolbar-status')).tooltip,
        '服务状态'.tr,
      );
      expect(tester.takeException(), isNull);
      await _capture(tester, captureKey, 'terminal-status-${mode.name}');
    }
    await settings.updateTerminalAppearance(
      (value) =>
          value.copyWith(colorSchemeId: TerminalColorSchemeId.tokyoNight),
    );
    await tester.pumpAndSettle();
    final newToolbar =
        tester.widget<Container>(toolbar).decoration! as BoxDecoration;
    expect(
      newToolbar.color,
      TerminalColorSchemeId.tokyoNight.toolbarBackground,
    );
    expect(
      (newToolbar.border! as Border).bottom.color,
      TerminalColorSchemeId.tokyoNight.toolbarBorder,
    );
    expect(
      tester.widget<TerminalView>(_terminal(controller, second)).theme,
      TerminalThemes.tokyoNight,
    );
    expect(
      tester.state<TerminalViewState>(_terminal(controller, second)),
      same(state),
    );
    expect(engine.sessions.map((session) => session.shellStarts), [1, 1, 0]);
    await tester.runAsync(controller.closeAll);
    await tester.pumpAndSettle();
  });

  for (final locale in [const Locale('zh', 'CN'), const Locale('en', 'US')]) {
    testWidgets('进程详情点击才读取、无定时查询、可手动刷新及关闭 ${locale.languageCode}', (
      tester,
    ) async {
      final (controller, engine, captureKey) = await _mount(tester);
      unawaited(Get.updateLocale(locale));
      await tester.pumpAndSettle();
      await controller.open(_host, _credentials);
      await tester.pumpAndSettle();
      await tester.tap(_button('toolbar-processes'));
      await tester.pumpAndSettle();
      final source = engine.sessions.last;
      expect(source.detailsRead, isEmpty);
      source.detailsGate = Completer<ProcessDetails>();
      await tester.tap(find.byKey(const ValueKey('process-details-42')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('正在获取进程详情…'.tr), findsOneWidget);
      expect(source.detailsRead.single.pid, 42);
      await tester.pump(const Duration(seconds: 6));
      expect(source.detailsRead, hasLength(1));
      source.detailsGate!.complete(
        processDetails(process: source.detailsRead.single),
      );
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('process-details-path')),
        findsOneWidget,
      );
      expect(find.text('/usr/local/libexec/cpu-worker'), findsOneWidget);
      final details = find.byKey(const ValueKey('process-details-view'));
      final terminal = _terminal(controller, controller.activeSessionId.value!);
      expect(
        tester.getRect(terminal).right,
        lessThanOrEqualTo(tester.getRect(details).left),
      );
      await tester.tap(terminal);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      expect(engine.sessions.first.written.last, '\r');
      expect(details, findsOneWidget);
      expect(find.text('父进程 PID'.tr), findsOneWidget);
      expect(find.text('1-02:03:04'), findsOneWidget);
      await _capture(
        tester,
        captureKey,
        'process-details-${locale.languageCode}',
      );
      await tester.pump(const Duration(seconds: 6));
      expect(source.detailsRead, hasLength(1));
      source.detailsGate = null;
      await tester.tap(find.byKey(const ValueKey('process-details-refresh')));
      await tester.pumpAndSettle();
      expect(source.detailsRead, hasLength(2));
      await tester.tap(find.byKey(const ValueKey('process-details-close')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('process-details-view')), findsNothing);
      expect(source.terminated, isEmpty);
      await tester.runAsync(controller.closeAll);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('详情格平滑展开，切换运维面板时收起，窄窗口可切换进程', (tester) async {
    final (controller, engine, _) = await _mount(tester);
    await controller.open(_host, _credentials);
    await tester.pumpAndSettle();
    await tester.tap(_button('toolbar-docker'));
    await tester.pumpAndSettle();
    final resource = dockerResource(kind: DockerResourceKind.container);
    final dockerCard = find.byKey(ValueKey('docker-card-${resource.identity}'));
    await tester.tap(
      find.byKey(ValueKey('docker-details-${resource.identity}')),
    );
    final inspector = find.byKey(
      const ValueKey('terminal-operations-inspector'),
    );
    await tester.pump();
    await tester.pump(AppTheme.sidebarTransitionDuration ~/ 2);
    final openingWidth = tester.getSize(inspector).width;
    expect(openingWidth, greaterThan(0));
    await tester.pumpAndSettle();
    final fullWidth = tester.getSize(inspector).width;
    expect(fullWidth, greaterThan(openingWidth));
    expect(dockerCard.hitTestable(), findsOneWidget);
    expect(
      tester.getRect(inspector).left,
      greaterThan(tester.getRect(dockerCard).right),
    );
    final dockerView = find.byKey(const ValueKey('docker-details-view'));
    expect(dockerView, findsOneWidget);

    await tester.tap(_button('toolbar-processes'));
    await tester.pump();
    await tester.pump(AppTheme.sidebarTransitionDuration ~/ 2);
    expect(tester.getSize(inspector).width, lessThan(fullWidth));
    expect(tester.getSize(inspector).width, greaterThan(0));
    expect(
      find.byKey(const ValueKey('docker-details-refresh')).hitTestable(),
      findsNothing,
    );
    await tester.pumpAndSettle();
    expect(inspector, findsNothing);
    await tester.tap(_button('toolbar-docker'));
    await tester.pumpAndSettle();
    expect(dockerView, findsNothing);
    await tester.tap(_button('toolbar-processes'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('process-details-42')));
    await tester.pumpAndSettle();
    expect(
      find.descendant(of: inspector, matching: find.text('42')),
      findsOneWidget,
    );

    final source = engine.sessions.last;
    tester.view.physicalSize = const Size(860, 700);
    Get.find<SettingsController>().sidebarVisible.value = true;
    await tester.pumpAndSettle();
    final processes = find.byKey(const ValueKey('process-manager-details'));
    expect(
      tester.getRect(inspector).top,
      closeTo(tester.getRect(processes).bottom, 1),
    );
    expect(source.detailsRead.map((process) => process.pid), [42]);
    final opened = tester.element(inspector);
    final other = find.byKey(const ValueKey('process-details-81'));
    await tester.ensureVisible(other);
    await tester.tap(other);
    await tester.pumpAndSettle();
    expect(tester.element(inspector), same(opened));
    expect(
      find.descendant(of: inspector, matching: find.text('81')),
      findsOneWidget,
    );
    await tester.tap(find.byKey(const ValueKey('process-details-close')));
    final fullHeight = tester.getSize(inspector).height;
    await tester.pump();
    await tester.pump(AppTheme.sidebarTransitionDuration ~/ 2);
    expect(tester.getSize(inspector).height, lessThan(fullHeight));
    expect(tester.getSize(inspector).height, greaterThan(0));
    await tester.pumpAndSettle();
    expect(inspector, findsNothing);
    expect(other.hitTestable(), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.runAsync(controller.closeAll);
    await tester.pumpAndSettle();
  });

  testWidgets('切回 SSH 主页签后容器详情仍可打开终端和日志', (tester) async {
    final (controller, _, _) = await _mount(tester);
    final id = await controller.open(_host, _credentials);
    await tester.pumpAndSettle();
    await tester.tap(_button('toolbar-docker'));
    await tester.pumpAndSettle();
    final resource = dockerResource();
    await tester.tap(
      find.byKey(ValueKey('docker-details-${resource.identity}')),
    );
    await tester.pumpAndSettle();
    final view = find.byKey(const ValueKey('docker-details-view'));
    final terminal = find.descendant(
      of: view,
      matching: findAppIconButton('终端'.tr),
    );
    final logs = find.descendant(
      of: view,
      matching: findAppIconButton('查看实时日志'.tr),
    );

    await tester.tap(logs);
    await tester.pumpAndSettle();
    expect(controller.activeSession?.kind, SessionKind.containerLogs);
    expect(view, findsNothing);

    controller.activate(id);
    await tester.pump();
    expect(logs.hitTestable(), findsOneWidget);
    expect(terminal.hitTestable(), findsOneWidget);
    await tester.tap(terminal);
    await tester.pumpAndSettle();
    expect(controller.activeSession?.kind, SessionKind.containerTerminal);
    expect(controller.activeSession?.dockerTarget?.id, resource.id);

    controller.activate(id);
    await tester.pump();
    expect(terminal.hitTestable(), findsOneWidget);
    await tester.tap(logs);
    await tester.pumpAndSettle();
    expect(controller.activeSession?.kind, SessionKind.containerLogs);
    expect(controller.tabs, hasLength(3));
    await tester.runAsync(controller.closeAll);
    await tester.pumpAndSettle();
  });

  testWidgets('进程详情折叠时保留，切换分屏主机后返回列表', (tester) async {
    final (controller, _, _) = await _mount(tester);
    final first = await controller.open(_host, _credentials);
    await tester.pumpAndSettle();
    await tester.tap(_button('toolbar-processes'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('process-details-42')));
    await tester.pumpAndSettle();
    final details = find.byKey(const ValueKey('process-details-view'));
    expect(details, findsOneWidget);
    await tester.tap(_button('toolbar-processes'));
    await tester.pumpAndSettle();
    await tester.tap(_button('toolbar-processes'));
    await tester.pumpAndSettle();
    expect(details, findsOneWidget);
    await controller.splitToHost(
      first,
      const Host(id: 'new-target', name: 'New target', hostname: 'target.test'),
      _credentials,
      edge: SessionSplitEdge.right,
    );
    await tester.pumpAndSettle();
    expect(details.hitTestable(), findsNothing);
    controller.activate(first);
    await tester.pumpAndSettle();
    expect(details, findsNothing);
    expect(
      find.byKey(const ValueKey('process-details-42')).hitTestable(),
      findsOneWidget,
    );
    await tester.runAsync(controller.closeAll);
    await tester.pumpAndSettle();
  });

  testWidgets('进程详情失败可重试，关闭后迟到结果不更新界面或发起额外查询', (tester) async {
    final (controller, engine, _) = await _mount(tester);
    await controller.open(_host, _credentials);
    await tester.pumpAndSettle();
    await tester.tap(_button('toolbar-processes'));
    await tester.pumpAndSettle();
    final source = engine.sessions.last;
    source.detailsFailure = const SshEngineException('进程已退出，请刷新列表');
    await tester.tap(find.byKey(const ValueKey('process-details-81')));
    await tester.pumpAndSettle();
    expect(find.text('进程已退出，请刷新列表'), findsOneWidget);
    expect(source.closes, 0);
    source.detailsFailure = null;
    await tester.tap(find.byKey(const ValueKey('process-details-refresh')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('process-details-error')), findsNothing);
    expect(source.detailsRead.map((p) => p.pid), [81, 81]);
    await tester.tap(find.byKey(const ValueKey('process-details-close')));
    await tester.pumpAndSettle();
    source.detailsGate = Completer<ProcessDetails>();
    await tester.tap(find.byKey(const ValueKey('process-details-42')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.byKey(const ValueKey('process-details-close')));
    await tester.pumpAndSettle();
    source.detailsGate!.complete(
      processDetails(process: source.detailsRead.last),
    );
    await tester.pumpAndSettle();
    expect(source.detailsRead.map((p) => p.pid), [81, 81, 42]);
    expect(find.byKey(const ValueKey('process-details-view')), findsNothing);
    expect(find.byKey(const ValueKey('process-card-42')), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.runAsync(controller.closeAll);
    await tester.pumpAndSettle();
  });

  for (final locale in [const Locale('zh', 'CN'), const Locale('en', 'US')]) {
    testWidgets('进程面板排序搜索、动画折叠、切换服务状态和分屏保留数据 ${locale.languageCode}', (
      tester,
    ) async {
      final (controller, engine, captureKey) = await _mount(tester);
      unawaited(Get.updateLocale(locale));
      await tester.pumpAndSettle();
      final first = await controller.open(_host, _credentials);
      await tester.pumpAndSettle();
      final state = tester.state<TerminalViewState>(
        _terminal(controller, first),
      );
      final terminalWidth = state.widget.terminal.viewWidth;
      await tester.tap(_button('toolbar-processes'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 80));
      final details = find.byKey(const ValueKey('process-manager-details'));
      expect(details, findsOneWidget);
      await tester.pumpAndSettle();
      final width = tester.getSize(details).width;
      final source = engine.sessions.last;
      expect(engine.sessions, hasLength(2));
      expect(source.shellStarts, 0);
      expect(source.processReads, 1);
      expect(source.samples, 0);
      expect(find.byKey(const ValueKey('server-status-details')), findsNothing);
      expect(find.text('150.0%'), findsOneWidget);
      expect(find.text('50.0%'), findsOneWidget);
      expect(find.byType(shadcn.Select<ProcessSort>), findsNothing);
      expect(find.byType(shadcn.RadioCard<ProcessSort>), findsNWidgets(2));
      for (final sort in ProcessSort.values) {
        expect(
          find.descendant(
            of: find.byKey(ValueKey('process-sort-${sort.name}')),
            matching: findAppIcon(AppIcons.arrowDown),
          ),
          findsOneWidget,
        );
      }
      final search = find.byKey(const ValueKey('process-manager-search'));
      expect(tester.getSize(search).height, lessThan(AppTheme.inputMinHeight));
      expect(find.byKey(const ValueKey('process-path-42')), findsNothing);
      expect(source.detailsRead, isEmpty);
      expect(find.byKey(const ValueKey('process-details-42')), findsOneWidget);
      final terminateButton = find.byKey(
        const ValueKey('process-terminate-42'),
      );
      final detailsButton = find.byKey(const ValueKey('process-details-42'));
      expect(
        tester.getCenter(terminateButton).dy,
        closeTo(tester.getCenter(detailsButton).dy, 1),
      );
      expect(
        tester.getBottomRight(detailsButton).dx,
        lessThan(tester.getTopLeft(terminateButton).dx),
      );
      expect(
        find.descendant(
          of: detailsButton,
          matching: findAppIcon(AppIcons.info),
        ),
        findsOneWidget,
      );
      final metrics = find.byKey(const ValueKey('process-metrics-42'));
      final cpu = find.descendant(of: metrics, matching: find.text('150.0%'));
      final memory = find.descendant(of: metrics, matching: find.text('9.8%'));
      final bytes = find.descendant(
        of: metrics,
        matching: find.text(' / 100.0 MiB'),
      );
      expect(tester.getCenter(cpu).dy, closeTo(tester.getCenter(memory).dy, 1));
      expect(
        tester.getCenter(memory).dy,
        closeTo(tester.getCenter(bytes).dy, 1),
      );
      expect(
        tester.getSize(find.byKey(const ValueKey('process-card-42'))).height,
        lessThan(100),
      );
      expect(
        tester.getTopLeft(find.byKey(const ValueKey('process-card-81'))).dy,
        lessThan(
          tester.getTopLeft(find.byKey(const ValueKey('process-card-42'))).dy,
        ),
      );
      await _capture(
        tester,
        captureKey,
        'process-manager-${locale.languageCode}',
      );
      expect(
        tester
            .widget<shadcn.RadioGroup<ProcessSort>>(
              find.byKey(const ValueKey('process-manager-sort')),
            )
            .value,
        ProcessSort.memory,
      );
      await tester.tap(find.byKey(const ValueKey('process-sort-cpu')));
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<shadcn.RadioGroup<ProcessSort>>(
              find.byKey(const ValueKey('process-manager-sort')),
            )
            .value,
        ProcessSort.cpu,
      );
      expect(
        tester.getTopLeft(find.byKey(const ValueKey('process-card-42'))).dy,
        lessThan(
          tester.getTopLeft(find.byKey(const ValueKey('process-card-81'))).dy,
        ),
      );
      await tester.enterText(search, 'MEMORY');
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('process-card-81')), findsOneWidget);
      expect(find.byKey(const ValueKey('process-card-42')), findsNothing);
      final before = source.processReads;
      await tester.tap(_button('toolbar-processes'));
      await tester.pumpAndSettle();
      await tester.pump(RenderTerminal.resizeInterval);
      expect(details, findsNothing);
      expect(state.widget.terminal.viewWidth, terminalWidth);
      await tester.pump(const Duration(seconds: 6));
      expect(source.processReads, before);
      await tester.tap(_button('toolbar-processes'));
      await tester.pumpAndSettle();
      expect(tester.widget<AppTextFormField>(search).controller.text, 'MEMORY');
      expect(tester.getSize(details).width, width);
      await tester.tap(_button('toolbar-status'));
      await tester.pumpAndSettle();
      expect(details, findsNothing);
      expect(source.samples, 1);
      expect(engine.sessions, hasLength(2));
      final paused = source.processReads;
      await tester.pump(const Duration(seconds: 3));
      expect(source.processReads, paused);
      await tester.tap(_button('toolbar-processes'));
      await tester.pumpAndSettle();
      expect(tester.widget<AppTextFormField>(search).controller.text, 'MEMORY');
      final bounds = tester.getRect(details);
      await tester.tap(_button('split-horizontal'));
      await tester.pump();
      expect(tester.getRect(details), bounds);
      await tester.pumpAndSettle();
      final reads = source.processReads;
      controller.activate(first);
      await tester.pumpAndSettle();
      expect(source.processReads, reads);
      expect(
        tester.state<TerminalViewState>(_terminal(controller, first)),
        same(state),
      );
      await tester.dragFrom(
        tester.getCenter(
          find.byKey(const ValueKey('terminal-side-panel-dragger')),
        ),
        const Offset(300, 0),
      );
      await tester.pumpAndSettle();
      expect(
        tester.getSize(details).width,
        closeTo(AppTheme.serverStatusMinWidth, 1),
      );
      expect(tester.takeException(), isNull);
      await _capture(
        tester,
        captureKey,
        'process-manager-narrow-${locale.languageCode}',
      );
      await tester.runAsync(controller.closeAll);
      await tester.pumpAndSettle();
    });
  }

  for (final locale in [const Locale('zh', 'CN'), const Locale('en', 'US')]) {
    testWidgets('结束进程名称必须完全匹配，取消不发请求，成功后刷新，权限失败保持列表 ${locale.languageCode}', (
      tester,
    ) async {
      final (controller, engine, captureKey) = await _mount(tester);
      unawaited(Get.updateLocale(locale));
      await tester.pumpAndSettle();
      await controller.open(_host, _credentials);
      await tester.pumpAndSettle();
      await tester.tap(_button('toolbar-processes'));
      await tester.pumpAndSettle();
      final source = engine.sessions.last;
      final end = find.byKey(const ValueKey('process-terminate-42'));
      await tester.tap(end);
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('process-terminate-confirmation')),
        findsOneWidget,
      );
      expect(find.text('高危操作：结束进程'.tr), findsOneWidget);
      expect(source.terminated, isEmpty);
      final confirmation = find.byKey(
        const ValueKey('process-confirm-terminate'),
      );
      final nameInput = find.byKey(const ValueKey('process-terminate-name'));
      expect(
        tester.widget<shadcn.DestructiveButton>(confirmation).onPressed,
        isNull,
      );
      await _capture(
        tester,
        captureKey,
        'process-terminate-confirmation-${locale.languageCode}',
      );
      await tester.tap(find.text('取消'.tr));
      await tester.pumpAndSettle();
      expect(source.terminated, isEmpty);
      await tester.tap(end);
      await tester.pumpAndSettle();
      for (final wrong in ['', 'CPU-worker', 'cpu-worker ', ' cpu-worker']) {
        await tester.enterText(nameInput, wrong);
        await tester.pumpAndSettle();
        expect(
          tester.widget<shadcn.DestructiveButton>(confirmation).onPressed,
          isNull,
        );
        await tester.testTextInput.receiveAction(TextInputAction.done);
        await tester.pumpAndSettle();
        expect(source.terminated, isEmpty);
        expect(nameInput, findsOneWidget);
        await tester.tap(nameInput);
        await tester.pumpAndSettle();
      }
      await tester.enterText(nameInput, 'cpu-worker');
      await tester.pumpAndSettle();
      expect(
        tester.widget<shadcn.DestructiveButton>(confirmation).onPressed,
        isNotNull,
      );
      final readsBeforeConfirmation = source.processReads;
      await tester.tap(confirmation);
      await tester.pumpAndSettle();
      expect(source.terminated.single.pid, 42);
      expect(source.terminated.single.startedAt, 'Fri Nov 6 14:20:00 2026');
      expect(find.text('已发送结束请求'.tr), findsOneWidget);
      expect(source.processReads, greaterThan(readsBeforeConfirmation));
      expect(
        tester
            .widget<AppIconButton>(
              find.byKey(const ValueKey('process-terminate-1')),
            )
            .onPressed,
        isNull,
      );
      source.terminationFailure = const SshEngineException(
        '无法结束进程，进程可能已退出或权限不足',
      );
      await tester.tap(find.byKey(const ValueKey('process-terminate-81')));
      await tester.pumpAndSettle();
      await tester.enterText(nameInput, 'Memory Worker');
      await tester.pumpAndSettle();
      await tester.tap(confirmation);
      await tester.pumpAndSettle();
      expect(find.text('无法结束进程，进程可能已退出或权限不足'.tr), findsOneWidget);
      expect(find.byKey(const ValueKey('process-card-81')), findsOneWidget);
      await tester.pump(const Duration(seconds: 6));
      expect(source.terminated.map((p) => p.pid), [42, 81]);
      expect(tester.takeException(), isNull);
      await tester.runAsync(controller.closeAll);
      await tester.pumpAndSettle();
    });
  }

  testWidgets('进程列表按需构建全部进程可检索，切换页签暂停采样', (tester) async {
    final (controller, engine, _) = await _mount(tester);
    final first = await controller.open(_host, _credentials);
    await tester.pumpAndSettle();
    await tester.tap(_button('toolbar-processes'));
    await tester.pumpAndSettle();
    final source = engine.sessions.last;
    source.processList = [
      for (var i = 0; i < 2500; i++)
        remoteProcess(pid: i + 2, name: 'worker-${i + 2}'),
    ];
    await tester.tap(find.byKey(const ValueKey('process-manager-refresh')));
    await tester.pumpAndSettle();
    final visibleCards = find.byWidgetPredicate(
      (w) =>
          w.key is ValueKey<String> &&
          (w.key! as ValueKey<String>).value.startsWith('process-card-'),
    );
    expect(visibleCards.evaluate().length, lessThan(30));
    expect(find.text('2500 / 2500 个进程'), findsOneWidget);
    await tester.enterText(
      find.byKey(const ValueKey('process-manager-search')),
      '2501',
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('process-card-2501')), findsOneWidget);
    await controller.open(
      const Host(id: 'two', name: 'Other server', hostname: 'other.test'),
      _credentials,
    );
    await tester.pumpAndSettle();
    final reads = source.processReads;
    await tester.pump(const Duration(seconds: 6));
    expect(source.processReads, reads);
    controller.activateTab(first);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('process-card-2501')), findsOneWidget);
    expect(source.processReads, reads + 1);
    expect(engine.sessions, hasLength(3));
    await tester.runAsync(controller.closeAll);
    await tester.pumpAndSettle();
  });

  for (final direction in ['horizontal', 'vertical']) {
    testWidgets('$direction 分屏连接期间服务面板持续显示且宽度不跳变', (tester) async {
      final (controller, engine, captureKey) = await _mount(tester);
      final first = await controller.open(_host, _credentials);
      await tester.pumpAndSettle();
      await tester.tap(_button('toolbar-status'));
      await tester.pumpAndSettle();
      final details = find.byKey(const ValueKey('server-status-details'));
      final dragger = find.byKey(const ValueKey('terminal-side-panel-dragger'));
      await tester.dragFrom(tester.getCenter(dragger), const Offset(-80, 0));
      await tester.pumpAndSettle();
      final originalBounds = tester.getRect(details);
      final originalElement = tester.element(details);
      final originalTerminal = tester.state<TerminalViewState>(
        _terminal(controller, first),
      );
      final statusSource = engine.sessions.last;
      final samples = statusSource.samples;
      final basic = find.byKey(const ValueKey('server-status-card-basic'));
      final basicElement = tester.element(basic);
      final gate = Completer<void>();
      engine.nextConnection = gate;
      addTearDown(() {
        if (!gate.isCompleted) gate.complete();
      });

      await tester.tap(_button('split-$direction'));
      final second = controller.activeSessionId.value!;
      expect(second, isNot(first));
      expect(controller.activeSession!.phase, SessionPhase.connecting);
      expect(controller.activeSession!.engineSession, isNull);
      for (final elapsed in [
        Duration.zero,
        const Duration(milliseconds: 16),
        const Duration(milliseconds: 200),
        const Duration(seconds: 3),
      ]) {
        await tester.pump(elapsed);
        expect(details, findsOneWidget);
        expect(find.text('连接建立后将显示服务状态'.tr), findsNothing);
        expect(find.text('正在获取服务状态…'.tr), findsNothing);
        expect(find.text('Ubuntu 24.04 LTS'), findsOneWidget);
        expect(tester.element(basic), same(basicElement));
        expect(tester.element(details), same(originalElement));
        expect(tester.getRect(details), originalBounds);
        expect(_pane(second), findsOneWidget);
        expect(
          tester.getRect(_pane(second)).right,
          lessThanOrEqualTo(originalBounds.left),
        );
        expect(
          tester.widget<AppIconButton>(_button('toolbar-status')).semanticLabel,
          '折叠服务状态'.tr,
        );
        expect(
          tester.state<TerminalViewState>(_terminal(controller, first)),
          same(originalTerminal),
        );
      }
      expect(statusSource.samples, samples + 1);
      expect(engine.sessions.first.samples, 0);
      await _capture(tester, captureKey, 'status-split-$direction-connecting');
      gate.complete();
      await tester.pumpAndSettle();
      expect(controller.activeSession!.phase, SessionPhase.ready);
      expect(tester.element(details), same(originalElement));
      expect(tester.getRect(details), originalBounds);
      expect(engine.sessions.last.samples, 0);
      expect(statusSource.samples, samples + 1);
      expect(engine.sessions, hasLength(3));
      await _capture(tester, captureKey, 'status-split-$direction-connected');
      await tester.tap(find.byKey(ValueKey('terminal-pane-close-$second')));
      await tester.pumpAndSettle();
      expect(tester.element(details), same(originalElement));
      expect(tester.getRect(details), originalBounds);
      expect(controller.activeSessionId.value, first);
      expect(tester.takeException(), isNull);
      await tester.runAsync(controller.closeAll);
      await tester.pumpAndSettle();
    });
  }

  testWidgets('分屏连接期间可折叠服务面板，连接完成后保持折叠且不采样', (tester) async {
    final (controller, engine, _) = await _mount(tester);
    await controller.open(_host, _credentials);
    await tester.pumpAndSettle();
    await tester.tap(_button('toolbar-status'));
    await tester.pumpAndSettle();
    final details = find.byKey(const ValueKey('server-status-details'));
    final statusSource = engine.sessions.last;
    final width = tester.getSize(details).width;
    final gate = Completer<void>();
    engine.nextConnection = gate;
    addTearDown(() {
      if (!gate.isCompleted) gate.complete();
    });
    await tester.tap(_button('split-vertical'));
    await tester.pump();
    expect(details, findsOneWidget);
    final toggle = tester.widget<AppIconButton>(_button('toolbar-status'));
    expect(toggle.onPressed, isNotNull);
    await tester.tap(_button('toolbar-status'));
    await tester.pump();
    expect(details, findsOneWidget);
    await tester.pump(const Duration(milliseconds: 250));
    expect(details, findsNothing);
    gate.complete();
    await tester.pumpAndSettle();
    expect(details, findsNothing);
    expect(engine.sessions.last.samples, 0);
    expect(statusSource.samples, 1);
    await tester.tap(_button('toolbar-status'));
    await tester.pumpAndSettle();
    expect(tester.getSize(details).width, width);
    expect(statusSource.samples, 2);
    expect(engine.sessions, hasLength(3));
    expect(tester.takeException(), isNull);
    await tester.runAsync(controller.closeAll);
    await tester.pumpAndSettle();
  });

  testWidgets('分屏切换共用页签独立状态连接并保留采样，关闭首个窗格后仍可用', (tester) async {
    final (controller, engine, _) = await _mount(tester);
    final first = await controller.open(_host, _credentials);
    await tester.pumpAndSettle();
    final second = (await controller.splitTerminal(
      first,
      SessionSplitAxis.horizontal,
    ))!;
    await tester.pumpAndSettle();
    await tester.tap(_button('toolbar-status'));
    await tester.pumpAndSettle();
    final source = engine.sessions.last;
    final details = find.byKey(const ValueKey('server-status-details'));
    final panelElement = tester.element(details);
    final card = find.byKey(const ValueKey('server-status-card-cpu'));
    final cpuElement = tester.element(card);
    expect(engine.sessions.map((session) => session.samples), [0, 0, 1]);
    expect(engine.sessions.map((session) => session.shellStarts), [1, 1, 0]);
    await tester.pump(const Duration(seconds: 3));
    await tester.pumpAndSettle();
    expect(find.text('60.0%'), findsOneWidget);
    final updated = find.byKey(const ValueKey('server-status-updated'));
    final timestamp = tester.widget<Text>(updated).data;
    await tester.tap(_terminal(controller, first));
    for (final elapsed in [Duration.zero, const Duration(milliseconds: 16)]) {
      await tester.pump(elapsed);
      expect(tester.element(details), same(panelElement));
      expect(tester.element(card), same(cpuElement));
      expect(tester.widget<Text>(updated).data, timestamp);
      expect(find.text('60.0%'), findsOneWidget);
      expect(find.text('正在获取服务状态…'.tr), findsNothing);
    }
    expect(engine.sessions.map((session) => session.samples), [0, 0, 2]);
    await tester.tap(_terminal(controller, second));
    await tester.pumpAndSettle();
    expect(engine.sessions, hasLength(3));
    expect(source.samples, 2);
    await tester.pump(const Duration(seconds: 3));
    await tester.pump();
    expect(engine.sessions.map((session) => session.samples), [0, 0, 3]);
    await tester.tap(find.byKey(ValueKey('terminal-pane-close-$first')));
    await tester.pumpAndSettle();
    expect(controller.activeSessionId.value, second);
    expect(source.samples, 3);
    expect(source.closes, 0);
    expect(tester.element(details), same(panelElement));
    expect(find.text('60.0%'), findsOneWidget);
    await controller.splitTerminal(second, SessionSplitAxis.horizontal);
    await tester.pumpAndSettle();
    await controller.splitTerminal(second, SessionSplitAxis.vertical);
    await tester.pumpAndSettle();
    tester.view.physicalSize = const Size(480, 360);
    await tester.pumpAndSettle();
    expect(find.byType(TerminalView), findsNWidgets(3));
    expect(find.byKey(const ValueKey('server-status-details')), findsNothing);
    expect(
      find.byKey(const ValueKey('server-status-floating-toggle')),
      findsNothing,
    );
    expect(tester.takeException(), isNull);
    await tester.runAsync(controller.closeAll);
    await tester.pumpAndSettle();
    expect(source.closes, 1);
  });
}
