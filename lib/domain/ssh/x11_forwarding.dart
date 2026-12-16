import '../terminal/terminal_frame.dart';

/// Only an explicitly opened SSH terminal may request a local display.
enum X11Status {
  requesting,
  ready,
  noDisplay,
  invalidDisplay,
  noAuthority,
  localUnavailable,
  authRejected,
  serverRejected,
  timeout,
  unavailable,
  interrupted;

  bool get isForwarding => this == ready || this == interrupted;
  bool get isActive => isForwarding || this == requesting;
}

abstract interface class X11DisplayProbe {
  Future<X11Status> probeX11();
}

abstract interface class X11TerminalSource {
  Stream<TerminalFrame> startX11Terminal({
    required int cols,
    required int rows,
    required void Function(X11Status status) onStatus,
    int scrollback = 10000,
  });

  /// Close pending and active X11 channels without closing the PTY.
  Future<void> stopX11();
}
