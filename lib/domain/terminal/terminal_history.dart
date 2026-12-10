/// Optional access to saved shell history, separate from interactive PTY input.
abstract interface class TerminalHistorySource {
  /// Returns recent commands, newest first. Does not modify the shell history.
  Future<List<String>> readTerminalHistory();
}
