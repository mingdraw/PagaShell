import 'package:pagashell/domain/terminal/terminal_frame.dart';

import '../../terminal.dart';
import '../../utils/circular_buffer.dart';
import 'cell_offset.dart';
import 'line.dart';
import 'range.dart';
import 'range_line.dart';

/// Incremental read model. Row lifetime/order is supplied by the Rust core.
class Buffer {
  Buffer(this.terminal) {
    // 关闭后首次读取未使用的屏幕时，保持空屏，不再分配回看历史。
    if (terminal.isDisposed) return;
    for (var i = 0; i < terminal.viewHeight; i++) {
      lines.push(BufferLine(terminal.viewWidth));
    }
  }

  final Terminal terminal;
  late final lines = IndexAwareCircularBuffer<BufferLine>(
    terminal.isDisposed ? 1 : terminal.maxLines + 1024,
  );
  final Map<int, BufferLine> _byId = {};
  int _cursorColumn = 0;
  int _cursorRow = 0;
  int _revision = 0;
  int _checkpoint = -1;
  int _unchangedRows = 0;

  /// 主备屏切换、行序和列宽都会影响选区文本，单独移动光标不会。
  (Buffer, int, int) get textRevision => (this, _revision, viewWidth);

  /// 保留上次标记后仍在屏幕开头的连续原文。另一个读者更新过标记时，
  /// 旧读者从头读取。软换行被拆开或接上时，上一行也需要重新匹配。
  int unchangedRowsSince((Buffer, int, int)? previous) =>
      previous == (this, _checkpoint, viewWidth)
      ? _logicalStart(_unchangedRows)
      : 0;

  (Buffer, int, int) markRows() {
    _checkpoint = _revision;
    _unchangedRows = height;
    return textRevision;
  }

  int _logicalStart(int row) {
    while (row > 0 && row < height && lines[row].isWrapped) {
      row--;
    }
    return row;
  }

  void _invalidateFrom(int row) {
    if (row < _unchangedRows) _unchangedRows = _logicalStart(row);
  }

  int get viewWidth => terminal.viewWidth;
  int get viewHeight => terminal.viewHeight;
  int get height => lines.length;
  int get cursorX => _cursorColumn.clamp(0, viewWidth - 1);
  int get cursorY => _cursorRow.clamp(0, viewHeight - 1);
  int get scrollBack => height - viewHeight;
  int get absoluteCursorY => cursorY + scrollBack;

  void applyFrame(TerminalFrame frame) {
    var changed = false;
    for (final update in frame.lines) {
      final existing = _byId[update.id];
      if (existing == null) {
        _byId[update.id] = BufferLine.fromFrame(update, frame.columns);
      } else {
        if (existing.sameContents(update, frame.columns)) continue;
        if (_unchangedRows > 0 && existing.attached) {
          _invalidateFrom(existing.index);
        }
        existing.update(update, frame.columns);
      }
      changed = true;
    }
    // 只更新行内容的帧（最常见）不改变行序，不分配 removed 列表。
    final reordered =
        frame.trimFront > 0 ||
        lines.length > frame.keepRows ||
        frame.appendRows.isNotEmpty;
    if (reordered || changed) _revision++;
    if (reordered) {
      if (_unchangedRows > 0) {
        _invalidateFrom(frame.trimFront + frame.keepRows);
        _unchangedRows = (_unchangedRows - frame.trimFront).clamp(0, height);
      }
      final removed = <BufferLine>[
        for (var i = 0; i < frame.trimFront; i++) lines[i],
      ];
      lines.trimStart(frame.trimFront);
      while (lines.length > frame.keepRows) {
        removed.add(lines.pop());
      }
      for (final id in frame.appendRows) {
        lines.push(_byId[id]!);
      }
      if (_unchangedRows > 0 &&
          (height < frame.keepRows + frame.appendRows.length ||
              (frame.trimFront > 0 && lines[0].isWrapped))) {
        _unchangedRows = 0;
      }
      for (final line in removed) {
        if (!line.attached) {
          line.dispose();
          _byId.remove(line.id);
        }
      }
    }
    _cursorColumn = frame.cursorX;
    _cursorRow = frame.cursorY;
  }

  CellAnchor createAnchor(int x, int y) => lines[y].createAnchor(x);
  CellAnchor createAnchorFromOffset(CellOffset offset) =>
      createAnchor(offset.x, offset.y);

  static final defaultWordSeparators = <int>{
    0,
    32,
    46,
    58,
    45,
    92,
    34,
    42,
    43,
    47,
  };

  BufferRangeLine? getWordBoundary(CellOffset position) {
    if (position.y < 0 || position.y >= lines.length) return null;
    final separators = terminal.wordSeparators ?? defaultWordSeparators;
    final line = lines[position.y];
    var start = position.x.clamp(0, line.length);
    var end = start;
    while (start > 0 && !separators.contains(line.getCodePoint(start - 1))) {
      start--;
    }
    while (end < line.length && !separators.contains(line.getCodePoint(end))) {
      end++;
    }
    if (start == end) return null;
    return BufferRangeLine(
      CellOffset(start, position.y),
      CellOffset(end, position.y),
    );
  }

  String getText([BufferRange? range]) {
    if (height == 0) return '';
    range ??= BufferRangeLine(
      CellOffset(0, 0),
      CellOffset(viewWidth, height - 1),
    );
    final builder = StringBuffer();
    var first = true;
    range.visitRows(0, height - 1, (row, start, end) {
      final line = lines[row];
      if (!first && !line.isWrapped) builder.write('\n');
      builder.write(line.getText(start, end));
      first = false;
    });
    return builder.toString();
  }

  void release() {
    _revision++;
    _unchangedRows = 0;
    lines.forEach((line) => line.dispose());
    lines.clear();
    _byId.clear();
  }
}
