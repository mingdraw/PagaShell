import 'terminal_frame.dart';

abstract interface class TerminalRecorder {
  Future<void> startRecording(String path, int columns, int rows);
  Future<void> stopRecording();
}

abstract interface class TerminalPlayback {
  double get duration;
  Future<TerminalFrame?> render(double seconds, {required bool restart});
  void dispose();
}

abstract interface class TerminalPlaybackEngine {
  Future<TerminalPlayback> openRecording(String path);
}

typedef RecordingEntry = ({String path, DateTime added, bool external});

abstract interface class RecordingRepository {
  Future<String?> readRecordingDirectory();
  Future<void> saveRecordingDirectory(String? directory);
  Future<List<RecordingEntry>> readRecordings();
  Future<void> saveRecordings(List<RecordingEntry> entries);
}
