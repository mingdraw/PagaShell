import 'terminal_frame.dart';

abstract interface class LocalTerminalEngine {
  Future<LocalTerminalProcess> open({required int cols, required int rows});

  Future<LocalTerminalProcess> openTelnet({
    required String host,
    required int port,
    required int cols,
    required int rows,
  });
}

/// A user's local PTY offers no SSH, file transfer, credentials or Agent APIs.
abstract interface class LocalTerminalProcess implements TerminalScreenSource {
  void write(String data);
  void resizeTerminal(int cols, int rows);
  Future<void> close();
}
