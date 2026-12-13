import 'dart:math';
import 'dart:typed_data';

class TextFileEdit {
  const TextFileEdit(this.oldText, this.newText);
  final String oldText, newText;
}

String applyTextFileEdits(String original, List<TextFileEdit> edits) {
  var result = original;
  for (final edit in edits) {
    if (edit.oldText.isEmpty) throw const FormatException('待替换文本不能为空');
    final index = result.indexOf(edit.oldText);
    if (index < 0) throw const FormatException('未找到待替换文本，请重新读取文件');
    if (result.indexOf(edit.oldText, index + 1) != -1) {
      throw const FormatException('待替换文本出现多次，请提供更具体的片段');
    }
    result = result.replaceRange(
      index,
      index + edit.oldText.length,
      edit.newText,
    );
    if (result.length > 2 * 1024 * 1024) {
      throw const FormatException('文本文件不能超过 2 MiB');
    }
  }
  return result;
}

enum DiffLineKind { context, added, removed }

class DiffLine {
  const DiffLine(this.kind, this.text);
  final DiffLineKind kind;

  /// Includes the line ending when present.
  final String text;
}

class DiffHunk {
  const DiffHunk(
    this.oldStart,
    this.newStart,
    this.oldCount,
    this.newCount,
    this.lines,
  );
  final int oldStart, newStart, oldCount, newCount;
  final List<DiffLine> lines;
}

class UnifiedDiff {
  UnifiedDiff._(this.hunks, this.added, this.removed);
  final List<DiffHunk> hunks;
  final int added, removed;

  String toText(String path, {int maxChars = 24000}) {
    if (hunks.isEmpty) return '';
    final result = StringBuffer('--- $path\n+++ $path\n');
    for (final hunk in hunks) {
      result.writeln(
        '@@ -${hunk.oldStart},${hunk.oldCount} +${hunk.newStart},${hunk.newCount} @@',
      );
      for (final line in hunk.lines) {
        final prefix = switch (line.kind) {
          DiffLineKind.context => ' ',
          DiffLineKind.added => '+',
          DiffLineKind.removed => '-',
        };
        if (result.length + line.text.length + 1 > maxChars) {
          result.writeln('…');
          return result.toString();
        }
        result.write(prefix);
        result.write(line.text);
        if (!line.text.endsWith('\n')) {
          result.writeln();
          result.writeln(r'\ No newline at end of file');
        }
      }
    }
    return result.toString();
  }

  factory UnifiedDiff.between(
    String original,
    String updated, {
    int context = 3,
  }) {
    RangeError.checkNotNegative(context, 'context');
    if (original == updated) return UnifiedDiff._(const [], 0, 0);
    // Trim whole matching lines before allocating strings for the change.
    final firstBreak = original.indexOf('\n');
    final singleLine = firstBreak < 0 || firstBreak == original.length - 1;
    final common = singleLine && original.length == updated.length
        ? 0
        : min(original.length, updated.length);
    var prefix = 0;
    var first = 0;
    for (var i = 0; i < common; i++) {
      final unit = original.codeUnitAt(i);
      if (unit != updated.codeUnitAt(i)) break;
      if (unit == 10) {
        first = i + 1;
        prefix++;
      }
    }
    var suffix = 0;
    for (var i = 1; i <= common - first; i++) {
      final a = original.length - i;
      final b = updated.length - i;
      if (original.codeUnitAt(a) != updated.codeUnitAt(b)) break;
      if ((a == first || original.codeUnitAt(a - 1) == 10) &&
          (b == first || updated.codeUnitAt(b - 1) == 10)) {
        suffix = i;
      }
    }
    final leading = max(0, prefix - context);
    var before = first;
    for (var i = leading; i < prefix; i++) {
      before = before < 2 ? 0 : original.lastIndexOf('\n', before - 2) + 1;
    }
    final last = original.length - suffix;
    final lines = [
      for (final line in _lines(original, before, first))
        DiffLine(DiffLineKind.context, line),
      ..._changes(
        singleLine && last > first ? [original] : _lines(original, first, last),
        _lines(updated, first, updated.length - suffix),
      ),
      for (final line in _lines(
        original,
        last,
        original.length,
        limit: context,
      ))
        DiffLine(DiffLineKind.context, line),
    ];
    final hunks = <DiffHunk>[];
    var added = 0;
    var removed = 0;
    var i = 0;
    while (i < lines.length) {
      if (lines[i].kind == DiffLineKind.context) {
        i++;
        continue;
      }
      final start = max(0, i - context);
      final oldStart = leading + start - added + 1;
      final newStart = leading + start - removed + 1;
      var end = i;
      // Changes with touching context belong to the same hunk.
      while (i < lines.length && i - context <= end) {
        switch (lines[i++].kind) {
          case DiffLineKind.context:
            continue;
          case DiffLineKind.added:
            added++;
          case DiffLineKind.removed:
            removed++;
        }
        end = min(lines.length, i + context);
      }
      final oldCount = leading + end - added + 1 - oldStart;
      final newCount = leading + end - removed + 1 - newStart;
      hunks.add(
        DiffHunk(
          oldCount == 0 ? oldStart - 1 : oldStart,
          newCount == 0 ? newStart - 1 : newStart,
          oldCount,
          newCount,
          List.unmodifiable(lines.getRange(start, end)),
        ),
      );
    }
    return UnifiedDiff._(List.unmodifiable(hunks), added, removed);
  }
}

List<String> _lines(String text, int start, int end, {int? limit}) {
  final lines = <String>[];
  while (start < end && lines.length != limit) {
    final newline = text.indexOf('\n', start);
    final next = newline < 0 ? end : newline + 1;
    lines.add(text.substring(start, next));
    start = next;
  }
  return lines;
}

const _maxMyersDistance = 1500;

/// Myers O((M + N) * D) shortest edit script.
/// Falls back to a single remove/add block only when the edit distance itself
/// exceeds [_maxMyersDistance], rather than failing on large files with small
/// edits near both ends.
Iterable<DiffLine> _changes(List<String> oldLines, List<String> newLines) {
  final m = oldLines.length;
  final n = newLines.length;
  List<DiffLine> replaceAll() => [
    for (final line in oldLines) DiffLine(DiffLineKind.removed, line),
    for (final line in newLines) DiffLine(DiffLineKind.added, line),
  ];
  if (m == 0 ||
      n == 0 ||
      (m == 1 && n == 1) ||
      (m - n).abs() > _maxMyersDistance) {
    return replaceAll();
  }
  final maxD = min(m + n, _maxMyersDistance);
  // Avoid repeatedly comparing long lines with the same prefix.
  Int32List hashes(List<String> lines) {
    final values = Int32List(lines.length);
    for (var i = 0; i < lines.length; i++) {
      values[i] = lines[i].hashCode;
    }
    return values;
  }

  late final oldHashes = hashes(oldLines);
  late final newHashes = hashes(newLines);
  // At distance d there are d+1 possible deletion counts. The other edits
  // are insertions, so y = x + d - 2 * deletions.
  bool insert(Int32List prev, int deletions) =>
      deletions == 0 ||
      (deletions < prev.length && prev[deletions - 1] < prev[deletions]);
  final trace = <Int32List>[];
  var prev = Int32List(1);
  var deletions = -1;
  search:
  for (var d = 0; d <= maxD; d++) {
    final next = Int32List(d + 1);
    for (var i = 0; i <= d; i++) {
      var x = insert(prev, i) ? prev[i] : prev[i - 1] + 1;
      var y = x + d - 2 * i;
      while (x < m &&
          y < n &&
          (d < 8 || oldHashes[x] == newHashes[y]) &&
          oldLines[x] == newLines[y]) {
        x++;
        y++;
      }
      next[i] = x;
      if (x >= m && y >= n) {
        deletions = i;
        break search;
      }
    }
    trace.add(next);
    prev = next;
  }
  if (deletions < 0) return replaceAll();
  final reversed = <DiffLine>[];
  var x = m;
  var y = n;
  for (var d = trace.length - 1; d >= 0; d--) {
    final row = trace[d];
    if (!insert(row, deletions)) deletions--;
    final prevX = row[deletions];
    final prevY = prevX + d - 2 * deletions;
    while (x > prevX && y > prevY) {
      x--;
      y--;
      reversed.add(DiffLine(DiffLineKind.context, oldLines[x]));
    }
    if (x > prevX) {
      x--;
      reversed.add(DiffLine(DiffLineKind.removed, oldLines[x]));
    } else if (y > prevY) {
      y--;
      reversed.add(DiffLine(DiffLineKind.added, newLines[y]));
    }
  }
  assert(x == 0 && y == 0); // Common prefix already trimmed.
  return reversed.reversed;
}
