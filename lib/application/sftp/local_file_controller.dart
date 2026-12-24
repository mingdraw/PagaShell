import 'dart:async';

import 'package:get/get.dart';

import '../../domain/entities/file_entry.dart';
import '../../domain/entities/local_file_entry.dart';
import '../../domain/repositories/local_file_repository.dart';
import 'directory_listing.dart';

/// 每个文件传输标签独立的本地浏览状态。
class LocalFileController extends GetxController {
  LocalFileController({
    required this.files,
    this.onRecordDirectory,
    this.loadOnInit = true,
  });

  final LocalFileRepository files;
  final bool loadOnInit;
  final void Function(String path)? onRecordDirectory;
  final cwd = ''.obs;
  final roots = <String>[].obs;
  final _listing = DirectoryListing<LocalFileEntry>(const []).obs;
  List<LocalFileEntry> get entries => _listing.value.sorted;
  final loading = true.obs;
  final error = RxnString();
  final permissionDeniedPath = RxnString();
  final showHidden = false.obs;
  int _request = 0;
  int _rootsRequest = 0;
  bool _disposed = false;
  late final Future<void> initialNavigation;

  /// 系统选择窗口返回时，用于判断是否已有新的目录导航。
  int get navigationRevision => _request;

  List<LocalFileEntry> get visibleEntries =>
      showHidden.value ? entries : entries.where((e) => e.visible).toList();

  List<LocalFileEntry> get allEntries => _listing.value.all;
  List<LocalFileEntry> get browserEntries =>
      showHidden.value ? allEntries : _listing.value.visible;

  @override
  void onInit() {
    super.onInit();
    if (!loadOnInit) {
      loading.value = false;
      initialNavigation = Future.value();
      return;
    }
    initialNavigation = refreshDirectory();
    unawaited(initialNavigation);
  }

  String pathOf(String name) => files.pathOf(cwd.value, name);

  Future<void> refreshDirectory() {
    unawaited(_loadRoots());
    return navigate(cwd.value.isEmpty ? files.homeDirectory : cwd.value);
  }

  Future<void> _loadRoots() async {
    final provider = files;
    if (_disposed || provider is! LocalDriveProvider) return;
    final request = ++_rootsRequest;
    try {
      final paths = await (provider as LocalDriveProvider).listRoots();
      if (!_disposed && request == _rootsRequest) roots.assignAll(paths);
    } on Exception {
      // Drive discovery is optional and should not interrupt folder browsing.
    }
  }

  Future<void> up() => navigate(
    cwd.value.isEmpty ? files.homeDirectory : files.parentOf(cwd.value),
  );

  /// 将创建失败交给命名弹窗显示，保持当前目录列表可用。
  Future<void> createDirectory(String name) async {
    if (_disposed) return;
    final directory = cwd.value;
    if (directory.isEmpty) throw StateError('请先打开目标目录');
    final version = navigationRevision;
    await files.createDirectory(
      files.pathOf(directory, name),
      rejectExisting: true,
    );
    if (!_disposed && version == navigationRevision && directory == cwd.value) {
      await refreshDirectory();
    }
  }

  Future<String?> rename(FileEntry entry, String newName) =>
      _run(() => files.rename(entry.path, newName, isDir: entry.isDir));

  Future<String?> remove(FileEntry entry) =>
      _run(() => files.remove(entry.path, isDir: entry.isDir));

  /// 同一目录批量删除，完成后只刷新一次；失败项仍保留在列表中。
  Future<String?> removeMany(List<FileEntry> selected) async {
    if (_disposed || selected.isEmpty) return null;
    final directory = cwd.value;
    final revision = navigationRevision;
    bool current() =>
        !_disposed && revision == navigationRevision && cwd.value == directory;
    var failed = false;
    for (final entry in List.of(selected)) {
      if (!current()) return null;
      try {
        await files.remove(entry.path, isDir: entry.isDir);
      } on Object {
        failed = true;
      }
    }
    if (!current()) return null;
    await refreshDirectory();
    if (!_disposed &&
        navigationRevision == revision + 1 &&
        cwd.value == directory &&
        failed) {
      return '部分文件删除失败，请重试';
    }
    return null;
  }

  Future<String?> _run(Future<void> Function() action) async {
    if (_disposed) return null;
    final directory = cwd.value;
    final revision = navigationRevision;
    try {
      await action();
      if (!_disposed &&
          revision == navigationRevision &&
          directory == cwd.value) {
        await refreshDirectory();
      }
    } on Object catch (e) {
      if (!_disposed &&
          revision == navigationRevision &&
          directory == cwd.value) {
        return switch (e) {
          LocalFileTargetExists() => '目标位置已存在同名文件或目录',
          LocalDirectoryPermissionDenied() => '没有访问此文件夹的权限',
          ArgumentError() => '文件名包含当前系统不支持的字符',
          _ => '本地文件操作失败，请重试',
        };
      }
    }
    return null;
  }

  Future<void> navigate(String path, {bool recordRecent = false}) async {
    if (_disposed) return;
    final provider = files;
    if (provider is LocalDriveProvider) {
      path = (provider as LocalDriveProvider).normalizeDirectory(path);
    }
    final request = ++_request;
    loading.value = true;
    error.value = null;
    permissionDeniedPath.value = null;
    try {
      final listed = await files.listDirectory(path);
      if (_disposed || request != _request) return;
      cwd.value = path;
      _listing.value = DirectoryListing(listed);
      if (recordRecent) onRecordDirectory?.call(path);
    } on LocalDirectoryAccessDenied {
      if (!_disposed && request == _request) {
        permissionDeniedPath.value = path;
        error.value = '需要授权才能访问此文件夹';
      }
    } on LocalDirectoryPermissionDenied {
      if (!_disposed && request == _request) {
        error.value = '没有访问此文件夹的权限';
      }
    } on Object {
      if (!_disposed && request == _request) {
        error.value = '无法读取本地目录，请重试';
      }
    } finally {
      if (!_disposed && request == _request) loading.value = false;
    }
  }

  @override
  void onClose() {
    _disposed = true;
    _request++;
    super.onClose();
  }
}
