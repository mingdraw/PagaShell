import 'dart:convert';

import '../../gateways/gateway_chain.dart';
import '../config_text_decoder.dart';
import '../ssh_tool_import.dart';
import 'parser_helpers.dart';

SshToolImportPreview parseElectermImport(
  List<ImportedConfigFile> files, {
  required String localUsername,
}) {
  final bookmarks = <Map<String, Object?>>[];
  final groupById = <String, ({String name, List<String> childIds})>{};
  final parentOfGroup = <String, String>{};
  final groupOfBookmark = <String, String>{};

  for (final file in files) {
    final text = decodeConfigText(file.bytes).trim();
    if (text.isEmpty) continue;
    final Object? decoded = jsonDecode(text);
    if (decoded is List<Object?>) {
      for (final item in decoded) {
        final map = asJsonMap(item);
        if (map != null) bookmarks.add(map);
      }
      continue;
    }
    final root = asJsonMap(decoded);
    if (root == null) continue;

    final groups = asJsonList(root['bookmarkGroups']);
    if (groups != null) {
      for (final item in groups) {
        final map = asJsonMap(item);
        if (map == null) continue;
        final id = readJsonString(map, const ['id']);
        final name = readJsonString(map, const ['title', 'name']);
        if (id == null || name == null) continue;
        final childGroups = readJsonStringList(map, const ['bookmarkGroupIds']);
        for (final childId in childGroups) {
          parentOfGroup[childId] = id;
        }
        final bookmarkIds = readJsonStringList(map, const ['bookmarkIds']);
        for (final bookmarkId in bookmarkIds) {
          groupOfBookmark[bookmarkId] = id;
        }
        groupById[id] = (
          name: sanitizeDisplayName(name, id),
          childIds: childGroups,
        );
      }
    }

    final list = asJsonList(root['bookmarks']);
    if (list != null) {
      for (final item in list) {
        final map = asJsonMap(item);
        if (map != null) bookmarks.add(map);
      }
    }
  }

  List<String> resolveGroupPath(String? groupId) {
    if (groupId == null || groupId.isEmpty) return const [];
    final chain = <String>[];
    final visited = <String>{};
    String? current = groupId;
    while (current != null && current.isNotEmpty && visited.add(current)) {
      final group = groupById[current];
      if (group == null) break;
      chain.insert(0, group.name);
      current = parentOfGroup[current];
    }
    return List.unmodifiable(chain);
  }

  final entries = <ImportedServiceEntry>[];
  var skippedNonSsh = 0;

  for (final bookmark in bookmarks) {
    final type =
        (readJsonString(bookmark, const ['type', 'connectionType']) ?? '')
            .toLowerCase();
    if (type.isNotEmpty && !const {'ssh', 'sftp'}.contains(type)) {
      skippedNonSsh++;
      continue;
    }

    enforceEntryCap(entries.length);
    final id = readJsonString(bookmark, const ['id']);
    final rawHost = readJsonString(bookmark, const ['host', 'hostname']) ?? '';
    final spec = parseHostSpec(rawHost);
    final host = spec?.host ?? rawHost;
    final title = sanitizeDisplayName(
      readJsonString(bookmark, const ['title', 'name']) ?? host,
      host.isEmpty ? 'Electerm' : host,
    );
    final port = readJsonPort(bookmark, const ['port']) ?? spec?.port ?? 22;
    final user =
        readJsonString(bookmark, const ['username', 'user']) ??
        spec?.user ??
        localUsername;
    final note = readJsonString(bookmark, const ['description', 'note']) ?? '';
    final password = readJsonRawString(bookmark, const ['password']);
    final keyPath = readJsonString(bookmark, const [
      'privateKeyPath',
      'keyPath',
    ]);
    final rawInlineKey = readJsonRawString(bookmark, const ['privateKey']);
    final inlineKey =
        rawInlineKey != null && looksLikeInlinePrivateKey(rawInlineKey)
        ? rawInlineKey
        : null;
    final pathFromPrivateKey =
        rawInlineKey != null &&
            inlineKey == null &&
            looksLikeFilePath(rawInlineKey)
        ? rawInlineKey.trim()
        : null;
    final passphrase = readJsonRawString(bookmark, const ['passphrase']);

    final identityFiles = <String>[
      if (keyPath != null && looksLikeFilePath(keyPath))
        normalizeKeyFilePath(keyPath),
      if (pathFromPrivateKey != null) normalizeKeyFilePath(pathFromPrivateKey),
    ];

    final endpoint = ImportedEndpoint.tryCreate(
      alias: title,
      hostname: host,
      username: user,
      port: port,
      identityFiles: identityFiles,
      inlinePrivateKey: inlineKey,
      inlinePassphrase: passphrase,
    );

    var jumps = const <ImportedEndpoint>[];
    ImportedServiceIssue? issue = endpoint == null
        ? ImportedServiceIssue.invalidEndpoint
        : null;

    final rawHoppings = bookmark['connectionHoppings'];
    final hoppings = asJsonList(rawHoppings);
    if (issue == null && rawHoppings != null && hoppings == null) {
      issue = ImportedServiceIssue.unsupportedProxy;
    }
    if (issue == null && hoppings != null && hoppings.isNotEmpty) {
      if (hoppings.length > maxGatewayChainLength) {
        issue = ImportedServiceIssue.unsupportedProxy;
      } else {
        final parsedJumps = <ImportedEndpoint>[];
        for (final item in hoppings) {
          final hop = asJsonMap(item);
          if (hop == null) {
            issue = ImportedServiceIssue.unsupportedProxy;
            break;
          }
          final hopHost = readJsonString(hop, const ['host', 'hostname']) ?? '';
          final hopPort = readJsonPort(hop, const ['port']) ?? 22;
          final hopUser =
              readJsonString(hop, const ['username', 'user']) ?? localUsername;
          final hopKeyPath = readJsonString(hop, const ['privateKeyPath']);
          final hopRawKey = readJsonRawString(hop, const ['privateKey']);
          final hopInlineKey =
              hopRawKey != null && looksLikeInlinePrivateKey(hopRawKey)
              ? hopRawKey
              : null;
          final hopEndpoint = ImportedEndpoint.tryCreate(
            alias: hopHost,
            hostname: hopHost,
            username: hopUser,
            port: hopPort,
            identityFiles: hopKeyPath != null && looksLikeFilePath(hopKeyPath)
                ? [hopKeyPath]
                : const [],
            inlinePrivateKey: hopInlineKey,
            inlinePassphrase: readJsonRawString(hop, const ['passphrase']),
          );
          if (hopEndpoint == null) {
            issue = ImportedServiceIssue.unsupportedProxy;
            break;
          }
          parsedJumps.add(hopEndpoint);
        }
        if (issue == null) {
          jumps = parsedJumps;
        }
      }
    }

    final explicitGroup = readJsonString(bookmark, const ['group']);
    final folderPath = resolveGroupPath(
      explicitGroup ?? (id == null ? null : groupOfBookmark[id]),
    );

    entries.add(
      ImportedServiceEntry(
        name: title,
        source: SshImportSource.electerm,
        endpoint: endpoint,
        jumps: jumps,
        folderPath: folderPath,
        note: note,
        plaintextPassword: password != null && password.isNotEmpty
            ? password
            : null,
        issue: issue,
      ),
    );
  }

  return SshToolImportPreview(
    detectedSource: SshImportSource.electerm,
    entries: List.unmodifiable(entries),
    skippedNonSshCount: skippedNonSsh,
  );
}
