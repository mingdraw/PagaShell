import 'package:path/path.dart' as p;

/// A local folder and its stable name in the remote Windows session.
class RdpDriveMapping {
  const RdpDriveMapping({required this.name, required this.localPath});

  factory RdpDriveMapping.forFolder(
    String localPath,
    Iterable<RdpDriveMapping> existing,
  ) {
    final leaf = p.basename(localPath);
    final cleaned = (leaf == p.separator ? '' : leaf)
        .replaceAll(RegExp(r'[<>:"/\\|?*\x00-\x1f]'), '_')
        .trim()
        .replaceFirst(RegExp(r'[ .]+$'), '');
    // Leave room for the duplicate suffix in a Windows path component.
    final stem = String.fromCharCodes(cleaned.runes.take(120))
        .replaceFirst(RegExp(r'[ .]+$'), '');
    final base = stem.isEmpty ? 'Drive' : stem;
    final taken = existing.map((item) => item.name.toLowerCase()).toSet();
    var name = base;
    for (var suffix = 2; taken.contains(name.toLowerCase()); suffix++) {
      name = '$base($suffix)';
    }
    return RdpDriveMapping(name: name, localPath: localPath);
  }

  factory RdpDriveMapping.fromJson(Map<String, Object?> json) =>
      RdpDriveMapping(
        name: json['name']! as String,
        localPath: json['localPath']! as String,
      );

  static const maxCount = 16;

  final String name;
  final String localPath;

  Map<String, String> toJson() => {'name': name, 'localPath': localPath};
}
