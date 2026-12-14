import 'package:flutter_test/flutter_test.dart';
import 'package:pagashell/domain/terminal/local_terminal.dart';
import 'package:pagashell/domain/terminal/terminal_recording.dart';

/// Mount the terminal toolbar and playback tab without native dependencies.
class FakeTerminalTools extends Fake
    implements
        LocalTerminalEngine,
        TerminalPlaybackEngine,
        RecordingRepository {
  @override
  Future<String?> readRecordingDirectory() async => null;
  @override
  Future<List<RecordingEntry>> readRecordings() async => [];
}
