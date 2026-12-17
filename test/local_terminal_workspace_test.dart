import 'dart:async';

import 'package:drift/native.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:pagashell/app.dart';
import 'package:pagashell/application/forward/global_port_forward_controller.dart';
import 'package:pagashell/application/forward/x11_forwarding_controller.dart';
import 'package:pagashell/application/hosts/host_controller.dart';
import 'package:pagashell/application/session/session.dart';
import 'package:pagashell/application/session/session_controller.dart';
import 'package:pagashell/application/session/session_layout.dart';
import 'package:pagashell/application/settings/settings_controller.dart';
import 'package:pagashell/domain/entities/host.dart';
import 'package:pagashell/domain/ssh/host_key.dart';
import 'package:pagashell/domain/ssh/ssh_engine.dart';
import 'package:pagashell/domain/terminal/local_terminal.dart';
import 'package:pagashell/domain/terminal/terminal_history.dart';
import 'package:pagashell/domain/terminal/terminal_recording.dart';
import 'package:pagashell/infrastructure/db/app_database.dart';
import 'package:pagashell/infrastructure/db/drift_known_host_repository.dart';
import 'package:pagashell/presentation/components/app_text_form_field.dart';
import 'package:pagashell/presentation/hosts/host_edit_dialog.dart';
import 'package:pagashell/presentation/shell/connect_flow.dart';

import 'support/fixture_terminal.dart';
import 'support/in_memory_binding.dart';

class _LocalEngine implements LocalTerminalEngine {
  final connections = <({String host, int port})>[];
  bool failNext = false;

  @override
  Future<LocalTerminalProcess> openTelnet({
    required String host,
    required int port,
    required int cols,
    required int rows,
  }) {
    connections.add((host: host, port: port));
    if (failNext) {
      failNext = false;
      throw StateError('unavailable');
    }
    return open(cols: cols, rows: rows);
  }

  final processes = <_LocalProcess>[];
  Completer<void>? gate;

  @override
  Future<_LocalProcess> open({required int cols, required int rows}) async {
    final process = _LocalProcess();
    processes.add(process);
    await gate?.future;
    return process;
  }
}

class _LocalProcess
    implements LocalTerminalProcess, TerminalHistorySource, TerminalRecorder {
  int stops = 0;
  @override
  Future<void> startRecording(String path, int columns, int rows) async {}
  @override
  Future<void> stopRecording() async {
    stops++;
  }

  final output = StreamController<String>();
  final writes = <String>[];
  final resizes = <(int, int)>[];
  int closes = 0;

  @override
  Future<TerminalHistorySnapshot> readTerminalHistory() async =>
      const TerminalHistorySnapshot(
        shell: 'zsh',
        entries: [TerminalHistoryEntry(command: 'git status')],
      );

  @override
  Stream<TerminalFrame> startTerminalShell({
    required int cols,
    required int rows,
    int scrollback = 10000,
  }) => TerminalFrameFixture(
    columns: cols,
    rows: rows,
    scrollback: scrollback,
  ).decode(output.stream);
  @override
  Future<void> acknowledgeTerminalFrame(int frameId) async {}
  @override
  void write(String data) => writes.add(data);
  @override
  void resizeTerminal(int cols, int rows) => resizes.add((cols, rows));
  @override
  Future<void> close() async {
    closes++;
    if (!output.isClosed) unawaited(output.close());
  }
}

class _MoshProcess extends _LocalProcess implements MoshReachability {
  final network = StreamController<bool>();
  @override
  Stream<bool> get interruptions => network.stream;

  @override
  Future<void> close() async {
    unawaited(network.close());
    await super.close();
  }
}

class _MoshEngine implements SshEngine, MoshEngine {
  final connections = <(Host, SshCredentials)>[];
  int sshAttempts = 0;
  final processes = <_MoshProcess>[];
  SshHostKey? presented;
  bool waitForCancel = false;

  @override
  Future<LocalTerminalProcess> connectMosh(
    Host host,
    SshCredentials credentials, {
    required HostKeyVerifier verifyHostKey,
    required Future<void> cancelled,
    required int cols,
    required int rows,
  }) async {
    connections.add((host, credentials));
    if (presented case final key?) {
      if (!await verifyHostKey(key)) throw const SshEngineException('连接已取消');
    }
    if (waitForCancel) await cancelled;
    final process = _MoshProcess();
    processes.add(process);
    return process;
  }

  @override
  Future<SshEngineSession> connect(
    Host host,
    SshCredentials credentials, {
    HostKeyVerifier? verifyHostKey,
    Future<void>? cancelled,
    SshGateway? gateway,
  }) {
    sshAttempts++;
    throw StateError('Mosh must never fall back to a plain SSH shell');
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  tearDown(Get.reset);

  const mosh = Host(
    id: 'mobile',
    name: 'Mobile',
    hostname: 'mobile.test',
    port: 2222,
    moshUdpPorts: '60001:60009',
    moshEnabled: true,
  );
  const login = SshCredentials.agent(username: 'operator');

  test('关闭实验开关后，已存 Mosh 改用 SSH，编辑和重连不会丢失 UDP 配置', () async {
    final engine = _MoshEngine();
    InMemoryBinding(sshEngine: engine).dependencies();
    final settings = Get.find<SettingsController>();
    await settings.ready;
    final hosts = Get.find<HostController>();
    final sessions = Get.find<SessionController>();
    await hosts.save(mosh);
    await settings.setExperimentalMosh(false);
    await Future<void>.delayed(Duration.zero);
    expect(hosts.byId(mosh.id)!.supportsSshChannels, isTrue);
    final saved = (await hosts.findSaved(mosh.id))!;
    expect(saved.moshUdpPorts, isNull);
    expect((await hosts.loadAll()).single.connectionLabel, 'SSH');
    await hosts.save(saved.copyWith(note: 'note'));
    await sessions.open(mosh, login);
    expect(engine.sshAttempts, 1);
    expect(engine.connections, isEmpty);
    await settings.setExperimentalMosh(true);
    await Future<void>.delayed(Duration.zero);
    expect(hosts.byId(mosh.id)!.moshEnabled, isTrue);
    expect((await hosts.findSaved(mosh.id))!.moshUdpPorts, mosh.moshUdpPorts);
    final id = await sessions.open(mosh, login);
    expect(engine.connections, hasLength(1));
    await settings.setExperimentalMosh(false);
    expect(sessions.sessionById(id)!.host.moshEnabled, isTrue);
    await sessions.reconnect(id);
    expect(engine.connections, hasLength(1));
    expect(engine.sshAttempts, 2);
    expect(sessions.sessionById(id)!.host.moshEnabled, isFalse);
    await sessions.closeAll();
  });

  testWidgets('默认提供 Mosh 选项，新建 SSH 服务不自动启用 Mosh', (tester) async {
    await tester.pumpWidget(PagaShellApp(binding: InMemoryBinding()));
    await tester.pumpAndSettle();
    unawaited(showHostEditDialog(tester.element(find.text('服务'))));
    await tester.pumpAndSettle();
    final advanced = find.byKey(const ValueKey('host-advanced-toggle'));
    await tester.ensureVisible(advanced);
    await tester.tap(advanced);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('host-mosh-enabled')), findsOneWidget);
    expect(find.byKey(const ValueKey('mosh-udp-ports')), findsNothing);
    final settings = Get.find<SettingsController>();
    await settings.setExperimentalMosh(false);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('host-mosh-enabled')), findsNothing);
    await settings.setExperimentalMosh(true);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('host-mosh-enabled')), findsOneWidget);
  });

  test('关闭实验开关会取消正在启动的 Mosh 并释放迟到的进程，重试使用 SSH', () async {
    final engine = _MoshEngine()..waitForCancel = true;
    final allowed = true.obs;
    final sessions = SessionController(engine: engine, moshAllowed: allowed);
    addTearDown(sessions.onClose);
    final opening = sessions.open(mosh, login);
    expect(engine.connections, hasLength(1));
    allowed.value = false;
    final id = await opening.timeout(const Duration(seconds: 2));
    final stopped = sessions.sessionById(id)!;
    expect(stopped.phase, SessionPhase.failed);
    expect(stopped.terminal, isNull);
    expect(stopped.host.supportsSshChannels, isTrue);
    expect(engine.processes.single.closes, 1);
    expect(engine.sshAttempts, 0);
    await sessions.retry(id);
    expect(engine.sshAttempts, 1);
    await sessions.closeAll();
  });

  test('Mosh 复用 SSH 信任，重新连接时拒绝变更的主机指纹', () async {
    final database = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(database.close);
    final known = DriftKnownHostRepository(database);
    SshHostKey key(String fingerprint) => SshHostKey(
      hostname: mosh.hostname,
      port: mosh.port,
      keyType: 'ssh-ed25519',
      fingerprint: fingerprint,
    );
    final engine = _MoshEngine()..presented = key('trusted');
    await known.trustIfAbsent(engine.presented!);
    InMemoryBinding(sshEngine: engine, knownHosts: known).dependencies();
    await Get.find<SettingsController>().setExperimentalMosh(true);
    final sessions = Get.find<SessionController>();
    final id = await sessions.open(mosh, login);
    final first = sessions.activeSession!;
    expect(first.phase, SessionPhase.ready);
    expect(first.address, 'operator@mobile.test:2222');
    expect(sessions.canRecord(first), isTrue);
    expect(await sessions.startRecording(first, 'mobile.cast'), isTrue);
    expect(sessions.canOpenFileTransfer(id), isFalse);
    expect(sessions.focusExisting(mosh.id, moshEnabled: false), isFalse);
    expect(sessions.focusExisting(mosh.id, moshEnabled: true), isTrue);
    expect(sessions.canSplitToHost(id, mosh), isTrue);
    expect(
      sessions.canSplitToHost(id, mosh.copyWith(moshEnabled: false)),
      isFalse,
    );
    expect(sessions.canSendCommandToSession(id), isFalse);
    expect(sessions.terminalHistorySource(id), isNull);
    expect(
      sessions.insertTextToSession(id, 'pwd', allowLocal: true),
      TerminalInsertResult.inserted,
    );
    expect(engine.processes.single.writes, ['pwd']);
    engine.presented = key('changed');
    final reconnecting = sessions.reconnect(id);
    for (
      var i = 0;
      i < 100 && sessions.activeSession?.hostKeyReview == null;
      i++
    ) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(sessions.activeSession!.hostKeyReview?.hasChanged, isTrue);
    sessions.confirmHostKey(id, trust: true);
    await reconnecting;
    expect(engine.processes.single.stops, 1);
    expect(engine.processes.single.closes, 1);
    expect(sessions.activeSession!.phase, SessionPhase.failed);
    expect(sessions.activeSession!.hostKeyFailure!.hasChanged, isTrue);
    engine.presented = key('trusted');
    await sessions.retry(id);
    expect(sessions.activeSession!.phase, SessionPhase.ready);
    expect(await sessions.startRecording(first, 'old.cast'), isFalse);
    final split = await sessions.splitTerminal(id, SessionSplitAxis.horizontal);
    expect(split, isNotNull);
    expect(sessions.canSyncInput(sessions.activeTabId!), isTrue);
    expect(engine.connections, List.filled(4, (mosh, login)));
    expect(engine.processes, hasLength(3));
    await sessions.closeAll();
    expect(engine.processes.map((p) => p.closes), [1, 1, 1]);
  });

  test('Mosh 不走网关或文件传输，关闭等待中的连接会释放迟到的终端', () async {
    final engine = _MoshEngine()..waitForCancel = true;
    InMemoryBinding(sshEngine: engine).dependencies();
    await Get.find<SettingsController>().setExperimentalMosh(true);
    final sessions = Get.find<SessionController>();
    await expectLater(
      sessions.open(mosh.copyWith(gatewayId: 'jump'), login),
      throwsA(isA<SshEngineException>()),
    );
    for (final kind in [
      SessionKind.fileTransfer,
      SessionKind.portForward,
      SessionKind.x11Forward,
    ]) {
      await expectLater(
        sessions.open(mosh, login, kind: kind),
        throwsA(
          isA<SshEngineException>().having(
            (error) => error.message,
            'message',
            SshEngineException.moshChannelsMessage,
          ),
        ),
      );
    }
    expect(() => sessions.openX11Terminal(mosh, login), throwsArgumentError);
    expect(engine.connections, isEmpty);
    final opening = sessions.open(mosh, login);
    await sessions.closeAll().timeout(const Duration(seconds: 2));
    await opening;
    expect(sessions.sessions, isEmpty);
    expect(engine.processes.single.closes, 1);
  });

  test('失败的 SFTP 和 X11 标签不能绕过后来启用的 Mosh 设置重连', () async {
    final engine = _MoshEngine();
    InMemoryBinding(sshEngine: engine).dependencies();
    await Get.find<SettingsController>().setExperimentalMosh(true);
    final hosts = Get.find<HostController>();
    final sessions = Get.find<SessionController>();
    final plain = mosh.copyWith(moshEnabled: false);
    await hosts.save(plain);
    final transfer = await sessions.open(
      plain,
      login,
      kind: SessionKind.fileTransfer,
    );
    final x11 = await sessions.openX11Terminal(plain, login);
    expect(engine.sshAttempts, 2);
    await hosts.save(mosh);
    await Future<void>.delayed(Duration.zero);
    for (final id in [transfer, x11]) {
      expect(sessions.canRetry(id), isTrue);
      await sessions.retry(id);
      expect(
        sessions.sessionById(id)?.error,
        SshEngineException.moshChannelsMessage,
      );
    }
    expect(engine.sshAttempts, 2);
    expect(engine.connections, isEmpty);
    await sessions.closeAll();
  });

  testWidgets('SSH 和 Mosh 都能搜到已开启的服务，文件传输快捷键不会误开终端', (tester) async {
    final engine = _MoshEngine();
    await tester.pumpWidget(
      PagaShellApp(
        binding: InMemoryBinding(sshEngine: engine),
        platform: TargetPlatform.macOS,
      ),
    );
    await tester.pumpAndSettle();
    final hosts = Get.find<HostController>();
    await Get.find<SettingsController>().setExperimentalMosh(true);
    await hosts.save(mosh);
    await hosts.savePassword(mosh.id, 'fixture');
    await tester.pumpAndSettle();
    Future<void> shortcut(LogicalKeyboardKey key) async {
      await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
      await tester.sendKeyEvent(key);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
      await tester.pumpAndSettle();
    }

    for (final palette in [false, true]) {
      if (palette) await shortcut(LogicalKeyboardKey.keyK);
      final input = find.byKey(
        ValueKey(palette ? 'command-palette-input' : 'welcome-search-input'),
      );
      await tester.enterText(input, 'SSH Mosh');
      await tester.pumpAndSettle();
      expect(
        find.byKey(
          ValueKey(
            palette ? 'palette-host-mobile' : 'welcome-search-host-mobile',
          ),
        ),
        findsOneWidget,
      );
      await shortcut(LogicalKeyboardKey.enter);
      expect(Get.find<SessionController>().sessions, isEmpty);
      expect(engine.sshAttempts, 0);
      expect(engine.connections, isEmpty);
      expect(find.text(SshEngineException.moshChannelsMessage), findsOneWidget);
      await tester.pump(const Duration(seconds: 6));
      await tester.pumpAndSettle();
    }
  });

  testWidgets('保存并连接 IPv6 Mosh，校验端口、复用密码并提示 UDP 中断和恢复', (tester) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final engine = _MoshEngine();
    await tester.pumpWidget(
      PagaShellApp(
        binding: InMemoryBinding(sshEngine: engine),
        platform: TargetPlatform.macOS,
      ),
    );
    await tester.pumpAndSettle();
    await Get.find<SettingsController>().setExperimentalMosh(true);
    final context = tester.element(find.text('服务'));
    unawaited(showHostEditDialog(context));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey('host-password')),
      'for-test',
    );
    expect(find.text('Mosh'), findsNothing);
    final advanced = find.byKey(const ValueKey('host-advanced-toggle'));
    await tester.ensureVisible(advanced);
    await tester.tap(advanced);
    await tester.pumpAndSettle();
    final toggle = find.byKey(const ValueKey('host-mosh-enabled'));
    final udp = find.byKey(const ValueKey('mosh-udp-ports'));
    expect(udp, findsNothing);
    await tester.ensureVisible(toggle);
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(find.text('SSH 端口'), findsOneWidget);
    expect(find.textContaining('Mosh 模式不支持端口转发'), findsOneWidget);
    expect(find.textContaining('支持 IPv4 和 IPv6 直连'), findsOneWidget);
    final address = find.byKey(const ValueKey('host-address'));
    final save = find.byKey(const ValueKey('host-save-connect'));
    await tester.ensureVisible(address);
    await tester.enterText(address, '2001:db8:::1');
    await tester.tap(save);
    await tester.pumpAndSettle();
    expect(find.textContaining('请输入主机地址或有效的 SSH 连接地址'), findsOneWidget);
    expect(engine.connections, isEmpty);
    await tester.enterText(address, 'dev@[2001:db8::1]:2222');
    await tester.ensureVisible(udp);
    await tester.enterText(udp, '60008:60001');
    await tester.tap(save);
    await tester.pumpAndSettle();
    expect(find.textContaining('请输入 1–65535'), findsOneWidget);
    expect(engine.connections, isEmpty);
    await tester.enterText(udp, '60001:60008');
    await tester.tap(save);
    await tester.pumpAndSettle();
    final sessions = Get.find<SessionController>();
    final session = sessions.activeSession!;
    final host = (await Get.find<HostController>().findSaved(session.host.id))!;
    expect(host.serviceType, ServiceType.ssh);
    expect(host.moshEnabled, isTrue);
    expect(host.supportsSshChannels, isFalse);
    expect(host.username, 'dev');
    expect(host.hostname, '2001:db8::1');
    expect(host.address, 'dev@[2001:db8::1]:2222');
    expect(session.address, host.address);
    expect(engine.connections.single.$1.hostname, host.hostname);
    expect(host.port, 2222);
    expect(host.moshUdpPorts, '60001:60008');
    expect(engine.connections.single.$2.password, 'for-test');
    expect(find.byKey(const ValueKey('terminal-toolbar-status')), findsNothing);
    expect(find.byKey(const ValueKey('open-sftp')), findsNothing);
    expect(
      Get.find<GlobalPortForwardController>().canAddService(host.id),
      isFalse,
    );
    expect(Get.find<X11ForwardingController>().canAddService(host.id), isFalse);
    final hint = find.textContaining('正在自动恢复');
    engine.processes.single.network.add(true);
    await tester.pumpAndSettle();
    expect(hint, findsOneWidget);
    engine.processes.single.network.add(false);
    await tester.pumpAndSettle();
    expect(hint, findsNothing);
    expect(sessions.activeSession!.terminal, same(session.terminal));
    await tester.runAsync(sessions.closeAll);
    await tester.pumpAndSettle();

    unawaited(showHostEditDialog(tester.element(find.text('服务')), host: host));
    await tester.pumpAndSettle();
    expect(toggle, findsNothing);
    expect(udp, findsNothing);
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    final hosts = Get.find<HostController>();
    final saved = (await hosts.findSaved(host.id))!;
    expect(saved.moshEnabled, isTrue);
    expect(saved.moshUdpPorts, host.moshUdpPorts);
    unawaited(showHostEditDialog(tester.element(find.text('服务')), host: saved));
    await tester.pumpAndSettle();
    await tester.ensureVisible(advanced);
    await tester.tap(advanced);
    await tester.pumpAndSettle();
    expect(tester.widget<AppTextFormField>(udp).controller.text, '60001:60008');
    await tester.ensureVisible(toggle);
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(udp, findsNothing);
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    final plain = (await hosts.findSaved(host.id))!;
    expect(plain.supportsSshChannels, isTrue);
    expect(plain.hostname, host.hostname);
    expect(plain.moshUdpPorts, isNull);
    expect(plain.port, host.port);
    expect(await hosts.passwordOf(host.id), 'for-test');
    expect(
      Get.find<GlobalPortForwardController>().canAddService(host.id),
      isTrue,
    );
    expect(Get.find<X11ForwardingController>().canAddService(host.id), isTrue);
  });

  testWidgets('Telnet 保存为服务、重试时加载新地址并按服务 ID 聚焦', (tester) async {
    const type = ServiceType.telnet;
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final engine = _LocalEngine()..failNext = true;
    await tester.pumpWidget(
      PagaShellApp(
        binding: InMemoryBinding(localTerminalEngine: engine),
        platform: TargetPlatform.macOS,
      ),
    );
    await tester.pumpAndSettle();
    final context = tester.element(
      find.byKey(const ValueKey('open-local-terminal')),
    );
    unawaited(showHostEditDialog(context));
    await tester.pumpAndSettle();
    await tester.tap(find.text(type.label));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('host-password')), findsNothing);
    expect(find.text('认证方式'), findsNothing);
    final username = find.byKey(const ValueKey('host-username'));
    expect(username, findsNothing);
    expect(find.textContaining('Telnet 不加密'), findsOneWidget);
    await tester.enterText(
      find.byKey(const ValueKey('host-address')),
      'first.test',
    );
    await tester.tap(find.byKey(const ValueKey('host-save-connect')));
    await tester.pumpAndSettle();
    final hosts = Get.find<HostController>();
    final sessions = Get.find<SessionController>();
    final session = sessions.activeSession!;
    final host = (await hosts.findSaved(session.host.id))!;
    expect(host.serviceType, type);
    expect(host.port, type.defaultPort);
    expect(host.username, isEmpty);
    expect(session.phase, SessionPhase.failed);
    expect(savedHostControllerForSession(session), same(hosts));
    expect(
      Get.find<GlobalPortForwardController>().canAddService(host.id),
      isFalse,
    );
    await tester.tap(find.byKey(const ValueKey('failed-edit-host')));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey('host-address')),
      'second.test',
    );
    await tester.tap(find.byKey(const ValueKey('host-save-connect')));
    await tester.pumpAndSettle();
    expect(sessions.activeSession!.id, session.id);
    expect(sessions.activeSession!.phase, SessionPhase.ready);
    expect(engine.connections.last.host, 'second.test');
    expect(find.byKey(const ValueKey('terminal-toolbar-status')), findsNothing);
    expect(sessions.canOpenFileTransfer(session.id), isFalse);
    await connectToHost(tester.element(find.byType(TerminalView)), host);
    expect(engine.connections, hasLength(2));
    final other = await sessions.splitTerminal(
      session.id,
      SessionSplitAxis.horizontal,
    );
    await tester.pumpAndSettle();
    expect(sessions.sessionById(other!)!.host.id, host.id);
    expect(sessions.isTemporarySession(other), isFalse);
    expect(engine.connections.last.host, 'second.test');
    await tester.runAsync(sessions.closeAll);
    await tester.pumpAndSettle();
    expect(engine.processes.map((p) => p.closes), [1, 1]);
  });

  test('Telnet 重连沿用地址和端口，不使用 SSH、本机历史或过期的录制目标', () async {
    final engine = _LocalEngine();
    InMemoryBinding(localTerminalEngine: engine).dependencies();
    final sessions = Get.find<SessionController>();
    const host = Host(
      id: 'telnet',
      name: 'Telnet',
      hostname: 'example.org',
      username: '',
      port: 2323,
      serviceType: ServiceType.telnet,
    );
    final id = (await sessions.openTerminalService(host))!;
    final old = sessions.activeSession!;
    expect(old.kind, SessionKind.terminal);
    expect(old.address, 'example.org:2323');
    expect(sessions.isTemporarySession(id), isFalse);
    expect(sessions.terminalHistorySource(id), isNull);
    expect(sessions.canOpenFileTransfer(id), isFalse);
    expect(sessions.canSplitTerminal(id), isTrue);
    expect(await sessions.startRecording(old, 'first.cast'), isTrue);
    expect(await sessions.startRecording(old, 'duplicate.cast'), isFalse);
    final first = engine.processes.last;
    await sessions.reconnect(id);
    expect(first.stops, 1);
    expect(first.closes, 1);
    expect(sessions.isRecording(id), isFalse);
    expect(await sessions.startRecording(old, 'stale.cast'), isFalse);
    expect(engine.connections, [
      (host: host.hostname, port: host.port),
      (host: host.hostname, port: host.port),
    ]);
    expect(
      await sessions.startRecording(sessions.activeSession!, 'next.cast'),
      isTrue,
    );
    await sessions.close(id);
    expect(engine.processes.last.stops, 1);
  });

  testWidgets('本地终端入口、分屏和退出重启均使用独立进程', (tester) async {
    tester.view.physicalSize = const Size(1280, 720);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final engine = _LocalEngine();
    await tester.pumpWidget(
      PagaShellApp(
        binding: InMemoryBinding(localTerminalEngine: engine),
        platform: TargetPlatform.macOS,
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('open-local-terminal')));
    await tester.pumpAndSettle();
    final sessions = Get.find<SessionController>();
    final first = sessions.activeSession!;
    expect(first.kind, SessionKind.localTerminal);
    expect(first.engineSession, isNull);
    expect(sessions.canSendCommandToSession(first.id), isFalse);
    expect(sessions.canOpenFileTransfer(first.id), isFalse);
    expect(find.byKey(const ValueKey('terminal-toolbar-status')), findsNothing);
    expect(sessions.recentHostIds, isEmpty);
    await tester.tap(find.byType(TerminalView));
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    expect(engine.processes.single.writes, ['\r']);
    expect(
      sessions.insertTextToSession(first.id, 'pwd'),
      TerminalInsertResult.unavailable,
    );
    expect(
      sessions.insertTextToSession(first.id, 'pwd', allowLocal: true),
      TerminalInsertResult.inserted,
    );
    expect(
      sessions.insertTextToSession(first.id, 'echo\tword', allowLocal: true),
      TerminalInsertResult.requiresBracketedPaste,
    );
    final historyButton = find.byKey(
      const ValueKey('terminal-toolbar-history'),
    );
    final historyPanel = find.byKey(const ValueKey('terminal-history-panel'));
    await tester.tap(historyButton);
    await tester.pumpAndSettle();
    expect(
      tester.getRect(historyPanel).left,
      greaterThanOrEqualTo(tester.getRect(find.byType(TerminalView)).right),
    );
    await tester.tap(find.text('git status'));
    await tester.pumpAndSettle();
    expect(engine.processes.single.writes, ['\r', 'pwd', 'git status']);
    expect(historyPanel, findsOneWidget);
    await tester.tap(historyButton);
    await tester.pumpAndSettle();
    expect(historyPanel, findsNothing);

    await tester.tap(find.byKey(const ValueKey('terminal-split-horizontal')));
    await tester.pumpAndSettle();
    final second = sessions.activeSession!;
    expect(sessions.tabs.single.sessionIds, [first.id, second.id]);
    expect(engine.processes, hasLength(2));
    await tester.tap(find.byKey(const ValueKey('terminal-input-sync')));
    await tester.tap(historyButton);
    await tester.pumpAndSettle();
    await tester.tap(find.text('git status'));
    await tester.pumpAndSettle();
    expect(engine.processes.first.writes, [
      '\r',
      'pwd',
      'git status',
      'git status',
    ]);
    expect(engine.processes.last.writes, ['git status']);
    await tester.tap(historyButton);
    await tester.pumpAndSettle();
    await engine.processes[1].output.close();
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pumpAndSettle();
    expect(
      sessions.sessions.singleWhere((item) => item.id == second.id).phase,
      SessionPhase.closed,
    );
    expect(find.text('本地终端已退出'), findsOneWidget);
    await tester.tap(
      find.byKey(const ValueKey('terminal-disconnected-reconnect')),
    );
    await tester.pumpAndSettle();
    expect(
      sessions.sessions.singleWhere((item) => item.id == second.id).phase,
      SessionPhase.ready,
    );
    expect(engine.processes, hasLength(3));

    await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyT);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
    await tester.pumpAndSettle();
    expect(sessions.tabs, hasLength(2));
    expect(engine.processes, hasLength(4));
    await tester.runAsync(sessions.closeAll);
    await tester.pumpAndSettle();
    expect(engine.processes.map((process) => process.closes), [1, 1, 1, 1]);
  });

  test('关闭启动中的标签，迟到的 PTY 也会释放', () async {
    final engine = _LocalEngine()..gate = Completer<void>();
    InMemoryBinding(localTerminalEngine: engine).dependencies();
    final sessions = Get.find<SessionController>();
    final starting = sessions.openLocalTerminal();
    final id = sessions.activeSession!.id;
    final closing = sessions.close(id);
    expect(sessions.sessions, isEmpty);
    engine.gate!.complete();
    await starting;
    await closing;
    expect(engine.processes.single.closes, 1);
    expect(sessions.sessions, isEmpty);
  });

  testWidgets('反复展开收起历史与常用指令面板期间不发送中间尺寸，稳定后仅同步一次', (tester) async {
    tester.view.physicalSize = const Size(1280, 720);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final engine = _LocalEngine();
    await tester.pumpWidget(
      PagaShellApp(
        binding: InMemoryBinding(localTerminalEngine: engine),
        platform: TargetPlatform.macOS,
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('open-local-terminal')));
    await tester.pumpAndSettle();
    final process = engine.processes.single;
    final initialCount = process.resizes.length;
    expect(initialCount, 1);

    final historyButton = find.byKey(
      const ValueKey('terminal-toolbar-history'),
    );
    final quickButton = find.byKey(
      const ValueKey('terminal-toolbar-quick-commands'),
    );

    Future<void> toggleAndVerifySingleFinalResize(Finder button) async {
      final before = process.resizes.length;
      await tester.tap(button);
      await tester.pump();
      // 220ms 动画期间（已超过 150ms 的冷却期）不能发送任何中间宽度/高度。
      for (var i = 0; i < 4; i++) {
        await tester.pump(const Duration(milliseconds: 50));
        expect(process.resizes.length, before);
      }
      await tester.pumpAndSettle();
      await tester.pump(const Duration(milliseconds: 200));
      expect(process.resizes.length, before + 1);
    }

    await toggleAndVerifySingleFinalResize(historyButton);
    await toggleAndVerifySingleFinalResize(historyButton);
    await toggleAndVerifySingleFinalResize(quickButton);
    await toggleAndVerifySingleFinalResize(quickButton);
    await toggleAndVerifySingleFinalResize(historyButton);
    await toggleAndVerifySingleFinalResize(historyButton);

    await tester.runAsync(Get.find<SessionController>().closeAll);
    await tester.pumpAndSettle();
  });
}
