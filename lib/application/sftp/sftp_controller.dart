import 'dart:async';
import 'dart:collection';

import 'package:get/get.dart';

import '../../domain/ssh/ssh_engine.dart';

/// 每个文件传输标签独立的远程浏览状态；连接归会话所有。
class SftpController extends GetxController {
  SftpController({
    required this.engine,
    this.reconnect,
    this._terminalDirectory,
  });

  SshEngineSession engine;
  final Future<SshEngineSession> Function()? reconnect;
  final cwd = ''.obs;
  final recentDirectories = <String>[].obs;
  final _entries = Rx<List<SftpDirEntry>>(const []);
  List<SftpDirEntry> get entries => _entries.value;
  final loading = true.obs;
  final error = RxnString();
  final needsReconnect = false.obs;
  final reconnecting = false.obs;
  int _request = 0;
  bool _disposed = false;
  Future<String?>? _terminalDirectory;

  /// 确认或批量操作期间检查是否发生过目录导航或连接更替。
  int get navigationRevision => _request;

  @override
  void onInit() {
    super.onInit();
    unawaited(_loadCurrentDirectory());
  }

  Future<void> initialize() async {
    final request = ++_request;
    loading.value = true;
    String home;
    try {
      home = await engine.canonicalize('.');
    } on Object catch (e) {
      if (_disposed || request != _request) return;
      if (e is SshEngineException && e.isConnectionClosed) {
        _recordError(e, '无法读取远程目录，请重试');
        loading.value = false;
        return;
      }
      home = '/';
    }
    if (_disposed || request != _request) return;
    await _load(home);
  }

  String pathOf(String name) => join(cwd.value, name);

  static String join(String directory, String name) =>
      directory == '/' ? '/$name' : '$directory/$name';

  Future<void> followTerminalDirectory(Future<String?> directory) async {
    if (_disposed) return;
    _terminalDirectory = directory;
    if (!needsReconnect.value && !reconnecting.value) {
      await _loadCurrentDirectory(keepCurrent: true);
    }
  }

  Future<void> _loadCurrentDirectory({bool keepCurrent = false}) async {
    final directory = _terminalDirectory;
    if (directory != null) {
      final request = ++_request;
      loading.value = true;
      final path = await directory;
      if (_disposed ||
          request != _request ||
          !identical(directory, _terminalDirectory)) {
        return;
      }
      if (path != null) {
        final navigation = _load(path);
        final revision = _request;
        await navigation;
        // 如果连接刚中断，下一次重连仍尝试本次请求的目录。
        if (revision == _request &&
            !needsReconnect.value &&
            identical(directory, _terminalDirectory)) {
          _terminalDirectory = null;
        }
        return;
      }
      _terminalDirectory = null;
      if (keepCurrent && cwd.value.isNotEmpty) {
        loading.value = false;
        return;
      }
    }
    await (cwd.value.isEmpty ? initialize() : _load(cwd.value));
  }

  /// 只有用户主动刷新才尝试重连；传输完成后的后台刷新不发起连接。
  Future<void> refreshDirectory({bool reconnectIfNeeded = true}) async {
    if (_disposed ||
        reconnecting.value ||
        (!reconnectIfNeeded && _terminalDirectory != null && loading.value)) {
      return;
    }
    if (!needsReconnect.value) {
      await _loadCurrentDirectory();
    }
    if (!_disposed && needsReconnect.value && reconnectIfNeeded) {
      await _reconnect();
    }
  }

  void replaceEngine(SshEngineSession replacement) {
    if (_disposed || identical(engine, replacement)) return;
    _request++;
    engine = replacement;
    needsReconnect.value = false;
    error.value = null;
    loading.value = false;
  }

  /// 传输可能先于目录请求检测到连接中断。
  void markConnectionClosed() {
    if (_disposed || needsReconnect.value || reconnecting.value) return;
    _request++;
    needsReconnect.value = true;
    error.value = SshEngineException.connectionClosedMessage;
    loading.value = false;
  }

  Future<void> _reconnect() async {
    final connect = reconnect;
    if (connect == null || reconnecting.value) return;
    reconnecting.value = true;
    loading.value = true;
    error.value = null;
    _request++;
    try {
      final replacement = await connect();
      if (_disposed) return;
      replaceEngine(replacement);
    } on Object catch (e) {
      if (_disposed) return;
      needsReconnect.value = true;
      _recordError(e, '重新连接失败，请刷新重试');
      loading.value = false;
    } finally {
      if (!_disposed) reconnecting.value = false;
    }
    if (!_disposed && !needsReconnect.value) await _loadCurrentDirectory();
  }

  Future<void> enter(String name) => navigate(pathOf(name));

  Future<void> navigate(String path, {bool recordRecent = false}) async {
    if (needsReconnect.value || reconnecting.value) return;
    _terminalDirectory = null;
    await _load(path, recordRecent: recordRecent);
  }

  Future<void> up() async {
    final path = cwd.value;
    if (path.isEmpty || path == '/') return;
    final cut = path.lastIndexOf('/');
    await navigate(cut <= 0 ? '/' : path.substring(0, cut));
  }

  /// 手动打开路径或成功上传后记录；一般浏览不改变最近目录。
  void recordRecentDirectory(String path) {
    if (_disposed || path.isEmpty || recentDirectories.firstOrNull == path) {
      return;
    }
    recentDirectories.assignAll([
      path,
      ...recentDirectories.where((item) => item != path).take(9),
    ]);
  }

  Future<void> _load(String path, {bool recordRecent = false}) async {
    if (_disposed) return;
    final request = ++_request;
    loading.value = true;
    error.value = null;
    try {
      final listed = await engine.listDir(path);
      if (_disposed || request != _request) return;
      final result =
          [
            for (final entry in listed)
              if (entry.name != '.' && entry.name != '..') entry,
          ]..sort((a, b) {
            if (a.isDir != b.isDir) return a.isDir ? -1 : 1;
            return a.name.compareTo(b.name);
          });
      cwd.value = path;
      _entries.value = UnmodifiableListView(result);
      if (recordRecent) recordRecentDirectory(path);
    } on Object catch (e) {
      if (_disposed || request != _request) return;
      _recordError(e, '无法读取远程目录，请重试');
    } finally {
      if (!_disposed && request == _request) loading.value = false;
    }
  }

  Future<String?> createDir(String name) =>
      _run(() => engine.createDir(pathOf(name)));

  Future<String?> rename(String oldName, String newName) =>
      _run(() => engine.rename(pathOf(oldName), pathOf(newName)));

  Future<String?> changeMode(String absolutePath, int mode) {
    final current = engine;
    if (current is! SftpPermissionsSource || mode < 0 || mode > 0xfff) {
      return Future.value('远程文件权限值无效');
    }
    return _run(
      () => (current as SftpPermissionsSource).changeMode(absolutePath, mode),
    );
  }

  Future<String?> remove(SftpDirEntry entry) =>
      _run(() => engine.remove(pathOf(entry.name), isDir: entry.isDir));

  /// 同一连接、同一目录中的批量删除；连接失效时停止后续请求。
  Future<String?> removeMany(List<SftpDirEntry> selected) async {
    if (_disposed ||
        needsReconnect.value ||
        reconnecting.value ||
        selected.isEmpty) {
      return null;
    }
    final directory = cwd.value;
    final revision = _request;
    final activeEngine = engine;
    bool current() =>
        !_disposed &&
        revision == _request &&
        cwd.value == directory &&
        identical(activeEngine, engine) &&
        !needsReconnect.value &&
        !reconnecting.value;
    final removed = <String>{};
    var failed = false;
    for (final entry in List<SftpDirEntry>.of(selected)) {
      if (!current()) return null;
      try {
        if (entry.name.isEmpty ||
            entry.name == '.' ||
            entry.name == '..' ||
            entry.name.contains('/')) {
          throw const SshEngineException('文件传输路径无效');
        }
        await activeEngine.remove(
          join(directory, entry.name),
          isDir: entry.isDir,
        );
        removed.add(entry.name);
      } on Object catch (e) {
        if (!current()) return null;
        if (e is SshEngineException && e.isConnectionClosed) {
          // 无法刷新失效连接，先从当前列表移除已确认成功的条目。
          _entries.value = UnmodifiableListView([
            for (final entry in entries)
              if (!removed.contains(entry.name)) entry,
          ]);
          _recordError(e, '远程文件操作失败，请重试');
          return null;
        }
        failed = true;
      }
    }
    if (!current()) return null;
    await refreshDirectory(reconnectIfNeeded: false);
    if (!_disposed &&
        revision + 1 == _request &&
        cwd.value == directory &&
        identical(activeEngine, engine) &&
        failed) {
      return '部分文件删除失败，请重试';
    }
    return null;
  }

  Future<String?> _run(Future<void> Function() action) async {
    if (_disposed || needsReconnect.value || reconnecting.value) return null;
    final activeEngine = engine;
    final revision = _request;
    try {
      await action();
      if (!_disposed &&
          revision == _request &&
          identical(activeEngine, engine)) {
        await refreshDirectory(reconnectIfNeeded: false);
      }
    } on Object catch (e) {
      if (!_disposed && identical(activeEngine, engine)) {
        if (e is SshEngineException && e.isConnectionClosed) {
          _recordError(e, '远程文件操作失败，请重试');
        } else if (revision == _request) {
          return e is SshEngineException ? e.message : '远程文件操作失败，请重试';
        }
      }
    }
    return null;
  }

  void _recordError(Object failure, String fallback) {
    if (failure is SshEngineException) {
      if (failure.isConnectionClosed) {
        needsReconnect.value = true;
        error.value = SshEngineException.connectionClosedMessage;
      } else {
        error.value = failure.message;
      }
    } else {
      error.value = fallback;
    }
  }

  @override
  void onClose() {
    _disposed = true;
    _request++;
    super.onClose();
  }
}
