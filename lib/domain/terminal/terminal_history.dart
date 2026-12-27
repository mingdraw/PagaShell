/// A single command entry parsed from a shell's saved history.
class const TerminalHistoryEntry({
  required final String command,
  final DateTime? executedAt,
  final int count = 1,
}) {
  bool get isMultiline => command.contains('\n');

  int get lineCount => isMultiline ? '\n'.allMatches(command).length + 1 : 1;

  @override
  bool operator ==(Object other) =>
      other is TerminalHistoryEntry &&
      other.command == command &&
      other.executedAt == executedAt &&
      other.count == count;

  @override
  int get hashCode => Object.hash(command, executedAt, count);
}

/// Snapshot of saved shell history along with detected shell metadata.
class const TerminalHistorySnapshot({
  required final List<TerminalHistoryEntry> entries,
  final String? shell,
  final bool supported = true,
}) {
  static const empty = TerminalHistorySnapshot(entries: []);

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    if (other is! TerminalHistorySnapshot ||
        other.shell != shell ||
        other.supported != supported ||
        other.entries.length != entries.length) {
      return false;
    }
    for (var i = 0; i < entries.length; i++) {
      if (entries[i] != other.entries[i]) return false;
    }
    return true;
  }

  @override
  int get hashCode => Object.hash(shell, supported, Object.hashAll(entries));
}

/// Optional access to saved shell history, separate from interactive PTY input.
abstract interface class TerminalHistorySource {
  /// Returns recent command history snapshot. Does not modify the shell history.
  Future<TerminalHistorySnapshot> readTerminalHistory();
}
