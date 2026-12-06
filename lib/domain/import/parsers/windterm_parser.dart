import 'dart:convert';

import '../config_text_decoder.dart';
import '../ssh_tool_import.dart';
import 'parser_helpers.dart';

SshToolImportPreview parseWindTermImport(
  List<ImportedConfigFile> files, {
  required String localUsername,
}) {
  final entries = <ImportedServiceEntry>[];
  var skippedNonSsh = 0;
  var hasEncryptedCreds = false;

  for (final file in files) {
    final text = decodeConfigText(file.bytes).trim();
    if (text.isEmpty) continue;
    final Object? decoded = jsonDecode(text);
    final items = <Map<String, Object?>>[];
    if (decoded is List<Object?>) {
      for (final item in decoded) {
        final map = asJsonMap(item);
        if (map != null) items.add(map);
      }
    } else {
      final root = asJsonMap(decoded);
      final list = asJsonList(root?['sessions'] ?? root?['items']);
      if (list != null) {
        for (final item in list) {
          final map = asJsonMap(item);
          if (map != null) items.add(map);
        }
      } else if (root != null) {
        items.add(root);
      }
    }

    for (final session in items) {
      final protocol =
          (readJsonString(session, const ['session.protocol', 'protocol']) ??
                  '')
              .toLowerCase();
      if (protocol.isNotEmpty && !const {'ssh', 'sftp'}.contains(protocol)) {
        skippedNonSsh++;
        continue;
      }
      final rawTarget =
          readJsonString(session, const ['session.target', 'target', 'host']) ??
          '';
      if (rawTarget.isEmpty && protocol.isEmpty) continue;

      enforceEntryCap(entries.length);
      final spec = parseHostSpec(rawTarget);
      final host = spec?.host ?? rawTarget;
      final port =
          readJsonPort(session, const ['session.port', 'port']) ??
          spec?.port ??
          22;
      final user =
          readJsonString(session, const [
            'ssh.userName',
            'session.userName',
            'session.username',
            'userName',
            'username',
          ]) ??
          spec?.user ??
          localUsername;
      final label = sanitizeDisplayName(
        readJsonString(session, const ['session.label', 'label', 'name']) ??
            host,
        host.isEmpty ? 'WindTerm' : host,
      );
      final rawGroup =
          readJsonString(session, const ['session.group', 'group']) ?? '';
      final folderPath = rawGroup.isEmpty
          ? const <String>[]
          : normalizeFolderSegments(rawGroup.split('>'));
      final note =
          readJsonString(session, const [
            'session.description',
            'session.note',
            'description',
            'note',
          ]) ??
          '';
      final rawKey = readJsonString(session, const [
        'ssh.privateKey',
        'session.privateKey',
        'privateKey',
      ]);
      final identityFiles = rawKey != null && looksLikeFilePath(rawKey)
          ? [rawKey]
          : const <String>[];
      final hasSecret =
          readJsonRawString(session, const [
            'ssh.password',
            'session.password',
            'password',
          ]) !=
          null;
      if (hasSecret) hasEncryptedCreds = true;

      final endpoint = ImportedEndpoint.tryCreate(
        alias: label,
        hostname: host,
        username: user,
        port: port,
        identityFiles: identityFiles,
      );

      entries.add(
        ImportedServiceEntry(
          name: label,
          source: SshImportSource.windTerm,
          endpoint: endpoint,
          folderPath: folderPath,
          note: note,
          hasEncryptedCredential: hasSecret,
          issue: endpoint == null ? ImportedServiceIssue.invalidEndpoint : null,
        ),
      );
    }
  }

  return SshToolImportPreview(
    detectedSource: SshImportSource.windTerm,
    entries: List.unmodifiable(entries),
    skippedNonSshCount: skippedNonSsh,
    hasEncryptedCredentials: hasEncryptedCreds,
  );
}
