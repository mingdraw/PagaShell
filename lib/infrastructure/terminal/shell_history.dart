import 'dart:convert';
import 'dart:typed_data';

import '../../domain/terminal/terminal_history.dart';

enum ShellHistoryFormat { bash, zsh, fish, ash, powerShell }

const shellHistoryMaxBytes = 256 * 1024;
const _maxCommands = 1000;
const _minValidEpochSeconds = 946684800; // 2000-01-01T00:00:00Z
const _maxValidEpochSeconds = 4102444800; // 2100-01-01T00:00:00Z

final _unsafeInput = RegExp(r'[\x00-\x08\x0b-\x1f\x7f-\x9f\ufffd]');
final _bashTimestamp = RegExp(r'^#([0-9]+)$');
final _zshPrefix = RegExp(r'^: ([0-9]+):[0-9]+;');
final _zshTrailingEscape = RegExp(r'\\ +$');
final _fishEscape = RegExp(r'\\[\\n]');
final _fishWhen = RegExp(r'^\s+when:\s*([0-9]+)\s*$');

typedef _ParsedEntry = ({String command, DateTime? executedAt});

/// The reader takes at most [shellHistoryMaxBytes] plus one byte, so we can
/// recognize when the window begins in the middle of a history record.
List<String> parseShellHistory(Uint8List bytes, ShellHistoryFormat format) =>
    parseShellHistoryEntries(
      bytes,
      format,
    ).map((entry) => entry.command).toList(growable: false);

/// Parses saved shell history into deduplicated entries sorted newest-first,
/// preserving frequency counts and timestamps when available.
List<TerminalHistoryEntry> parseShellHistoryEntries(
  Uint8List bytes,
  ShellHistoryFormat format,
) {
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
    ShellHistoryFormat.bash || ShellHistoryFormat.ash => _bashEntries(
      lines,
      clipped: clipped,
      incomplete: lineStart < bytes.length,
    ),
    ShellHistoryFormat.zsh => _continuedEntries(
      lines,
      r'\',
      clipped: clipped,
    ).map(_parseZshEntry),
    ShellHistoryFormat.fish => _fishEntries(lines),
    ShellHistoryFormat.powerShell => _continuedEntries(
      lines,
      '`',
      clipped: clipped,
    ).map((command) => (command: command, executedAt: null)),
  };

  final aggregated =
      <String, ({int count, int latestOrder, DateTime? latestTime})>{};
  var order = 0;
  for (final item in entries) {
    final command = item.command;
    if (command.trim().isEmpty || _unsafeInput.hasMatch(command)) continue;
    final current = aggregated[command];
    aggregated[command] = (
      count: (current?.count ?? 0) + 1,
      latestOrder: order++,
      latestTime: item.executedAt ?? current?.latestTime,
    );
  }
  if (aggregated.isEmpty) return const [];
  final sorted = aggregated.entries.toList()
    ..sort((a, b) => b.value.latestOrder.compareTo(a.value.latestOrder));
  return List.unmodifiable([
    for (final entry in sorted.take(_maxCommands))
      TerminalHistoryEntry(
        command: entry.key,
        executedAt: entry.value.latestTime,
        count: entry.value.count,
      ),
  ]);
}

DateTime? _parseEpochSeconds(String raw) {
  final seconds = int.tryParse(raw);
  if (seconds == null ||
      seconds < _minValidEpochSeconds ||
      seconds > _maxValidEpochSeconds) {
    return null;
  }
  return DateTime.fromMillisecondsSinceEpoch(seconds * 1000, isUtc: true);
}

Iterable<_ParsedEntry> _bashEntries(
  List<String> lines, {
  required bool clipped,
  required bool incomplete,
}) sync* {
  final first = lines.indexWhere(_bashTimestamp.hasMatch);
  if (first < 0) {
    for (final line in lines) {
      yield (command: line, executedAt: null);
    }
    return;
  }
  if (!clipped) {
    for (final line in lines.take(first)) {
      yield (command: line, executedAt: null);
    }
  }
  var timestamp = _parseEpochSeconds(
    _bashTimestamp.firstMatch(lines[first])![1]!,
  );
  final entry = <String>[];
  for (final line in lines.skip(first + 1)) {
    final match = _bashTimestamp.firstMatch(line);
    if (match != null) {
      if (entry.isNotEmpty) {
        yield (command: entry.join('\n'), executedAt: timestamp);
      }
      entry.clear();
      timestamp = _parseEpochSeconds(match[1]!);
    } else {
      entry.add(line);
    }
  }
  if (!incomplete && entry.isNotEmpty) {
    yield (command: entry.join('\n'), executedAt: timestamp);
  }
}

Iterable<_ParsedEntry> _fishEntries(List<String> lines) sync* {
  String? currentCommand;
  DateTime? currentTime;
  for (final line in lines) {
    if (line.startsWith('- cmd: ')) {
      if (currentCommand != null) {
        yield (command: currentCommand, executedAt: currentTime);
      }
      currentCommand = line
          .substring(7)
          .replaceAllMapped(
            _fishEscape,
            (match) => match[0] == r'\n' ? '\n' : r'\',
          );
      currentTime = null;
      continue;
    }
    if (currentCommand != null && currentTime == null) {
      final whenMatch = _fishWhen.firstMatch(line);
      if (whenMatch != null) {
        currentTime = _parseEpochSeconds(whenMatch[1]!);
      }
    }
  }
  if (currentCommand != null) {
    yield (command: currentCommand, executedAt: currentTime);
  }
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

_ParsedEntry _parseZshEntry(String entry) {
  final prefix = _zshPrefix.firstMatch(entry);
  final executedAt = prefix == null ? null : _parseEpochSeconds(prefix[1]!);
  final text = prefix != null
      ? entry.substring(prefix.end)
      : entry.startsWith(r'\:')
      ? entry.substring(1)
      : entry;
  // Zsh pads a trailing backslash with a space so it is not read as a newline.
  final command = _zshTrailingEscape.hasMatch(text)
      ? text.substring(0, text.length - 1)
      : text;
  return (command: command, executedAt: executedAt);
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
