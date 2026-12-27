import '../config_text_decoder.dart';

Map<String, Object?>? asJsonMap(Object? value) {
  if (value is Map<String, Object?>) return value;
  if (value is! Map<Object?, Object?>) return null;
  return {
    for (final entry in value.entries)
      if (entry.key != null) '${entry.key}': entry.value,
  };
}

List<Object?>? asJsonList(Object? value) {
  if (value is List<Object?>) return value;
  if (value is Iterable<Object?>) return value.toList();
  return null;
}

String? readJsonString(Map<String, Object?> map, List<String> keys) {
  for (final key in keys) {
    if (!map.containsKey(key)) continue;
    final value = map[key];
    if (value is String) {
      final trimmed = value.trim();
      if (trimmed.isNotEmpty) return trimmed;
    } else if (value is num || value is bool) {
      return '$value';
    }
  }
  return null;
}

String? readJsonRawString(Map<String, Object?> map, List<String> keys) {
  for (final key in keys) {
    final value = map[key];
    if (value is String && value.isNotEmpty) return value;
  }
  return null;
}

int? readJsonPort(Map<String, Object?> map, List<String> keys) {
  for (final key in keys) {
    if (!map.containsKey(key)) continue;
    final value = map[key];
    if (value is num) {
      final port = value.toInt();
      return port == value && port >= 1 && port <= 65535 ? port : -1;
    }
    if (value is String && value.trim().isNotEmpty) {
      final port = int.tryParse(value.trim());
      return port != null && port >= 1 && port <= 65535 ? port : -1;
    }
  }
  return null;
}

List<String> readJsonStringList(Map<String, Object?> map, List<String> keys) {
  List<String> clean(Iterable<String> parts) =>
      parts.map((s) => s.trim()).where((s) => s.isNotEmpty).toList();
  for (final key in keys) {
    final value = map[key];
    if (value is List<Object?>) {
      final out = clean(value.whereType<String>());
      if (out.isNotEmpty) return out;
    } else if (value is String && value.trim().isNotEmpty) {
      return clean(value.split(RegExp(r'[,;|]+')));
    }
  }
  return const [];
}

String normalizeKeyFilePath(String raw) {
  var value = raw.trim();
  if (value.isEmpty) return '';
  if (value.toLowerCase().startsWith('file://')) {
    var rest = safeUrlDecode(value.substring('file://'.length));
    if (RegExp(r'^/[A-Za-z]:[/\\]').hasMatch(rest)) {
      rest = rest.substring(1);
    }
    value = rest;
  }
  return value.trim();
}

bool looksLikeFilePath(String value) {
  final trimmed = normalizeKeyFilePath(value);
  if (trimmed.isEmpty || trimmed.contains('\n') || trimmed.contains('\r')) {
    return false;
  }
  return const [
        '~/',
        '~\\',
        '/',
        '_CurrentDrive_',
        r'$HOME/',
      ].any(trimmed.startsWith) ||
      RegExp(r'^%USERPROFILE%[/\\]', caseSensitive: false).hasMatch(trimmed) ||
      RegExp(r'^[A-Za-z]:[/\\]').hasMatch(trimmed);
}

bool looksLikeInlinePrivateKey(String value) {
  final trimmed = value.trim();
  return trimmed.contains('-----BEGIN ') ||
      trimmed.startsWith('PuTTY-User-Key-File-');
}

void enforceEntryCap(int count) {
  if (count >= maxImportedEntries) {
    throw const FormatException('too many imported entries');
  }
}

List<String> folderSegmentsFromRelativePath(String relativePath) {
  final normalized = relativePath.replaceAll('\\', '/');
  final slash = normalized.lastIndexOf('/');
  if (slash <= 0) return const [];
  return normalizeFolderSegments([normalized.substring(0, slash)]);
}

String fileStem(String fileName) {
  final dot = fileName.lastIndexOf('.');
  if (dot <= 0) return fileName;
  return fileName.substring(0, dot);
}
