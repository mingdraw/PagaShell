import '../entities/local_file_entry.dart';

/// 本地文件浏览与平台路径规则，隔离 UI/控制器中的文件系统访问。
abstract interface class LocalFileRepository {
  String get homeDirectory;
  String parentOf(String path);
  String pathOf(String directory, String name);
  Future<LocalFileEntry> entryAt(String path);
  Future<List<LocalFileEntry>> listDirectory(String path);

  /// 默认允许复用已有目录；交互式新建使用 [rejectExisting] 提示重名。
  Future<void> createDirectory(String path, {bool rejectExisting = false});
  Future<void> rename(String path, String newName, {required bool isDir});
  Future<void> remove(String path, {required bool isDir});
}

class LocalFileTargetExists implements Exception {
  const LocalFileTargetExists();
}

abstract interface class LocalFileMover {
  Future<void> moveTo(String path, String targetPath, {required bool isDir});
}

abstract interface class LocalDriveProvider {
  String normalizeDirectory(String path);
  Future<List<String>> listRoots();
}

/// macOS 目录访问被拒绝，可通过系统文件夹选择窗口请求授权。
class LocalDirectoryAccessDenied implements Exception {
  const LocalDirectoryAccessDenied(this.path);

  final String path;
}

/// Windows 目录访问被拒绝，没有可弹窗授权的沙盒作用域。
class LocalDirectoryPermissionDenied implements Exception {
  const LocalDirectoryPermissionDenied(this.path);

  final String path;
}
