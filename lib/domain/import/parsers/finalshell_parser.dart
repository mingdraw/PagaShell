import 'dart:convert';

import '../config_text_decoder.dart';
import '../ssh_tool_import.dart';
import 'parser_helpers.dart';

SshToolImportPreview parseFinalShellImport(
  List<ImportedConfigFile> files, {
  required String localUsername,
}) {
  final nodes = <Map<String, Object?>>[];
  var nonEmptyFileCount = 0;
  var decodedFileCount = 0;
  FormatException? lastJsonError;

  for (final file in files) {
    final text = decodeConfigText(file.bytes).trim();
    if (text.isEmpty) continue;
    nonEmptyFileCount++;
    try {
      final Object? decoded = jsonDecode(text);
      decodedFileCount++;
      if (decoded is List<Object?>) {
        for (final item in decoded) {
          final map = asJsonMap(item);
          if (map != null) nodes.add(map);
        }
      } else {
        final map = asJsonMap(decoded);
        if (map != null) {
          final nestedList = asJsonList(
            map['connections'] ?? map['hosts'] ?? map['list'] ?? map['items'],
          );
          if (nestedList != null) {
            for (final item in nestedList) {
              final nested = asJsonMap(item);
              if (nested != null) nodes.add(nested);
            }
          } else {
            nodes.add(map);
          }
        }
      }
    } on FormatException catch (e) {
      lastJsonError = e;
    }
  }

  if (nonEmptyFileCount > 0 && decodedFileCount == 0 && lastJsonError != null) {
    throw lastJsonError;
  }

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
    final chain = <String>[];
    final visited = <String>{};
    var currentParent = readJsonString(node, const ['parent_id', 'parentId']);
    while (currentParent != null &&
        currentParent.isNotEmpty &&
        currentParent.toLowerCase() != 'root' &&
        visited.add(currentParent)) {
      final folder = folders[currentParent];
      if (folder == null) break;
      chain.insert(0, folder.name);
      currentParent = folder.parentId;
    }
    return List.unmodifiable(chain);
  }

  final entries = <ImportedServiceEntry>[];
  var skippedNonSsh = 0;
  var hasEncryptedCreds = false;

  for (final node in nodes) {
    final rawHost = readJsonString(node, const ['host', 'hostname', 'ip']);
    if (rawHost == null || rawHost.isEmpty) continue;

    final connType = _readFinalShellType(node);
    final protocolStr =
        readJsonString(node, const ['protocol'])?.toLowerCase() ?? '';
    final isNonSsh =
        (connType != null && connType != 100) ||
        (protocolStr.isNotEmpty &&
            !const {'ssh', 'sftp'}.contains(protocolStr));
    if (isNonSsh) {
      skippedNonSsh++;
      continue;
    }

    enforceEntryCap(entries.length);
    final spec = parseHostSpec(rawHost);
    final host = spec?.host ?? rawHost;
    final name = sanitizeDisplayName(
      readJsonString(node, const ['name', 'title', 'label']) ?? host,
      host,
    );
    final port = readJsonPort(node, const ['port']) ?? spec?.port ?? 22;
    final username =
        readJsonString(node, const [
          'user_name',
          'userName',
          'username',
          'user',
        ]) ??
        spec?.user ??
        localUsername;
    final description =
        readJsonString(node, const ['description', 'note', 'remark']) ?? '';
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
    final hasSecret =
        (password != null && password.trim().isNotEmpty) || secretKeyId != null;
    if (hasSecret) hasEncryptedCreds = true;

    final endpoint = ImportedEndpoint.tryCreate(
      alias: name,
      hostname: host,
      username: username,
      port: port,
      identityFiles: keyPath != null && looksLikeFilePath(keyPath)
          ? [normalizeKeyFilePath(keyPath)]
          : const [],
    );

    entries.add(
      ImportedServiceEntry(
        name: name,
        source: SshImportSource.finalShell,
        endpoint: endpoint,
        folderPath: resolveFolderPath(node),
        note: description,
        hasEncryptedCredential: hasSecret,
        issue: endpoint == null ? ImportedServiceIssue.invalidEndpoint : null,
      ),
    );
  }

  return SshToolImportPreview(
    detectedSource: SshImportSource.finalShell,
    entries: List.unmodifiable(entries),
    skippedNonSshCount: skippedNonSsh,
    hasEncryptedCredentials: hasEncryptedCreds,
  );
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
