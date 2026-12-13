import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pagashell/terminal/paga_terminal.dart';

import '../support/shadcn_test_app.dart';

const _columns = 20;
const _rows = 5;
const _red = CellColor.rgb | 0xFF0000;

TerminalLine _line(
  int id,
  String text, {
  int background = 0,
  int cells = 0,
  int storedColumns = _columns,
  bool wrapped = false,
}) {
  final data = Uint32List(storedColumns * 4);
  for (var i = 0; i < storedColumns; i++) {
    final char = i < text.length ? text.codeUnitAt(i) : 0;
    data[i * 4 + 1] = i < cells ? background : 0;
    data[i * 4 + 3] = char | (1 << CellContent.widthShift);
  }
  return TerminalLine(id: id, wrapped: wrapped, cells: data);
}

TerminalFrame _frame({
  required List<TerminalLine> lines,
  int keepRows = _rows,
  int trimFront = 0,
  List<int> appendRows = const [],
  int cursorX = 0,
  int cursorY = 0,
  int columns = _columns,
  int modes = 0,
  bool alternate = false,
  bool bell = false,
  String? title,
}) => TerminalFrame(
  columns: columns,
  rows: _rows,
  alternate: alternate,
  cursorX: cursorX,
  cursorY: cursorY,
  modes: modes,
  bell: bell,
  title: title,
  cursorBlink: false,
  trimFront: trimFront,
  keepRows: keepRows,
  appendRows: appendRows,
  lines: lines,
);

void main() {
  test('选区反向、越界裁剪、矩形列界限和软换行保持原文', () {
    final terminal = Terminal()
      ..applyFrame(
        _frame(
          keepRows: 0,
          appendRows: const [1, 2, 3],
          lines: [
            _line(1, 'abcdef'),
            TerminalLine(id: 2, wrapped: true, cells: _line(2, 'ghijkl').cells),
            _line(3, 'mnopqr'),
          ],
        ),
      );
    addTearDown(terminal.dispose);
    final text = terminal.buffer.getText;
    const first = CellOffset(1, 0), last = CellOffset(4, 2);
    final block = BufferRangeBlock(last, first);
    final line = BufferRangeLine(last, first);
    expect(text(block), 'bcdhij\nnop');
    expect(text(line), 'bcdefghijkl\nmnop');
    expect(block, isNot(line));
    expect(block.normalized, BufferRangeBlock(first, last));
    expect(line.normalized, BufferRangeLine(first, last));
    expect(
      text(BufferRangeLine(const CellOffset(4, -2), const CellOffset(1, 7))),
      'abcdefghijkl\nmnopqr',
    );
    final rows = <(int, int?, int?)>[];
    void record(int row, int? start, int? end) => rows.add((row, start, end));
    line.visitRows(1, 2, record);
    block.visitRows(1, 1, record);
    block.visitRows(6, 10, record);
    expect(rows, [(1, null, null), (2, null, 4), (1, 1, 4)]);
  });

  test('链接保留配对括号和 IPv6 地址，排除软换行后的标点和用户信息', () {
    final terminal = Terminal();
    addTearDown(terminal.dispose);
    void show(String text) {
      final rows = <TerminalLine>[];
      for (var i = 0; i < text.length; i += _columns) {
        final id = rows.length + 1;
        rows.add(
          TerminalLine(
            id: id,
            wrapped: i != 0,
            cells: _line(id, text.substring(i)).cells,
          ),
        );
      }
      terminal.applyFrame(
        _frame(
          keepRows: 0,
          appendRows: [for (final row in rows) row.id],
          lines: rows,
        ),
      );
    }

    Uri? at(int index) => terminalLinkAt(
      terminal.buffer,
      CellOffset(index % _columns, index ~/ _columns),
    )?.url;
    const url = 'https://example.org/a_(b)';
    show('x $url${')' * 900}.,;:!?');
    expect(at(1), isNull);
    expect(at(2), Uri.parse(url));
    expect(at(url.length + 1), Uri.parse(url));
    expect(at(url.length + 2), isNull);
    show('https://[::1]] https://example.net/a...b!');
    expect(at(9), Uri.parse('https://[::1]'));
    expect(at(13), isNull);
    expect(at(22), Uri.parse('https://example.net/a...b'));
    show('https://user@example.org/ http://');
    expect(at(11), isNull);
    expect(at(27), isNull);
  });

  test('相邻匹配跨空白软换行，空格、双宽字符和组合字符保持列坐标', () async {
    final terminal = Terminal();
    final search = TerminalTextSearch();
    addTearDown(terminal.dispose);
    addTearDown(search.dispose);
    Future<List<TerminalTextMatch>> find() =>
        search.find(terminal.buffer, r'.', regex: true, caseSensitive: true);
    terminal.applyFrame(
      _frame(
        keepRows: 0,
        appendRows: [1, 2, 3],
        lines: [
          _line(1, 'x y'),
          TerminalLine(id: 2, wrapped: true, cells: Uint32List(0)),
          TerminalLine(id: 3, wrapped: true, cells: _line(3, 'abcdef').cells),
        ],
      ),
    );
    expect((await find()).map((m) => (m.first.id, m.start, m.end)), [
      (1, 0, 1),
      (1, 1, 2),
      (1, 2, 3),
      for (var i = 0; i < 6; i++) (3, i, i + 1),
    ]);
    final data = Uint32List(7 * 4);
    data[3] = 65 | (1 << CellContent.widthShift);
    data[11] = 0x4e2d | (2 << CellContent.widthShift);
    data[19] = 0x1f642 | (2 << CellContent.widthShift);
    data[27] = 101 | (1 << CellContent.widthShift);
    terminal.applyFrame(
      _frame(
        keepRows: 3,
        lines: [
          TerminalLine(
            id: 3,
            wrapped: true,
            cells: data,
            clusters: const {6: 'e\u0301'},
          ),
        ],
      ),
    );
    expect((await find()).skip(3).map((m) => (m.start, m.end)), [
      (0, 1),
      (2, 4),
      (4, 6),
      (6, 7),
      (6, 7),
    ]);
    final pending = find();
    terminal.applyFrame(_frame(keepRows: 2, lines: const []));
    expect(await pending, isEmpty);
  });

  test('搜索保留软换行边界、匹配顺序，过滤搜索期间被改写的行', () async {
    final terminal = Terminal()
      ..applyFrame(
        _frame(
          keepRows: 0,
          appendRows: const [1, 2, 3],
          lines: [
            _line(1, 'left'),
            TerminalLine(id: 2, wrapped: true, cells: _line(2, 'right').cells),
            _line(3, 'left left'),
          ],
        ),
      );
    final search = TerminalTextSearch();
    addTearDown(terminal.dispose);
    addTearDown(search.dispose);
    Future<List<TerminalTextMatch>> find(String pattern) => search.find(
      terminal.buffer,
      pattern,
      regex: false,
      caseSensitive: true,
    );
    final cross = (await find('ftri')).single;
    expect(
      (cross.first.id, cross.start, cross.last.id, cross.end),
      (1, 2, 2, 2),
    );
    expect((await find('right')).single.first.id, 2);
    expect(await find('rightleft'), isEmpty);
    final matches = await find('left');
    expect(matches.map((m) => (m.first.id, m.start, m.last.id, m.end)), [
      (1, 0, 1, 4),
      (3, 0, 3, 4),
      (3, 5, 3, 9),
    ]);
    final pending = find('left');
    terminal.applyFrame(_frame(keepRows: 3, lines: [_line(2, 'changed')]));
    expect((await pending).map((m) => m.first.id), [3, 3]);
  });

  test('滚动查找复用稳定匹配，多帧改写、重排和裁剪后按当前行序返回', () async {
    final terminal = Terminal()
      ..applyFrame(
        _frame(
          keepRows: 0,
          appendRows: [1, 2, 3, 4],
          lines: [
            _line(1, 'abc'),
            _line(2, 'ABC'),
            _line(3, 'abc'),
            _line(4, 'x'),
          ],
        ),
      );
    final search = TerminalTextSearch();
    addTearDown(terminal.dispose);
    addTearDown(search.dispose);
    Future<List<TerminalTextMatch>> find({bool sensitive = false}) => search
        .find(terminal.buffer, 'abc', regex: false, caseSensitive: sensitive);
    final initial = await find();
    final retained = initial[1];
    initial.clear();
    terminal
      ..applyFrame(_frame(keepRows: 4, lines: [_line(3, 'removed')]))
      ..applyFrame(
        _frame(
          trimFront: 1,
          keepRows: 3,
          appendRows: [5],
          lines: [_line(5, 'abc')],
        ),
      )
      ..applyFrame(_frame(keepRows: 4, lines: [_line(4, 'abc')]));
    expect(search.hasSmallUpdate, isTrue);
    final next = await find();
    expect(next.map((m) => m.first.id), [2, 4, 5]);
    expect(next.first, same(retained));
    terminal.applyFrame(
      _frame(keepRows: 1, appendRows: [5, 4, 3], lines: const []),
    );
    expect((await find()).map((m) => m.first.id), [2, 5, 4]);
    expect((await find(sensitive: true)).map((m) => m.first.id), [5, 4]);
    terminal.applyFrame(_frame(keepRows: 1, lines: const []));
    expect(await find(sensitive: true), isEmpty);
    expect((await find()).single.first.id, 2);
  });

  test('软换行拆分、拼接及裁掉首行后重新判断逻辑行首尾', () async {
    final terminal = Terminal()
      ..applyFrame(
        _frame(
          keepRows: 0,
          appendRows: [1, 2],
          lines: [_line(1, 'ab'), _line(2, 'cd')],
        ),
      );
    final search = TerminalTextSearch();
    addTearDown(terminal.dispose);
    addTearDown(search.dispose);
    Future<List<int>> find() async {
      final hits = await search.find(
        terminal.buffer,
        r'^(ab|cd)$',
        regex: true,
        caseSensitive: true,
      );
      return [for (final hit in hits) hit.first.id];
    }

    expect(await find(), [1, 2]);
    terminal.applyFrame(
      _frame(keepRows: 2, lines: [_line(2, 'cd', wrapped: true)]),
    );
    expect(search.hasSmallUpdate, isFalse);
    expect(await find(), isEmpty);
    terminal.applyFrame(_frame(keepRows: 2, lines: [_line(2, 'cd')]));
    expect(await find(), [1, 2]);
    terminal.applyFrame(
      _frame(
        keepRows: 2,
        appendRows: [3],
        lines: [_line(3, 'ab', wrapped: true)],
      ),
    );
    expect(await find(), [1]);
    terminal.applyFrame(_frame(trimFront: 2, keepRows: 1, lines: const []));
    expect(await find(), [3]);
    terminal.applyFrame(
      _frame(
        keepRows: 1,
        appendRows: [4],
        lines: [_line(4, 'cd', wrapped: true)],
      ),
    );
    expect(await find(), isEmpty);
    terminal.applyFrame(_frame(keepRows: 1, lines: const []));
    expect(await find(), [3]);
  });

  test('超过 256 行的软换行被裁头后按新起点重新分段', () async {
    final terminal = Terminal()
      ..applyFrame(
        _frame(
          keepRows: 0,
          appendRows: [for (var i = 1; i <= 257; i++) i],
          lines: [for (var i = 1; i <= 257; i++) _line(i, 'a', wrapped: i > 1)],
        ),
      );
    final search = TerminalTextSearch();
    addTearDown(terminal.dispose);
    addTearDown(search.dispose);
    Future<(int, int)> span() async {
      final results = await search.find(
        terminal.buffer,
        r'^a{256}$',
        regex: true,
        caseSensitive: true,
      );
      return (results.single.first.id, results.single.last.id);
    }

    expect(await span(), (1, 256));
    terminal.applyFrame(_frame(trimFront: 1, keepRows: 256, lines: const []));
    expect(await span(), (2, 257));
  });

  test('超过上限优先保留新行和边界行的前几处，删掉新行后补回旧匹配', () async {
    final terminal = Terminal()
      ..applyFrame(
        _frame(
          keepRows: 0,
          appendRows: [for (var i = 1; i <= 101; i++) i],
          lines: [for (var i = 1; i <= 101; i++) _line(i, 'a' * 20)],
        ),
      );
    final search = TerminalTextSearch();
    addTearDown(terminal.dispose);
    addTearDown(search.dispose);
    Future<List<TerminalTextMatch>> find() =>
        search.find(terminal.buffer, 'a', regex: false, caseSensitive: false);
    expect((await find()).first.first.id, 2);
    terminal.applyFrame(
      _frame(keepRows: 101, appendRows: [102], lines: [_line(102, 'aaaaa')]),
    );
    expect(search.hasSmallUpdate, isFalse);
    final hits = await find();
    expect(hits, hasLength(terminalSearchLimit));
    expect(hits.take(15).map((m) => (m.first.id, m.start)), [
      for (var i = 0; i < 15; i++) (2, i),
    ]);
    expect((hits[15].first.id, hits.last.first.id), (3, 102));
    terminal.applyFrame(_frame(keepRows: 102, lines: [_line(102, 'aaaaaa')]));
    final rewritten = await find();
    expect(rewritten.first, same(hits.first));
    expect((rewritten[14].first.id, rewritten.last.end), (3, 6));
    terminal.applyFrame(_frame(keepRows: 100, lines: const []));
    final back = await find();
    expect(back, hasLength(terminalSearchLimit));
    expect((back.first.first.id, back.last.first.id), (1, 100));
  });

  test('查找器交错、切换表达式、取消及关闭终端后不复用失效结果', () async {
    final terminal = Terminal()
      ..applyFrame(
        _frame(
          keepRows: 0,
          appendRows: [1, 2],
          lines: [_line(1, 'a.b'), _line(2, 'axb')],
        ),
      );
    final search = TerminalTextSearch(), other = TerminalTextSearch();
    addTearDown(terminal.dispose);
    addTearDown(search.dispose);
    addTearDown(other.dispose);
    Future<List<TerminalTextMatch>> find(
      TerminalTextSearch reader, {
      bool regex = false,
    }) =>
        reader.find(terminal.buffer, 'a.b', regex: regex, caseSensitive: true);
    expect(await find(search), hasLength(1));
    expect(await find(search, regex: true), hasLength(2));
    terminal.applyFrame(_frame(keepRows: 2, lines: [_line(1, 'deleted')]));
    expect(await find(other), isEmpty);
    expect((await find(search, regex: true)).single.first.id, 2);
    final cancelled = find(search, regex: true);
    search.cancel();
    expect(search.hasSmallUpdate, isFalse);
    expect(await cancelled, isEmpty);
    await expectLater(
      search.find(terminal.buffer, '[', regex: true, caseSensitive: true),
      throwsFormatException,
    );
    expect(await find(search, regex: true), hasLength(1));
    final pending = find(search, regex: true);
    terminal.dispose();
    expect(await pending, isEmpty);
  });

  test('重传相同单元格时保留搜索快照，样式、组合字符、列宽和软换行变化仍然失效', () async {
    final terminal = Terminal();
    final search = TerminalTextSearch();
    addTearDown(terminal.dispose);
    addTearDown(search.dispose);
    TerminalLine row({
      String cluster = 'e\u0301',
      bool wrap = true,
      int color = 0,
    }) => TerminalLine(
      id: 2,
      wrapped: wrap,
      cells: _line(2, 'e', background: color, cells: 1).cells,
      clusters: {0: cluster},
    );
    terminal.applyFrame(
      _frame(keepRows: 0, appendRows: [1, 2], lines: [_line(1, 'ab'), row()]),
    );
    final buffer = terminal.buffer;
    final revision = buffer.markRows();
    final line = buffer.lines[1];
    final cells = line.data;
    final version = line.version;
    Future<List<TerminalTextMatch>> find() =>
        search.find(buffer, 'abe\u0301', regex: false, caseSensitive: true);
    expect(await find(), hasLength(1));
    terminal.applyFrame(_frame(keepRows: 2, lines: [_line(1, 'ab'), row()]));
    expect(line.data, same(cells));
    expect(line.version, version);
    expect(buffer.textRevision, revision);
    expect(buffer.unchangedRowsSince(revision), 2);
    expect(await find(), hasLength(1));
    terminal.applyFrame(_frame(keepRows: 2, lines: [row(color: _red)]));
    expect(line.version, version + 1);
    expect(line.data[1], _red);
    expect(buffer.unchangedRowsSince(revision), 0);
    terminal.applyFrame(
      _frame(
        keepRows: 2,
        lines: [row(color: _red, cluster: 'e\u0300')],
      ),
    );
    expect(line.getText(), 'e\u0300');
    expect(await find(), isEmpty);
    terminal.applyFrame(
      _frame(
        keepRows: 2,
        lines: [row(wrap: false, color: _red, cluster: 'e\u0300')],
      ),
    );
    expect(buffer.getText(), 'ab\ne\u0300');
    expect(line.version, version + 3);
    terminal.applyFrame(
      _frame(
        keepRows: 2,
        columns: 18,
        lines: [row(wrap: false, color: _red, cluster: 'e\u0300')],
      ),
    );
    expect(line.length, 18);
    expect(line.version, version + 4);
  });

  testWidgets('只重新录制内容变化的行，光标移动复用全部行', (tester) async {
    final terminal = Terminal()
      ..applyFrame(
        _frame(
          keepRows: 0,
          appendRows: [for (var id = 1; id <= _rows; id++) id],
          lines: [for (var id = 1; id <= _rows; id++) _line(id, 'row-$id')],
        ),
      );
    final focus = FocusNode();
    addTearDown(focus.dispose);
    addTearDown(terminal.dispose);
    await tester.pumpWidget(
      ShadcnTestApp(
        home: Align(
          alignment: Alignment.topLeft,
          child: SizedBox(
            width: 400,
            height: 300,
            child: TerminalView(terminal, focusNode: focus),
          ),
        ),
      ),
    );
    await tester.pump();
    final render = tester
        .state<TerminalViewState>(find.byType(TerminalView))
        .renderTerminal;
    expect(render.cachedLinePictureCount, _rows);
    final recorded = render.linePictureRecordCount;

    var signals = 0;
    var bells = 0;
    final titles = <String>[];
    terminal.addListener(() => signals++);
    terminal.onBell = () => bells++;
    terminal.onTitleChange = titles.add;
    terminal.applyFrame(
      _frame(
        lines: [for (var id = 1; id <= _rows; id++) _line(id, 'row-$id')],
        modes: 1 << 4,
        title: 'updated',
        bell: true,
      ),
    );
    expect(terminal.bracketedPasteMode, isTrue);
    expect(titles, ['updated']);
    expect(bells, 1);
    expect(signals, 1);
    expect(terminal.outputRevision, 2);
    expect(tester.binding.hasScheduledFrame, isFalse);
    terminal.applyFrame(
      _frame(
        lines: [
          for (var id = 1; id <= _rows; id++)
            _line(id, id == 3 ? 'changed' : 'row-$id'),
        ],
      ),
    );
    expect(tester.binding.hasScheduledFrame, isTrue);
    await tester.pump();
    expect(render.linePictureRecordCount, recorded + 1);
    expect(terminal.lines[2].getText(), startsWith('changed'));

    terminal.applyFrame(_frame(lines: const [], cursorX: 4));
    expect(tester.binding.hasScheduledFrame, isTrue);
    await tester.pump();
    expect(render.linePictureRecordCount, recorded + 1);
    expect(render.cachedLinePictureCount, _rows);
    terminal.applyFrame(_frame(lines: const [], cursorX: 4, cursorY: 1));
    expect(tester.binding.hasScheduledFrame, isTrue);
    await tester.pump();
    terminal.applyFrame(
      _frame(lines: const [], cursorX: 4, cursorY: 1, modes: 1),
    );
    expect(tester.binding.hasScheduledFrame, isTrue);
    await tester.pump();
    expect(render.linePictureRecordCount, recorded + 1);
    terminal.applyFrame(
      _frame(
        alternate: true,
        keepRows: 0,
        appendRows: [1, 2, 3, 4, 5],
        lines: [for (var id = 1; id <= _rows; id++) _line(id, 'alt-$id')],
        cursorX: 4,
        cursorY: 1,
        modes: 1,
      ),
    );
    await tester.pump();
    expect(render.linePictureRecordCount, recorded + 1 + _rows);
    terminal.applyFrame(
      _frame(lines: const [], cursorX: 4, cursorY: 1, modes: 1),
    );
    expect(tester.binding.hasScheduledFrame, isTrue);
    await tester.pump();
    expect(render.linePictureRecordCount, recorded + 1 + 2 * _rows);
  });

  testWidgets('合并绘制的同色背景覆盖整段单元格', (tester) async {
    final terminal = Terminal()
      ..applyFrame(
        _frame(
          keepRows: 0,
          appendRows: [1],
          lines: [_line(1, '', background: _red, cells: 10, storedColumns: 10)],
        ),
      );
    final focus = FocusNode();
    final capture = GlobalKey();
    addTearDown(focus.dispose);
    addTearDown(terminal.dispose);
    await tester.pumpWidget(
      ShadcnTestApp(
        home: Align(
          alignment: Alignment.topLeft,
          child: RepaintBoundary(
            key: capture,
            child: SizedBox(
              width: 400,
              height: 120,
              child: TerminalView(
                terminal,
                focusNode: focus,
                padding: EdgeInsets.zero,
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    final render = tester
        .state<TerminalViewState>(find.byType(TerminalView))
        .renderTerminal;
    final cell = render.cellSize;
    final boundary =
        capture.currentContext!.findRenderObject()! as RenderRepaintBoundary;

    final (inside, outside) = (await tester.runAsync(() async {
      final image = await boundary.toImage();
      try {
        final pixels = (await image.toByteData(
          format: ui.ImageByteFormat.rawRgba,
        ))!;
        int red(double x) {
          final i = ((cell.height / 2).floor() * image.width + x.floor()) * 4;
          return pixels.getUint8(i);
        }

        // 第 2–9 格（避开光标所在的第 0 格）在红色背景内，第 12 格之后不在。
        return (
          [for (var c = 2; c < 10; c++) red((c + .5) * cell.width)],
          red(12.5 * cell.width),
        );
      } finally {
        image.dispose();
      }
    }))!;
    expect(inside, everyElement(greaterThan(200)));
    expect(outside, lessThan(100));
  });

  testWidgets('传入等价的非 const TerminalStyle 重建时复用已录制的行缓存', (tester) async {
    final terminal = Terminal()
      ..applyFrame(
        _frame(
          keepRows: 0,
          appendRows: [for (var id = 1; id <= _rows; id++) id],
          lines: [for (var id = 1; id <= _rows; id++) _line(id, 'row-$id')],
        ),
      );
    final focus = FocusNode();
    addTearDown(focus.dispose);
    addTearDown(terminal.dispose);

    Widget buildView(double fontSize) => ShadcnTestApp(
      home: Align(
        alignment: Alignment.topLeft,
        child: SizedBox(
          width: 400,
          height: 300,
          child: TerminalView(
            terminal,
            focusNode: focus,
            textStyle: TerminalStyle(
              fontSize: fontSize,
              fontFamily: 'Cascadia Mono',
              fontFamilyFallback: List<String>.of(['Menlo', 'monospace']),
            ),
          ),
        ),
      ),
    );

    await tester.pumpWidget(buildView(14));
    await tester.pump();
    final render = tester
        .state<TerminalViewState>(find.byType(TerminalView))
        .renderTerminal;
    final recorded = render.linePictureRecordCount;

    await tester.pumpWidget(buildView(14));
    await tester.pump();
    expect(render.linePictureRecordCount, recorded);
  });

  test('Buffer.applyFrame 直接复用新帧 cells 且 getText 正确提取宽字符与组合字符', () {
    final cells = Uint32List(6 * 4);
    // "A中🙂é" -> col 0: 'A'(w1), col 1: '中'(w2), col 3: 🙂(w2), col 5: cluster 'e\u0301'(w1)
    cells[0 * 4 + 3] = 0x41 | (1 << CellContent.widthShift);
    cells[1 * 4 + 3] = 0x4E2D | (2 << CellContent.widthShift);
    cells[3 * 4 + 3] = 0x1F642 | (2 << CellContent.widthShift);
    cells[5 * 4 + 3] = 0x65 | (1 << CellContent.widthShift);
    final frameLine = TerminalLine(
      id: 9,
      wrapped: false,
      cells: cells,
      clusters: const {5: 'e\u0301'},
    );
    final terminal = Terminal()
      ..applyFrame(
        _frame(keepRows: 0, appendRows: const [9], lines: [frameLine]),
      );
    addTearDown(terminal.dispose);

    final row = terminal.lines[0];
    expect(identical(row.data, cells), isTrue);
    expect(row.version, 1);
    expect(row.getText(), 'A中🙂e\u0301');
    expect(row.getText(0, 3), 'A中');
    expect(row.getText(1, 5), '中🙂');
    expect(row.getText(10, 20), '');
    expect(row.length, _columns);
    expect(row.isBlankCell(_columns - 1), isTrue);
    expect(row.getContent(_columns - 1), 1 << CellContent.widthShift);

    terminal.applyFrame(_frame(lines: [_line(9, '', storedColumns: 0)]));
    expect(terminal.lines[0], same(row));
    expect(row.getText(), '');
  });
}
