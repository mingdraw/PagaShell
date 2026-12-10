import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:pagashell/presentation/terminal/app_terminal_view.dart';

import 'support/fixture_terminal.dart';

import 'support/shadcn_test_app.dart';

Widget _terminalApp(
  Terminal terminal,
  FocusNode focus, {
  bool active = true,
  GlobalKey? captureKey,
}) => ShadcnTestApp(
  home: Center(
    child: SizedBox(
      width: 640,
      height: 320,
      child: RepaintBoundary(
        key: captureKey,
        child: AppTerminalView(terminal, focusNode: focus, active: active),
      ),
    ),
  ),
);

Future<Terminal> _openTerminal(
  WidgetTester tester, {
  GlobalKey? captureKey,
}) async {
  final terminal = Terminal(maxLines: 1000)..writeText('');
  final focus = FocusNode();
  addTearDown(focus.dispose);
  await tester.pumpWidget(
    _terminalApp(terminal, focus, captureKey: captureKey),
  );
  await tester.pumpAndSettle();
  for (var row = 0; row < 200; row++) {
    terminal.writeText(
      'row-${row.toString().padLeft(3, '0')} abcdefghijklmnop\r\n',
    );
  }
  await tester.pumpAndSettle();
  final state = tester.state<TerminalViewState>(find.byType(TerminalView));
  tester
      .state<ScrollableState>(
        find.descendant(
          of: find.byType(TerminalView),
          matching: find.byType(Scrollable),
        ),
      )
      .position
      .jumpTo(state.renderTerminal.lineHeight * 70);
  await tester.pump();
  return terminal;
}

TerminalController _selection(WidgetTester tester) =>
    tester.widget<TerminalView>(find.byType(TerminalView)).controller!;

ScrollPosition _scroll(WidgetTester tester) => tester
    .state<ScrollableState>(
      find.descendant(
        of: find.byType(TerminalView),
        matching: find.byType(Scrollable),
      ),
    )
    .position;

Offset _cellPosition(WidgetTester tester, int x, int y) {
  final render = tester
      .state<TerminalViewState>(find.byType(TerminalView))
      .renderTerminal;
  return render.localToGlobal(
    render.getOffset(CellOffset(x, y)) +
        Offset(render.cellSize.width / 2, render.lineHeight / 2),
  );
}

Future<(int, int)?> _highlightRows(WidgetTester tester, GlobalKey key) async {
  final boundary =
      key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
  final render = tester
      .state<TerminalViewState>(find.byType(TerminalView))
      .renderTerminal;
  final theme = tester.widget<TerminalView>(find.byType(TerminalView)).theme;
  final selection = Color.alphaBlend(
    theme.selectionOverlay,
    theme.background,
  ).toARGB32();
  // 在每行文本末尾之后的空白处取样，检查当前配色的选区颜色。
  final sampleX = boundary
      .globalToLocal(
        render.localToGlobal(
          Offset(render.size.width - render.cellSize.width * 5, 0),
        ),
      )
      .dx
      .floor();
  return tester.runAsync<(int, int)?>(() async {
    final image = await boundary.toImage();
    try {
      final pixels = (await image.toByteData(
        format: ui.ImageByteFormat.rawRgba,
      ))!;
      int? first;
      var last = 0;
      for (var y = 0; y < image.height; y++) {
        final offset = (y * image.width + sampleX) * 4;
        if (pixels.getUint8(offset) == (selection >> 16) & 0xFF &&
            pixels.getUint8(offset + 1) == (selection >> 8) & 0xFF &&
            pixels.getUint8(offset + 2) == selection & 0xFF) {
          first ??= y;
          last = y;
        }
      }
      return first == null ? null : (first, last);
    } finally {
      image.dispose();
    }
  });
}

void main() {
  testWidgets('拖选时保留普通和 ANSI 字形，选区边缘与底色一致', (tester) async {
    tester.view.physicalSize = const Size(800, 600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final terminal = Terminal()..writeText('');
    final focus = FocusNode();
    final capture = GlobalKey();
    addTearDown(focus.dispose);
    addTearDown(terminal.dispose);
    await tester.pumpWidget(_terminalApp(terminal, focus, captureKey: capture));
    await tester.pumpAndSettle();
    terminal
      ..writeText(' ABC')
      ..writeText(
        'DEF',
        foreground: CellColor.rgb | 0xFFE090,
        background: CellColor.rgb | 0x6B1838,
      )
      ..writeText('    \r\nready');
    await tester.pumpAndSettle();
    final render = tester
        .state<TerminalViewState>(find.byType(TerminalView))
        .renderTerminal;
    final boundary =
        capture.currentContext!.findRenderObject()! as RenderRepaintBoundary;
    final origin = boundary.globalToLocal(
      render.localToGlobal(render.getOffset(const CellOffset(0, 0))),
    );
    final cellSize = render.cellSize;
    final recorded = render.linePictureRecordCount;

    Future<({int plain, int styled, int fill, int left, int right})>
    sample() async => (await tester.runAsync(() async {
      final image = await boundary.toImage();
      try {
        final pixels = (await image.toByteData(
          format: ui.ImageByteFormat.rawRgba,
        ))!;
        int x(double column) => (origin.dx + cellSize.width * column).round();
        int green(int x, int y) =>
            pixels.getUint8((y * image.width + x) * 4 + 1);
        int contrast(int column) {
          var dark = 255;
          var bright = 0;
          for (var y = origin.dy.ceil(); y < origin.dy + cellSize.height; y++) {
            for (var dx = x(column.toDouble()); dx < x(column + 1.0); dx++) {
              final value = green(dx, y);
              if (value < dark) dark = value;
              if (value > bright) bright = value;
            }
          }
          return bright - dark;
        }

        final centerY = (origin.dy + cellSize.height / 2).floor();
        return (
          plain: contrast(2),
          styled: contrast(5),
          fill: green(x(8.5), centerY),
          left: green(x(0), centerY),
          right: green(x(10) - 1, centerY),
        );
      } finally {
        image.dispose();
      }
    }))!;

    final before = await sample();
    expect(before.plain, greaterThan(100));
    expect(before.styled, greaterThan(100));
    for (final forward in [true, false]) {
      final mouse = await tester.startGesture(
        _cellPosition(tester, forward ? 0 : 9, 0),
        kind: PointerDeviceKind.mouse,
      );
      await mouse.moveTo(_cellPosition(tester, forward ? 9 : 0, 0));
      await tester.pump();
      final after = await sample();
      await mouse.up();
      await tester.pump(const Duration(milliseconds: 350));

      expect(after.plain, greaterThan(before.plain / 2));
      expect(after.styled, greaterThan(before.styled / 2));
      expect(after.fill, greaterThan(before.fill + 10));
      expect(after.left, closeTo(after.fill, 1));
      expect(after.right, closeTo(after.fill, 1));
      expect(
        _selection(tester).selection!.end,
        CellOffset(forward ? 10 : 0, 0),
      );
      expect(render.linePictureRecordCount, recorded);
    }
  });

  testWidgets('三击选中完整的一行', (tester) async {
    final terminal = await _openTerminal(tester);
    final cell = _cellPosition(tester, 2, 72);
    for (var click = 0; click < 3; click++) {
      await tester.tapAt(cell, kind: PointerDeviceKind.mouse);
      await tester.pump(const Duration(milliseconds: 80));
    }
    expect(
      terminal.buffer.getText(_selection(tester).selection),
      'row-072 abcdefghijklmnop',
    );
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('Shift 拖选在备用屏幕保留本地选区并抑制鼠标报告', (tester) async {
    final focus = FocusNode();
    addTearDown(focus.dispose);
    final output = <String>[];
    final terminal = Terminal()..onOutput = output.add;
    await tester.pumpWidget(_terminalApp(terminal, focus));
    final fixture = TerminalFrameFixture()
      ..showAlternateScreen()
      ..enableMouseReporting();
    terminal.applyFrame(fixture.writeText('abcdefghij'));
    await tester.pumpAndSettle();
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    final start = _cellPosition(tester, 1, 0);
    final drag = await tester.startGesture(
      start,
      kind: PointerDeviceKind.mouse,
    );
    await drag.moveTo(_cellPosition(tester, 8, 0));
    await tester.pump();
    await drag.up();
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    expect(terminal.buffer.getText(_selection(tester).selection), 'bcdefghi');
    expect(output, isEmpty);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  tearDown(() {
    Get.reset();
    Get.locale = null;
    Get.fallbackLocale = null;
    Get.clearTranslations();
  });

  testWidgets('滚动后选区高亮跟随文本移动，移出视口后不残留原位置', (tester) async {
    final capture = GlobalKey();
    final terminal = await _openTerminal(tester, captureKey: capture);
    final mouse = await tester.startGesture(
      _cellPosition(tester, 2, 75),
      kind: PointerDeviceKind.mouse,
    );
    await mouse.moveTo(_cellPosition(tester, terminal.viewWidth - 2, 78));
    await mouse.up();
    await tester.pumpAndSettle();
    final selected = _selection(tester).selection!;
    final before = (await _highlightRows(tester, capture))!;
    final render = tester
        .state<TerminalViewState>(find.byType(TerminalView))
        .renderTerminal;
    final scroll = _scroll(tester);
    final initialScroll = scroll.pixels;
    final delta = render.lineHeight * 2.25;
    scroll.jumpTo(initialScroll + delta);
    await tester.pumpAndSettle();
    final after = (await _highlightRows(tester, capture))!;
    expect(after.$1, closeTo(before.$1 - delta, 1));
    expect(after.$2, closeTo(before.$2 - delta, 1));
    expect(_selection(tester).selection, selected);

    scroll.jumpTo(initialScroll + render.lineHeight * 20);
    await tester.pumpAndSettle();
    expect(await _highlightRows(tester, capture), isNull);
    expect(_selection(tester).selection, selected);
    scroll.jumpTo(initialScroll);
    await tester.pumpAndSettle();
    expect(await _highlightRows(tester, capture), before);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('按住鼠标滚动时高亮起点跟随文本，末端保留在鼠标位置', (tester) async {
    final capture = GlobalKey();
    final terminal = await _openTerminal(tester, captureKey: capture);
    final mouse = await tester.startGesture(
      _cellPosition(tester, 2, 75),
      kind: PointerDeviceKind.mouse,
    );
    final end = _cellPosition(tester, terminal.viewWidth - 2, 78);
    await mouse.moveTo(end);
    await tester.pumpAndSettle();
    final before = (await _highlightRows(tester, capture))!;
    final render = tester
        .state<TerminalViewState>(find.byType(TerminalView))
        .renderTerminal;
    final scroll = _scroll(tester);
    final initialScroll = scroll.pixels;
    final delta = render.lineHeight * 2.25;
    await tester.sendEventToBinding(
      PointerScrollEvent(position: end, scrollDelta: Offset(0, delta)),
    );
    await tester.pumpAndSettle();
    expect(scroll.pixels, closeTo(initialScroll + delta, .01));
    final after = (await _highlightRows(tester, capture))!;
    expect(after.$1, closeTo(before.$1 - delta, 1));
    expect(after.$2, closeTo(before.$2, render.lineHeight));
    expect(_selection(tester).selection!.begin, const CellOffset(2, 75));
    await mouse.up();
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('按住鼠标拖选时滚动并继续拖动，保留文本起点与完整选区', (tester) async {
    final terminal = await _openTerminal(tester);
    final start = _cellPosition(tester, 2, 75);
    final end = _cellPosition(tester, 12, 78);
    final mouse = await tester.startGesture(
      start,
      kind: PointerDeviceKind.mouse,
    );
    await mouse.moveTo(end);
    await tester.pump();
    expect(_selection(tester).selection!.begin, const CellOffset(2, 75));
    final originalText = terminal.buffer.getText(_selection(tester).selection!);

    await tester.sendEventToBinding(
      PointerScrollEvent(
        position: end,
        scrollDelta: Offset(0, _scroll(tester).viewportDimension / 4),
      ),
    );
    await tester.pump();
    expect(
      _scroll(tester).pixels,
      greaterThan(
        70 *
            tester
                .state<TerminalViewState>(find.byType(TerminalView))
                .renderTerminal
                .lineHeight,
      ),
    );
    expect(_selection(tester).selection!.begin, const CellOffset(2, 75));
    expect(_selection(tester).selection!.end.y, greaterThan(78));

    await mouse.moveTo(end + const Offset(8, 0));
    await tester.pump();
    expect(_selection(tester).selection!.begin, const CellOffset(2, 75));
    expect(
      terminal.buffer.getText(_selection(tester).selection!),
      startsWith(originalText),
    );
    await mouse.up();
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('松开后的选区经过滚轮和触控板滚动仍保留，可复制完整文本', (tester) async {
    final terminal = await _openTerminal(tester);
    final start = _cellPosition(tester, 2, 75);
    final end = _cellPosition(tester, 12, 78);
    final mouse = await tester.startGesture(
      start,
      kind: PointerDeviceKind.mouse,
    );
    await mouse.moveTo(end);
    await mouse.up();
    await tester.pump();
    final selected = _selection(tester).selection!;
    final text = terminal.buffer.getText(selected);
    final before = _scroll(tester).pixels;
    await tester.sendEventToBinding(
      PointerScrollEvent(position: end, scrollDelta: const Offset(0, -160)),
    );
    await tester.pumpAndSettle();
    expect(_scroll(tester).pixels, lessThan(before));
    final wheelOffset = _scroll(tester).pixels;
    final trackpad = await tester.createGesture(
      kind: PointerDeviceKind.trackpad,
    );
    await trackpad.panZoomStart(end);
    await trackpad.panZoomUpdate(end, pan: const Offset(0, -90));
    await trackpad.panZoomEnd();
    await tester.pumpAndSettle();
    expect(_scroll(tester).pixels, greaterThan(wheelOffset));
    expect(_selection(tester).selection, selected);

    String? copied;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') {
          copied = (call.arguments as Map<Object?, Object?>)['text'] as String;
        }
        return null;
      },
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        null,
      ),
    );
    await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyC);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
    await tester.pump();
    expect(copied, text);

    // 单击仍可清除选区；双击仍按单词选择。
    await tester.tapAt(end, kind: PointerDeviceKind.mouse);
    await tester.pump(const Duration(milliseconds: 400));
    expect(_selection(tester).selection, isNull);
    final word = _cellPosition(
      tester,
      12,
      _scroll(tester).pixels ~/
              tester
                  .state<TerminalViewState>(find.byType(TerminalView))
                  .renderTerminal
                  .lineHeight +
          5,
    );
    await tester.tapAt(word, kind: PointerDeviceKind.mouse);
    await tester.pump(const Duration(milliseconds: 50));
    await tester.tapAt(word, kind: PointerDeviceKind.mouse);
    await tester.pump(const Duration(milliseconds: 400));
    expect(
      terminal.buffer.getText(_selection(tester).selection!),
      'abcdefghijklmnop',
    );
    await tester.pumpWidget(const SizedBox.shrink());
  });

  for (final upward in [true, false]) {
    testWidgets('拖选到${upward ? '上' : '下'}边缘后自动滚动，松开停止且保留选区', (tester) async {
      final terminal = await _openTerminal(tester);
      final start = _cellPosition(tester, 2, 75);
      final mouse = await tester.startGesture(
        start,
        kind: PointerDeviceKind.mouse,
      );
      await mouse.moveTo(_cellPosition(tester, 10, 77));
      await tester.pump();
      final rect = tester.getRect(find.byType(TerminalView));
      await mouse.moveTo(
        Offset(start.dx + 60, upward ? rect.top + 1 : rect.bottom - 1),
      );
      await tester.pump();
      final before = _scroll(tester).pixels;
      final firstExtent = _selection(tester).selection!.end.y;
      await tester.pump(const Duration(milliseconds: 240));
      if (upward) {
        expect(_scroll(tester).pixels, lessThan(before));
        expect(_selection(tester).selection!.end.y, lessThan(firstExtent));
      } else {
        expect(_scroll(tester).pixels, greaterThan(before));
        expect(_selection(tester).selection!.end.y, greaterThan(firstExtent));
      }
      expect(
        _selection(tester).selection!.begin,
        CellOffset(upward ? 3 : 2, 75),
      );
      await mouse.up();
      await tester.pump();
      final stopped = _scroll(tester).pixels;
      final text = terminal.buffer.getText(_selection(tester).selection!);
      await tester.pump(const Duration(milliseconds: 300));
      expect(_scroll(tester).pixels, stopped);
      expect(terminal.buffer.getText(_selection(tester).selection!), text);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  testWidgets('跨行正向和反向拖选复制相同的首尾字符', (tester) async {
    final terminal = await _openTerminal(tester);
    final first = _cellPosition(tester, 10, 75);
    final last = _cellPosition(tester, 4, 76);
    for (final (from, to) in [(first, last), (last, first)]) {
      final mouse = await tester.startGesture(
        from,
        kind: PointerDeviceKind.mouse,
      );
      await mouse.moveTo(to);
      await mouse.up();
      await tester.pump(const Duration(milliseconds: 350));
      final selection = _selection(tester).selection!;
      expect(selection.normalized.begin, const CellOffset(10, 75));
      expect(selection.normalized.end, const CellOffset(5, 76));
      expect(terminal.buffer.getText(selection), 'cdefghijklmnop\nrow-0');
    }
    await tester.pumpWidget(const SizedBox.shrink());
  });

  for (final stop in ['移回中间', '取消手势', '切换页签', '关闭页签']) {
    testWidgets('拖选自动滚动在$stop时停止', (tester) async {
      final terminal = await _openTerminal(tester);
      final start = _cellPosition(tester, 2, 75);
      final mouse = await tester.startGesture(
        start,
        kind: PointerDeviceKind.mouse,
      );
      final rect = tester.getRect(find.byType(TerminalView));
      // 拖到视口外仍可滚动，不要求鼠标持续移动。
      await mouse.moveTo(Offset(start.dx + 60, rect.bottom + 60));
      await tester.pump();
      final before = _scroll(tester).pixels;
      await tester.pump(const Duration(milliseconds: 160));
      expect(_scroll(tester).pixels, greaterThan(before));
      final position = _scroll(tester);
      final selected = _selection(tester).selection;
      switch (stop) {
        case '移回中间':
          await mouse.moveTo(rect.center);
        case '取消手势':
          await mouse.cancel();
        case '切换页签':
          final view = tester.widget<AppTerminalView>(
            find.byType(AppTerminalView),
          );
          await tester.pumpWidget(
            _terminalApp(terminal, view.focusNode, active: false),
          );
        case '关闭页签':
          await tester.pumpWidget(const SizedBox.shrink());
      }
      await tester.pump();
      final stopped = position.pixels;
      await tester.pump(const Duration(milliseconds: 300));
      expect(position.pixels, stopped);
      if (stop == '取消手势' || stop == '切换页签') {
        expect(_selection(tester).selection, selected);
      }
      if (stop != '取消手势') await mouse.up();
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  testWidgets('Vim 等备用屏幕保留原有滚轮输入，不触发历史缓冲区自动滚动', (tester) async {
    final terminal = await _openTerminal(tester);
    final output = <String>[];
    terminal.onOutput = output.add;
    terminal.showAlternateScreen();
    await tester.pumpAndSettle();
    expect(terminal.isUsingAltBuffer, isTrue);
    final rect = tester.getRect(find.byType(TerminalView));
    final mouse = await tester.startGesture(
      rect.center,
      kind: PointerDeviceKind.mouse,
    );
    await mouse.moveTo(Offset(rect.center.dx, rect.bottom - 1));
    await tester.pump(const Duration(milliseconds: 300));
    expect(output, isEmpty);
    await mouse.up();
    await tester.sendEventToBinding(
      PointerScrollEvent(
        position: rect.center,
        scrollDelta: const Offset(0, 80),
      ),
    );
    await tester.pumpAndSettle();
    expect(output, isNotEmpty);
    final firstScroll = List<String>.of(output);
    final normal = TerminalFrameFixture(
      columns: terminal.viewWidth,
      rows: terminal.viewHeight,
    );
    terminal.applyFrame(normal.snapshot());
    await tester.pumpAndSettle();
    output.clear();
    terminal.showAlternateScreen();
    await tester.pumpAndSettle();
    await tester.sendEventToBinding(
      PointerScrollEvent(
        position: rect.center,
        scrollDelta: const Offset(0, 80),
      ),
    );
    await tester.pumpAndSettle();
    expect(output, firstScroll);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('距离底部不足一个像素时，后续输出继续贴底；全选包含历史', (tester) async {
    final terminal = await _openTerminal(tester);
    final position = _scroll(tester);
    position.jumpTo(position.maxScrollExtent - 0.5);
    await tester.pump();
    terminal.writeText('final output\r\n');
    await tester.pumpAndSettle();
    expect(position.pixels, position.maxScrollExtent);
    final pane = tester.state<TerminalPaneState>(find.byType(TerminalPane));
    pane.selectAll();
    expect(pane.selectedText, startsWith('row-000'));
    expect(pane.selectedText, contains('final output'));
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
