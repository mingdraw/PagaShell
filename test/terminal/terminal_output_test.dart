import 'dart:typed_data';

import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pagashell/terminal/paga_terminal.dart';

import '../support/shadcn_test_app.dart';

TerminalFrame _output(int kept, int count, {bool alternate = false}) {
  final lines = <TerminalLine>[];
  for (int id = kept + 1; id <= kept + count; id++) {
    final text = 'line-$id';
    final data = Uint32List(text.length * 4);
    for (int i = 0; i < text.length; i++) {
      data[4 * i + 3] = text.codeUnitAt(i) | (1 << CellContent.widthShift);
    }
    lines.add(TerminalLine(id: id, wrapped: false, cells: data));
  }
  return TerminalFrame(
    columns: 40,
    rows: 6,
    cursorX: 0,
    cursorY: 5,
    modes: 1,
    cursorBlink: false,
    alternate: alternate,
    trimFront: 0,
    keepRows: kept,
    appendRows: [for (final line in lines) line.id],
    lines: lines,
  );
}

void main() {
  late Terminal terminal;
  late FocusNode focus;
  late List<bool> reports;

  setUp(() {
    terminal = Terminal()..applyFrame(_output(0, 100));
    focus = FocusNode();
    reports = [];
  });
  tearDown(() {
    terminal.dispose();
    focus.dispose();
  });

  Future<void> show(
    WidgetTester tester, {
    bool hidden = false,
    bool muted = false,
    bool active = false,
  }) async {
    await tester.pumpWidget(
      ShadcnTestApp(
        home: Center(
          child: SizedBox(
            width: 480,
            height: 260,
            child: Offstage(
              offstage: hidden,
              child: TickerMode(
                enabled: !hidden && !muted,
                child: TerminalPane(
                  terminal,
                  focusNode: focus,
                  active: active,
                  showScrollbar: true,
                  onScrollPositionChanged: reports.add,
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  ScrollPosition position(WidgetTester tester) => tester
      .widget<TerminalView>(find.byType(TerminalView))
      .scrollController!
      .position;

  testWidgets(
    '桌面终端只显示一条滚动条，追加与回看在当帧完成，拖动后仍能贴底',
    (tester) async {
      await show(tester, active: true);
      final bars = find.descendant(
        of: find.byType(TerminalPane),
        matching: find.bySubtype<RawScrollbar>(),
      );
      expect(bars, findsOneWidget);
      final scroll = position(tester);
      final pane = tester.state<TerminalPaneState>(find.byType(TerminalPane));
      final start = scroll.maxScrollExtent;
      reports.clear();
      terminal.applyFrame(_output(100, 3));
      await tester.pump();
      expect(scroll.maxScrollExtent, greaterThan(start));
      expect(scroll.pixels, scroll.maxScrollExtent);
      expect(reports, [true]);
      expect(tester.binding.hasScheduledFrame, isFalse);
      final rect = tester.getRect(bars);
      final mouse = await tester.startGesture(
        rect.bottomRight - const Offset(2, 12),
        kind: PointerDeviceKind.mouse,
      );
      await mouse.moveBy(const Offset(0, -40));
      await tester.pump();
      await mouse.moveBy(const Offset(0, -55));
      await mouse.up();
      await tester.pumpAndSettle();
      expect(pane.hasSelection, isFalse);
      expect(pane.atBottom, isFalse);
      final oldOffset = scroll.pixels;
      reports.clear();
      terminal.applyFrame(_output(103, 1));
      await tester.pump();
      expect(scroll.pixels, oldOffset);
      expect(reports, [false]);
      expect(tester.binding.hasScheduledFrame, isFalse);
      pane.scrollToBottom();
      await tester.pumpAndSettle();
      expect(pane.atBottom, isTrue);
      expect(reports.last, isTrue);
    },
    semanticsEnabled: false,
    variant: TargetPlatformVariant.only(TargetPlatform.macOS),
  );

  testWidgets('后台按序应用全部日志并在重新显示时一次贴底，未聚焦的可见终端照常更新', (tester) async {
    await show(tester);
    final scroll = position(tester);
    final old = scroll.maxScrollExtent;
    await show(tester, hidden: true);
    reports.clear();
    for (var i = 0; i < 80; i++) {
      terminal.applyFrame(_output(100 + i, 1));
      expect(tester.binding.hasScheduledFrame, isFalse);
    }
    expect(terminal.lines.length, 180);
    expect(terminal.lines[179].getText(), 'line-180');
    expect(scroll.maxScrollExtent, old);
    expect(reports, isEmpty);
    await show(tester);
    expect(position(tester), same(scroll));
    expect(scroll.maxScrollExtent, greaterThan(old));
    expect(scroll.pixels, scroll.maxScrollExtent);
    expect(reports.last, isTrue);
    final visible = scroll.maxScrollExtent;
    await show(tester, muted: true);
    terminal.applyFrame(_output(180, 1));
    await tester.pumpAndSettle();
    expect(scroll.maxScrollExtent, greaterThan(visible));
    expect(scroll.pixels, scroll.maxScrollExtent);
  });

  testWidgets('后台切换主备屏并继续输出，恢复回看位置、选区和进入视口的新内容', (tester) async {
    await show(tester);
    final scroll = position(tester);
    final render = tester
        .state<TerminalViewState>(find.byType(TerminalView))
        .renderTerminal;
    final offset = render.lineHeight * 20.25;
    scroll.jumpTo(offset);
    final pane = tester.state<TerminalPaneState>(find.byType(TerminalPane));
    tester
        .widget<TerminalView>(find.byType(TerminalView))
        .controller!
        .setSelection(
          terminal.buffer.createAnchor(0, 21),
          terminal.buffer.createAnchor(7, 21),
        );
    await tester.pumpAndSettle();
    expect(pane.selectedText, 'line-22');
    await show(tester, hidden: true);
    terminal.applyFrame(_output(0, 6, alternate: true));
    await tester.pumpAndSettle();
    terminal.applyFrame(_output(100, 10));
    await tester.pumpAndSettle();
    await show(tester);
    expect(pane.selectedText, 'line-22');
    expect(position(tester).pixels, closeTo(offset, .001));
    expect(pane.atBottom, isFalse);
    pane.scrollToBottom();
    await tester.pumpAndSettle();
    expect(pane.atBottom, isTrue);
    expect(terminal.lines[109].getText(), 'line-110');
    expect(
      render.cursorOffset.dy,
      inInclusiveRange(0, render.size.height - render.lineHeight + .001),
    );
  });
}
