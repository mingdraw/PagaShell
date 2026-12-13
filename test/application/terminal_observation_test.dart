import 'package:flutter_test/flutter_test.dart';
import 'package:pagashell/application/ai/ssh_ops_tools.dart';
import 'package:pagashell/application/session/session.dart';
import 'package:pagashell/domain/entities/host.dart';

import '../support/fixture_terminal.dart';

class _TrackedTerminal extends Terminal {
  int historyAllocations = 0;

  @override
  int get maxLines {
    historyAllocations++;
    return super.maxLines;
  }
}

void main() {
  test('读取主屏快照和关闭终端不会为未使用的屏幕分配历史，迟到读取仍为空', () {
    final unused = _TrackedTerminal()..dispose();
    expect(unused.historyAllocations, 0);
    expect(unused.mainBuffer.height, 0);
    expect(unused.altBuffer.height, 0);
    expect(unused.historyAllocations, 0);

    final terminal = _TrackedTerminal();
    final main = terminal.mainBuffer;
    final anchor = main.createAnchor(0, 0);
    expect(terminal.historyAllocations, 1);
    expect(
      readTerminalSnapshot(_session(terminal))['alternateScreen'],
      isFalse,
    );
    expect(terminal.historyAllocations, 1);
    terminal.dispose();
    terminal.dispose();
    expect(terminal.mainBuffer, same(main));
    expect(main.height, 0);
    expect(anchor.attached, isFalse);
    expect(terminal.altBuffer.getText(), isEmpty);
    expect(terminal.historyAllocations, 1);
  });

  test('主屏和备用屏都使用过时，关闭解除两个屏幕的锚点并清空内容', () {
    final terminal = Terminal();
    final primary = terminal.mainBuffer.createAnchor(0, 1);
    final alternate = terminal.altBuffer.createAnchor(1, 1);
    expect(primary.attached && alternate.attached, isTrue);
    terminal.dispose();
    expect(primary.attached, isFalse);
    expect(alternate.attached, isFalse);
    expect(terminal.mainBuffer.height, 0);
    expect(terminal.altBuffer.height, 0);
  });

  testWidgets('光标、模式和相同文本重绘不算新输出，也不推迟静默计时', (tester) async {
    final terminal = Terminal();
    addTearDown(terminal.dispose);
    final fixture = TerminalFrameFixture(columns: 12, rows: 2);
    terminal.applyFrame(fixture.writeText('first\r\nsecond'));
    final session = _session(terminal);
    TerminalObservation start() => observeTerminalOutput(
      session,
      live: () => session,
      timeout: const Duration(seconds: 1),
    );
    final pending = start();
    final revision = terminal.buffer.textRevision;
    terminal.applyFrame(_frame(cursor: 1));
    expect(terminal.buffer.textRevision, revision);
    terminal.applyFrame(fixture.setBracketedPaste(true));
    await tester.pump(const Duration(seconds: 1));
    final expired = await pending.result;
    expect(expired['observation'], 'observation_timeout');
    expect(expired['outputChanged'], isFalse);
    final next = start();
    terminal.applyFrame(fixture.writeText('!'));
    await tester.pump(const Duration(milliseconds: 500));
    terminal.applyFrame(_frame(cursor: 2));
    terminal.applyFrame(fixture.setBracketedPaste(false));
    await tester.pump(const Duration(milliseconds: 100));
    expect(terminal.listeners, isEmpty);
    final observed = await next.result;
    expect(observed['observation'], 'output_observed');
    expect(observed['output'], 'first\nsecond!');
    expect(observed['completionKnown'], isFalse);
  });

  testWidgets('没有行内容补丁时仍识别行重排、缩短、列宽和主备屏切换', (tester) async {
    final terminal = Terminal();
    addTearDown(terminal.dispose);
    final fixture = TerminalFrameFixture(columns: 12, rows: 2);
    terminal.applyFrame(fixture.writeText('first\r\nsecond'));
    final alt = TerminalFrameFixture(columns: 12, rows: 2)
      ..showAlternateScreen();
    terminal.applyFrame(alt.writeText('alt'));
    final session = _session(terminal);
    final outputRevision = terminal.outputRevision;
    Future<void> check(TerminalFrame frame, String expected) async {
      final observation = observeTerminalOutput(
        session,
        live: () => session,
        timeout: const Duration(seconds: 2),
      );
      terminal.applyFrame(frame);
      await tester.pump(const Duration(milliseconds: 600));
      expect(terminal.listeners, isEmpty);
      final value = await observation.result;
      expect(value['outputChanged'], isTrue);
      expect(value['output'], expected);
      expect(value['alternateScreen'], frame.alternate);
      expect(terminal.outputRevision, outputRevision);
    }

    await check(_frame(), 'first\nsecond');
    await check(_frame(keep: 0, append: const [2, 1]), 'second\nfirst');
    await check(_frame(keep: 1), 'second');
    await check(_frame(keep: 1, columns: 5), 'seco');
    await check(_frame(alternate: true), 'alt');
  });
}

Session _session(Terminal terminal) => Session(
  id: 'tab',
  host: const Host(id: 'id', name: 'Test', hostname: 'example.test'),
  phase: SessionPhase.ready,
  terminal: terminal,
);

TerminalFrame _frame({
  int columns = 12,
  int keep = 2,
  List<int> append = const [],
  int cursor = 0,
  bool alternate = false,
}) => TerminalFrame(
  columns: columns,
  rows: keep + append.length,
  alternate: alternate,
  cursorX: cursor,
  cursorY: 0,
  modes: cursor,
  cursorBlink: false,
  trimFront: 0,
  keepRows: keep,
  appendRows: append,
  lines: const [],
);
