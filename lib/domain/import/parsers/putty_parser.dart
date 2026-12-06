import 'dart:convert';

import '../config_text_decoder.dart';
import '../ssh_tool_import.dart';
import 'parser_helpers.dart';

SshToolImportPreview parsePuttyRegImport(
  List<ImportedConfigFile> files, {
  required String localUsername,
}) {
  final sessionPattern = RegExp(
    r'^(?:HKEY_CURRENT_USER|HKEY_LOCAL_MACHINE|HKEY_USERS\\[^\\]+)\\Software\\(?:SimonTatham\\PuTTY|9bis\.com\\KiTTY)\\Sessions\\(.+)$',
    caseSensitive: false,
  );
  final entries = <ImportedServiceEntry>[];
  var skippedNonSsh = 0;

  for (final file in files) {
    final sections = _parseRegSections(decodeConfigText(file.bytes));
    for (final section in sections) {
      final match = sessionPattern.firstMatch(section.name);
      if (match == null) continue;
      final rawSessionName = match[1]!;
      final decodedName = safeUrlDecode(rawSessionName).trim();

      final values = section.values;
      final rawHost = (values['hostname'] ?? '').trim();
      // Skip PuTTY Default Settings and pure color/font preset entries.
      if (rawHost.isEmpty) continue;

      final protocol = (values['protocol'] ?? '').trim().toLowerCase();
      if (protocol.isNotEmpty && protocol != 'ssh') {
        skippedNonSsh++;
        continue;
      }

      enforceEntryCap(entries.length);
      final parsedHost = parseHostSpec(rawHost);
      final hostname = parsedHost?.host ?? rawHost;
      final regUser = (values['username'] ?? '').trim();
      final username = regUser.isNotEmpty
          ? regUser
          : (parsedHost?.user ?? localUsername);
      final rawPort = parseHexOrDecimalInt(
        values['portnumber'],
        hexByDefault: true,
      );
      final port = (rawPort == null || rawPort == 0)
          ? (parsedHost?.port ?? 22)
          : rawPort;
      final keyFile = (values['publickeyfile'] ?? '').trim();
      final rawFolder = (values['folder'] ?? '').trim();
      final folderPath =
          rawFolder.isEmpty || rawFolder.toLowerCase() == 'default'
          ? const <String>[]
          : normalizeFolderSegments([rawFolder]);
      final note = (values['comment'] ?? values['notes'] ?? '').trim();
      final displayName = sanitizeDisplayName(
        decodedName,
        hostname.isEmpty ? 'PuTTY' : hostname,
      );

      final endpoint = ImportedEndpoint.tryCreate(
        alias: displayName,
        hostname: hostname,
        username: username,
        port: port,
        identityFiles: keyFile.isNotEmpty ? [keyFile] : const [],
      );

      entries.add(
        ImportedServiceEntry(
          name: displayName,
          source: SshImportSource.putty,
          endpoint: endpoint,
          folderPath: folderPath,
          note: note,
          issue: endpoint == null ? ImportedServiceIssue.invalidEndpoint : null,
        ),
      );
    }
  }

  return SshToolImportPreview(
    detectedSource: SshImportSource.putty,
    entries: List.unmodifiable(entries),
    skippedNonSshCount: skippedNonSsh,
  );
}

List<({String name, Map<String, String> values})> _parseRegSections(
  String text,
) {
  final sections = <({String name, Map<String, String> values})>[];
  Map<String, String>? current;
  final physicalLines = const LineSplitter().convert(text);
  final logicalLines = <String>[];
  final pending = StringBuffer();

  for (final rawLine in physicalLines) {
    final cleaned = rawLine.replaceFirst(RegExp(r'^\uFEFF'), '');
    final trimmedRight = cleaned.trimRight();
    if (pending.isNotEmpty) {
      pending.write(cleaned.trimLeft());
    } else {
      pending.write(trimmedRight);
    }
    final currentText = pending.toString();
    if (currentText.endsWith(r'\') && !currentText.endsWith(r'\\')) {
      pending
        ..clear()
        ..write(currentText.substring(0, currentText.length - 1));
      continue;
    }
    logicalLines.add(currentText);
    pending.clear();
  }
  if (pending.isNotEmpty) logicalLines.add(pending.toString());

  for (final rawLine in logicalLines) {
    final line = rawLine.trim();
    if (line.isEmpty || line.startsWith(';')) continue;
    if (line.startsWith('[') && line.endsWith(']') && line.length >= 2) {
      current = <String, String>{};
      sections.add((
        name: line.substring(1, line.length - 1).trim(),
        values: current,
      ));
      continue;
    }
    if (current == null) continue;
    final split = _splitRegKeyValue(line);
    if (split == null) continue;
    final key = split.$1.toLowerCase();
    final rawVal = split.$2.trim();
    current[key] = rawVal.startsWith('"')
        ? unescapeRegistryString(rawVal)
        : rawVal;
  }
  return sections;
}

(String, String)? _splitRegKeyValue(String line) {
  if (line.startsWith('@=')) {
    return ('@', line.substring(2));
  }
  if (!line.startsWith('"')) {
    final eq = line.indexOf('=');
    if (eq <= 0) return null;
    return (line.substring(0, eq).trim(), line.substring(eq + 1));
  }
  for (var i = 1; i < line.length; i++) {
    final ch = line[i];
    if (ch == r'\') {
      i++;
      continue;
    }
    if (ch == '"') {
      final rest = line.substring(i + 1).trimLeft();
      if (!rest.startsWith('=')) return null;
      final key = unescapeRegistryString(line.substring(0, i + 1));
      return (key, rest.substring(1));
    }
  }
  return null;
}
