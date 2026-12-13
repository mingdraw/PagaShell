import 'dart:math' show max, min;

import 'package:pagashell/terminal/src/core/buffer/cell_offset.dart';

abstract class BufferRange {
  final CellOffset begin;

  final CellOffset end;

  const BufferRange(this.begin, this.end);

  BufferRange.collapsed(this.begin) : end = begin;

  bool get isNormalized {
    return begin.isBefore(end) || begin.isEqual(end);
  }

  bool get isCollapsed {
    return begin.isEqual(end);
  }

  BufferRange get normalized;

  bool get rectangular => false;

  /// Clip before iterating. Null column bounds denote the start or end of a row.
  void visitRows(
    int firstLine,
    int lastLine,
    void Function(int row, int? start, int? end) visit,
  ) {
    final range = normalized;
    final first = max(firstLine, range.begin.y);
    final last = min(lastLine, range.end.y);
    final block = rectangular;
    for (var row = first; row <= last; row++) {
      visit(
        row,
        block || row == range.begin.y ? range.begin.x : null,
        block || row == range.end.y ? range.end.x : null,
      );
    }
  }

  /// Returns true if the given[position] is within this range.
  bool contains(CellOffset position);

  /// Returns the smallest range that contains both this range and the given
  /// [range].
  BufferRange merge(BufferRange range);

  /// Returns the smallest range that contains both this range and the given
  /// [position].
  BufferRange extend(CellOffset position);

  @override
  bool operator ==(Object other) {
    return other is BufferRange &&
        runtimeType == other.runtimeType &&
        begin == other.begin &&
        end == other.end;
  }

  @override
  int get hashCode => begin.hashCode ^ end.hashCode;

  @override
  String toString() => 'Range($begin, $end)';
}
