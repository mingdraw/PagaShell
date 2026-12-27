import 'dart:convert';

import '../config_text_decoder.dart';
import '../ssh_tool_import.dart';
import 'import_batch.dart';
import 'parser_helpers.dart';

SshToolImportPreview parseTermiusOrTableImport(
  List<ImportedConfigFile> files, {
  required SshImportSource source,
  required String localUsername,
}) {
  final batch = ImportBatch(source, localUsername);
  for (final file in files) {
    final text = decodeConfigText(file.bytes).trim();
    if (text.isEmpty) continue;
    if (text.startsWith('{') || text.startsWith('[')) {
      _parseHostJson(text, batch);
    } else {
      _parseHostCsv(text, batch);
    }
  }
  return batch.preview();
}

void _parseHostCsv(String text, ImportBatch batch) {
  final rows = parseCsvRows(text);
  if (rows.length < 2) return;
  final headers = rows.first.map(_normalizeHeader).toList();

  int findColumn(List<String> candidates) => candidates
      .map(headers.indexOf)
      .firstWhere((index) => index >= 0, orElse: () => -1);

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

  if (hostCol < 0) return;
  String rawCell(List<String> row, int col) =>
      col >= 0 && col < row.length ? row[col] : '';
  String cell(List<String> row, int col) => rawCell(row, col).trim();

  for (final row in rows.skip(1)) {
    if (batch.skipProtocol(cell(row, protocolCol))) continue;
    final rawHost = cell(row, hostCol);
    final rawName = cell(row, nameCol);
    if (rawHost.isEmpty && rawName.isEmpty) continue;

    final groupText = cell(row, groupCol);
    final tagsText = cell(row, tagsCol);
    final tags = tagsText.isEmpty
        ? const <String>[]
        : tagsText
              .split(RegExp(r'[,;|]+'))
              .map((s) => s.trim())
              .where((s) => s.isNotEmpty);
    final password = rawCell(row, passwordCol);
    final jump = cell(row, jumpCol);
    batch.add(
      batch.target(
        rawHost,
        name: rawName,
        fallback: 'Host',
        username: cell(row, userCol),
        port: importPort(cell(row, portCol)),
        privateKey: cell(row, keyCol),
      ),
      folderPath: groupText.isEmpty
          ? const []
          : normalizeFolderSegments([groupText]),
      note: cell(row, noteCol),
      tags: List.unmodifiable(tags),
      plaintextPassword: password.isNotEmpty ? password : null,
      jumps: jump.isEmpty || jump.toLowerCase() == 'none'
          ? null
          : () => importJumpHosts(jump, batch.localUsername),
    );
  }
}

void _parseHostJson(String text, ImportBatch batch) {
  final Object? decoded = jsonDecode(text);
  final root = asJsonMap(decoded);
  final groupsById = <String, ({String name, String? parentId})>{};

  for (final map in jsonObjects(root?['groups'] ?? root?['folders'])) {
    final id = readJsonString(map, const ['id']);
    final name = readJsonString(map, const ['label', 'name', 'title']);
    if (id != null && name != null) {
      groupsById[id] = (
        name: sanitizeDisplayName(name, id),
        parentId: readJsonString(map, const ['parentId', 'parent_id']),
      );
    }
  }

  const hostFields = ['host', 'hostname', 'address', 'ip', 'server'];
  final hosts = jsonConnections(decoded, const [
    'hosts',
    'servers',
    'sessions',
    'connections',
    'items',
  ], singleHostFields: hostFields);

  List<String> resolveFolder(Map<String, Object?> item) {
    final explicit = readJsonString(item, const [
      'group',
      'groups',
      'folder',
      'folderPath',
    ]);
    if (explicit != null && !groupsById.containsKey(explicit)) {
      return normalizeFolderSegments([explicit]);
    }
    final id = explicit ?? readJsonString(item, const ['groupId', 'folderId']);
    if (id == null || !groupsById.containsKey(id)) return const [];
    return importGroupPath(id, (key) => groupsById[key]);
  }

  for (final item in hosts) {
    final protocol = readJsonString(item, const ['protocol', 'type']);
    if (batch.skipProtocol(protocol)) continue;
    final rawHost = readJsonString(item, hostFields) ?? '';
    final rawName = readJsonString(item, const [
      'label',
      'name',
      'title',
      'alias',
    ]);
    if (rawHost.isEmpty && rawName == null) continue;

    final keyPath = readJsonString(item, const [
      'identityFile',
      'privateKeyPath',
      'keyPath',
      'key_path',
    ]);
    batch.add(
      batch.target(
        rawHost,
        name: rawName,
        fallback: 'Host',
        username: readJsonString(item, const ['username', 'user', 'userName']),
        port: readJsonPort(item, const ['port']),
        identityFiles: importKeyFiles(keyPath),
        privateKey: readJsonRawString(item, const ['privateKey']),
      ),
      folderPath: resolveFolder(item),
      note:
          readJsonString(item, const [
            'note',
            'notes',
            'description',
            'remark',
          ]) ??
          '',
      tags: List.unmodifiable(readJsonStringList(item, const ['tags'])),
      plaintextPassword: readJsonRawString(item, const ['password']),
    );
  }
}

String _normalizeHeader(String header) =>
    header.trim().toLowerCase().replaceAll(RegExp(r'[\s_-]+'), '');
