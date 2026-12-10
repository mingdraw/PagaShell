import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:pagashell/app.dart';
import 'package:pagashell/application/session/session.dart';
import 'package:pagashell/application/session/session_controller.dart';
import 'package:pagashell/domain/terminal/local_terminal.dart';
import 'package:pagashell/domain/terminal/terminal_history.dart';

import 'support/fixture_terminal.dart';
import 'support/in_memory_binding.dart';

class _LocalEngine implements LocalTerminalEngine {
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

class _LocalProcess implements LocalTerminalProcess, TerminalHistorySource {
  final output = StreamController<String>();
  final writes = <String>[];
  int closes = 0;

  @override
  Future<List<String>> readTerminalHistory() async => ['git status'];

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
  void resizeTerminal(int cols, int rows) {}
  @override
  Future<void> close() async {
    closes++;
    if (!output.isClosed) unawaited(output.close());
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  tearDown(Get.reset);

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
}
