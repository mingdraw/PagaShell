import 'dart:convert';

import '../config_text_decoder.dart';
import '../ssh_tool_import.dart';
import 'import_batch.dart';
import 'parser_helpers.dart';

SshToolImportPreview parseFinalShellImport(
  List<ImportedConfigFile> files, {
  required String localUsername,
}) {
  final nodes = <Map<String, Object?>>[];
  var decodedAny = false;
  FormatException? lastJsonError;

  for (final file in files) {
    final text = decodeConfigText(file.bytes).trim();
    if (text.isEmpty) continue;
    try {
      final Object? decoded = jsonDecode(text);
      decodedAny = true;
      nodes.addAll(
        jsonConnections(decoded, const [
          'connections',
          'hosts',
          'list',
          'items',
        ]),
      );
    } on FormatException catch (e) {
      lastJsonError = e;
    }
  }

  if (!decodedAny && lastJsonError != null) throw lastJsonError;

  final folders = <String, ({String name, String? parentId})>{};
  final referencedParents = <String>{};
  for (final node in nodes) {
    final parentId = readJsonString(node, const ['parent_id', 'parentId']);
    if (parentId != null &&
        parentId.toLowerCase() != 'root' &&
        parentId.isNotEmpty) {
      referencedParents.add(parentId);
    }
  }

  for (final node in nodes) {
    final id = readJsonString(node, const ['id']);
    final host = readJsonString(node, const ['host', 'hostname', 'ip']);
    final name = readJsonString(node, const ['name', 'title', 'label']);
    final connType = _readFinalShellType(node);
    final isFolder =
        id != null &&
        name != null &&
        (host == null || host.isEmpty) &&
        (referencedParents.contains(id) ||
            connType == 0 ||
            node['isFolder'] == true ||
            node['type'] == 'folder');
    if (isFolder) {
      final parentId = readJsonString(node, const ['parent_id', 'parentId']);
      folders[id] = (
        name: sanitizeDisplayName(name, id),
        parentId: parentId != null && parentId.toLowerCase() == 'root'
            ? null
            : parentId,
      );
    }
  }

  List<String> resolveFolderPath(Map<String, Object?> node) {
    final explicitGroup = readJsonString(node, const ['group', 'folder']);
    if (explicitGroup != null) {
      return normalizeFolderSegments([explicitGroup]);
    }
    final parent = readJsonString(node, const ['parent_id', 'parentId']);
    if (parent?.toLowerCase() == 'root') return const [];
    return importGroupPath(parent, (id) => folders[id]);
  }

  final batch = ImportBatch(SshImportSource.finalShell, localUsername);

  for (final node in nodes) {
    final rawHost = readJsonString(node, const ['host', 'hostname', 'ip']);
    if (rawHost == null || rawHost.isEmpty) continue;

    final connType = _readFinalShellType(node);
    if (connType != null && connType != 100) {
      batch.skippedNonSsh++;
      continue;
    }
    if (batch.skipProtocol(readJsonString(node, const ['protocol']))) continue;

    final keyPath = readJsonString(node, const [
      'key_path',
      'keyPath',
      'private_key_path',
      'privateKeyPath',
      'identityFile',
    ]);
    final password = readJsonRawString(node, const ['password']);
    final secretKeyId = readJsonString(node, const [
      'secret_key_id',
      'secretKeyId',
    ]);
    batch.add(
      batch.target(
        rawHost,
        name: readJsonString(node, const ['name', 'title', 'label']),
        username: readJsonString(node, const [
          'user_name',
          'userName',
          'username',
          'user',
        ]),
        port: readJsonPort(node, const ['port']),
        identityFiles: importKeyFiles(keyPath),
      ),
      folderPath: resolveFolderPath(node),
      note: readJsonString(node, const ['description', 'note', 'remark']) ?? '',
      encrypted:
          (password != null && password.trim().isNotEmpty) ||
          secretKeyId != null,
    );
  }
  return batch.preview();
}

int? _readFinalShellType(Map<String, Object?> node) {
  for (final key in const ['conection_type', 'connection_type', 'type']) {
    final value = node[key];
    if (value is int) return value;
    if (value is num) return value.toInt();
    if (value is String) {
      final parsed = int.tryParse(value.trim());
      if (parsed != null) return parsed;
    }
  }
  return null;
}
