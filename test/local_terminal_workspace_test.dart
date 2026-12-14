import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:pagashell/app.dart';
import 'package:pagashell/application/forward/global_port_forward_controller.dart';
import 'package:pagashell/application/hosts/host_controller.dart';
import 'package:pagashell/application/session/session.dart';
import 'package:pagashell/application/session/session_controller.dart';
import 'package:pagashell/application/session/session_layout.dart';
import 'package:pagashell/domain/entities/host.dart';
import 'package:pagashell/domain/terminal/local_terminal.dart';
import 'package:pagashell/domain/terminal/terminal_history.dart';
import 'package:pagashell/domain/terminal/terminal_recording.dart';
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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  tearDown(Get.reset);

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
