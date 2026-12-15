import '../../domain/entities/host.dart';
import '../../domain/gateways/gateway_chain.dart';
import '../../domain/repositories/host_repository.dart';
import '../../domain/ssh/ssh_engine.dart';
import '../../domain/vault/secret_store.dart';
import '../folders/folder_controller.dart';
import '../hosts/host_controller.dart';
import '../hosts/host_tree_controller.dart';
import '../session/session_controller.dart';

/// 网关复用 SSH 端点和树操作，仓库按分组隔离服务与网关。
class GatewayController extends HostController {
  GatewayController({
    required super.repository,
    required super.secretStore,
    required super.treeRepository,
    required this.services,
    super.sessions,
  }) : _sessions = sessions,
       _gateways = repository;

  final SessionController? _sessions;
  final HostRepository _gateways;
  final HostRepository services;

  /// 删除网关前由全局动态代理控制器注册的清理回调。
  Future<void> Function(String gatewayId)? onGatewayRemoving;

  /// 读已提交的链路，避免依赖侧栏订阅的投递时机。
  Future<Map<String, Host>> loadChainNodes(String id) =>
      _gateways.gatewayNodes(id);

  @override
  Future<void> save(Host host) async {
    await _gateways.checkGatewayParent(host);
    await super.save(host);
  }

  /// 先检查全部网关，避免因后面的网关被引用而提前删除前面的网关。
  @override
  Future<void> removeInFolders(Set<String> folderIds) async {
    final allGateways = await _gateways.getAll();
    final targets = allGateways
        .where((gateway) => folderIds.contains(gateway.folderId))
        .toList();
    final ids = targets.map((gateway) => gateway.id).toSet();
    for (final id in ids) {
      checkRemoval?.call(id);
    }
    if ((await services.getAll()).any((host) => ids.contains(host.gatewayId))) {
      throw const SshEngineException('网关正在被服务使用，请先修改服务的网关配置');
    }
    if (allGateways.any(
      (gateway) => !ids.contains(gateway.id) && ids.contains(gateway.gatewayId),
    )) {
      throw const SshEngineException('网关正在被其他网关引用，请先修改对应网关的上级网关配置');
    }
    for (final gateway in sortGatewaysParentsFirst(targets).reversed) {
      await remove(gateway.id);
    }
  }

  @override
  Future<void> remove(String id) async {
    checkRemoval?.call(id);
    if (await services.usesGateway(id)) {
      throw const SshEngineException('网关正在被服务使用，请先修改服务的网关配置');
    }
    if (await _gateways.usesGateway(id)) {
      throw const SshEngineException('网关正在被其他网关引用，请先修改对应网关的上级网关配置');
    }
    final password = await passwordOf(id);
    // Restore system settings before deleting credentials or metadata. A failed
    // restoration must leave the gateway available for retry.
    await onGatewayRemoving?.call(id);
    await _sessions?.closeProxyForHost(id);
    // 钥匙串不可用时保留网关，允许用户重试删除。
    await clearPassword(id);
    try {
      // 数据库在事务中复查引用，防止检查后被另一个服务绑定。
      await _gateways.remove(id);
    } on Object {
      if (password != null) {
        try {
          await savePassword(id, password);
        } on Object {
          throw const SecretStoreException('网关删除失败，密码恢复失败，请解锁系统钥匙串后重新保存网关密码');
        }
      }
      rethrow;
    }
  }
}

class GatewayFolderController extends FolderController {
  GatewayFolderController({
    required super.folderRepository,
    required super.hostRepository,
    required super.treeRepository,
  });
}

class GatewayTreeController extends HostTreeController {
  GatewayTreeController({
    required super.repository,
    required GatewayFolderController folders,
    required GatewayController hosts,
  }) : super(folders: folders, hosts: hosts);
}
