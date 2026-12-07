import 'package:yaml/yaml.dart';

import '../../gateways/gateway_chain.dart';
import '../config_text_decoder.dart';
import '../ssh_tool_import.dart';
import 'parser_helpers.dart';

SshToolImportPreview parseTabbyImport(
  List<ImportedConfigFile> files, {
  required String localUsername,
}) {
  final groups = <String, ({String name, String? parent})>{};
  final rawProfiles = <_RawTabbyProfile>[];
  var skippedNonSsh = 0;

  for (final file in files) {
    final text = decodeConfigText(file.bytes).trim();
    if (text.isEmpty) continue;
    final Object? loaded = loadYaml(text);
    final root = asJsonMap(_yamlToDart(loaded));
    if (root == null) continue;

    final groupsList = asJsonList(root['groups']);
    if (groupsList != null) {
      for (final item in groupsList) {
        final groupMap = asJsonMap(item);
        if (groupMap == null) continue;
        final id = readJsonString(groupMap, const ['id']);
        final name = readJsonString(groupMap, const ['name']);
        if (id != null && name != null) {
          groups[id] = (
            name: sanitizeDisplayName(name, id),
            parent: readJsonString(groupMap, const ['parent', 'parentId']),
          );
        }
      }
    }

    final topProfiles = asJsonList(root['profiles']);
    if (topProfiles != null) {
      for (final item in topProfiles) {
        final profile = asJsonMap(item);
        if (profile == null) continue;
        final type = (readJsonString(profile, const ['type']) ?? '')
            .toLowerCase();
        if (type != 'ssh') {
          if (type.isNotEmpty) skippedNonSsh++;
          continue;
        }
        final parsed = _extractTabbyProfile(
          profile,
          isLegacy: false,
          localUsername: localUsername,
        );
        if (parsed != null) rawProfiles.add(parsed);
      }
    }

    final sshSection = asJsonMap(root['ssh']);
    final legacyProfiles = asJsonList(sshSection?['profiles']);
    if (legacyProfiles != null) {
      for (final item in legacyProfiles) {
        final profile = asJsonMap(item);
        if (profile == null) continue;
        final type = (readJsonString(profile, const ['type']) ?? 'ssh')
            .toLowerCase();
        if (type != 'ssh') {
          skippedNonSsh++;
          continue;
        }
        final parsed = _extractTabbyProfile(
          profile,
          isLegacy: true,
          localUsername: localUsername,
        );
        if (parsed != null) rawProfiles.add(parsed);
      }
    }
  }

  List<String> resolveGroupPath(String? rawGroup) {
    final trimmed = rawGroup?.trim() ?? '';
    if (trimmed.isEmpty) return const [];
    if (!groups.containsKey(trimmed)) {
      return normalizeFolderSegments([trimmed]);
    }
    final chain = <String>[];
    final visited = <String>{};
    String? current = trimmed;
    while (current != null && current.isNotEmpty && visited.add(current)) {
      final group = groups[current];
      if (group == null) break;
      chain.insert(0, group.name);
      current = group.parent;
    }
    return List.unmodifiable(chain);
  }

  final byId = <String, _RawTabbyProfile>{};
  final byName = <String, _RawTabbyProfile>{};
  for (final profile in rawProfiles) {
    if (profile.id != null) byId[profile.id!.toLowerCase()] = profile;
    byName.putIfAbsent(profile.name.toLowerCase(), () => profile);
  }

  List<ImportedEndpoint>? resolveTabbyJumps(_RawTabbyProfile start) {
    final reversed = <ImportedEndpoint>[];
    final visited = <_RawTabbyProfile>{start};
    var currentRef = start.jumpHost?.trim();
    while (currentRef != null && currentRef.isNotEmpty) {
      if (reversed.length >= maxGatewayChainLength) return null;
      final lowerRef = currentRef.toLowerCase();
      final target = byId[lowerRef] ?? byName[lowerRef];
      if (target != null) {
        if (!visited.add(target) || target.endpoint == null) {
          return null;
        }
        reversed.add(target.endpoint!);
        currentRef = target.jumpHost?.trim();
      } else {
        final parts = currentRef.split(',');
        if (parts.length + reversed.length > maxGatewayChainLength) {
          return null;
        }
        final inlineHops = <ImportedEndpoint>[];
        for (final part in parts) {
          final spec = parseHostSpec(part.trim());
          final hop = spec == null
              ? null
              : ImportedEndpoint.tryCreate(
                  alias: spec.host,
                  hostname: spec.host,
                  username: spec.user ?? localUsername,
                  port: spec.port ?? 22,
                );
          if (hop == null) return null;
          inlineHops.add(hop);
        }
        for (var i = inlineHops.length - 1; i >= 0; i--) {
          reversed.add(inlineHops[i]);
        }
        break;
      }
    }
    return List.unmodifiable(reversed.reversed);
  }

  final entries = <ImportedServiceEntry>[];
  for (final profile in rawProfiles) {
    enforceEntryCap(entries.length);
    final folderPath = resolveGroupPath(profile.group);

    var jumps = const <ImportedEndpoint>[];
    ImportedServiceIssue? issue = profile.endpoint == null
        ? ImportedServiceIssue.invalidEndpoint
        : null;

    final jumpRef = profile.jumpHost?.trim();
    if (issue == null && jumpRef != null && jumpRef.isNotEmpty) {
      final resolved = resolveTabbyJumps(profile);
      if (resolved == null) {
        issue = ImportedServiceIssue.unsupportedProxy;
      } else {
        jumps = resolved;
      }
    }

    entries.add(
      ImportedServiceEntry(
        name: profile.name,
        source: SshImportSource.tabby,
        endpoint: profile.endpoint,
        jumps: jumps,
        folderPath: folderPath,
        issue: issue,
      ),
    );
  }

  return SshToolImportPreview(
    detectedSource: SshImportSource.tabby,
    entries: List.unmodifiable(entries),
    skippedNonSshCount: skippedNonSsh,
  );
}

class _RawTabbyProfile {
  const _RawTabbyProfile({
    required this.id,
    required this.name,
    required this.group,
    required this.endpoint,
    required this.jumpHost,
  });

  final String? id;
  final String name;
  final String? group;
  final ImportedEndpoint? endpoint;
  final String? jumpHost;
}

_RawTabbyProfile? _extractTabbyProfile(
  Map<String, Object?> profile, {
  required bool isLegacy,
  required String localUsername,
}) {
  final options = asJsonMap(profile['options']) ?? (isLegacy ? profile : null);
  if (options == null) return null;
  final id = readJsonString(profile, const ['id']);
  final rawHost = readJsonString(options, const ['host', 'hostname']) ?? '';
  final spec = parseHostSpec(rawHost);
  final host = spec?.host ?? rawHost;
  final rawName =
      readJsonString(profile, const ['name']) ??
      (host.isEmpty ? 'Tabby' : host);
  final name = sanitizeDisplayName(rawName, host.isEmpty ? 'Tabby' : host);
  final port = readJsonPort(options, const ['port']) ?? spec?.port ?? 22;
  final user =
      readJsonString(options, const ['user', 'username']) ??
      spec?.user ??
      localUsername;
  final group = readJsonString(profile, const ['group']);
  final jumpHost = readJsonString(options, const ['jumpHost']);

  final rawKeys = readJsonStringList(options, const [
    'privateKeys',
    'privateKey',
  ]);
  final identityFiles = [
    for (final rawKey in rawKeys)
      if (looksLikeFilePath(rawKey)) normalizeKeyFilePath(rawKey),
  ];

  final endpoint = ImportedEndpoint.tryCreate(
    alias: name,
    hostname: host,
    username: user,
    port: port,
    identityFiles: identityFiles,
  );

  return _RawTabbyProfile(
    id: id,
    name: name,
    group: group,
    endpoint: endpoint,
    jumpHost: jumpHost,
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
