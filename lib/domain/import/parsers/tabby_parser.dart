import 'package:yaml/yaml.dart';

import '../../gateways/gateway_chain.dart';
import '../config_text_decoder.dart';
import '../ssh_tool_import.dart';
import 'import_batch.dart';
import 'parser_helpers.dart';

SshToolImportPreview parseTabbyImport(
  List<ImportedConfigFile> files, {
  required String localUsername,
}) {
  final groups = <String, ({String name, String? parentId})>{};
  final rawProfiles = <_RawTabbyProfile>[];
  final batch = ImportBatch(SshImportSource.tabby, localUsername);
  void addProfiles(Object? raw, {required bool legacy}) {
    for (final profile in jsonObjects(raw)) {
      final type =
          (readJsonString(profile, const ['type']) ?? (legacy ? 'ssh' : ''))
              .toLowerCase();
      if (type != 'ssh') {
        if (type.isNotEmpty) batch.skippedNonSsh++;
        continue;
      }
      final parsed = _extractTabbyProfile(
        profile,
        isLegacy: legacy,
        batch: batch,
      );
      if (parsed != null) rawProfiles.add(parsed);
    }
  }

  for (final file in files) {
    final text = decodeConfigText(file.bytes).trim();
    if (text.isEmpty) continue;
    final Object? loaded = loadYaml(text);
    final root = asJsonMap(_yamlToDart(loaded));
    if (root == null) continue;

    for (final groupMap in jsonObjects(root['groups'])) {
      final id = readJsonString(groupMap, const ['id']);
      final name = readJsonString(groupMap, const ['name']);
      if (id != null && name != null) {
        groups[id] = (
          name: sanitizeDisplayName(name, id),
          parentId: readJsonString(groupMap, const ['parent', 'parentId']),
        );
      }
    }
    addProfiles(root['profiles'], legacy: false);
    addProfiles(asJsonMap(root['ssh'])?['profiles'], legacy: true);
  }

  List<String> resolveGroupPath(String? rawGroup) {
    final trimmed = rawGroup?.trim() ?? '';
    if (trimmed.isEmpty) return const [];
    if (!groups.containsKey(trimmed)) {
      return normalizeFolderSegments([trimmed]);
    }
    return importGroupPath(trimmed, (id) => groups[id]);
  }

  final byId = <String, _RawTabbyProfile>{};
  final byName = <String, _RawTabbyProfile>{};
  for (final profile in rawProfiles) {
    if (profile.id != null) byId[profile.id!.toLowerCase()] = profile;
    byName.putIfAbsent(profile.target.name.toLowerCase(), () => profile);
  }

  List<ImportedEndpoint>? resolveTabbyJumps(_RawTabbyProfile start) {
    final reversed = <ImportedEndpoint>[];
    final visited = <_RawTabbyProfile>{start};
    var currentRef = start.jumpHost?.trim();
    while (currentRef != null && currentRef.isNotEmpty) {
      if (reversed.length >= maxGatewayChainLength) return null;
      final lowerRef = currentRef.toLowerCase();
      final profile = byId[lowerRef] ?? byName[lowerRef];
      if (profile != null) {
        final endpoint = profile.target.endpoint;
        if (!visited.add(profile) || endpoint == null) return null;
        reversed.add(endpoint);
        currentRef = profile.jumpHost?.trim();
      } else {
        final hops = importJumpHosts(
          currentRef,
          localUsername,
          used: reversed.length,
        );
        if (hops == null) return null;
        reversed.addAll(hops.reversed);
        break;
      }
    }
    return reversed.reversed.toList(growable: false);
  }

  for (final profile in rawProfiles) {
    batch.add(
      profile.target,
      folderPath: resolveGroupPath(profile.group),
      jumps: profile.jumpHost == null ? null : () => resolveTabbyJumps(profile),
    );
  }
  return batch.preview();
}

class const _RawTabbyProfile(
  final ImportTarget target,
  final String? id,
  final String? group,
  final String? jumpHost,
);

_RawTabbyProfile? _extractTabbyProfile(
  Map<String, Object?> profile, {
  required bool isLegacy,
  required ImportBatch batch,
}) {
  final options = asJsonMap(profile['options']) ?? (isLegacy ? profile : null);
  if (options == null) return null;
  final rawKeys = readJsonStringList(options, const [
    'privateKeys',
    'privateKey',
  ]);
  return _RawTabbyProfile(
    batch.target(
      readJsonString(options, const ['host', 'hostname']) ?? '',
      name: readJsonString(profile, const ['name']),
      fallback: 'Tabby',
      username: readJsonString(options, const ['user', 'username']),
      port: readJsonPort(options, const ['port']),
      identityFiles: [
        for (final rawKey in rawKeys)
          if (looksLikeFilePath(rawKey)) normalizeKeyFilePath(rawKey),
      ],
    ),
    readJsonString(profile, const ['id']),
    readJsonString(profile, const ['group']),
    readJsonString(options, const ['jumpHost']),
  );
}

Object? _yamlToDart(Object? value) {
  if (value is YamlMap) {
    final map = <String, Object?>{};
    for (final entry in value.nodes.entries) {
      final key = entry.key is YamlScalar
          ? (entry.key as YamlScalar).value
          : entry.key;
      if (key != null) {
        map['$key'] = _yamlToDart(entry.value.value);
      }
    }
    return map;
  }
  if (value is YamlList) {
    return [for (final item in value.nodes) _yamlToDart(item.value)];
  }
  return value;
}
