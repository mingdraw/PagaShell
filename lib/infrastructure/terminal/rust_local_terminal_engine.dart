import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import '../../domain/terminal/local_terminal.dart';
import '../../domain/terminal/terminal_frame.dart';
import '../../domain/terminal/terminal_history.dart';
import '../../src/rust/api/local_terminal.dart' as native;
import 'local_terminal_history.dart';
import 'rust_terminal_frame.dart';
import 'rust_terminal_recording.dart';

class RustLocalTerminalEngine implements LocalTerminalEngine {
  const RustLocalTerminalEngine();

  /// Takes ownership of an embedded Mosh terminal after SSH bootstrap.
  static LocalTerminalProcess attachMosh(int id) => _RustMoshTerminal(id);

  @override
  Future<LocalTerminalProcess> openTelnet({
    required String host,
    required int port,
    required int cols,
    required int rows,
  }) async => _RustTerminalProcess(
    await native.telnetOpen(host: host, port: port, cols: cols, rows: rows),
  );

  @override
  Future<LocalTerminalProcess> open({
    required int cols,
    required int rows,
  }) async => _RustLocalTerminal(
    await native.localTerminalOpen(cols: cols, rows: rows),
  );
}

class _RustMoshTerminal extends _RustTerminalProcess
    implements MoshReachability {
  _RustMoshTerminal(super.id);

  @override
  Stream<bool> get interruptions => native.moshInterruptions(terminalId: _id);
}

class _RustLocalTerminal extends _RustTerminalProcess
    implements TerminalHistorySource {
  _RustLocalTerminal(super.id);

  @override
  Future<TerminalHistorySnapshot> readTerminalHistory() =>
      readLocalTerminalHistory();
}

class _RustTerminalProcess
    with RustTerminalRecorder
    implements LocalTerminalProcess {
  _RustTerminalProcess(this._id);

  static const _chunkSize = 65536;
  final int _id;
  @override
  int get recordingId => _id;
  @override
  bool get recordsSsh => false;
  final _input = BytesBuilder(copy: false);
  bool _writing = false;
  bool _resizing = false;
  (int, int)? _size;
  Future<void>? _closing;

  @override
  Stream<TerminalFrame> startTerminalShell({
    required int cols,
    required int rows,
    int scrollback = 10000,
  }) => native
      .localTerminalFrames(terminalId: _id, scrollback: scrollback)
      .map(decodeTerminalFrame);

  @override
  Future<void> acknowledgeTerminalFrame(int frameId) async {
    if (_closing == null) {
      await native.localTerminalAck(terminalId: _id, frameId: frameId);
    }
  }

  @override
  void write(String data) {
    if (_closing != null || data.isEmpty) return;
    _input.add(utf8.encode(data));
    if (!_writing) unawaited(_drainInput());
  }

  Future<void> _drainInput() async {
    _writing = true;
    try {
      while (_closing == null && _input.isNotEmpty) {
        final bytes = _input.takeBytes();
        for (
          var start = 0;
          start < bytes.length && _closing == null;
          start += _chunkSize
        ) {
          final end = (start + _chunkSize).clamp(0, bytes.length);
          await native.localTerminalWrite(
            terminalId: _id,
            data: Uint8List.sublistView(bytes, start, end),
          );
        }
      }
    } on Object {
      // A process can exit while input is in flight. Its frame stream owns
      // the exit notification.
      _input.clear();
    } finally {
      _writing = false;
    }
  }

  @override
  void resizeTerminal(int cols, int rows) {
    if (_closing != null) return;
    _size = (cols, rows);
    if (!_resizing) unawaited(_drainSize());
  }

  Future<void> _drainSize() async {
    _resizing = true;
    try {
      while (_closing == null && _size != null) {
        final (cols, rows) = _size!;
        _size = null;
        await native.localTerminalResize(
          terminalId: _id,
          cols: cols,
          rows: rows,
        );
      }
    } on Object {
      _size = null;
    } finally {
      _resizing = false;
    }
  }

  @override
  Future<void> close() => _closing ??= () {
    _input.clear();
    _size = null;
    return native.localTerminalClose(terminalId: _id);
  }();
}
