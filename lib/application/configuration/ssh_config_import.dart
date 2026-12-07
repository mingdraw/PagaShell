import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../../domain/entities/host.dart';
import '../../domain/import/ssh_config_parser.dart';
import '../gateways/gateway_controller.dart';
import '../hosts/host_controller.dart';
import '../identities/identity_controller.dart';

enum SshImportConflict { skip, rename }

class SshConfigImport {
  const SshConfigImport({
    required this.hosts,
    required this.gateways,
    required this.identities,
    required this.home,
  });

  static const maxBytes = 256 * 1024;
  final HostController hosts;
  final GatewayController gateways;
  final IdentityController identities;
  final String? home;

  static Future<String> readLocalFile(String path) async {
    final file = File(path);
    // The selected file may be on a slow volume; keep stat off the UI isolate.
    // ignore: avoid_slow_async_io
    final stat = await file.stat();
    if (stat.type != FileSystemEntityType.file || stat.size > maxBytes) {
      throw const FormatException('not a regular file or too large');
    }
    final bytes = await file
        .openRead(0, maxBytes + 1)
        .expand((b) => b)
        .toList();
    if (bytes.length > maxBytes) throw const FormatException('file too large');
    return utf8.decode(bytes);
  }

  /// Check file metadata for the preview. Key contents are only read by save,
  /// after the user has opted in for the selected rows.
  Future<String?> findKey(SshConfigEndpoint endpoint) async {
    for (final identityFile in endpoint.identityFiles) {
      final path = _resolveKey(identityFile, endpoint);
      if (path == null) continue;
      // Preview may inspect many paths; keep file I/O asynchronous.
      // ignore: avoid_slow_async_io
      final stat = await File(path).stat();
      if (stat.type == FileSystemEntityType.file && stat.size <= maxBytes) {
        return path;
      }
    }
    return null;
  }

  String? _resolveKey(String value, SshConfigEndpoint endpoint) {
    if (value.contains('\u0000')) return null;
    final tokens = {
      '%': '%',
      'd': ?home,
      'h': endpoint.hostname,
      'n': endpoint.alias,
      'p': '${endpoint.port}',
      'r': endpoint.username,
    };
    var supported = true;
    var path = value.replaceAllMapped(RegExp(r'%(.)|%$'), (match) {
      final token = tokens[match[1]];
      if (token == null) supported = false;
      return token ?? '';
    });
    if (!supported) return null;
    if (path.startsWith('~/') ||
        (Platform.isWindows && path.startsWith('~\\'))) {
      final directory = home;
      if (directory == null) return null;
      path = p.join(directory, path.substring(2));
    }
    if (!p.isAbsolute(path) ||
        path.startsWith('//') ||
        path.startsWith(r'\\')) {
      return null;
    }
    return p.normalize(path);
  }

  Future<SshImportResult> save({
    required Iterable<SshConfigEntry> selected,
    required String? folderId,
    required SshImportConflict conflict,
    required Map<SshConfigEndpoint, String> approvedKeys,
  }) async {
    final existingHosts = await hosts.loadAll();
    final hostNames = existingHosts
        .where((host) => host.folderId == folderId)
        .map((host) => host.name.toLowerCase())
        .toSet();
    final existingGateways = await gateways.loadAll();
    final gatewayNames = existingGateways
        .where((host) => host.folderId == null)
        .map((host) => host.name.toLowerCase())
        .toSet();
    final savedGateways = <(String, String?, String?), String>{};
    final stamp = DateTime.now().microsecondsSinceEpoch;
    var sequence = 0;
    var imported = 0;
    var skipped = 0;
    var failed = 0;
    var failedKeys = 0;

    Future<String?> saveKey(SshConfigEndpoint endpoint, String name) async {
      final path = approvedKeys[endpoint];
      if (path == null) return null;
      try {
        final key = await readLocalFile(path);
        var identityName = '$name · OpenSSH';
        var suffix = 2;
        while (identities.isNameTaken(identityName)) {
          identityName = '$name · OpenSSH (${suffix++})';
        }
        return (await identities.saveWithPrivateKey(
          name: identityName,
          username: endpoint.username,
          privateKey: key,
        )).id;
      } on Object {
        // Never log key contents or exceptions returned by a key decoder.
        failedKeys++;
        return null;
      }
    }

    Future<void> removeUnused(Future<void> Function() remove) async {
      try {
        await remove();
      } on Object {
        // A concurrent reference or unavailable vault may prevent cleanup.
        // The failed row remains visible in the final import result.
      }
    }

    for (final entry in selected) {
      final endpoint = entry.endpoint;
      if (entry.issue != null || endpoint == null) {
        skipped++;
        continue;
      }
      final alias = entry.alias;
      if (hostNames.contains(alias.toLowerCase()) &&
          conflict == SshImportConflict.skip) {
        skipped++;
        continue;
      }
      final name = _uniqueName(alias, hostNames);
      String? parentGatewayId;
      final createdGateways = <({String id, String nameLower})>[];
      final createdIdentityIds = <String>[];
      final pendingCacheEntries = <((String, String?, String?), String)>[];
      try {
        for (final jump in entry.jumps) {
          final keyPath = approvedKeys[jump];
          final cacheKey = (jump.address, keyPath, parentGatewayId);
          var hopGatewayId = savedGateways[cacheKey];
          if (hopGatewayId == null && keyPath == null) {
            hopGatewayId = existingGateways
                .where(
                  (host) =>
                      host.gatewayType == GatewayType.ssh &&
                      host.gatewayId == parentGatewayId &&
                      host.name == jump.alias &&
                      host.hostname == jump.hostname &&
                      host.port == jump.port &&
                      host.username == jump.username,
                )
                .firstOrNull
                ?.id;
          }
          if (hopGatewayId == null) {
            final gatewayName = _uniqueName(jump.alias, gatewayNames);
            final newGatewayKey = await saveKey(jump, gatewayName);
            if (newGatewayKey != null) {
              createdIdentityIds.add(newGatewayKey);
            }
            final gateway = Host(
              id: 'gateway-ssh-import-$stamp-${sequence++}',
              name: gatewayName,
              hostname: jump.hostname,
              port: jump.port,
              username: jump.username,
              identityId: newGatewayKey,
              gatewayId: parentGatewayId,
            );
            await gateways.save(gateway);
            final nameLower = gatewayName.toLowerCase();
            gatewayNames.add(nameLower);
            createdGateways.add((id: gateway.id, nameLower: nameLower));
            hopGatewayId = gateway.id;
          }
          pendingCacheEntries.add((cacheKey, hopGatewayId));
          parentGatewayId = hopGatewayId;
        }
        final newHostKey = await saveKey(endpoint, name);
        if (newHostKey != null) {
          createdIdentityIds.add(newHostKey);
        }
        await hosts.save(
          Host(
            id: 'host-ssh-import-$stamp-${sequence++}',
            name: name,
            hostname: endpoint.hostname,
            port: endpoint.port,
            username: endpoint.username,
            folderId: folderId,
            identityId: newHostKey,
            gatewayId: parentGatewayId,
          ),
        );
        for (final (cacheKey, id) in pendingCacheEntries) {
          savedGateways[cacheKey] = id;
        }
        hostNames.add(name.toLowerCase());
        imported++;
      } on Object {
        for (final created in createdGateways.reversed) {
          var removed = false;
          await removeUnused(() async {
            await gateways.remove(created.id);
            removed = true;
          });
          if (removed) {
            gatewayNames.remove(created.nameLower);
          }
        }
        for (final id in createdIdentityIds.reversed) {
          await removeUnused(() => identities.remove(id));
        }
        failed++;
      }
    }
    return SshImportResult(imported, skipped, failed, failedKeys);
  }

  static String _uniqueName(String name, Set<String> taken) {
    var candidate = name;
    var suffix = 2;
    while (taken.contains(candidate.toLowerCase())) {
      candidate = '$name (${suffix++})';
    }
    return candidate;
  }
}

class SshImportResult {
  const SshImportResult(
    this.imported,
    this.skipped,
    this.failed,
    this.failedKeys,
  );
  final int imported;
  final int skipped;
  final int failed;
  final int failedKeys;
}
