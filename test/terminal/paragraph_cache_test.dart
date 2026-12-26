import 'dart:typed_data';
import 'dart:ui' show Canvas, Paragraph, PictureRecorder;

import 'package:flutter/painting.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pagashell/terminal/paga_terminal.dart';
import 'package:pagashell/terminal/src/ui/painter.dart';
import 'package:pagashell/terminal/src/ui/paragraph_cache.dart';

Paragraph _layout(String text) =>
    ParagraphCache.layout(text, const TextStyle(), TextScaler.noScaling);

void main() {
  test('跳过普通空格的字形，保留装饰和组合字符，切换主题时更新正反色', () {
    const style = TerminalStyle(fontSize: 16);
    const scaler = TextScaler.noScaling;
    final cache = ParagraphCache.acquire(style, scaler);
    addTearDown(() => ParagraphCache.release(style, scaler));
    final painter = TerminalPainter(
      theme: TerminalThemes.defaultTheme,
      textStyle: style,
      textScaler: scaler,
    );
    addTearDown(painter.dispose);
    const space = 0x20 | (1 << CellContent.widthShift);
    const letter = 0x41 | (1 << CellContent.widthShift);
    final cells = Uint32List.fromList([
      0,
      0,
      0,
      space,
      0,
      0,
      CellFlags.underline,
      space,
      0,
      0,
      CellFlags.strikethrough,
      space,
      0,
      0,
      0,
      space,
      0,
      0,
      0,
      letter,
      0,
      0,
      CellFlags.inverse,
      letter,
    ]);
    final line = BufferLine.fromFrame(
      TerminalLine(
        id: 1,
        wrapped: false,
        cells: cells,
        clusters: const {3: ' \u0301'},
      ),
      6,
    );
    for (final theme in [
      TerminalThemes.defaultTheme,
      TerminalThemes.whiteOnBlack,
    ]) {
      painter.theme = theme;
      final recorder = PictureRecorder();
      painter.paintLine(Canvas(recorder), Offset.zero, line);
      recorder.endRecording().dispose();
      final fg = theme.foreground.toARGB32();
      final bg = theme.background.toARGB32();
      expect(cache.glyph(ParagraphCache.glyphKey(space, fg, 0)), isNull);
      for (final decoration in [
        ParagraphCache.underline,
        ParagraphCache.strikethrough,
      ]) {
        expect(
          cache.glyph(ParagraphCache.glyphKey(space, fg, decoration)),
          isNotNull,
        );
      }
      expect(
        cache.cluster(' \u0301', ParagraphCache.clusterStyle(fg, 0)),
        isNotNull,
      );
      // 连续可打印等宽 ASCII 通过多段 Paragraph 批量绘制，不再逐格写入 ParagraphCache。
      expect(cache.glyph(ParagraphCache.glyphKey(letter, fg, 0)), isNull);
      expect(cache.glyph(ParagraphCache.glyphKey(letter, bg, 0)), isNull);
    }
  });

  test('字形键精确区分码点、颜色与样式', () {
    const content = 0x41 | (1 << CellContent.widthShift);
    final keys = {
      ParagraphCache.glyphKey(content, 0xFFFFFFFF, 0),
      ParagraphCache.glyphKey(content, 0xFFFFFFFE, 0),
      ParagraphCache.glyphKey(content, 0xFFFFFFFF, ParagraphCache.bold),
      ParagraphCache.glyphKey(
        content,
        0xFFFFFFFF,
        ParagraphCache.strikethrough,
      ),
      ParagraphCache.glyphKey(content + 1, 0xFFFFFFFF, 0),
      ParagraphCache.glyphKey(
        0x41 | (2 << CellContent.widthShift),
        0xFFFFFFFF,
        0,
      ),
    };
    expect(keys, hasLength(6));
  });

  test('超出容量时淘汰最久未用的条目并释放', () {
    final cache = ParagraphCache(2);
    addTearDown(cache.clear);
    final a = cache.putGlyph(1, _layout('a'));
    final b = cache.putGlyph(2, _layout('b'));
    expect(cache.glyph(1), same(a)); // a 变为最近使用
    final c = cache.putCluster('é', 3, _layout('é'));

    expect(cache.length, 2);
    expect(cache.glyph(2), isNull);
    expect(b.debugDisposed, isTrue);
    expect(cache.glyph(1), same(a));
    expect(cache.cluster('é', 3), same(c));
    expect(a.debugDisposed, isFalse);
  });

  test('只剩新条目所在表时淘汰另一张表，不淘汰刚放入的条目', () {
    final cache = ParagraphCache(1);
    addTearDown(cache.clear);
    final old = cache.putCluster('x', 0, _layout('x'));
    final fresh = cache.putGlyph(1, _layout('a'));
    expect(old.debugDisposed, isTrue);
    expect(fresh.debugDisposed, isFalse);
    expect(cache.glyph(1), same(fresh));
  });

  test('同一字体样式共享缓存，最后一个引用释放时清空', () {
    const style = TerminalStyle(fontSize: 11);
    final first = ParagraphCache.acquire(style, TextScaler.noScaling);
    final second = ParagraphCache.acquire(style, TextScaler.noScaling);
    expect(second, same(first));
    final glyph = first.putGlyph(1, _layout('a'));

    ParagraphCache.release(style, TextScaler.noScaling);
    expect(glyph.debugDisposed, isFalse);
    ParagraphCache.release(style, TextScaler.noScaling);
    expect(glyph.debugDisposed, isTrue);
    expect(
      ParagraphCache.acquire(style, TextScaler.noScaling),
      isNot(same(first)),
    );
    ParagraphCache.release(style, TextScaler.noScaling);
  });

  group('未绘制终端的共享缓存引用', () {
    const style = TerminalStyle(fontSize: 17);
    const scaler = TextScaler.noScaling;
    late ParagraphCache activeCache;
    late Paragraph glyph;
    TerminalPainter? painter;

    setUp(() {
      activeCache = ParagraphCache.acquire(style, scaler);
      glyph = activeCache.putGlyph(1, _layout('a'));
      painter = TerminalPainter(
        theme: TerminalThemes.defaultTheme,
        textStyle: style,
        textScaler: scaler,
      );
    });

    tearDown(() {
      painter?.dispose();
      ParagraphCache.release(style, scaler);
      expect(glyph.debugDisposed, isTrue);
    });

    test('销毁时保留其他终端正在使用的字形', () {
      painter!.dispose();
      painter = null;

      expect(glyph.debugDisposed, isFalse);
      expect(activeCache.glyph(1), same(glyph));
    });

    test('更换字体样式时保留其他终端正在使用的字形', () {
      painter!.textStyle = const TerminalStyle(fontSize: 19);

      expect(glyph.debugDisposed, isFalse);
      expect(activeCache.glyph(1), same(glyph));
    });

    test('更换文字缩放时保留其他终端正在使用的字形', () {
      painter!.textScaler = const TextScaler.linear(2);

      expect(glyph.debugDisposed, isFalse);
      expect(activeCache.glyph(1), same(glyph));
    });
  });

  test('非 const 的等价 TerminalStyle 共享字形缓存且赋值时不失效绘制版本', () {
    final firstStyle = TerminalStyle(
      fontSize: 15,
      fontFamily: 'Cascadia Mono',
      fontFamilyFallback: List<String>.of(['Menlo', 'PingFang SC']),
    );
    final secondStyle = TerminalStyle(
      fontSize: 15,
      fontFamily: 'Cascadia Mono',
      fontFamilyFallback: List<String>.of(['Menlo', 'PingFang SC']),
    );
    expect(identical(firstStyle, secondStyle), isFalse);
    expect(firstStyle, secondStyle);
    expect(firstStyle.hashCode, secondStyle.hashCode);

    final firstCache = ParagraphCache.acquire(firstStyle, TextScaler.noScaling);
    final secondCache = ParagraphCache.acquire(
      secondStyle,
      TextScaler.noScaling,
    );
    expect(secondCache, same(firstCache));
    final glyph = firstCache.putGlyph(42, _layout('A'));

    final painter = TerminalPainter(
      theme: TerminalThemes.defaultTheme,
      textStyle: firstStyle,
      textScaler: TextScaler.noScaling,
    );
    final generationBefore = painter.generation;
    painter.textStyle = secondStyle;
    expect(painter.generation, generationBefore);
    expect(glyph.debugDisposed, isFalse);

    painter.dispose();
    ParagraphCache.release(firstStyle, TextScaler.noScaling);
    ParagraphCache.release(secondStyle, TextScaler.noScaling);
    expect(glyph.debugDisposed, isTrue);
  });

  test('字体粗细使用独立字形缓存，终端粗体始终使用 700', () {
    const regular = TerminalStyle();
    final medium = regular.copyWith(fontWeight: FontWeight.w500);
    final regularCache = ParagraphCache.acquire(regular, TextScaler.noScaling);
    final mediumCache = ParagraphCache.acquire(medium, TextScaler.noScaling);
    addTearDown(() => ParagraphCache.release(regular, TextScaler.noScaling));
    addTearDown(() => ParagraphCache.release(medium, TextScaler.noScaling));
    expect(mediumCache, isNot(same(regularCache)));
    expect(medium.toTextStyle().fontWeight, FontWeight.w500);
    expect(medium.toTextStyle(bold: true).fontWeight, FontWeight.w700);
  });

  test('TerminalTheme 支持值相等与哈希一致', () {
    final themeA = TerminalTheme(
      cursor: TerminalThemes.defaultTheme.cursor,
      selection: TerminalThemes.defaultTheme.selection,
      foreground: TerminalThemes.defaultTheme.foreground,
      background: TerminalThemes.defaultTheme.background,
      black: TerminalThemes.defaultTheme.black,
      red: TerminalThemes.defaultTheme.red,
      green: TerminalThemes.defaultTheme.green,
      yellow: TerminalThemes.defaultTheme.yellow,
      blue: TerminalThemes.defaultTheme.blue,
      magenta: TerminalThemes.defaultTheme.magenta,
      cyan: TerminalThemes.defaultTheme.cyan,
      white: TerminalThemes.defaultTheme.white,
      brightBlack: TerminalThemes.defaultTheme.brightBlack,
      brightRed: TerminalThemes.defaultTheme.brightRed,
      brightGreen: TerminalThemes.defaultTheme.brightGreen,
      brightYellow: TerminalThemes.defaultTheme.brightYellow,
      brightBlue: TerminalThemes.defaultTheme.brightBlue,
      brightMagenta: TerminalThemes.defaultTheme.brightMagenta,
      brightCyan: TerminalThemes.defaultTheme.brightCyan,
      brightWhite: TerminalThemes.defaultTheme.brightWhite,
      searchHitBackground: TerminalThemes.defaultTheme.searchHitBackground,
      searchHitBackgroundCurrent:
          TerminalThemes.defaultTheme.searchHitBackgroundCurrent,
      searchHitForeground: TerminalThemes.defaultTheme.searchHitForeground,
    );
    expect(identical(themeA, TerminalThemes.defaultTheme), isFalse);
    expect(themeA, TerminalThemes.defaultTheme);
    expect(themeA.hashCode, TerminalThemes.defaultTheme.hashCode);
  });
}
