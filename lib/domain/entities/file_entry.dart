/// A live transfer target lookup. Only a confirmed missing entry returns null.
abstract interface class TransferTargetSource {
  Future<bool?> targetIsDir(String path);
}

/// A directory listing supplies names and metadata before the browser resolves
/// paths relative to its current directory.
class DirectoryEntry {
  const DirectoryEntry({
    required this.name,
    required this.isDir,
    required this.size,
    this.modified,
    this.permissions,
    this.isSymlink = false,
    this.symlinkTarget,
  });

  final String name;
  final bool isDir;
  final int size;
  final DateTime? modified;
  final int? permissions;
  final bool isSymlink;
  final String? symlinkTarget;

  bool get visible => !name.startsWith('.');
}

class FileEntry extends DirectoryEntry {
  const FileEntry({
    required this.path,
    required super.name,
    required super.isDir,
    required super.size,
    super.modified,
    super.permissions,
    super.isSymlink,
    super.symlinkTarget,
  });

  final String path;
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
