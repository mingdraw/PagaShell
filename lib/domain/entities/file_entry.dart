/// A live transfer target lookup. Only a confirmed missing entry returns null.
abstract interface class TransferTargetSource {
  Future<bool?> targetIsDir(String path);
}

/// A directory listing supplies names and metadata before the browser resolves
/// paths relative to its current directory.
class const DirectoryEntry({
  required final String name,
  required final bool isDir,
  required final int size,
  final DateTime? modified,
  final int? permissions,
  final bool isSymlink = false,
  final String? symlinkTarget,
}) {
  bool get visible => !name.startsWith('.');
}

class const FileEntry({
  required final String path,
  required super.name,
  required super.isDir,
  required super.size,
  super.modified,
  super.permissions,
  super.isSymlink,
  super.symlinkTarget,
}) extends DirectoryEntry {
  String get lowerName => name.toLowerCase();

  bool sameContents(FileEntry other) =>
      path == other.path &&
      name == other.name &&
      visible == other.visible &&
      isDir == other.isDir &&
      size == other.size &&
      modified == other.modified &&
      permissions == other.permissions &&
      isSymlink == other.isSymlink &&
      symlinkTarget == other.symlinkTarget;
}
