import 'file_entry.dart';

/// 本地目录条目。路径使用宿主平台格式，文件名不包含目录分隔符。
class LocalFileEntry extends FileEntry {
  const LocalFileEntry({
    required super.path,
    required super.name,
    required super.isDir,
    required super.size,
    super.modified,
    this.isHidden = false,
    bool isSymbolicLink = false,
  }) : super(isSymlink: isSymbolicLink);

  final bool isHidden;
  bool get isSymbolicLink => isSymlink;
  @override
  bool get visible => !isHidden && super.visible;
}
