import 'dart:convert';

import '../../gateways/gateway_chain.dart';
import '../config_text_decoder.dart';
import '../ssh_tool_import.dart';
import 'import_batch.dart';
import 'parser_helpers.dart';

SshToolImportPreview parseElectermImport(
  List<ImportedConfigFile> files, {
  required String localUsername,
}) {
  final bookmarks = <Map<String, Object?>>[];
  final groupNames = <String, String>{};
  final parentOfGroup = <String, String>{};
  final groupOfBookmark = <String, String>{};

  for (final file in files) {
    final text = decodeConfigText(file.bytes).trim();
    if (text.isEmpty) continue;
    final Object? decoded = jsonDecode(text);
    if (decoded is List<Object?>) {
      bookmarks.addAll(jsonObjects(decoded));
      continue;
    }
    final root = asJsonMap(decoded);
    if (root == null) continue;

    for (final map in jsonObjects(root['bookmarkGroups'])) {
      final id = readJsonString(map, const ['id']);
      final name = readJsonString(map, const ['title', 'name']);
      if (id == null || name == null) continue;
      groupNames[id] = sanitizeDisplayName(name, id);
      for (final childId in readJsonStringList(map, const [
        'bookmarkGroupIds',
      ])) {
        parentOfGroup[childId] = id;
      }
      for (final bookmarkId in readJsonStringList(map, const ['bookmarkIds'])) {
        groupOfBookmark[bookmarkId] = id;
      }
    }
    bookmarks.addAll(jsonObjects(root['bookmarks']));
  }

  List<String> resolveGroupPath(String? groupId) {
    if (groupId == null || groupId.isEmpty) return const [];
    return importGroupPath(groupId, (id) {
      final name = groupNames[id];
      return name == null ? null : (name: name, parentId: parentOfGroup[id]);
    });
  }

  final batch = ImportBatch(SshImportSource.electerm, localUsername);

  for (final bookmark in bookmarks) {
    final type = readJsonString(bookmark, const ['type', 'connectionType']);
    if (batch.skipProtocol(type)) continue;

    final id = readJsonString(bookmark, const ['id']);
    final rawHost = readJsonString(bookmark, const ['host', 'hostname']) ?? '';
    final keyPath = readJsonString(bookmark, const [
      'privateKeyPath',
      'keyPath',
    ]);
    final explicitGroup = readJsonString(bookmark, const ['group']);
    final folderPath = resolveGroupPath(
      explicitGroup ?? (id == null ? null : groupOfBookmark[id]),
    );
    batch.add(
      batch.target(
        rawHost,
        name: readJsonString(bookmark, const ['title', 'name']),
        username: readJsonString(bookmark, const ['username', 'user']),
        port: readJsonPort(bookmark, const ['port']),
        identityFiles: importKeyFiles(keyPath),
        privateKey: readJsonRawString(bookmark, const ['privateKey']),
        passphrase: readJsonRawString(bookmark, const ['passphrase']),
      ),
      folderPath: folderPath,
      note: readJsonString(bookmark, const ['description', 'note']) ?? '',
      plaintextPassword: readJsonRawString(bookmark, const ['password']),
      jumps: () => _parseHops(bookmark['connectionHoppings'], localUsername),
    );
  }
  return batch.preview();
}

List<ImportedEndpoint>? _parseHops(Object? raw, String localUsername) {
  if (raw == null) return const [];
  final items = asJsonList(raw);
  if (items == null || items.length > maxGatewayChainLength) return null;
  final hops = <ImportedEndpoint>[];
  for (final item in items) {
    final hop = asJsonMap(item);
    if (hop == null) return null;
    final host = readJsonString(hop, const ['host', 'hostname']) ?? '';
    final privateKey = readJsonRawString(hop, const ['privateKey']);
    // Electerm 的跳板地址与端口分开保存，不按目标主机的 URL 规则拆分。
    final endpoint = ImportedEndpoint.tryCreate(
      alias: host,
      hostname: host,
      username:
          readJsonString(hop, const ['username', 'user']) ?? localUsername,
      port: readJsonPort(hop, const ['port']) ?? 22,
      identityFiles: importKeyFiles(
        readJsonString(hop, const ['privateKeyPath']),
        normalize: false,
      ),
      inlinePrivateKey:
          privateKey != null && looksLikeInlinePrivateKey(privateKey)
          ? privateKey
          : null,
      inlinePassphrase: readJsonRawString(hop, const ['passphrase']),
    );
    if (endpoint == null) return null;
    hops.add(endpoint);
  }
  return hops;
}
