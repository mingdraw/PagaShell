import 'package:pagashell/terminal/src/core/buffer/cell_offset.dart';
import 'package:pagashell/terminal/src/core/buffer/range.dart';

class BufferRangeLine extends BufferRange {
  BufferRangeLine(super.begin, super.end);

  BufferRangeLine.collapsed(super.begin) : super.collapsed();

  @override
  BufferRangeLine get normalized {
    return isNormalized ? this : BufferRangeLine(end, begin);
  }

  @override
  bool contains(CellOffset position) {
    final self = normalized;
    return self.begin.isBeforeOrSame(position) &&
        self.end.isAfterOrSame(position);
  }

  @override
  BufferRangeLine merge(BufferRange range) {
    final self = normalized;
    final begin = self.begin.isBefore(range.begin) ? self.begin : range.begin;
    final end = self.end.isAfter(range.end) ? self.end : range.end;
    return BufferRangeLine(begin, end);
  }

  @override
  BufferRangeLine extend(CellOffset position) {
    final self = normalized;
    final begin = self.begin.isAfter(position) ? position : self.begin;
    final end = self.end.isBefore(position) ? position : self.end;
    return BufferRangeLine(begin, end);
  }

  @override
  String toString() => 'Line Range($begin, $end)';
}
