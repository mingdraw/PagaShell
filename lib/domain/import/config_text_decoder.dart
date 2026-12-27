import 'dart:convert';
import 'dart:typed_data';

/// Maximum number of parsed entries accepted from a single import batch.
const int maxImportedEntries = 2048;

/// Decodes configuration file bytes supporting UTF-8 BOM, UTF-16LE/BE BOM,
/// BOM-less UTF-16LE heuristic, strict UTF-8, and Latin-1 fallback.
String decodeConfigText(Uint8List bytes) => switch (bytes) {
  [] => '',
  [0xEF, 0xBB, 0xBF, ...] => _decodeUtf8OrLatin1(
    Uint8List.sublistView(bytes, 3),
  ),
  [0xFF, 0xFE, ...] => _decodeUtf16(
    Uint8List.sublistView(bytes, 2),
    Endian.little,
  ),
  [0xFE, 0xFF, ...] => _decodeUtf16(
    Uint8List.sublistView(bytes, 2),
    Endian.big,
  ),
  _ when _looksLikeBomlessUtf16Le(bytes) => _decodeUtf16(bytes, Endian.little),
  _ => _decodeUtf8OrLatin1(bytes),
};

String _decodeUtf8OrLatin1(Uint8List bytes) {
  try {
    return utf8.decode(bytes);
  } on FormatException {
    return latin1.decode(bytes);
  }
}

bool _looksLikeBomlessUtf16Le(Uint8List bytes) {
  if (bytes.length < 4 || bytes.length.isOdd) return false;
  final samplePairs = (bytes.length ~/ 2).clamp(0, 64);
  var oddZeroCount = 0;
  var evenNonZeroCount = 0;
  for (var i = 0; i < samplePairs; i++) {
    final even = bytes[i * 2];
    final odd = bytes[i * 2 + 1];
    if (odd == 0) oddZeroCount++;
    if (even != 0) evenNonZeroCount++;
  }
  return oddZeroCount >= (samplePairs * 3) ~/ 4 && evenNonZeroCount > 0;
}

String _decodeUtf16(Uint8List bytes, Endian endian) {
  final data = ByteData.sublistView(bytes);
  final codeUnits = Uint16List(bytes.length ~/ 2);
  for (var i = 0; i < codeUnits.length; i++) {
    codeUnits[i] = data.getUint16(i * 2, endian);
  }
  return String.fromCharCodes(codeUnits);
}

/// Ordered INI section preserving duplicate keys and insertion order.
class IniSection {
  IniSection(this.name) : entries = <(String, String)>[];

  final String name;
  final List<(String key, String value)> entries;

  /// Case-insensitive lookup returning the first matching value, if any.
  String? valueOf(String key) {
    final target = key.toLowerCase();
    for (final (entryKey, value) in entries) {
      if (entryKey.toLowerCase() == target) return value;
    }
    return null;
  }

  String? operator [](String key) => valueOf(key);
}

/// Parses INI-style sections (`[Section]` and `key=value` lines).
List<IniSection> parseIniSections(String text) {
  final sections = <IniSection>[];
  IniSection? current;
  for (final rawLine in LineSplitter.split(text)) {
    final line = rawLine.replaceFirst(RegExp(r'^\uFEFF'), '').trim();
    if (line.isEmpty || line.startsWith(';') || line.startsWith('#')) continue;
    if (line.startsWith('[') && line.endsWith(']') && line.length >= 2) {
      current = IniSection(line.substring(1, line.length - 1).trim());
      sections.add(current);
      continue;
    }
    final equalsIndex = line.indexOf('=');
    if (equalsIndex <= 0) continue;
    current ??= IniSection('');
    if (sections.isEmpty) sections.add(current);
    final key = line.substring(0, equalsIndex).trim();
    final value = line.substring(equalsIndex + 1).trim();
    current.entries.add((key, value));
  }
  return sections;
}

/// RFC 4180 CSV parser supporting CRLF/LF, quoted fields, and semicolon fallback.
List<List<String>> parseCsvRows(String text) {
  final cleaned = text.replaceFirst(RegExp(r'^\uFEFF'), '');
  if (cleaned.trim().isEmpty) return const [];
  final firstLineEnd = cleaned.indexOf('\n');
  final headerLine = firstLineEnd >= 0
      ? cleaned.substring(0, firstLineEnd)
      : cleaned;
  final delimiter = _detectCsvDelimiter(headerLine);

  final rows = <List<String>>[];
  var row = <String>[];
  final field = StringBuffer();
  var inQuotes = false;
  var atFieldStart = true;

  void finishField() {
    row.add(field.toString());
    field.clear();
    atFieldStart = true;
  }

  void finishRow() {
    finishField();
    if (row.length > 1 || row.first.trim().isNotEmpty) rows.add(row);
    row = <String>[];
  }

  for (var i = 0; i < cleaned.length; i++) {
    final ch = cleaned[i];
    if (inQuotes) {
      if (ch == '"') {
        if (i + 1 < cleaned.length && cleaned[i + 1] == '"') {
          field.write('"');
          i++;
        } else {
          inQuotes = false;
        }
      } else {
        field.write(ch);
      }
      continue;
    }
    if (atFieldStart && ch == '"') {
      inQuotes = true;
      atFieldStart = false;
    } else if (ch == delimiter) {
      finishField();
    } else if (ch == '\r' || ch == '\n') {
      if (ch == '\r' && i + 1 < cleaned.length && cleaned[i + 1] == '\n') i++;
      finishRow();
    } else {
      field.write(ch);
      atFieldStart = false;
    }
  }
  if (field.isNotEmpty || row.isNotEmpty) {
    finishRow();
  }
  return rows;
}

String _detectCsvDelimiter(String headerLine) {
  var inQuotes = false;
  var semicolon = false;
  for (var i = 0; i < headerLine.length; i++) {
    final ch = headerLine[i];
    if (ch == '"') {
      inQuotes = !inQuotes;
    } else if (!inQuotes) {
      if (ch == ',') return ',';
      if (ch == ';') semicolon = true;
    }
  }
  return semicolon ? ';' : ',';
}

/// Parses `ssh://user@host:port`, `user@[ipv6]:port`, `user@host:port`,
/// `[ipv6]:port`, `host:port`, bare IPv6, or bare hostname.
({String host, String? user, int? port})? parseHostSpec(String raw) {
  var value = raw.trim();
  if (value.isEmpty) return null;

  final schemeMatch = RegExp(
    r'^(?:ssh|sftp)://(.*)$',
    caseSensitive: false,
  ).firstMatch(value);
  if (schemeMatch != null) {
    value = schemeMatch[1]!;
    final slash = value.indexOf('/');
    if (slash >= 0) value = value.substring(0, slash);
  }
  if (value.isEmpty) return null;

  String? user;
  final atIndex = value.lastIndexOf('@');
  if (atIndex >= 0) {
    final candidateUser = value.substring(0, atIndex).trim();
    if (candidateUser.isNotEmpty) user = candidateUser;
    value = value.substring(atIndex + 1).trim();
  }
  if (value.isEmpty) return null;

  String host;
  String? portText;
  if (value.startsWith('[')) {
    final close = value.indexOf(']');
    if (close <= 1) return null;
    host = value.substring(1, close).trim();
    final rest = value.substring(close + 1).trim();
    if (rest.isNotEmpty) {
      if (!rest.startsWith(':')) return null;
      portText = rest.substring(1);
    }
  } else {
    final colon = value.indexOf(':');
    if (colon >= 0 && colon == value.lastIndexOf(':')) {
      host = value.substring(0, colon).trim();
      portText = value.substring(colon + 1).trim();
    } else {
      host = value;
    }
  }
  if (host.isEmpty) return null;
  int? port;
  if (portText != null) {
    port = int.tryParse(portText);
    if (port == null || port < 1 || port > 65535) return null;
  }
  return (host: host, user: user, port: port);
}

/// Splits raw path strings on `/` or `\` and removes unsafe/empty segments.
List<String> normalizeFolderSegments(Iterable<String> raw) {
  final segments = <String>[];
  for (final item in raw) {
    for (final part in item.split(RegExp(r'[/\\]+'))) {
      final cleaned = _stripControlChars(part).trim();
      if (cleaned.isEmpty ||
          cleaned == '.' ||
          cleaned == '..' ||
          cleaned.toLowerCase() == 'root') {
        continue;
      }
      segments.add(cleaned);
    }
  }
  return List.unmodifiable(segments);
}

/// Cleans a display name by removing control characters and applying fallback.
String sanitizeDisplayName(String raw, String fallback) {
  final cleaned = _stripControlChars(raw).trim();
  if (cleaned.isNotEmpty) return cleaned;
  final cleanFallback = _stripControlChars(fallback).trim();
  return cleanFallback.isEmpty ? 'Imported' : cleanFallback;
}

String _stripControlChars(String value) =>
    value.replaceAll(RegExp(r'[\x00-\x1f\x7f]'), '');

/// Parses Registry `dword:...`, `0x...`, hex-by-default, or decimal integers.
int? parseHexOrDecimalInt(String? raw, {bool hexByDefault = false}) {
  if (raw == null) return null;
  final value = raw.trim();
  if (value.isEmpty) return null;
  if (value.toLowerCase().startsWith('dword:')) {
    return int.tryParse(value.substring(6).trim(), radix: 16);
  }
  if (value.toLowerCase().startsWith('0x')) {
    return int.tryParse(value.substring(2).trim(), radix: 16);
  }
  if (hexByDefault && RegExp(r'^[0-9a-fA-F]+$').hasMatch(value)) {
    return int.tryParse(value, radix: 16);
  }
  return int.tryParse(value);
}

/// Decodes `%XX` sequences, falling back to the original string if malformed.
String safeUrlDecode(String value) {
  if (!value.contains('%')) return value;
  try {
    return Uri.decodeComponent(value);
  } on ArgumentError {
    return value;
  } on FormatException {
    return value;
  }
}

/// Unescapes Windows `.reg` string literal quotes and backslashes.
String unescapeRegistryString(String raw) {
  var value = raw.trim();
  if (value.length >= 2 && value.startsWith('"') && value.endsWith('"')) {
    value = value.substring(1, value.length - 1);
  }
  return value.replaceAllMapped(RegExp(r'\\([\\"])'), (match) => match[1]!);
}
