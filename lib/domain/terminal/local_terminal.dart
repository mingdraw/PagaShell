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

/// Standalone screen and input, without SSH channels or file transfer.
abstract interface class LocalTerminalProcess implements TerminalScreenSource {
  void write(String data);
  void resizeTerminal(int cols, int rows);
  Future<void> close();
}

/// A temporary UDP interruption does not end the Mosh session.
abstract interface class MoshReachability {
  Stream<bool> get interruptions;
}
