import 'dart:async';
import 'dart:isolate';

import 'buffer.dart';
import 'cell_offset.dart';
import 'line.dart';

const terminalSearchLimit = 2000;

typedef _TextMatch = ({int row, int start, int end});
typedef _Hit = ({_LogicalLine line, TerminalTextMatch match});
typedef _Wrap = ({BufferLine line, int version, int start});
typedef _SearchPattern = ({String query, bool regex, bool caseSensitive});
typedef _SearchRequest = ({List<String> lines, _SearchPattern pattern});

bool _smallLiteral(_SearchPattern? pattern, int rows) =>
    pattern != null &&
    !pattern.regex &&
    pattern.query.length <= 128 &&
    rows <= 32;

class TerminalTextMatch {
  const TerminalTextMatch(this.first, this.start, this.last, this.end);

  final BufferLine first;
  final int start;
  final BufferLine last;
  final int end;
  bool get attached => first.attached && last.attached;

  bool contains(CellOffset cell) =>
      attached &&
      cell.y >= first.index &&
      cell.y <= last.index &&
      (cell.y != first.index || cell.x >= start) &&
      (cell.y != last.index || cell.x < end);
}

class _LogicalLine {
  _LogicalLine(this.first, this.wraps) : version = first.version;

  // Keep only row references and offsets in cached hits, not the joined text.
  static (_LogicalLine, String) read(Buffer buffer, int start, int end) {
    final first = buffer.lines[start];
    if (end == start + 1) {
      return (_LogicalLine(first, const []), first.getText().trimRight());
    }
    final builder = StringBuffer(first.getText());
    final wraps = <_Wrap>[];
    for (var i = start + 1; i < end; i++) {
      final line = buffer.lines[i];
      wraps.add((line: line, version: line.version, start: builder.length));
      builder.write(line.getText());
    }
    return (_LogicalLine(first, wraps), builder.toString().trimRight());
  }

  final BufferLine first;
  final int version;
  final List<_Wrap> wraps;

  // Both callers resolve sorted, non-overlapping matches synchronously. Check
  // the snapshot once, after the worker replies, and walk each wrap once.
  bool get current {
    if (!first.attached || first.version != version) return false;
    for (var i = 0; i < wraps.length; i++) {
      final row = wraps[i];
      if (!row.line.attached ||
          row.line.version != row.version ||
          row.line.index != first.index + i + 1) {
        return false;
      }
    }
    return true;
  }

  late final bool _valid = current;
  int _nextWrap = 0;

  (BufferLine, int) _rowAt(int offset) {
    while (_nextWrap < wraps.length && wraps[_nextWrap].start <= offset) {
      _nextWrap++;
    }
    if (_nextWrap == 0) return (first, 0);
    final row = wraps[_nextWrap - 1];
    return (row.line, row.start);
  }

  TerminalTextMatch? range(int start, int end) {
    if (!_valid) return null;
    final (from, fromOffset) = _rowAt(start);
    final (to, toOffset) = _rowAt(end - 1);
    return TerminalTextMatch(
      from,
      from.columnForTextOffset(start - fromOffset),
      to,
      to.columnForTextOffset(end - toOffset, exclusive: true),
    );
  }
}

/// Takes a local snapshot of the scrollback. Hard line breaks delimit matches;
/// soft wraps are joined so search and link detection agree with selection.
Future<List<TerminalTextMatch>> searchTerminalText(
  Buffer buffer,
  String query, {
  required bool regex,
  required bool caseSensitive,
}) async {
  final search = TerminalTextSearch();
  try {
    return await search.find(
      buffer,
      query,
      regex: regex,
      caseSensitive: caseSensitive,
    );
  } finally {
    search.dispose();
  }
}

/// Reuses an isolate during a search session. Only immutable text crosses the
/// isolate boundary; cell coordinates are resolved against still-live rows.
class TerminalTextSearch {
  TerminalTextSearch({this.timeout = const Duration(milliseconds: 650)});

  final Duration timeout;
  final _ports = <ReceivePort>{};
  Isolate? _worker;
  Future<SendPort>? _ready;
  int _generation = 0;
  bool _disposed = false;
  _SearchPattern? _pattern;
  (Buffer, int, int)? _revision;
  List<_Hit> _hits = const [];

  /// The UI can refresh a short literal search more frequently. Recheck the
  /// actual delta in find(), since more output can arrive before the timer.
  bool get hasSmallUpdate {
    final revision = _revision;
    if (revision == null || _hits.length == terminalSearchLimit) return false;
    final buffer = revision.$1;
    final start = buffer.unchangedRowsSince(revision);
    return start > 0 && _smallLiteral(_pattern, buffer.height - start);
  }

  Future<List<TerminalTextMatch>> find(
    Buffer buffer,
    String query, {
    required bool regex,
    required bool caseSensitive,
  }) async {
    if (_disposed || query.isEmpty) return const [];
    final generation = _generation;
    final pattern = (query: query, regex: regex, caseSensitive: caseSensitive);
    var start = pattern == _pattern ? buffer.unchangedRowsSince(_revision) : 0;
    final revision = buffer.markRows();
    final hits = <_Hit>[
      if (start > 0)
        for (final hit in _hits)
          if (hit.line.first.attached && hit.line.first.index < start) hit,
    ];
    final mayNeedOlder =
        start > 0 &&
        _hits.length == terminalSearchLimit &&
        hits.length < terminalSearchLimit;
    final small = _smallLiteral(pattern, buffer.height - start);
    // Avoid reading a large suffix twice if a capped result may need backfill.
    if (mayNeedOlder && !small) {
      hits.clear();
      start = 0;
    }
    final lines = <_LogicalLine>[];
    final text = <String>[];
    for (var row = start; row < buffer.height;) {
      var end = row + 1;
      while (end < buffer.height &&
          end - row < 256 &&
          buffer.lines[end].isWrapped) {
        end++;
      }
      final (line, value) = _LogicalLine.read(buffer, row, end);
      lines.add(line);
      text.add(value);
      row = end;
    }
    final request = (lines: text, pattern: pattern);
    // Keep user regular expressions and large snapshots interruptible.
    final local = small && text.every((value) => value.length <= 256);
    final delta = local ? _find(request) : null;
    if (start > 0 &&
        mayNeedOlder &&
        hits.length + (delta?.length ?? 0) < terminalSearchLimit) {
      // The earlier search stopped at the limit. Start over on the same
      // snapshot before yielding, so a concurrent frame cannot change it.
      _revision = null;
      return find(buffer, query, regex: regex, caseSensitive: caseSensitive);
    }
    final matches = await (delta == null
        ? _search(request, generation)
        : Future.value(delta));
    if (generation != _generation) return const [];
    _makeRoom(hits, matches.length);
    final unchanged = revision == buffer.textRevision;
    if (!unchanged && hits.isNotEmpty) {
      final valid = <_LogicalLine, bool>{};
      hits.removeWhere((hit) => !(valid[hit.line] ??= hit.line.current));
    }
    for (final match in matches) {
      final line = lines[match.row];
      final range = line.range(match.start, match.end);
      if (range != null) hits.add((line: line, match: range));
    }
    if (unchanged) {
      _pattern = pattern;
      _revision = revision;
      _hits = hits;
    }
    return [for (final hit in hits) hit.match];
  }

  void _makeRoom(List<_Hit> hits, int added) {
    // The worker takes the first matches within the oldest included line.
    // When the limit splits a row, discard that row's last matches first.
    final excess = hits.length + added - terminalSearchLimit;
    if (excess <= 0) return;
    var first = excess - 1;
    var end = excess;
    final line = hits[first].line;
    while (first > 0 && hits[first - 1].line == line) {
      first--;
    }
    while (end < hits.length && hits[end].line == line) {
      end++;
    }
    hits.removeRange(end - (excess - first), end);
    hits.removeRange(0, first);
  }

  Future<List<_TextMatch>> _search(
    _SearchRequest request,
    int generation,
  ) async {
    final replies = _openPort();
    try {
      final sendPort = await (_ready ??= _start(generation)).timeout(timeout);
      if (generation != _generation) return const [];
      sendPort.send((request, replies.sendPort));
      final reply = await replies.first.timeout(timeout);
      if (generation != _generation) return const [];
      if (reply == null) throw const FormatException();
      return reply as List<_TextMatch>;
    } on Object catch (error) {
      if (generation != _generation) return const [];
      // A pathological RegExp cannot be interrupted cooperatively. Replace the
      // worker after a timeout so subsequent queries can still run.
      if (error is! FormatException) cancel();
      rethrow;
    } finally {
      _closePort(replies);
    }
  }

  ReceivePort _openPort() {
    final port = ReceivePort();
    _ports.add(port);
    return port;
  }

  void _closePort(ReceivePort port) {
    if (_ports.remove(port)) port.close();
  }

  Future<SendPort> _start(int generation) async {
    final ready = _openPort();
    try {
      final worker = await Isolate.spawn(_searchWorker, ready.sendPort);
      if (_generation != generation) {
        worker.kill(priority: Isolate.immediate);
        throw StateError('Terminal search cancelled');
      }
      _worker = worker;
      return (await ready.first) as SendPort;
    } finally {
      _closePort(ready);
    }
  }

  void cancel() {
    _generation++;
    _pattern = null;
    _revision = null;
    _hits = const [];
    _worker?.kill(priority: Isolate.immediate);
    _worker = null;
    _ready = null;
    final ports = _ports.toList();
    _ports.clear();
    for (final port in ports) {
      port.close();
    }
  }

  void dispose() {
    _disposed = true;
    cancel();
  }
}

List<_TextMatch> _find(_SearchRequest request) {
  final (:query, :regex, :caseSensitive) = request.pattern;
  final pattern = RegExp(
    regex ? query : RegExp.escape(query),
    caseSensitive: caseSensitive,
    unicode: true,
  );
  final matches = <_TextMatch>[];
  final rowMatches = <_TextMatch>[];
  // Keep the most recent matching rows if the result limit is reached.
  for (var row = request.lines.length - 1; row >= 0; row--) {
    for (final match in pattern.allMatches(request.lines[row])) {
      if (match.start == match.end) continue;
      rowMatches.add((row: row, start: match.start, end: match.end));
      if (rowMatches.length + matches.length >= terminalSearchLimit) break;
    }
    if (rowMatches.isEmpty) continue;
    matches.addAll(rowMatches.reversed);
    rowMatches.clear();
    if (matches.length >= terminalSearchLimit) break;
  }
  return matches.reversed.toList();
}

Future<void> _searchWorker(SendPort ready) async {
  final requests = ReceivePort();
  ready.send(requests.sendPort);
  await for (final Object? message in requests) {
    final (request, reply) = message as (_SearchRequest, SendPort);
    try {
      reply.send(_find(request));
    } on FormatException {
      reply.send(null);
    }
  }
}

final _linkPattern = RegExp(r'https?://[^\s<>"\x27]+', caseSensitive: false);

({Uri url, TerminalTextMatch range})? terminalLinkAt(
  Buffer buffer,
  CellOffset cell,
) {
  if (cell.y < 0 || cell.y >= buffer.height) return null;
  var start = cell.y;
  while (start > 0 && buffer.lines[start].isWrapped && cell.y - start < 64) {
    start--;
  }
  var end = cell.y + 1;
  while (end < buffer.height &&
      buffer.lines[end].isWrapped &&
      end - start < 128) {
    end++;
  }
  final (line, text) = _LogicalLine.read(buffer, start, end);
  for (final match in _linkPattern.allMatches(text)) {
    final value = match[0]!;
    var length = value.length;
    while ('.,;:!?'.contains(value[length - 1])) {
      length--;
    }
    for (final (open, close) in const [('(', ')'), ('[', ']'), ('{', '}')]) {
      if (value[length - 1] != close) continue;
      var extra =
          close.allMatches(value).length - open.allMatches(value).length;
      while (extra > 0 && value[length - 1] == close) {
        length--;
        extra--;
      }
    }
    final url = Uri.tryParse(value, 0, length);
    if (url == null || url.host.isEmpty || url.userInfo.isNotEmpty) continue;
    final range = line.range(match.start, match.start + length);
    if (range != null && range.contains(cell)) return (url: url, range: range);
  }
  return null;
}
