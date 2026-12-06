import 'dart:convert';

import 'package:xml/xml.dart';

import '../config_text_decoder.dart';
import '../ssh_tool_import.dart';
import 'parser_helpers.dart';

SshToolImportPreview parseSecureCrtImport(
  List<ImportedConfigFile> files, {
  required String localUsername,
}) {
  final entries = <ImportedServiceEntry>[];
  var skippedNonSsh = 0;
  var hasEncryptedCreds = false;

  for (final file in files) {
    final lowerName = file.fileName.toLowerCase();
    if (lowerName == 'default.ini' || lowerName == '__folderdata__.ini') {
      continue;
    }
    final text = decodeConfigText(file.bytes);
    final trimmed = text.trimLeft();
    if (trimmed.startsWith('<')) {
      final chunk = _parseSecureCrtXml(
        text,
        localUsername: localUsername,
        currentCount: entries.length,
      );
      entries.addAll(chunk.entries);
      skippedNonSsh += chunk.skippedNonSsh;
      if (chunk.hasEncryptedCreds) hasEncryptedCreds = true;
    } else {
      final result = _parseSecureCrtIni(
        text,
        relativePath: file.relativePath,
        fallbackName: fileStem(file.fileName),
        localUsername: localUsername,
      );
      if (result.skippedNonSsh) {
        skippedNonSsh++;
      } else if (result.entry case final entry?) {
        enforceEntryCap(entries.length);
        entries.add(entry);
        if (entry.hasEncryptedCredential) hasEncryptedCreds = true;
      }
    }
  }

  return SshToolImportPreview(
    detectedSource: SshImportSource.secureCrt,
    entries: List.unmodifiable(entries),
    skippedNonSshCount: skippedNonSsh,
    hasEncryptedCredentials: hasEncryptedCreds,
  );
}

class _CrtXmlChunk {
  const _CrtXmlChunk(this.entries, this.skippedNonSsh, this.hasEncryptedCreds);
  final List<ImportedServiceEntry> entries;
  final int skippedNonSsh;
  final bool hasEncryptedCreds;
}

_CrtXmlChunk _parseSecureCrtXml(
  String text, {
  required String localUsername,
  required int currentCount,
}) {
  final doc = XmlDocument.parse(text);
  final root = doc.rootElement;
  final entries = <ImportedServiceEntry>[];
  var skippedNonSsh = 0;
  var hasEncryptedCreds = false;

  void addFromKeyMap(
    String rawName,
    Map<String, String> props,
    List<String> folderPath,
  ) {
    final lowerName = rawName.trim().toLowerCase();
    final rawHost = (props['hostname'] ?? '').trim();
    if ((lowerName == 'default' || lowerName == '__folderdata__') &&
        rawHost.isEmpty) {
      return;
    }
    // Pure folder/template XML keys without a hostname should not become errors.
    if (rawHost.isEmpty) return;

    final protocol = (props['protocol name'] ?? '').trim().toLowerCase();
    if (protocol.isNotEmpty &&
        !const {'ssh', 'ssh1', 'ssh2'}.contains(protocol)) {
      skippedNonSsh++;
      return;
    }

    enforceEntryCap(currentCount + entries.length);
    final spec = parseHostSpec(rawHost);
    final host = spec?.host ?? rawHost;
    final name = sanitizeDisplayName(
      rawName,
      host.isEmpty ? 'SecureCRT' : host,
    );
    final rawUser = (props['username'] ?? '').trim();
    final user = rawUser.isNotEmpty ? rawUser : (spec?.user ?? localUsername);
    final parsedPort = parseHexOrDecimalInt(
      props['[ssh2] port'] ?? props['[ssh1] port'] ?? props['port'],
    );
    final port = parsedPort ?? spec?.port ?? 22;
    final keyFile =
        (props['identity filename v2'] ??
                props['identity filename'] ??
                props['[ssh2] identity filename v2'] ??
                props['[ssh2] identity filename'] ??
                '')
            .trim();
    final note = (props['description'] ?? '').trim();
    final hasPassword = (props['password v2'] ?? props['password'] ?? '')
        .trim()
        .isNotEmpty;
    if (hasPassword) hasEncryptedCreds = true;

    final endpoint = ImportedEndpoint.tryCreate(
      alias: name,
      hostname: host,
      username: user,
      port: port,
      identityFiles: keyFile.isNotEmpty && looksLikeFilePath(keyFile)
          ? [normalizeKeyFilePath(keyFile)]
          : const [],
    );

    entries.add(
      ImportedServiceEntry(
        name: name,
        source: SshImportSource.secureCrt,
        endpoint: endpoint,
        folderPath: List.unmodifiable(folderPath),
        note: note,
        hasEncryptedCredential: hasPassword,
        issue: endpoint == null ? ImportedServiceIssue.invalidEndpoint : null,
      ),
    );
  }

  void walkKey(XmlElement keyElement, List<String> folderPath) {
    final keyName = keyElement.getAttribute('name') ?? '';
    final props = <String, String>{};
    final childKeys = <XmlElement>[];
    for (final child in keyElement.childElements) {
      final tag = child.name.local.toLowerCase();
      if (tag == 'key') {
        childKeys.add(child);
      } else if (tag == 'string' || tag == 'dword' || tag == 'expanded') {
        final propName = child.getAttribute('name');
        if (propName != null && propName.isNotEmpty) {
          props[propName.toLowerCase()] = child.innerText.trim();
        }
      }
    }
    if (props.containsKey('hostname') || props.containsKey('protocol name')) {
      addFromKeyMap(keyName, props, folderPath);
    }
    final nextPath = keyName.isEmpty || keyName.toLowerCase() == 'sessions'
        ? folderPath
        : [...folderPath, sanitizeDisplayName(keyName, keyName)];
    for (final nested in childKeys) {
      walkKey(nested, nextPath);
    }
  }

  final sessionContainers = root
      .findAllElements('key')
      .where((e) => (e.getAttribute('name') ?? '').toLowerCase() == 'sessions')
      .toList();
  if (sessionContainers.isNotEmpty) {
    for (final container in sessionContainers) {
      for (final child in container.childElements.where(
        (e) => e.name.local.toLowerCase() == 'key',
      )) {
        walkKey(child, const []);
      }
    }
  } else {
    for (final session in root.findAllElements('session')) {
      final sessionName = session.getAttribute('name') ?? '';
      final props = <String, String>{};
      for (final child in session.childElements) {
        final propName = child.getAttribute('name') ?? child.name.local;
        props[propName.toLowerCase()] = child.innerText.trim();
      }
      addFromKeyMap(sessionName, props, const []);
    }
  }

  return _CrtXmlChunk(entries, skippedNonSsh, hasEncryptedCreds);
}

final RegExp _crtIniLine = RegExp(r'^([SDZB]):"([^"]+)"=(.*)$');

({ImportedServiceEntry? entry, bool skippedNonSsh}) _parseSecureCrtIni(
  String text, {
  required String relativePath,
  required String fallbackName,
  required String localUsername,
}) {
  final props = <String, String>{};
  for (final rawLine in const LineSplitter().convert(text)) {
    final line = rawLine.replaceFirst(RegExp(r'^\uFEFF'), '').trim();
    final match = _crtIniLine.firstMatch(line);
    if (match == null) continue;
    final kind = match[1]!;
    final key = match[2]!.toLowerCase();
    var value = match[3]!.trim();
    if (kind == 'S' && value.startsWith('"') && value.endsWith('"')) {
      value = value.substring(1, value.length - 1);
    }
    props[key] = value;
  }
  if (!props.containsKey('hostname') && !props.containsKey('protocol name')) {
    return (entry: null, skippedNonSsh: false);
  }
  final protocol = (props['protocol name'] ?? '').trim().toLowerCase();
  if (protocol.isNotEmpty &&
      !const {'ssh', 'ssh1', 'ssh2'}.contains(protocol)) {
    return (entry: null, skippedNonSsh: true);
  }
  final rawHost = (props['hostname'] ?? '').trim();
  final spec = parseHostSpec(rawHost);
  final host = spec?.host ?? rawHost;
  final name = sanitizeDisplayName(
    fallbackName,
    host.isEmpty ? 'SecureCRT' : host,
  );
  final rawUser = (props['username'] ?? '').trim();
  final user = rawUser.isNotEmpty ? rawUser : (spec?.user ?? localUsername);
  final parsedPort = parseHexOrDecimalInt(
    props['[ssh2] port'] ?? props['[ssh1] port'] ?? props['port'],
    hexByDefault: true,
  );
  final port = parsedPort ?? spec?.port ?? 22;
  final keyFile =
      (props['identity filename v2'] ??
              props['identity filename'] ??
              props['[ssh2] identity filename v2'] ??
              props['[ssh2] identity filename'] ??
              '')
          .trim();
  final note = (props['description'] ?? '').trim();
  final hasPassword = (props['password v2'] ?? props['password'] ?? '')
      .trim()
      .isNotEmpty;

  final endpoint = ImportedEndpoint.tryCreate(
    alias: name,
    hostname: host,
    username: user,
    port: port,
    identityFiles: keyFile.isNotEmpty && looksLikeFilePath(keyFile)
        ? [normalizeKeyFilePath(keyFile)]
        : const [],
  );

  return (
    entry: ImportedServiceEntry(
      name: name,
      source: SshImportSource.secureCrt,
      endpoint: endpoint,
      folderPath: folderSegmentsFromRelativePath(relativePath),
      note: note,
      hasEncryptedCredential: hasPassword,
      issue: endpoint == null ? ImportedServiceIssue.invalidEndpoint : null,
    ),
    skippedNonSsh: false,
  );
}
