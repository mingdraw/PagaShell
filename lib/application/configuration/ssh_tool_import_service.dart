import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import '../../domain/entities/folder.dart';
import '../../domain/entities/host.dart';
import '../../domain/import/parsers/parser_helpers.dart';
import '../../domain/import/ssh_tool_import.dart';
import '../folders/folder_controller.dart';
import '../gateways/gateway_controller.dart';
import '../hosts/host_controller.dart';
import '../identities/identity_controller.dart';

enum SshImportConflict { skip, rename }

/// 预览复用一次读取的目录和同级名称；保存时重新从仓库建立索引。
class SshImportIndex {
  SshImportIndex(Iterable<Host> hosts, Iterable<Folder> folders) {
    for (final host in hosts) {
      (_names[host.folderId] ??= {}).add(host.name.toLowerCase());
    }
    for (final folder in folders) {
      _folders[(folder.parentId, folder.name)] = folder.id;
    }
  }

  final _names = <String?, Set<String>>{};
  final _folders = <(String?, String), String>{};

  bool hasConflict(
    ImportedServiceEntry entry, {
    required String? baseFolderId,
    required bool preserveFolders,
  }) {
    var current = baseFolderId;
    if (preserveFolders) {
      for (final segment in entry.folderPath) {
        final clean = segment.trim();
        if (clean.isEmpty) continue;
        current = _folders[(current, clean)];
        if (current == null) return false;
      }
    }
    return _names[current]?.contains(entry.name.toLowerCase()) ?? false;
  }
}

class SshToolImportService {
  const SshToolImportService({
    required this.hosts,
    required this.folders,
    required this.gateways,
    required this.identities,
    required this.home,
  });

  static const int maxFileBytes = 4 * 1024 * 1024;
  static const int maxArchiveBytes = 16 * 1024 * 1024;
  static const int maxKeyBytes = 1024 * 1024;
  static const int maxDirectoryFiles = 2048;
  static const int maxDirectoryDepth = 16;

  final HostController hosts;
  final FolderController folders;
  final GatewayController gateways;
  final IdentityController identities;
  final String? home;

  static Future<List<ImportedConfigFile>> readFiles(
    Iterable<String> paths,
  ) async {
    final result = <ImportedConfigFile>[];
    for (final rawPath in paths) {
      final path = rawPath.trim();
      if (path.isEmpty) continue;
      final file = File(path);
      // Selected files may live on a slow volume; keep stat off the UI isolate.
      // ignore: avoid_slow_async_io
      final stat = await file.stat();
      final ext = p.extension(path).toLowerCase();
      final limit = ext == '.xts' || ext == '.rtsz' || ext == '.zip'
          ? maxArchiveBytes
          : maxFileBytes;
      if (stat.type != FileSystemEntityType.file || stat.size > limit) {
        throw const FormatException('not a regular file or too large');
      }
      final bytes = await _readBoundedBytes(file, limit);
      result.add(
        ImportedConfigFile(relativePath: p.basename(path), bytes: bytes),
      );
    }
    return List.unmodifiable(result);
  }

  static Future<List<ImportedConfigFile>> readDirectory(
    String directoryPath, {
    SshImportSource source = SshImportSource.auto,
  }) async {
    final root = Directory(directoryPath);
    // Directory can live on a network volume; keep existence check async.
    // ignore: avoid_slow_async_io
    if (!await root.exists()) {
      throw const FormatException('directory does not exist');
    }

    final allowedExtensions = source.fileExtensions.toSet();
    final files = <ImportedConfigFile>[];
    final queue = Queue<(Directory, String, int)>()..add((root, '', 0));

    while (queue.isNotEmpty) {
      final (dir, prefix, depth) = queue.removeFirst();
      await for (final entity in dir.list(followLinks: false)) {
        // Check entity type asynchronously without following symlinks.
        // ignore: avoid_slow_async_io
        final stat = await entity.stat();
        if (stat.type == FileSystemEntityType.link) continue;
        final name = p.basename(entity.path);
        final rel = prefix.isEmpty ? name : '$prefix/$name';
        if (stat.type == FileSystemEntityType.directory) {
          if (depth + 1 <= maxDirectoryDepth) {
            queue.add((Directory(entity.path), rel, depth + 1));
          }
          continue;
        }
        if (stat.type != FileSystemEntityType.file) continue;
        if (!_matchesDirectoryCandidate(name, source, allowedExtensions)) {
          continue;
        }
        final ext = p.extension(name).toLowerCase();
        final limit = ext == '.xts' || ext == '.rtsz'
            ? maxArchiveBytes
            : maxFileBytes;
        if (stat.size > limit) continue;
        if (files.length >= maxDirectoryFiles) {
          throw const FormatException('too many files in directory');
        }
        final bytes = await _readBoundedBytes(File(entity.path), limit);
        files.add(ImportedConfigFile(relativePath: rel, bytes: bytes));
      }
    }

    files.sort((a, b) => a.relativePath.compareTo(b.relativePath));
    return List.unmodifiable(files);
  }

  static bool _matchesDirectoryCandidate(
    String fileName,
    SshImportSource source,
    Set<String> allowedExtensions,
  ) {
    final lower = fileName.toLowerCase();
    if (lower.startsWith('.')) return false;
    final dot = lower.lastIndexOf('.');
    final ext = dot > 0 && dot < lower.length - 1
        ? lower.substring(dot + 1)
        : '';
    if (allowedExtensions.contains(ext)) return true;
    if (source == SshImportSource.auto &&
        (lower == 'config' || lower == 'user.sessions')) {
      return true;
    }
    return false;
  }

  static Future<Uint8List> _readBoundedBytes(File file, int limit) async {
    final builder = BytesBuilder(copy: false);
    await for (final chunk in file.openRead(0, limit + 1)) {
      builder.add(chunk);
      if (builder.length > limit) {
        throw const FormatException('file too large');
      }
    }
    return builder.takeBytes();
  }

  Future<String?> initialDirectoryFor(SshImportSource source) async {
    final homeDir = home;
    if (homeDir == null || homeDir.isEmpty) return null;
    final candidates = <String>[
      ...switch (source) {
        SshImportSource.auto ||
        SshImportSource.openSsh => [p.join(homeDir, '.ssh')],
        SshImportSource.tabby => [
          if (Platform.isMacOS)
            p.join(homeDir, 'Library', 'Application Support', 'tabby')
          else if (Platform.isWindows)
            p.join(
              Platform.environment['APPDATA'] ??
                  p.join(homeDir, 'AppData', 'Roaming'),
              'Tabby',
            )
          else
            p.join(homeDir, '.config', 'tabby'),
        ],
        SshImportSource.finalShell => [
          if (Platform.isMacOS)
            p.join(homeDir, 'Library', 'FinalShell', 'conn')
          else ...[
            p.join(homeDir, '.finalshell', 'conn'),
            if (Platform.isWindows)
              p.join(
                Platform.environment['APPDATA'] ??
                    p.join(homeDir, 'AppData', 'Roaming'),
                'finalshell',
                'conn',
              ),
          ],
        ],
        SshImportSource.fileZilla => [
          if (Platform.isWindows)
            p.join(
              Platform.environment['APPDATA'] ??
                  p.join(homeDir, 'AppData', 'Roaming'),
              'FileZilla',
            )
          else
            p.join(homeDir, '.config', 'filezilla'),
        ],
        SshImportSource.remmina => [
          p.join(homeDir, '.local', 'share', 'remmina'),
          p.join(homeDir, '.remmina'),
        ],
        SshImportSource.secureCrt => [
          if (Platform.isMacOS)
            p.join(
              homeDir,
              'Library',
              'Application Support',
              'VanDyke',
              'SecureCRT',
              'Config',
              'Sessions',
            )
          else if (Platform.isWindows)
            p.join(
              Platform.environment['APPDATA'] ??
                  p.join(homeDir, 'AppData', 'Roaming'),
              'VanDyke',
              'Config',
              'Sessions',
            )
          else
            p.join(homeDir, '.vandyke', 'Config', 'Sessions'),
        ],
        SshImportSource.xshell => [
          if (Platform.isWindows)
            p.join(
              homeDir,
              'Documents',
              'NetSarang Computer',
              '7',
              'Xshell',
              'Sessions',
            ),
        ],
        _ => const <String>[],
      },
    ];
    for (final dir in candidates) {
      // Initial picker directory check runs asynchronously off the UI isolate.
      // ignore: avoid_slow_async_io
      if (await Directory(dir).exists()) return dir;
    }
    return homeDir;
  }

  /// Checks metadata for local key paths referenced by [endpoint] without
  /// reading key contents until the user confirms saving.
  Future<String?> findKey(
    ImportedEndpoint endpoint, {
    SshImportSource? source,
  }) async {
    final expandOpenSshTokens = source == SshImportSource.openSsh;
    for (final identityFile in endpoint.identityFiles) {
      final path = _resolveKey(
        identityFile,
        endpoint,
        expandOpenSshTokens: expandOpenSshTokens,
      );
      if (path == null) continue;
      try {
        // Preview may inspect many key candidates; keep stat asynchronous.
        // ignore: avoid_slow_async_io
        final stat = await File(path).stat();
        if (stat.type == FileSystemEntityType.file &&
            stat.size <= maxKeyBytes) {
          return path;
        }
      } on FileSystemException {
        // Ignore inaccessible or malformed key file paths during preview.
      }
    }
    return null;
  }

  String? _resolveKey(
    String value,
    ImportedEndpoint endpoint, {
    required bool expandOpenSshTokens,
  }) {
    if (value.contains('\u0000')) return null;
    var path = normalizeKeyFilePath(value);
    if (path.isEmpty) return null;

    if (home case final directory?) {
      path = path.replaceAllMapped(
        RegExp(r'^%USERPROFILE%(?=[/\\]|$)', caseSensitive: false),
        (_) => directory,
      );
      if (path == r'$HOME' || path.startsWith(r'$HOME/')) {
        path = '$directory${path.substring(5)}';
      }
    }

    if (Platform.isWindows && path.startsWith('_CurrentDrive_')) {
      final drive = home != null && home!.length >= 2 && home![1] == ':'
          ? home!.substring(0, 2)
          : 'C:';
      path = '$drive${path.substring('_CurrentDrive_'.length)}';
    }

    if (expandOpenSshTokens) {
      final tokens = {
        '%': '%',
        'd': ?home,
        'h': endpoint.hostname,
        'n': endpoint.alias,
        'p': '${endpoint.port}',
        'r': endpoint.username,
      };
      var supported = true;
      path = path.replaceAllMapped(RegExp(r'%(.)|%$'), (match) {
        final token = tokens[match[1]];
        if (token == null) supported = false;
        return token ?? '';
      });
      if (!supported) return null;
    }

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

  Future<SshToolImportResult> save({
    required Iterable<ImportedServiceEntry> selected,
    required String? baseFolderId,
    required bool preserveFolders,
    required SshImportConflict conflict,
    required Map<ImportedEndpoint, String> approvedKeyPaths,
    required bool importInlineKeys,
    required bool importPasswords,
  }) async {
    var index = SshImportIndex(
      await hosts.loadAll(),
      await folders.folderRepository.getAll(),
    );
    final entries = selected.toList(growable: false);
    final stamp = DateTime.now().microsecondsSinceEpoch;
    var sequence = 0;

    Host service(
      ImportedServiceEntry entry,
      String name,
      String? parent, {
      String? identityId,
      String? gatewayId,
    }) => Host(
      id: 'host-import-$stamp-${sequence++}',
      name: name,
      hostname: entry.endpoint!.hostname,
      port: entry.endpoint!.port,
      username: entry.endpoint!.username,
      note: entry.note,
      tags: entry.tags,
      folderId: parent,
      identityId: identityId,
      gatewayId: gatewayId,
    );

    final writer = hosts.batchWriter;
    if (writer != null &&
        entries.length > 1 &&
        !importPasswords &&
        !importInlineKeys &&
        approvedKeyPaths.isEmpty &&
        entries.every(
          (e) => e.jumps.isEmpty && (!preserveFolders || e.folderPath.isEmpty),
        )) {
      final names = {...?index._names[baseFolderId]};
      final batch = <Host>[];
      for (final entry in entries) {
        if (entry.issue != null || entry.endpoint == null) continue;
        if (conflict == SshImportConflict.skip &&
            names.contains(entry.name.toLowerCase())) {
          continue;
        }
        final name = _uniqueName(entry.name, names);
        names.add(name.toLowerCase());
        batch.add(service(entry, name, baseFolderId));
      }
      try {
        await writer.appendDirectServices(batch);
        return SshToolImportResult(
          imported: batch.length,
          skipped: entries.length - batch.length,
          failed: 0,
          failedKeys: 0,
          failedPasswords: 0,
          createdFolders: 0,
        );
      } on Object {
        // 整批已回滚。重读并发写入的名称，按逐项失败和重名规则重试。
        index = SshImportIndex(
          await hosts.loadAll(),
          await folders.folderRepository.getAll(),
        );
      }
    }
    final existingGateways = await gateways.loadAll();
    // 倒序建表使相同端点仍优先匹配仓库中的第一条。
    late final gatewayIndex = {
      for (final g in existingGateways.reversed)
        if (g.gatewayType == GatewayType.ssh)
          (g.gatewayId, g.name, g.hostname, g.port, g.username): g.id,
    };

    final gatewayNames = existingGateways
        .where((host) => host.folderId == null)
        .map((host) => host.name.toLowerCase())
        .toSet();
    final takenIdentityNames = identities.identities
        .map((identity) => identity.name.toLowerCase())
        .toSet();

    final savedGateways = <(String, String?, String?), String>{};
    var imported = 0;
    var skipped = 0;
    var failed = 0;
    var failedKeys = 0;
    var failedPasswords = 0;
    var createdFolders = 0;

    Future<String?> ensureFolderPath(List<String> segments) async {
      if (!preserveFolders || segments.isEmpty) return baseFolderId;
      var current = baseFolderId;
      for (final segment in segments) {
        final clean = segment.trim();
        if (clean.isEmpty) continue;
        final existing = index._folders[(current, clean)];
        if (existing != null) {
          current = existing;
          continue;
        }
        final created = await folders.treeRepository.saveFolder(
          Folder(
            id: 'fld-import-$stamp-${sequence++}',
            name: clean,
            parentId: current,
          ),
        );
        index._folders[(current, clean)] = created.id;
        createdFolders++;
        current = created.id;
      }
      return current;
    }

    Future<({String id, String nameLower})?> saveKey(
      ImportedEndpoint endpoint,
      String name,
      SshImportSource source,
    ) async {
      final path = approvedKeyPaths[endpoint];
      final inline = importInlineKeys ? endpoint.inlinePrivateKey : null;
      if (path == null && inline == null) return null;
      try {
        final keyContent = path != null
            ? utf8.decode(await _readBoundedBytes(File(path), maxKeyBytes))
            : inline!;
        final suffixLabel = source.shortImportTag;
        var identityName = '$name · $suffixLabel';
        var suffix = 2;
        while (takenIdentityNames.contains(identityName.toLowerCase()) ||
            identities.isNameTaken(identityName)) {
          identityName = '$name · $suffixLabel (${suffix++})';
        }
        final saved = await identities.saveWithPrivateKey(
          name: identityName,
          username: endpoint.username,
          privateKey: keyContent,
          passphrase: path == null ? endpoint.inlinePassphrase : null,
        );
        final nameLower = identityName.toLowerCase();
        takenIdentityNames.add(nameLower);
        return (id: saved.id, nameLower: nameLower);
      } on Object {
        // Never log key contents or decoder exceptions.
        failedKeys++;
        return null;
      }
    }

    Future<void> removeUnused(Future<void> Function() remove) async {
      try {
        await remove();
      } on Object {
        // Best-effort cleanup if vault or repository refuses removal.
      }
    }

    for (final entry in entries) {
      final endpoint = entry.endpoint;
      if (entry.issue != null || endpoint == null) {
        skipped++;
        continue;
      }

      String? targetFolderId;
      try {
        targetFolderId = await ensureFolderPath(entry.folderPath);
      } on Object {
        failed++;
        continue;
      }

      final folderNames = index._names[targetFolderId] ??= <String>{};
      if (folderNames.contains(entry.name.toLowerCase()) &&
          conflict == SshImportConflict.skip) {
        skipped++;
        continue;
      }

      final hostName = _uniqueName(entry.name, folderNames);
      String? parentGatewayId;
      final createdGateways = <({String id, String nameLower})>[];
      final createdIdentities = <({String id, String nameLower})>[];
      final pendingCacheEntries = <((String, String?, String?), String)>[];
      String? savedPasswordFor;

      try {
        for (final jump in entry.jumps) {
          final keyPath = approvedKeyPaths[jump];
          final inlineHint = importInlineKeys && jump.inlinePrivateKey != null
              ? 'inline:${jump.inlinePrivateKey}\u0000${jump.inlinePassphrase ?? ''}'
              : null;
          final cacheKeyPart = keyPath ?? inlineHint;
          final cacheKey = (jump.address, cacheKeyPart, parentGatewayId);
          var hopGatewayId = savedGateways[cacheKey];
          if (hopGatewayId == null && cacheKeyPart == null) {
            hopGatewayId =
                gatewayIndex[(
                  parentGatewayId,
                  jump.alias,
                  jump.hostname,
                  jump.port,
                  jump.username,
                )];
          }
          if (hopGatewayId == null) {
            final gwName = _uniqueName(jump.alias, gatewayNames);
            final newGatewayKey = await saveKey(jump, gwName, entry.source);
            if (newGatewayKey != null) {
              createdIdentities.add(newGatewayKey);
            }
            final gateway = Host(
              id: 'gateway-import-$stamp-${sequence++}',
              name: gwName,
              hostname: jump.hostname,
              port: jump.port,
              username: jump.username,
              identityId: newGatewayKey?.id,
              gatewayId: parentGatewayId,
            );
            await gateways.save(gateway);
            final nameLower = gwName.toLowerCase();
            gatewayNames.add(nameLower);
            createdGateways.add((id: gateway.id, nameLower: nameLower));
            hopGatewayId = gateway.id;
          }
          pendingCacheEntries.add((cacheKey, hopGatewayId));
          parentGatewayId = hopGatewayId;
        }

        final newHostKey = await saveKey(endpoint, hostName, entry.source);
        if (newHostKey != null) {
          createdIdentities.add(newHostKey);
        }
        final host = service(
          entry,
          hostName,
          targetFolderId,
          identityId: newHostKey?.id,
          gatewayId: parentGatewayId,
        );
        await hosts.save(host);

        final password = entry.plaintextPassword;
        if (importPasswords &&
            newHostKey == null &&
            password != null &&
            password.isNotEmpty) {
          try {
            await hosts.savePassword(host.id, password);
            savedPasswordFor = host.id;
          } on Object {
            failedPasswords++;
          }
        }

        for (final (cacheKey, id) in pendingCacheEntries) {
          savedGateways[cacheKey] = id;
        }
        folderNames.add(hostName.toLowerCase());
        imported++;
      } on Object {
        if (savedPasswordFor case final id?) {
          await removeUnused(() => hosts.clearPassword(id));
        }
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
        for (final created in createdIdentities.reversed) {
          var removed = false;
          await removeUnused(() async {
            await identities.remove(created.id);
            removed = true;
          });
          if (removed) {
            takenIdentityNames.remove(created.nameLower);
          }
        }
        failed++;
      }
    }

    return SshToolImportResult(
      imported: imported,
      skipped: skipped,
      failed: failed,
      failedKeys: failedKeys,
      failedPasswords: failedPasswords,
      createdFolders: createdFolders,
    );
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

extension on SshImportSource {
  String get shortImportTag => switch (this) {
    SshImportSource.auto || SshImportSource.openSsh => 'OpenSSH',
    SshImportSource.xshell => 'Xshell',
    SshImportSource.finalShell => 'FinalShell',
    SshImportSource.putty => 'PuTTY',
    SshImportSource.mobaxterm => 'MobaXterm',
    SshImportSource.termius => 'Termius',
    SshImportSource.tabby => 'Tabby',
    SshImportSource.royalTsx => 'Royal TSX',
    SshImportSource.secureCrt => 'SecureCRT',
    SshImportSource.windTerm => 'WindTerm',
    SshImportSource.electerm => 'Electerm',
    SshImportSource.fileZilla => 'FileZilla',
    SshImportSource.winScp => 'WinSCP',
    SshImportSource.mRemoteNg => 'mRemoteNG',
    SshImportSource.superPutty => 'SuperPuTTY',
    SshImportSource.remmina => 'Remmina',
    SshImportSource.genericTable => 'Imported',
  };
}

class SshToolImportResult {
  const SshToolImportResult({
    required this.imported,
    required this.skipped,
    required this.failed,
    required this.failedKeys,
    required this.failedPasswords,
    required this.createdFolders,
  });

  final int imported;
  final int skipped;
  final int failed;
  final int failedKeys;
  final int failedPasswords;
  final int createdFolders;
}
