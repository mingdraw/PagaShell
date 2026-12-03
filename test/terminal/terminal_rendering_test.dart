import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:pagashell/application/settings/settings_controller.dart';
import 'package:pagashell/domain/entities/sidebar_state.dart';
import 'package:pagashell/domain/entities/terminal_appearance.dart';
import 'package:pagashell/domain/terminal/system_font_provider.dart';
import 'package:pagashell/presentation/settings/terminal_appearance_preview.dart';
import 'package:pagashell/presentation/settings/terminal_settings_section.dart';
import 'package:pagashell/presentation/terminal/app_terminal_view.dart';
import 'package:pagashell/presentation/theme/app_theme.dart';
import 'package:pagashell/terminal/paga_terminal.dart';
import 'package:pagashell/terminal/src/ui/painter.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../support/in_memory_settings_repository.dart';
import '../support/shadcn_test_app.dart';

const _red = CellColor.rgb | 0xF38BA8;
const _peach = CellColor.rgb | 0xFAB387;
const _yellow = CellColor.rgb | 0xF9E2AF;
const _lavender = CellColor.rgb | 0xB4BEFE;
const _crust = CellColor.rgb | 0x11111B;

Uint32List _encodeCells(
  int cols,
  List<(int codepoint, int fg, int bg, int flags)> items,
) {
  final cells = Uint32List(cols * 4);
  for (var i = 0; i < items.length && i < cols; i++) {
    final (cp, fg, bg, flags) = items[i];
    final base = i * 4;
    cells[base] = fg;
    cells[base + 1] = bg;
    cells[base + 2] = flags;
    cells[base + 3] = cp | (1 << CellContent.widthShift);
  }
  return cells;
}

Future<({Uint8List rgba, int width, int height})> _renderLineToRgba(
  TerminalPainter painter,
  BufferLine line, {
  required Offset offset,
  required int width,
  required int height,
}) => _rasterize(
  width,
  height,
  (canvas) => painter.paintLine(canvas, offset, line),
);

Future<({Uint8List rgba, int width, int height})> _rasterize(
  int width,
  int height,
  void Function(Canvas) draw,
) async {
  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder);
  canvas.drawRect(
    Rect.fromLTWH(0, 0, width.toDouble(), height.toDouble()),
    Paint()..color = const Color(0xFF000000),
  );
  draw(canvas);
  final picture = recorder.endRecording();
  final image = await picture.toImage(width, height);
  try {
    final data = (await image.toByteData(format: ui.ImageByteFormat.rawRgba))!;
    return (rgba: data.buffer.asUint8List(), width: width, height: height);
  } finally {
    image.dispose();
    picture.dispose();
  }
}

(int r, int g, int b) _pixelAt(
  ({Uint8List rgba, int width, int height}) img,
  int x,
  int y,
) {
  final i = (y * img.width + x) * 4;
  return (img.rgba[i], img.rgba[i + 1], img.rgba[i + 2]);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  tearDown(Get.reset);

  test('Powerline 矢量字形严格对齐单元格高度且背景不向外溢出 1px', () async {
    const cols = 12;
    // AB -> 测试左圆盖、连续分隔符、右圆盖以及紧跟的默认背景格
    final line = BufferLine.fromFrame(
      TerminalLine(
        id: 1,
        wrapped: false,
        cells: _encodeCells(cols, const [
          (0xE0B6, _red, 0, 0),
          (0x41, _crust, _red, 0),
          (0xE0B4, _red, _peach, 0),
          (0xE0B4, _peach, _yellow, 0),
          (0x42, _crust, _yellow, 0),
          (0xE0B4, _yellow, 0, 0),
          (0x20, 0, 0, 0),
          (0x20, _crust, _lavender, 0),
        ]),
      ),
      cols,
    );

    final painter = TerminalPainter(
      theme: TerminalThemes.defaultTheme,
      textStyle: const TerminalStyle(fontSize: 16, fontFamily: 'monospace'),
      textScaler: TextScaler.noScaling,
    );
    addTearDown(painter.dispose);

    const top = 12;
    const left = 10;
    final cellW = painter.cellSize.width;
    final cellH = painter.cellSize.height.toInt();
    expect(painter.cellSize.height, painter.cellSize.height.truncateToDouble());

    final img = await _renderLineToRgba(
      painter,
      line,
      offset: Offset(left.toDouble(), top.toDouble()),
      width: (left + cols * cellW + 16).ceil(),
      height: top + cellH + 12,
    );

    // 单元格正上方一行与正下方一行必须全黑：Powerline 字形不许上下冒出锯齿。
    for (var x = left; x < left + (8 * cellW).ceil(); x++) {
      expect(_pixelAt(img, x, top - 1), (0, 0, 0), reason: 'x=$x 上沿溢出');
      expect(_pixelAt(img, x, top + cellH), (0, 0, 0), reason: 'x=$x 下沿溢出');
    }

    // 第 7 格（_lavender 背景）右侧紧邻默认背景格：不得向右多画 1px。
    final lavenderRightEdge = (left + 8 * cellW).round();
    expect(_pixelAt(img, lavenderRightEdge, top + cellH ~/ 2), (0, 0, 0));

    // 第 0 格左圆盖  中间偏右处应填充红色，第 2 格  左半应填充红色。
    final capX = (left + cellW * 0.7).floor();
    expect(_pixelAt(img, capX, top + cellH ~/ 2).$1, greaterThan(200));

    // 第 3 格连续  中线左侧应保留前一格的 peach（未在尖端被后一格切掉）。
    final secondSepX = (left + 3 * cellW + cellW * 0.4).floor();
    final (r, g, b) = _pixelAt(img, secondSepX, top + cellH ~/ 2);
    expect(r, greaterThan(200));
    expect(g, greaterThan(150));
    expect(b, lessThan(160));
  });

  test('制表符、块元素在单元格内完整绘制，invisible 隐藏前景', () async {
    const cols = 6;
    final line = BufferLine.fromFrame(
      TerminalLine(
        id: 2,
        wrapped: false,
        cells: _encodeCells(cols, const [
          (0x2588, _red, 0, 0), // █ 满块
          (0x2580, _peach, 0, 0), // ▀ 上半块
          (0x256D, _yellow, 0, 0), // ╭ 圆角制表符
          (0x2588, _lavender, 0, CellFlags.invisible), // 隐藏前景
        ]),
      ),
      cols,
    );

    final painter = TerminalPainter(
      theme: TerminalThemes.defaultTheme,
      textStyle: const TerminalStyle(fontSize: 14, fontFamily: 'monospace'),
      textScaler: TextScaler.noScaling,
    );
    addTearDown(painter.dispose);

    const top = 8;
    const left = 8;
    final cellW = painter.cellSize.width;
    final cellH = painter.cellSize.height.toInt();

    final img = await _renderLineToRgba(
      painter,
      line,
      offset: Offset(left.toDouble(), top.toDouble()),
      width: (left + cols * cellW + 16).ceil(),
      height: top + cellH + 8,
    );

    // 满块 █ 覆盖上中下全高但不越界。
    final blockX = (left + cellW * 0.5).floor();
    expect(_pixelAt(img, blockX, top).$1, greaterThan(200));
    expect(_pixelAt(img, blockX, top + cellH - 1).$1, greaterThan(200));
    expect(_pixelAt(img, blockX, top - 1), (0, 0, 0));
    expect(_pixelAt(img, blockX, top + cellH), (0, 0, 0));

    // 上半块 ▀ 仅上半填充，下半保持背景黑。
    final halfX = (left + cellW * 1.5).floor();
    expect(_pixelAt(img, halfX, top + 1).$1, greaterThan(200));
    expect(_pixelAt(img, halfX, top + cellH - 1), (0, 0, 0));

    // 圆角 ╭ 不向上下越界。
    final arcStart = (left + 2 * cellW).round();
    final arcEnd = (left + 3 * cellW).round();
    for (var x = arcStart; x < arcEnd; x++) {
      expect(_pixelAt(img, x, top - 1), (0, 0, 0));
      expect(_pixelAt(img, x, top + cellH), (0, 0, 0));
    }

    // invisible 单元格不绘制前景。
    final hiddenX = (left + cellW * 3.5).floor();
    expect(_pixelAt(img, hiddenX, top + cellH ~/ 2), (0, 0, 0));
  });

  test('终端字号 pt 在 Windows 100% 和 125% 下都取整物理像素', () {
    expect(terminalFontSizeToLogicalPixels(13, TargetPlatform.macOS), 13);
    expect(
      terminalFontSizeToLogicalPixels(12, TargetPlatform.windows),
      closeTo(16, 1e-6),
    );
    expect(
      terminalFontSizeToLogicalPixels(12, TargetPlatform.linux),
      closeTo(16, 1e-6),
    );
    expect(terminalFontSizeToLogicalPixels(13, TargetPlatform.windows), 17);
    final win13At125 = terminalFontSizeToLogicalPixels(
      13,
      TargetPlatform.windows,
      devicePixelRatio: 1.25,
    );
    // 13 * 96 / 72 * 1.25 = 21.666... -> 22 物理像素 (17.6 逻辑像素)
    expect(win13At125, closeTo(17.6, 1e-6));
    expect((win13At125 * 1.25) % 1, closeTo(0, 1e-6));
  });

  test('Nerd 时钟跨过空邻格，紧挨文字或在末列时不越界', () async {
    await Future.wait([
      (FontLoader('Cascadia Mono')
            ..addFont(rootBundle.load('assets/fonts/CascadiaMono-Regular.ttf')))
          .load(),
      (FontLoader(TerminalStyle.symbolsFontFamily)..addFont(
            rootBundle.load('assets/fonts/SymbolsNerdFont-Regular.ttf'),
          ))
          .load(),
    ]);
    const glyph = (0xF017, CellColor.rgb | 0xFFFFFF, 0, 0);
    final painter = TerminalPainter(
      theme: TerminalThemes.pagaDark,
      textStyle: const TerminalStyle(fontSize: 16, fontFamily: 'Cascadia Mono'),
      textScaler: TextScaler.noScaling,
    );
    addTearDown(painter.dispose);
    final width = painter.cellSize.width.round();
    final height = painter.cellSize.height.round();
    for (final (label, columns, next, mayExtend) in const [
      ('空格', 3, (0x20, 0, 0, 0), true),
      ('空单元格', 3, (0, 0, 0, 0), true),
      ('相邻文字', 3, (0x41, CellColor.rgb | 0x00FF00, 0, 0), false),
      ('末列', 1, (0, 0, 0, 0), false),
    ]) {
      final line = BufferLine.fromFrame(
        TerminalLine(
          id: 1,
          wrapped: false,
          cells: _encodeCells(columns, [glyph, next]),
        ),
        columns,
      );
      final image = await _renderLineToRgba(
        painter,
        line,
        offset: Offset.zero,
        width: width * 3,
        height: height,
      );
      bool hasGlyph(int start, int end) {
        for (var y = 0; y < height; y++) {
          for (var x = start; x < end; x++) {
            if (_pixelAt(image, x, y).$1 > 32) return true;
          }
        }
        return false;
      }

      expect(hasGlyph(0, width), isTrue, reason: label);
      expect(hasGlyph(width, width * 2), mayExtend, reason: label);
      expect(hasGlyph(width * 2, width * 3), isFalse, reason: label);
    }
  });

  test('空心块、竖线和下划线光标贴齐单个物理像素', () async {
    final painter = TerminalPainter(
      theme: TerminalThemes.pagaDark,
      textStyle: const TerminalStyle(fontSize: 16),
      textScaler: TextScaler.noScaling,
    );
    addTearDown(painter.dispose);
    for (final dpr in [1.0, 1.25]) {
      painter.devicePixelRatio = dpr;
      const offset = Offset(3.2, 4.2);
      final left = (offset.dx * dpr).round();
      final top = (offset.dy * dpr).round();
      final right = left + (painter.cellSize.width * dpr).round();
      final bottom = top + (painter.cellSize.height * dpr).round();
      for (final type in TerminalCursorType.values) {
        final image = await _rasterize(right + 1, bottom + 1, (canvas) {
          canvas.scale(dpr);
          painter.paintCursor(
            canvas,
            offset,
            cursorType: type,
            hasFocus: type != TerminalCursorType.block,
          );
        });
        for (var y = top - 1; y <= bottom; y++) {
          for (var x = left - 1; x <= right; x++) {
            final inside = x >= left && x < right && y >= top && y < bottom;
            final onStroke =
                inside &&
                switch (type) {
                  TerminalCursorType.block =>
                    x == left || x == right - 1 || y == top || y == bottom - 1,
                  TerminalCursorType.verticalBar => x == left,
                  TerminalCursorType.underline => y == bottom - 1,
                };
            expect(
              _pixelAt(image, x, y),
              onStroke ? (0xD2, 0xD9, 0xE4) : (0, 0, 0),
              reason: '$dpr $type ($x, $y)',
            );
          }
        }
      }
    }
  });

  test('TerminalPainter 在 125% 缩放下将单元格宽高吸附到物理像素且 DPI 变化递增版本', () {
    const dpr = 1.25;
    final painter = TerminalPainter(
      theme: TerminalThemes.defaultTheme,
      textStyle: const TerminalStyle(fontSize: 17.6, fontFamily: 'monospace'),
      textScaler: TextScaler.noScaling,
      devicePixelRatio: dpr,
    );
    addTearDown(painter.dispose);

    final physW = painter.cellSize.width * dpr;
    final physH = painter.cellSize.height * dpr;
    expect(physW, closeTo(physW.roundToDouble(), 1e-6));
    expect(physH, closeTo(physH.roundToDouble(), 1e-6));

    final before = painter.generation;
    painter.devicePixelRatio = 1.5;
    expect(painter.generation, before + 1);
    final physW15 = painter.cellSize.width * 1.5;
    final physH15 = painter.cellSize.height * 1.5;
    expect(physW15, closeTo(physW15.roundToDouble(), 1e-6));
    expect(physH15, closeTo(physH15.roundToDouble(), 1e-6));
  });

  testWidgets('终端字号设置使用 pt 单位并兼容快捷键调整出的非预设字号', (tester) async {
    final repo = InMemorySettingsRepository(
      sidebarState: SidebarState(terminalFontSize: 17),
    );
    final settings = Get.put(SettingsController(repository: repo));
    await settings.ready;

    await tester.pumpWidget(
      const ShadcnTestApp(
        home: SizedBox(width: 420, child: TerminalSettingsSection()),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('17 pt'), findsOneWidget);
    await tester.tap(find.text('17 pt'));
    await tester.pumpAndSettle();
    expect(find.text('8 pt'), findsOneWidget);
    expect(find.text('13 pt'), findsOneWidget);
    expect(find.text('13 px'), findsNothing);
    await tester.tap(find.text('12 pt').last);
    await tester.pumpAndSettle();
    expect(settings.terminalFontSize.value, 12);
  });

  testWidgets('终端按平台换算 pt 字号并在快捷键缩放提示中展示 pt 单位', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final repo = InMemorySettingsRepository(
      sidebarState: SidebarState(terminalFontSize: 12),
    );
    final settings = Get.put(SettingsController(repository: repo));
    await settings.ready;
    final terminal = Terminal();
    final focus = FocusNode();
    addTearDown(focus.dispose);
    addTearDown(terminal.dispose);

    await tester.pumpWidget(
      ShadcnTestApp(
        home: shadcn.Theme(
          data: AppTheme.shadcnDark.copyWith(
            platform: () => TargetPlatform.windows,
          ),
          child: SizedBox(
            width: 600,
            height: 400,
            child: AppTerminalView(terminal, focusNode: focus, active: true),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(
      tester.widget<TerminalPane>(find.byType(TerminalPane)).textStyle.fontSize,
      closeTo(16, 1e-6),
    );
    final paneState = tester.state<TerminalPaneState>(
      find.byType(TerminalPane),
    );
    await settings.updateTerminalAppearance(
      (value) => value.copyWith(
        fontFamily: TerminalAppearance.jetBrainsMono,
        fontWeight: TerminalFontWeight.medium,
        lineHeight: 1.35,
        cursorStyle: TerminalCursorStyle.bar,
        colorSchemeId: TerminalColorSchemeId.campbell,
      ),
    );
    await tester.pump();
    final pane = tester.widget<TerminalPane>(find.byType(TerminalPane));
    expect(pane.textStyle.fontFamily, TerminalAppearance.jetBrainsMono);
    expect(pane.textStyle.fontWeight, FontWeight.w500);
    expect(pane.textStyle.height, 1.35);
    expect(pane.theme, TerminalThemes.campbell);
    expect(pane.cursorType, TerminalCursorType.verticalBar);
    expect(
      tester.state<TerminalPaneState>(find.byType(TerminalPane)),
      same(paneState),
    );

    focus.requestFocus();
    await tester.pump();
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.equal);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pump();

    expect(settings.terminalFontSize.value, 13);
    expect(find.text('终端字号：13 pt'), findsOneWidget);

    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.digit0);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pump();
    expect(settings.terminalFontSize.value, 12);

    await tester.pump(const Duration(seconds: 1));
  });

  testWidgets('选择本机等宽字体会实时更新终端预览', (tester) async {
    final repo = InMemorySettingsRepository();
    final settings = Get.put(
      SettingsController(repository: repo, systemFontProvider: const _Fonts()),
    );
    await settings.ready;
    await tester.pumpWidget(
      const ShadcnTestApp(
        home: SizedBox(width: 420, child: TerminalSettingsSection()),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byType(shadcn.Select<String>));
    await tester.pumpAndSettle();
    expect(find.text('内置字体'), findsOneWidget);
    expect(find.text('本机等宽字体'), findsOneWidget);
    await tester.tap(find.text('Consolas'));
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<TerminalAppearancePreview>(
            find.byType(TerminalAppearancePreview),
          )
          .textStyle
          .fontFamily,
      'Consolas',
    );
    expect(repo.terminalAppearance?.fontFamily, 'Consolas');
  });
}

class _Fonts implements SystemFontProvider {
  const _Fonts();

  @override
  Future<List<String>> listMonospaceFonts() async => [
    'Consolas',
    'Cascadia Mono',
  ];
}
