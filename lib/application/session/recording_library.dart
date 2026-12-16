import 'dart:io';

import 'package:get/get.dart';
import 'package:path/path.dart' as p;

import '../../domain/terminal/terminal_recording.dart';

/// Shared by all panes. Changing directories only affects new recordings.
class RecordingLibrary extends GetxController {
  RecordingLibrary(this._repository, this._engine, this._defaultDirectory);

  final RecordingRepository _repository;
  final TerminalPlaybackEngine _engine;
  final Future<String> Function() _defaultDirectory;
  final entries = <RecordingEntry>[].obs;
  final directory = ''.obs;
  final _active = <String>{}.obs;
  final cacheError = false.obs;
  Future<void>? _loading;
  Future<void> _writes = Future.value();

  Future<void> load() => _loading ??= _load();

  Future<void> _load() async {
    try {
      final folder = await _repository.readRecordingDirectory();
      directory.value = folder ?? await _defaultDirectory();
      entries.assignAll(await _repository.readRecordings());
    } on Object {
      _loading = null;
      rethrow;
    }
  }

  Future<void> setDirectory(String? folder) async {
    await load();
    final next = folder ?? await _defaultDirectory();
    if (!p.isAbsolute(next)) throw const FormatException();
    await _repository.saveRecordingDirectory(folder);
    directory.value = next;
  }

  Future<String> newPath() async {
    await load();
    final folder = await Directory(directory.value).create(recursive: true);
    final stamp = DateTime.now().toIso8601String().replaceAll(':', '-');
    return p.join(folder.path, 'PagaShell-$stamp.cast');
  }

  bool isActive(String path) => _active.contains(p.normalize(path));

  Future<void> started(String path) async {
    path = p.normalize(path);
    _active.add(path);
    await _remember(path, external: false);
  }

  void stopped(String path) => _active.remove(p.normalize(path));

  Future<bool> exists(String path) async =>
      (await FileStat.stat(path)).type == FileSystemEntityType.file;

  /// A moved recording may still have a useful parent directory.
  Future<Uri?> containingFolder(String path) async {
    final folder = File(path).absolute.parent;
    final stat = await FileStat.stat(folder.path);
    return stat.type == FileSystemEntityType.directory ? folder.uri : null;
  }

  Future<TerminalPlayback> open(String path) async {
    path = p.normalize(path);
    if (isActive(path)) throw StateError('正在录制');
    if (!await exists(path)) throw PathNotFoundException(path, const OSError());
    final player = await _engine.openRecording(path);
    await _remember(path, external: true);
    return player;
  }

  Future<void> _remember(String path, {required bool external}) async {
    try {
      await _update(() async {
        // Reopening an existing file through the picker preserves its origin.
        if (external && entries.any((e) => p.equals(e.path, path))) return;
        await _save([
          (path: path, added: DateTime.now(), external: external),
          ...entries.where((entry) => !p.equals(entry.path, path)),
        ]);
      });
    } on Object {
      // A failed index write must not orphan a running recorder or player.
      cacheError.value = true;
    }
  }

  Future<void> remove(
    RecordingEntry entry, {
    bool deleteFile = false,
  }) => _update(() async {
    if (!entries.contains(entry) || isActive(entry.path)) return;
    if (deleteFile) {
      if (entry.external) throw StateError('外部录制');
      try {
        await File(entry.path).delete();
      } on PathNotFoundException {
        // The file may have been moved since the confirmation dialog opened.
      }
    }
    await _save(entries.where((e) => e != entry).toList());
  });

  // Serialize read-modify-write operations across concurrently recording panes.
  Future<void> _update(Future<void> Function() change) {
    final result = _writes.then((_) async {
      await load();
      await change();
    });
    _writes = result.catchError((Object _) {});
    return result;
  }

  Future<void> _save(List<RecordingEntry> next) async {
    await _repository.saveRecordings(next);
    entries.assignAll(next);
    cacheError.value = false;
  }
}
