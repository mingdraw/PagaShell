import 'dart:convert';

import '../../gateways/gateway_chain.dart';
import '../config_text_decoder.dart';
import '../ssh_tool_import.dart';
import 'parser_helpers.dart';

SshToolImportPreview parseTermiusOrTableImport(
  List<ImportedConfigFile> files, {
  required SshImportSource source,
  required String localUsername,
}) {
  final entries = <ImportedServiceEntry>[];
  var skippedNonSsh = 0;

  for (final file in files) {
    final text = decodeConfigText(file.bytes).trim();
    if (text.isEmpty) continue;
    if (text.startsWith('{') || text.startsWith('[')) {
      final chunk = _parseHostJson(
        text,
        source: source,
        localUsername: localUsername,
        currentCount: entries.length,
      );
      entries.addAll(chunk.entries);
      skippedNonSsh += chunk.skippedNonSsh;
    } else {
      final chunk = _parseHostCsv(
        text,
        source: source,
        localUsername: localUsername,
        currentCount: entries.length,
      );
      entries.addAll(chunk.entries);
      skippedNonSsh += chunk.skippedNonSsh;
    }
  }

  return SshToolImportPreview(
    detectedSource: source,
    entries: List.unmodifiable(entries),
    skippedNonSshCount: skippedNonSsh,
  );
}

class _TableChunk {
  const _TableChunk(this.entries, this.skippedNonSsh);
  final List<ImportedServiceEntry> entries;
  final int skippedNonSsh;
}

_TableChunk _parseHostCsv(
  String text, {
  required SshImportSource source,
  required String localUsername,
  required int currentCount,
}) {
  final rows = parseCsvRows(text);
  if (rows.length < 2) return const _TableChunk([], 0);
  final headers = rows.first.map(_normalizeHeader).toList();

  int findColumn(List<String> candidates) {
    for (final candidate in candidates) {
      final index = headers.indexOf(candidate);
      if (index >= 0) return index;
    }
    return -1;
  }

  final nameCol = findColumn(const [
    'label',
    'name',
    'title',
    'alias',
    'session',
    'sessionname',
    '名称',
    '主机名',
    '别名',
  ]);
  final hostCol = findColumn(const [
    'hostname/ip',
    'hostname',
    'host',
    'ip',
    'address',
    'server',
    '地址',
    '主机地址',
    'ip地址',
  ]);
  final portCol = findColumn(const ['port', '端口']);
  final userCol = findColumn(const ['username', 'user', '用户名', '账号']);
  final passwordCol = findColumn(const ['password', 'pass', '密码']);
  final groupCol = findColumn(const [
    'groups',
    'group',
    'folder',
    'folders',
    '分组',
    '文件夹',
  ]);
  final protocolCol = findColumn(const ['protocol', 'type', '协议']);
  final tagsCol = findColumn(const ['tags', 'tag', '标签']);
  final noteCol = findColumn(const [
    'note',
    'notes',
    'description',
    'comment',
    'remark',
    '备注',
  ]);
  final keyCol = findColumn(const [
    'identityfile',
    'privatekey',
    'privatekeypath',
    'keypath',
    'key',
    '私钥',
  ]);
  final jumpCol = findColumn(const ['jumphost', 'jump', 'proxyjump', '跳板机']);

  if (hostCol < 0) return const _TableChunk([], 0);

  String cell(List<String> row, int col) =>
      col >= 0 && col < row.length ? row[col].trim() : '';

  String rawCell(List<String> row, int col) =>
      col >= 0 && col < row.length ? row[col] : '';

  final entries = <ImportedServiceEntry>[];
  var skippedNonSsh = 0;

  for (var i = 1; i < rows.length; i++) {
    final row = rows[i];
    final protocol = cell(row, protocolCol).toLowerCase();
    if (protocol.isNotEmpty && !const {'ssh', 'sftp'}.contains(protocol)) {
      skippedNonSsh++;
      continue;
    }
    final rawHost = cell(row, hostCol);
    final rawName = cell(row, nameCol);
    if (rawHost.isEmpty && rawName.isEmpty) continue;

    enforceEntryCap(currentCount + entries.length);
    final spec = parseHostSpec(rawHost);
    final host = spec?.host ?? rawHost;
    final portText = cell(row, portCol);
    final port = portText.isNotEmpty
        ? (int.tryParse(portText) ?? -1)
        : (spec?.port ?? 22);
    final userCell = cell(row, userCol);
    final user = userCell.isNotEmpty ? userCell : (spec?.user ?? localUsername);
    final name = sanitizeDisplayName(
      rawName.isNotEmpty ? rawName : host,
      host.isEmpty ? 'Host' : host,
    );
    final groupText = cell(row, groupCol);
    final folderPath = groupText.isEmpty
        ? const <String>[]
        : normalizeFolderSegments([groupText]);
    final tagsText = cell(row, tagsCol);
    final tags = tagsText.isEmpty
        ? const <String>[]
        : tagsText
              .split(RegExp(r'[,;|]+'))
              .map((s) => s.trim())
              .where((s) => s.isNotEmpty)
              .toList();
    final note = cell(row, noteCol);
    final keyRaw = rawCell(row, keyCol).trim();
    final inlineKey = looksLikeInlinePrivateKey(keyRaw) ? keyRaw : null;
    final keyFiles = inlineKey == null && looksLikeFilePath(keyRaw)
        ? [normalizeKeyFilePath(keyRaw)]
        : const <String>[];
    final password = rawCell(row, passwordCol);

    final endpoint = ImportedEndpoint.tryCreate(
      alias: name,
      hostname: host,
      username: user,
      port: port,
      identityFiles: keyFiles,
      inlinePrivateKey: inlineKey,
    );

    var jumps = const <ImportedEndpoint>[];
    ImportedServiceIssue? issue = endpoint == null
        ? ImportedServiceIssue.invalidEndpoint
        : null;
    final jumpRaw = cell(row, jumpCol);
    if (issue == null &&
        jumpRaw.isNotEmpty &&
        jumpRaw.toLowerCase() != 'none') {
      final parts = jumpRaw.split(',');
      if (parts.length > maxGatewayChainLength) {
        issue = ImportedServiceIssue.unsupportedProxy;
      } else {
        final parsedJumps = <ImportedEndpoint>[];
        for (final part in parts) {
          final gwSpec = parseHostSpec(part.trim());
          final hop = gwSpec == null
              ? null
              : ImportedEndpoint.tryCreate(
                  alias: gwSpec.host,
                  hostname: gwSpec.host,
                  username: gwSpec.user ?? localUsername,
                  port: gwSpec.port ?? 22,
                );
          if (hop == null) {
            issue = ImportedServiceIssue.unsupportedProxy;
            break;
          }
          parsedJumps.add(hop);
        }
        if (issue == null) {
          jumps = parsedJumps;
        }
      }
    }

    entries.add(
      ImportedServiceEntry(
        name: name,
        source: source,
        endpoint: endpoint,
        jumps: jumps,
        folderPath: folderPath,
        note: note,
        tags: List.unmodifiable(tags),
        plaintextPassword: password.isNotEmpty ? password : null,
        issue: issue,
      ),
    );
  }

  return _TableChunk(entries, skippedNonSsh);
}

_TableChunk _parseHostJson(
  String text, {
  required SshImportSource source,
  required String localUsername,
  required int currentCount,
}) {
  final Object? decoded = jsonDecode(text);
  final root = asJsonMap(decoded);
  final groupsById = <String, ({String name, String? parentId})>{};

  if (root != null) {
    final groupList = asJsonList(root['groups'] ?? root['folders']);
    if (groupList != null) {
      for (final item in groupList) {
        final map = asJsonMap(item);
        if (map == null) continue;
        final id = readJsonString(map, const ['id']);
        final name = readJsonString(map, const ['label', 'name', 'title']);
        if (id != null && name != null) {
          groupsById[id] = (
            name: sanitizeDisplayName(name, id),
            parentId: readJsonString(map, const ['parentId', 'parent_id']),
          );
        }
      }
    }
  }

  final extractedList = decoded is List<Object?>
      ? decoded
      : asJsonList(
          root?['hosts'] ??
              root?['servers'] ??
              root?['sessions'] ??
              root?['connections'] ??
              root?['items'],
        );
  final rawList =
      extractedList ??
      (root != null &&
              readJsonString(root, const [
                    'host',
                    'hostname',
                    'address',
                    'ip',
                    'server',
                  ]) !=
                  null
          ? <Object?>[root]
          : null);
  if (rawList == null) return const _TableChunk([], 0);

  List<String> resolveFolder(Map<String, Object?> item) {
    final explicit = readJsonString(item, const [
      'group',
      'groups',
      'folder',
      'folderPath',
    ]);
    if (explicit != null) {
      final byId = groupsById[explicit];
      if (byId == null) return normalizeFolderSegments([explicit]);
      return _walkGroupChain(explicit, groupsById);
    }
    final groupId = readJsonString(item, const ['groupId', 'folderId']);
    if (groupId != null && groupsById.containsKey(groupId)) {
      return _walkGroupChain(groupId, groupsById);
    }
    return const [];
  }

  final entries = <ImportedServiceEntry>[];
  var skippedNonSsh = 0;

  for (final element in rawList) {
    final item = asJsonMap(element);
    if (item == null) continue;
    final protocol = (readJsonString(item, const ['protocol', 'type']) ?? '')
        .toLowerCase();
    if (protocol.isNotEmpty && !const {'ssh', 'sftp'}.contains(protocol)) {
      skippedNonSsh++;
      continue;
    }
    final rawHost =
        readJsonString(item, const [
          'host',
          'hostname',
          'address',
          'ip',
          'server',
        ]) ??
        '';
    final rawName = readJsonString(item, const [
      'label',
      'name',
      'title',
      'alias',
    ]);
    if (rawHost.isEmpty && (rawName == null || rawName.isEmpty)) continue;

    enforceEntryCap(currentCount + entries.length);
    final spec = parseHostSpec(rawHost);
    final host = spec?.host ?? rawHost;
    final port = readJsonPort(item, const ['port']) ?? spec?.port ?? 22;
    final user =
        readJsonString(item, const ['username', 'user', 'userName']) ??
        spec?.user ??
        localUsername;
    final name = sanitizeDisplayName(
      rawName ?? host,
      host.isEmpty ? 'Host' : host,
    );
    final note =
        readJsonString(item, const [
          'note',
          'notes',
          'description',
          'remark',
        ]) ??
        '';
    final tags = readJsonStringList(item, const ['tags']);
    final password = readJsonRawString(item, const ['password']);
    final keyPath = readJsonString(item, const [
      'identityFile',
      'privateKeyPath',
      'keyPath',
      'key_path',
    ]);
    final rawPrivateKey = readJsonRawString(item, const ['privateKey']);
    final inlineKey =
        rawPrivateKey != null && looksLikeInlinePrivateKey(rawPrivateKey)
        ? rawPrivateKey
        : null;
    final identityFiles = <String>[
      if (keyPath != null && looksLikeFilePath(keyPath))
        normalizeKeyFilePath(keyPath),
      if (rawPrivateKey != null &&
          inlineKey == null &&
          looksLikeFilePath(rawPrivateKey))
        normalizeKeyFilePath(rawPrivateKey),
    ];

    final endpoint = ImportedEndpoint.tryCreate(
      alias: name,
      hostname: host,
      username: user,
      port: port,
      identityFiles: identityFiles,
      inlinePrivateKey: inlineKey,
    );

    entries.add(
      ImportedServiceEntry(
        name: name,
        source: source,
        endpoint: endpoint,
        folderPath: resolveFolder(item),
        note: note,
        tags: List.unmodifiable(tags),
        plaintextPassword: password != null && password.isNotEmpty
            ? password
            : null,
        issue: endpoint == null ? ImportedServiceIssue.invalidEndpoint : null,
      ),
    );
  }

  return _TableChunk(entries, skippedNonSsh);
}

List<String> _walkGroupChain(
  String id,
  Map<String, ({String name, String? parentId})> groups,
) {
  final chain = <String>[];
  final visited = <String>{};
  String? current = id;
  while (current != null && visited.add(current)) {
    final group = groups[current];
    if (group == null) break;
    chain.insert(0, group.name);
    current = group.parentId;
  }
  return List.unmodifiable(chain);
}

String _normalizeHeader(String header) =>
    header.trim().toLowerCase().replaceAll(RegExp(r'[\s_-]+'), '');
