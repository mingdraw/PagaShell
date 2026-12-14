import '../../domain/terminal/terminal_frame.dart';
import '../../domain/terminal/terminal_recording.dart';
import '../../src/rust/api/cast.dart' as native;
import 'rust_terminal_frame.dart';

mixin RustTerminalRecorder implements TerminalRecorder {
  int get recordingId;
  bool get recordsSsh;

  @override
  Future<void> startRecording(String path, int columns, int rows) =>
      native.startCast(
        id: recordingId,
        ssh: recordsSsh,
        path: path,
        cols: columns,
        rows: rows,
      );

  @override
  Future<void> stopRecording() =>
      native.stopCast(id: recordingId, ssh: recordsSsh);
}

class RustTerminalPlaybackEngine implements TerminalPlaybackEngine {
  const RustTerminalPlaybackEngine();
  @override
  Future<TerminalPlayback> openRecording(String path) async {
    final player = await native.CastPlayer.open(path: path);
    try {
      return _Playback(player, await player.durationSeconds());
    } on Object {
      player.dispose();
      rethrow;
    }
  }
}

class _Playback implements TerminalPlayback {
  _Playback(this._player, this.duration);
  final native.CastPlayer _player;
  @override
  final double duration;

  @override
  Future<TerminalFrame?> render(double seconds, {required bool restart}) async {
    final frame = await _player.render(seconds: seconds, restart: restart);
    return frame == null ? null : decodeTerminalFrame(frame);
  }

  @override
  void dispose() => _player.dispose();
}
