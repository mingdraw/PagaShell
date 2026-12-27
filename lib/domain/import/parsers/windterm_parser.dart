import 'dart:convert';

import '../config_text_decoder.dart';
import '../ssh_tool_import.dart';
import 'import_batch.dart';
import 'parser_helpers.dart';

SshToolImportPreview parseWindTermImport(
  List<ImportedConfigFile> files, {
  required String localUsername,
}) {
  final batch = ImportBatch(SshImportSource.windTerm, localUsername);

  for (final file in files) {
    final text = decodeConfigText(file.bytes).trim();
    if (text.isEmpty) continue;
    final Object? decoded = jsonDecode(text);
    for (final session in jsonConnections(decoded, const [
      'sessions',
      'items',
    ])) {
      final protocol = readJsonString(session, const [
        'session.protocol',
        'protocol',
      ]);
      if (batch.skipProtocol(protocol)) continue;
      final rawTarget =
          readJsonString(session, const ['session.target', 'target', 'host']) ??
          '';
      if (rawTarget.isEmpty && protocol == null) continue;

      final rawGroup =
          readJsonString(session, const ['session.group', 'group']) ?? '';
      final folderPath = rawGroup.isEmpty
          ? const <String>[]
          : normalizeFolderSegments(rawGroup.split('>'));
      final rawKey = readJsonString(session, const [
        'ssh.privateKey',
        'session.privateKey',
        'privateKey',
      ]);
      batch.add(
        batch.target(
          rawTarget,
          name: readJsonString(session, const [
            'session.label',
            'label',
            'name',
          ]),
          username: readJsonString(session, const [
            'ssh.userName',
            'session.userName',
            'session.username',
            'userName',
            'username',
          ]),
          port: readJsonPort(session, const ['session.port', 'port']),
          identityFiles: importKeyFiles(rawKey, normalize: false),
        ),
        folderPath: folderPath,
        note:
            readJsonString(session, const [
              'session.description',
              'session.note',
              'description',
              'note',
            ]) ??
            '',
        encrypted:
            readJsonRawString(session, const [
              'ssh.password',
              'session.password',
              'password',
            ]) !=
            null,
      );
    }
  }
  return batch.preview();
}
