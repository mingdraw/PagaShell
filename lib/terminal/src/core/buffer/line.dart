import 'dart:typed_data';

import 'package:pagashell/domain/terminal/terminal_frame.dart';

import '../../utils/circular_buffer.dart';
import '../cell.dart';
import 'cell_offset.dart';

/// One native row, retaining its selection anchors while its ID remains alive.
class BufferLine with IndexedItem {
  BufferLine(int length, {Uint32List? cells})
    : id = 0,
      _length = length,
      _data = cells ?? _emptyCells;

  static final _emptyCells = Uint32List(0);
  static const _blankContent = 1 << CellContent.widthShift;

  /// 直接接管新帧分配的只读单元格数据，避免先创建空缓冲再立刻丢弃。
  BufferLine.fromFrame(TerminalLine update, int columns)
    : id = update.id,
      _length = columns,
      _data = update.cells,
      _clusters = update.clusters,
      isWrapped = update.wrapped,
      _version = 1;

  final int id;
  int _length;
  Uint32List _data;
  Map<int, String> _clusters = const {};
  bool isWrapped = false;
  List<CellAnchor>? _anchors;

  int get length => _length;
  int get storedColumns => _data.length ~/ 4;
  Uint32List get data => _data;

  /// 行内容变化时递增，绘制和查找共用这个版本。
  int get version => _version;
  int _version = 0;
  int getContent(int index) {
    final offset = index * 4 + 3;
    return offset < _data.length ? _data[offset] : _blankContent;
  }

  int getCodePoint(int index) => getContent(index) & CellContent.codepointMask;

  bool isBlankCell(int index) {
    final codepoint = getCodePoint(index);
    return (codepoint == 0 || codepoint == 0x20) &&
        !_clusters.containsKey(index);
  }

  // 终端程序可能反复覆盖同一行。单元格还包含颜色、样式和字符宽度，
  // 仅比较可复制的文本会漏掉这些变化。
  bool sameContents(TerminalLine line, int columns) {
    final cells = line.cells;
    if (_length != columns ||
        isWrapped != line.wrapped ||
        _data.length != cells.length ||
        _clusters.length != line.clusters.length) {
      return false;
    }
    // 从末尾开始，输入回显和进度变化通常只修改行尾。
    for (var i = cells.length - 1; i >= 0; i--) {
      if (_data[i] != cells[i]) return false;
    }
    if (_clusters.isEmpty) return true;
    for (final column in _clusters.keys) {
      if (_clusters[column] != line.clusters[column]) return false;
    }
    return true;
  }

  void update(TerminalLine update, int columns) {
    _length = columns;
    // 帧数据只读且每帧新分配，直接持有，不再复制一份。
    _data = update.cells;
    _clusters = update.clusters;
    isWrapped = update.wrapped;
    _cachedText = null;
    _simpleColumns = 0;
    _version++;
  }

  void getCellData(int index, CellData cell) {
    final offset = index * 4;
    final data = _data;
    if (offset < data.length) {
      cell.foreground = data[offset];
      cell.background = data[offset + 1];
      cell.flags = data[offset + 2];
      cell.content = data[offset + 3];
      cell.text = _clusters.isEmpty ? null : _clusters[index];
    } else {
      cell.foreground = CellColor.normal;
      cell.background = CellColor.normal;
      cell.flags = 0;
      cell.content = _blankContent;
      cell.text = null;
    }
  }

  String? _cachedText;
  int _simpleColumns = 0;

  String getText([int? from, int? to]) {
    final start = (from ?? 0).clamp(0, length);
    final end = (to ?? length).clamp(0, length);
    if (start == 0 && end == length && _cachedText != null) return _cachedText!;
    final storedEnd = end.clamp(0, storedColumns);
    final text = StringBuffer();
    final clusters = _clusters.isEmpty ? null : _clusters;
    var simple = 0;
    for (var i = start; i < storedEnd; i++) {
      final content = _data[i * 4 + 3];
      final codepoint = content & CellContent.codepointMask;
      final width = content >> CellContent.widthShift;
      if (codepoint == 0 || i + width > end) continue;
      final cluster = clusters?[i];
      if (cluster != null) {
        text.write(cluster);
      } else {
        text.writeCharCode(codepoint);
        if (i == simple && width == 1 && codepoint <= 0xffff) simple++;
      }
    }
    final result = text.toString();
    if (start == 0 && end == length) {
      _cachedText = result;
      _simpleColumns = simple;
    }
    return result;
  }

  /// Maps a UTF-16 match boundary back to the terminal cell grid.
  int columnForTextOffset(int offset, {bool exclusive = false}) {
    // In the initial run of one-unit, one-column characters the offsets agree.
    final index = exclusive ? offset - 1 : offset;
    if (index >= 0 && index < _simpleColumns) return offset;
    var units = 0;
    final stored = storedColumns;
    for (var index = 0; index < stored; index++) {
      final content = _data[index * 4 + 3];
      final codepoint = content & CellContent.codepointMask;
      final width = content >> CellContent.widthShift;
      if (codepoint == 0 || index + width > length) continue;
      final end =
          units + (_clusters[index]?.length ?? (codepoint > 0xffff ? 2 : 1));
      if (offset < end || (exclusive && offset == end)) {
        return exclusive ? index + width.clamp(1, length - index) : index;
      }
      units = end;
    }
    return length;
  }

  CellAnchor createAnchor(int offset) {
    final anchor = CellAnchor(offset, owner: this);
    (_anchors ??= []).add(anchor);
    return anchor;
  }

  void dispose() {
    final anchors = _anchors;
    if (anchors == null) return;
    _anchors = null;
    for (final anchor in anchors) {
      anchor._owner = null;
    }
  }

  @override
  String toString() => getText();
}

class CellAnchor {
  CellAnchor(int offset, {this._owner}) : _offset = offset;

  final int _offset;
  BufferLine? _owner;
  int get x => _offset;
  int get y {
    assert(attached);
    return _owner!.index;
  }

  CellOffset get offset {
    assert(attached);
    return CellOffset(_offset, _owner!.index);
  }

  BufferLine? get line => _owner;
  bool get attached => _owner?.attached ?? false;

  void dispose() {
    _owner?._anchors?.remove(this);
    _owner = null;
  }

  @override
  String toString() =>
      attached ? 'CellAnchor($x, $y)' : 'CellAnchor($x, detached)';
}
