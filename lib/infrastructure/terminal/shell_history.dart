import 'dart:convert';
import 'dart:typed_data';

enum ShellHistoryFormat { bash, zsh, fish, powerShell }

const shellHistoryMaxBytes = 256 * 1024;
const _maxCommands = 1000;
final _unsafeInput = RegExp(r'[\x00-\x08\x0b-\x1f\x7f-\x9f\ufffd]');
final _bashTimestamp = RegExp(r'^#[0-9]+$');
final _zshPrefix = RegExp(r'^: [0-9]+:[0-9]+;');
final _zshTrailingEscape = RegExp(r'\\ +$');
final _fishEscape = RegExp(r'\\[\\n]');

/// The reader takes at most [shellHistoryMaxBytes] plus one byte, so we can
/// recognize when the window begins in the middle of a history record.
List<String> parseShellHistory(Uint8List bytes, ShellHistoryFormat format) {
  final clipped = bytes.length > shellHistoryMaxBytes;
  final start = clipped
      ? bytes.indexOf(0x0a, bytes.length - shellHistoryMaxBytes - 1) + 1
      : 0;
  if (clipped && start == 0) return const [];
  final lines = <String>[];
  var lineStart = start;
  for (var i = start; i < bytes.length; i++) {
    if (bytes[i] != 0x0a) continue;
    final end =
        format == ShellHistoryFormat.powerShell &&
            i > lineStart &&
            bytes[i - 1] == 0x0d
        ? i - 1
        : i;
    final line = Uint8List.sublistView(bytes, lineStart, end);
    lines.add(
      format == ShellHistoryFormat.zsh
          ? _decodeZshLine(line)
          : utf8.decode(line, allowMalformed: true),
    );
    lineStart = i + 1;
  }
  // Ignore a last line the shell has not finished writing yet.
  final entries = switch (format) {
    ShellHistoryFormat.bash => _bashEntries(
      lines,
      clipped: clipped,
      incomplete: lineStart < bytes.length,
    ),
    ShellHistoryFormat.zsh => _continuedEntries(
      lines,
      r'\',
      clipped: clipped,
    ).map(_stripZshMetadata),
    ShellHistoryFormat.fish =>
      lines
          .where((line) => line.startsWith('- cmd: '))
          .map(
            (line) => line
                .substring(7)
                .replaceAllMapped(
                  _fishEscape,
                  (match) => match[0] == r'\n' ? '\n' : r'\',
                ),
          ),
    ShellHistoryFormat.powerShell => _continuedEntries(
      lines,
      '`',
      clipped: clipped,
    ),
  };
  final seen = <String>{};
  return entries
      .toList()
      .reversed
      .where(
        (entry) =>
            entry.trim().isNotEmpty &&
            !_unsafeInput.hasMatch(entry) &&
            seen.add(entry),
      )
      .take(_maxCommands)
      .toList(growable: false);
}

Iterable<String> _bashEntries(
  List<String> lines, {
  required bool clipped,
  required bool incomplete,
}) sync* {
  final first = lines.indexWhere(_bashTimestamp.hasMatch);
  if (first < 0) {
    yield* lines;
    return;
  }
  if (!clipped) yield* lines.take(first);
  final entry = <String>[];
  for (final line in lines.skip(first + 1)) {
    if (_bashTimestamp.hasMatch(line)) {
      if (entry.isNotEmpty) yield entry.join('\n');
      entry.clear();
    } else {
      entry.add(line);
    }
  }
  if (!incomplete && entry.isNotEmpty) yield entry.join('\n');
}

Iterable<String> _continuedEntries(
  List<String> lines,
  String continuation, {
  required bool clipped,
}) sync* {
  final entry = StringBuffer();
  // The first complete physical line can still belong to a clipped command.
  var skipEntry = clipped;
  for (final line in lines) {
    if (line.endsWith(continuation)) {
      if (!skipEntry) entry.writeln(line.substring(0, line.length - 1));
      continue;
    }
    if (!skipEntry) {
      entry.write(line);
      yield entry.toString();
      entry.clear();
    }
    skipEntry = false;
  }
}

String _stripZshMetadata(String entry) {
  final prefix = _zshPrefix.firstMatch(entry);
  final text = prefix != null
      ? entry.substring(prefix.end)
      : entry.startsWith(r'\:')
      ? entry.substring(1)
      : entry;
  // Zsh pads a trailing backslash with a space so it is not read as a newline.
  return _zshTrailingEscape.hasMatch(text)
      ? text.substring(0, text.length - 1)
      : text;
}

String _decodeZshLine(Uint8List bytes) {
  try {
    return utf8.decode(bytes);
  } on FormatException {
    // Zsh 5.9 writes some bytes as Meta (0x83) followed by byte ^ 0x20.
    final decoded = <int>[];
    for (var i = 0; i < bytes.length; i++) {
      decoded.add(
        bytes[i] == 0x83 && i + 1 < bytes.length ? bytes[++i] ^ 0x20 : bytes[i],
      );
    }
    return utf8.decode(decoded, allowMalformed: true);
  }
}
