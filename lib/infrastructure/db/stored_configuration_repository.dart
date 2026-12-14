import 'dart:math';

import 'package:flutter/foundation.dart' show protected;

import '../../domain/entities/connection_configuration.dart';
import '../../domain/entities/folder.dart';
import '../../domain/entities/host.dart';
import '../../domain/entities/identity.dart';
import '../../domain/entities/named_entry.dart';
import '../../domain/gateways/gateway_chain.dart';
import '../../domain/repositories/configuration_repository.dart';
import '../../domain/repositories/folder_repository.dart';
import '../../domain/repositories/host_repository.dart';
import '../../domain/repositories/identity_folder_repository.dart';
import '../../domain/repositories/identity_repository.dart';
import '../../domain/vault/secret_store.dart';

/// 元数据在同一事务中提交；凭据写入失败或事务回滚时恢复原值。
abstract class StoredConfigurationRepository
    implements ConfigurationRepository {
  StoredConfigurationRepository({
    required this.serviceFolders,
    required this.services,
    required this.gatewayFolders,
    required this.gateways,
    required this.identityFolders,
    required this.identities,
    required this.secretStore,
  });

  final FolderRepository serviceFolders;
  final HostRepository services;
  final FolderRepository gatewayFolders;
  final HostRepository gateways;
  final IdentityFolderRepository identityFolders;
  final IdentityRepository identities;
  final SecretStore secretStore;

  Future<T> transaction<T>(Future<T> Function() action);

  Future<void> validateImportNamespace(
    ConnectionConfiguration incoming,
  ) async {}

  Future<ConnectionConfiguration> _metadata() async => ConnectionConfiguration(
    serviceFolders: await serviceFolders.getAll(),
    services: await services.getAll(),
    gatewayFolders: await gatewayFolders.getAll(),
    gateways: await gateways.getAll(),
    identityFolders: await identityFolders.getAll(),
    identities: await identities.getAll(),
  );

  @override
  Future<ConnectionConfiguration> read({
    ConfigurationExportScope scope = const ConfigurationExportScope.all(),
  }) => transaction(() async {
    final data = (await _metadata()).select(scope);
    final store = secretStore;
    final exportHosts = [
      for (final host in [...data.services, ...data.gateways])
        if (!host.serviceType.usesTerminalLogin &&
            host.sshAuth == null &&
            (host.identityId == null || host.gatewayType == GatewayType.page))
          host,
    ];
    final privateKeyServices = data.services.where(
      (service) => service.sshAuth == SshServiceAuth.privateKey,
    );
    final batch = store is BatchSecretStore
        ? await store.readMany([
            for (final identity in data.identities)
              if (identity.authType != AuthType.agent) ?identity.secretRef,
            for (final host in exportHosts) hostPasswordSecretRef(host.id),
            for (final service in privateKeyServices)
              servicePrivateKeySecretRef(service.id),
          ])
        : null;
    final identitySecrets = <String, String>{};
    final hostSecrets = <String, String>{};
    final servicePrivateKeys = <String, String>{};
    for (final identity in data.identities) {
      if (identity.secretRef == null || identity.authType == AuthType.agent) {
        continue;
      }
      final ref = identity.secretRef!;
      final secret = batch == null ? await store.read(ref) : batch[ref];
      if (secret == null) {
        throw const ConfigurationException('凭证密文不存在，请重新输入');
      }
      identitySecrets[identity.id] = secret;
    }
    for (final host in exportHosts) {
      final ref = hostPasswordSecretRef(host.id);
      final secret = batch == null ? await store.read(ref) : batch[ref];
      if (secret != null) hostSecrets[host.id] = secret;
    }
    for (final service in privateKeyServices) {
      final ref = servicePrivateKeySecretRef(service.id);
      final secret = batch == null ? await store.read(ref) : batch[ref];
      if (secret == null) {
        throw const ConfigurationException('服务私钥未保存，请重新导入私钥');
      }
      servicePrivateKeys[service.id] = secret;
    }
    return ConnectionConfiguration(
      serviceFolders: data.serviceFolders,
      services: data.services,
      gatewayFolders: data.gatewayFolders,
      gateways: data.gateways,
      identityFolders: data.identityFolders,
      identities: data.identities,
      identitySecrets: identitySecrets,
      hostSecrets: hostSecrets,
      servicePrivateKeys: servicePrivateKeys,
      partial: data.partial,
    );
  });

  @override
  Future<void> merge(ConnectionConfiguration incoming) async {
    incoming.validate();
    final store = secretStore;
    final batch = store is BatchSecretStore ? store : null;
    final previousSecrets = <String, String?>{};
    final written = <String>[];
    try {
      await transaction(() async {
        await validateImportNamespace(incoming);
        final current = await _metadata();
        final serviceTree = _mergeTree(
          current.serviceFolders,
          current.services,
          incoming.serviceFolders,
          incoming.services,
          preserveExistingRootParent: incoming.partial,
        );
        final gatewayTree = _mergeTree(
          current.gatewayFolders,
          current.gateways,
          incoming.gatewayFolders,
          incoming.gateways,
          preserveExistingRootParent: incoming.partial,
        );
        final identityTree = _mergeTree(
          current.identityFolders,
          current.identities,
          incoming.identityFolders,
          incoming.identities,
          preserveExistingRootParent: incoming.partial,
        );
        final oldIdentities = {
          for (final item in current.identities) item.id: item,
        };
        final oldServices = {
          for (final item in current.services) item.id: item,
        };
        late final oldRefs = _secretRefCounts(current.identities);
        Identity restoreIdentity(Identity item) {
          final old = oldIdentities[item.id];
          final ref = old?.secretRef;
          // 共享的本机键不能被单项导入覆盖。文件中的引用键不能跨设备复用。
          final String? target;
          if (incoming.identitySecrets.containsKey(item.id)) {
            target = ref != null && oldRefs[ref] == 1 ? ref : _newSecretRef();
          } else {
            target =
                old?.authType == item.authType &&
                    old?.serviceType == item.serviceType
                ? ref
                : null;
          }
          return item.secretRef == target
              ? item
              : item.copyWith(secretRef: target);
        }

        final finalIdentities = <Identity>[
          for (final item in identityTree.items.cast<Identity>())
            restoreIdentity(item),
        ];
        final merged = ConnectionConfiguration(
          serviceFolders: serviceTree.folders,
          services: [
            for (final item in serviceTree.items.cast<Host>())
              item.copyWith(
                rdpDriveMappings: switch (oldServices[item.id]) {
                  final old? when old.hasSameRdpEndpoint(item) =>
                    old.rdpDriveMappings,
                  _ => const [],
                },
              ),
          ],
          gatewayFolders: gatewayTree.folders,
          gateways: gatewayTree.items.cast<Host>(),
          identityFolders: identityTree.folders,
          identities: finalIdentities,
          identitySecrets: incoming.identitySecrets,
          hostSecrets: incoming.hostSecrets,
          servicePrivateKeys: incoming.servicePrivateKeys,
        );
        // 检查合并后才可能出现的跨组 ID 冲突、层级循环或断裂引用。
        merged.validate();
        final hostRefs = {
          for (final host in [...merged.services, ...merged.gateways])
            hostPasswordSecretRef(host.id),
          for (final service in merged.services)
            servicePrivateKeySecretRef(service.id),
        };
        final identityRefs = _secretRefCounts(finalIdentities);
        // 一个凭据键只能属于一个项目，避免文件中的 ID 间接覆盖其他凭据。
        for (final item in finalIdentities) {
          if (incoming.identitySecrets.containsKey(item.id) &&
              (hostRefs.contains(item.secretRef) ||
                  identityRefs[item.secretRef] != 1)) {
            throw const ConfigurationException('配置文件内容无效或引用不完整');
          }
        }
        final hostWrites = <String, String?>{
          for (final entry in incoming.hostSecrets.entries)
            hostPasswordSecretRef(entry.key): entry.value,
          for (final entry in incoming.servicePrivateKeys.entries)
            servicePrivateKeySecretRef(entry.key): entry.value,
          for (final service in incoming.services)
            if (service.sshAuth != null && oldServices.containsKey(service.id))
              hostPasswordSecretRef(service.id): null,
          for (final service in incoming.services)
            if (oldServices[service.id]?.sshAuth == SshServiceAuth.privateKey &&
                service.sshAuth != SshServiceAuth.privateKey)
              servicePrivateKeySecretRef(service.id): null,
        };
        if (hostWrites.keys.any(identityRefs.containsKey)) {
          throw const ConfigurationException('配置文件内容无效或引用不完整');
        }
        final writes = <String, String?>{
          for (final item in finalIdentities)
            if (incoming.identitySecrets.containsKey(item.id))
              item.secretRef!: incoming.identitySecrets[item.id]!,
          ...hostWrites,
        };
        // 引用键来自本机记录、随机新键或固定服务前缀，不接受文件提供的键名。
        if (batch != null) {
          previousSecrets.addAll(await batch.replaceMany(writes));
          written.addAll(writes.keys);
        } else {
          for (final ref in writes.keys) {
            previousSecrets[ref] = await store.read(ref);
          }
          for (final entry in writes.entries) {
            written.add(entry.key);
            if (entry.value case final value?) {
              await store.put(entry.key, value);
            } else {
              await store.delete(entry.key);
            }
          }
        }
        // 反转父子关系前先断开变更的旧上级，再按上级优先顺序写入。
        final oldGateways = {
          for (final item in current.gateways) item.id: item,
        };
        await writeMergedMetadata(merged, [
          for (final item in merged.gateways)
            if (oldGateways[item.id] case final old?
                when old.gatewayId != null && old.gatewayId != item.gatewayId)
              old.copyWith(gatewayId: null),
          ...sortGatewaysParentsFirst(merged.gateways),
        ]);
      });
    } on Object {
      var restored = true;
      if (batch != null && written.isNotEmpty) {
        try {
          await batch.replaceMany(previousSecrets);
        } on Object {
          restored = false;
        }
      } else {
        for (final ref in written.reversed) {
          try {
            final previous = previousSecrets[ref];
            if (previous == null) {
              await store.delete(ref);
            } else {
              await store.put(ref, previous);
            }
          } on Object {
            restored = false;
          }
        }
      }
      if (!restored) {
        throw const ConfigurationException('配置导入失败，凭据恢复失败，请解锁钥匙串后重试');
      }
      throw const ConfigurationException('配置导入失败，请检查文件或解锁钥匙串后重试');
    }
  }

  /// 仅在合并事务内完成分组、引用和整棵网关树的校验后调用。
  @protected
  Future<void> writeMergedMetadata(
    ConnectionConfiguration merged,
    List<Host> gatewayWrites,
  ) async {
    await Future.forEach(merged.identityFolders, identityFolders.upsert);
    await Future.forEach(merged.identities, identities.upsert);
    await Future.forEach(merged.gatewayFolders, gatewayFolders.upsert);
    await Future.forEach(gatewayWrites, gateways.upsert);
    await Future.forEach(merged.serviceFolders, serviceFolders.upsert);
    await Future.forEach(merged.services, services.upsert);
  }
}

Map<String, int> _secretRefCounts(List<Identity> identities) {
  final counts = <String, int>{};
  for (final item in identities) {
    if (item.secretRef case final ref?) counts[ref] = (counts[ref] ?? 0) + 1;
  }
  return counts;
}

String _newSecretRef() {
  final random = Random.secure();
  final suffix = List.generate(
    24,
    (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ).join();
  return 'sec-import-$suffix';
}

typedef _Tree = ({List<Folder> folders, List<NamedEntry> items});

String? _parentOf(NamedEntry item) => switch (item) {
  Folder() => item.parentId,
  Host() => item.folderId,
  Identity() => item.folderId,
  _ => throw const FormatException(),
};

/// 导入项保留文件中的混合排序，本机独有项放在对应同级末尾。同名不同 ID 保留两份。
///
/// 局部导出（[preserveExistingRootParent] 为 true）中脱离原目录的根级项，若本机已存在同 ID，
/// 在不引入目录循环的前提下沿用其本机目录，避免单项导入把共享凭证/网关移出原文件夹。
_Tree _mergeTree(
  List<Folder> oldFolders,
  List<NamedEntry> oldItems,
  List<Folder> newFolders,
  List<NamedEntry> newItems, {
  bool preserveExistingRootParent = false,
}) {
  var incomingFolders = newFolders;
  var incomingItems = newItems;
  if (preserveExistingRootParent &&
      (incomingFolders.isNotEmpty || incomingItems.isNotEmpty)) {
    final oldFolderById = {for (final folder in oldFolders) folder.id: folder};
    final incomingFolderIds = {for (final folder in incomingFolders) folder.id};
    bool canReuseFolderParent(String? parentId) {
      if (parentId == null) return false;
      final visited = <String>{};
      String? cursor = parentId;
      while (cursor != null) {
        if (incomingFolderIds.contains(cursor) || !visited.add(cursor)) {
          return false;
        }
        final folder = oldFolderById[cursor];
        if (folder == null) return false;
        cursor = folder.parentId;
      }
      return true;
    }

    incomingFolders = [
      for (final folder in incomingFolders)
        if (folder.parentId == null &&
            canReuseFolderParent(oldFolderById[folder.id]?.parentId))
          folder.copyWith(parentId: oldFolderById[folder.id]!.parentId)
        else
          folder,
    ];
    final oldItemParent = {
      for (final item in oldItems) item.id: _parentOf(item),
    };
    bool hasFolder(String? folderId) =>
        folderId != null &&
        (oldFolderById.containsKey(folderId) ||
            incomingFolderIds.contains(folderId));
    incomingItems = [
      for (final item in incomingItems)
        switch (item) {
          Host()
              when item.folderId == null && hasFolder(oldItemParent[item.id]) =>
            item.copyWith(folderId: oldItemParent[item.id]),
          Identity()
              when item.folderId == null && hasFolder(oldItemParent[item.id]) =>
            item.copyWith(folderId: oldItemParent[item.id]),
          _ => item,
        },
    ];
  }
  final imported = <NamedEntry>[...incomingFolders, ...incomingItems];
  // 三类实体均按类型和 ID 判等，文件夹与同 ID 的内容互不覆盖。
  final replacements = imported.toSet();
  final remaining = <NamedEntry>[
    for (final folder in oldFolders)
      if (!replacements.contains(folder)) folder,
    for (final item in oldItems)
      if (!replacements.contains(item)) item,
  ];
  int compare(NamedEntry a, NamedEntry b) {
    final order = a.sortOrder.compareTo(b.sortOrder);
    if (order != 0) return order;
    if ((a is Folder) != (b is Folder)) return a is Folder ? -1 : 1;
    final name = a.name.compareTo(b.name);
    return name == 0 ? a.id.compareTo(b.id) : name;
  }

  imported.sort(compare);
  remaining.sort(compare);
  final names = <(String?, bool), Set<String>>{};
  for (final item in remaining) {
    (names[(_parentOf(item), item is Folder)] ??= {}).add(item.name);
  }
  final orders = <String?, int>{};
  final folders = <Folder>[];
  final items = <NamedEntry>[];
  void append(NamedEntry item, {required bool rename}) {
    final parent = _parentOf(item);
    var name = item.name;
    if (rename) {
      final taken = names[(parent, item is Folder)] ??= {};
      var suffix = 2;
      while (!taken.add(name)) {
        name = '${item.name} ($suffix)';
        suffix++;
      }
    }
    final order = orders[parent] = (orders[parent] ?? -1) + 1;
    if (order != item.sortOrder || name != item.name) {
      item = switch (item) {
        Folder() => item.copyWith(name: name, sortOrder: order),
        Host() => item.copyWith(name: name, sortOrder: order),
        Identity() => item.copyWith(name: name, sortOrder: order),
        _ => throw const FormatException(),
      };
    }
    if (item is Folder) {
      folders.add(item);
    } else {
      items.add(item);
    }
  }

  for (final item in imported) {
    append(item, rename: true);
  }
  for (final item in remaining) {
    append(item, rename: false);
  }
  return (folders: folders, items: items);
}
