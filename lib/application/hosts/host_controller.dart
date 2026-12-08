import 'dart:async';

import 'package:get/get.dart';

import '../../domain/entities/host.dart';
import '../../domain/entities/host_label_catalog.dart';
import '../../domain/entities/host_tree_item.dart';
import '../../domain/entities/proxy_config.dart';
import '../../domain/repositories/host_repository.dart';
import '../../domain/repositories/host_tree_repository.dart';
import '../../domain/ssh/ssh_agent.dart';
import '../../domain/ssh/ssh_engine.dart';
import '../../domain/ssh/ssh_private_key_secret.dart';
import '../../domain/vault/secret_store.dart';
import '../session/session.dart';
import '../session/session_controller.dart';

/// 主机列表控制器：订阅仓库变化，提供搜索过滤与增删改入口，
/// 并维护直接配置在服务上的登录方式。
///
/// 密码密文经 [SecretStore] 进系统钥匙串，引用键按主机 id 派生，
/// 不落库、不进日志。依赖通过构造函数显式注入（装配见 AppBinding）。
class HostController extends GetxController {
  HostController({
    required this._repository,
    required this._secretStore,
    required this._treeRepository,
    this._privateKeyValidator,
    this._sessions,
  });

  final HostRepository _repository;
  final SecretStore _secretStore;
  final HostTreeRepository _treeRepository;
  final PrivateKeyValidator? _privateKeyValidator;
  final SessionController? _sessions;

  final RxList<Host> hosts = <Host>[].obs;

  /// 侧边栏搜索词。
  final RxString searchQuery = ''.obs;

  StreamSubscription<List<Host>>? _subscription;
  final _hostRemovingHandlers = <Future<void> Function(String hostId)>[];

  /// 注册删除主机前的异步清理回调（如停止端口转发中心中该 SSH 服务的活跃转发）。
  void addHostRemovingHandler(Future<void> Function(String hostId) handler) =>
      _hostRemovingHandlers.add(handler);

  @override
  void onInit() {
    super.onInit();
    _subscription = _repository.watchAll().listen(hosts.assignAll);
  }

  @override
  void onClose() {
    _subscription?.cancel();
    super.onClose();
  }

  /// 全量列表按名称排序（命令面板用，不受侧边栏搜索词影响）。
  List<Host> get sorted {
    final result = List<Host>.of(hosts);
    result.sort((a, b) => a.name.compareTo(b.name));
    return result;
  }

  /// 侧边栏展示的过滤后列表（按名称排序）。
  List<Host> get filtered {
    final query = searchQuery.value.trim().toLowerCase();
    final result = query.isEmpty
        ? List<Host>.of(hosts)
        : hosts.where((Host h) => h.searchText.contains(query)).toList();
    result.sort((a, b) => a.name.compareTo(b.name));
    return result;
  }

  /// [folderId] 同级（同文件夹）下是否已有同名主机（表单即时校验用，
  /// 读响应式缓存）。[excludeId] 用于编辑时排除自身。
  bool isNameTaken(String name, {String? folderId, String? excludeId}) {
    final trimmed = name.trim();
    return hosts.any(
      (h) => h.id != excludeId && h.folderId == folderId && h.name == trimmed,
    );
  }

  /// 读仓库中的最新配置，不等待侧边栏列表订阅刷新。
  Future<List<Host>> loadAll() => _repository.getAll();

  Future<Host?> findSaved(String id) async {
    for (final host in await _repository.getAll()) {
      if (host.id == id) return host;
    }
    return null;
  }

  /// 保存主机；同级（同文件夹）下主机名必须唯一。
  ///
  /// 兜底校验读仓库权威状态，避免依赖流投递时机；表单层应先用
  /// [isNameTaken] 校验并就地提示。
  Future<void> save(Host host) => _treeRepository.saveHost(host);

  Future<Host> bindIdentity(Host host, String identityId) async {
    final bound = host.copyWith(
      identityId: identityId,
      sshAuth: null,
      sshAgentFingerprint: null,
    );
    if (host.sshAuth == null) {
      await save(bound);
    } else {
      await saveWithServiceAuth(bound, previous: host);
    }
    return bound;
  }

  /// Save a service that uses, or is switching away from, its own SSH key authentication.
  Future<void> saveWithServiceAuth(
    Host host, {
    required Host? previous,
    String privateKey = '',
    String passphrase = '',
    String password = '',
  }) async {
    final keyRef = servicePrivateKeySecretRef(host.id);
    final passwordRef = hostPasswordSecretRef(host.id);
    final changes = <String, String?>{};
    if (host.sshAuth != null && (host.isDesktop || host.identityId != null)) {
      throw const SshEngineException('凭证类型与服务不匹配，请修改所选凭证');
    }
    final usedPassword =
        previous != null &&
        previous.sshAuth == null &&
        previous.identityId == null;
    final usesPassword = host.sshAuth == null && host.identityId == null;
    if (usesPassword && password.isNotEmpty) {
      changes[passwordRef] = password;
    } else if (usedPassword &&
        (!usesPassword || previous.serviceType != host.serviceType)) {
      changes[passwordRef] = null;
    }
    switch (host.sshAuth) {
      case SshServiceAuth.privateKey:
        if (privateKey.trim().isNotEmpty) {
          changes[keyRef] = await SshPrivateKeySecret.validateAndEncode(
            privateKey,
            passphrase,
            _privateKeyValidator,
          );
        } else if (passphrase.isNotEmpty) {
          throw const SshEngineException('更换私钥口令时请重新导入私钥');
        } else if (previous?.sshAuth != SshServiceAuth.privateKey ||
            await _readServiceKey(host.id) == null) {
          throw const SshEngineException('请导入或粘贴私钥');
        }
      case SshServiceAuth.agent:
        final fingerprint = host.sshAgentFingerprint;
        if (fingerprint != null && !isSshAgentFingerprint(fingerprint)) {
          throw const SshEngineException('请输入有效的 SHA256 公钥指纹');
        }
      case null:
        break;
    }
    if (host.sshAuth != SshServiceAuth.privateKey &&
        previous?.sshAuth == SshServiceAuth.privateKey) {
      changes[keyRef] = null;
    }
    await _changeSecrets(changes, () => save(host));
  }

  /// Resolve a service's own login for SSH, desktop, or an SSH gateway.
  Future<SshCredentials?> credentialsOf(Host host) async {
    switch (host.sshAuth) {
      case SshServiceAuth.privateKey:
        final key = await _readServiceKey(host.id);
        if (key == null) return null;
        return SshCredentials.privateKey(
          key.key,
          passphrase: key.passphrase,
          username: host.username,
        );
      case SshServiceAuth.agent:
        return SshCredentials.agent(
          username: host.username,
          agentFingerprint: host.sshAgentFingerprint,
        );
      case null:
        final password = await passwordOf(host.id);
        return password == null ? null : SshCredentials.password(password);
    }
  }

  Future<SshPrivateKeySecret?> _readServiceKey(String id) async {
    final secret = await _secretStore.read(servicePrivateKeySecretRef(id));
    if (secret == null) return null;
    try {
      return SshPrivateKeySecret.decode(secret);
    } on FormatException {
      throw const SecretStoreException('已保存的私钥无法读取，请重新导入私钥');
    }
  }

  Future<void> _changeSecrets(
    Map<String, String?> changes,
    Future<void> Function() saveMetadata,
  ) async {
    final store = _secretStore;
    if (changes.isEmpty) return saveMetadata();
    if (store is BatchSecretStore) {
      final previous = await store.replaceMany(changes);
      try {
        await saveMetadata();
      } on Object {
        try {
          await store.replaceMany(previous);
        } on Object {
          throw const SecretStoreException('无法恢复服务登录信息，请解锁钥匙串后重试');
        }
        rethrow;
      }
      return;
    }
    Future<void> write(String ref, String? value) =>
        value == null ? store.delete(ref) : store.put(ref, value);
    final previous = {
      for (final ref in changes.keys) ref: await store.read(ref),
    };
    final attempted = <String>[];
    try {
      for (final entry in changes.entries) {
        if (previous[entry.key] == entry.value) continue;
        attempted.add(entry.key);
        await write(entry.key, entry.value);
      }
      await saveMetadata();
    } on Object {
      var restored = true;
      for (final ref in attempted.reversed) {
        try {
          await write(ref, previous[ref]);
        } on Object {
          restored = false;
        }
      }
      if (!restored) {
        throw const SecretStoreException('无法恢复服务登录信息，请解锁钥匙串后重试');
      }
      rethrow;
    }
  }

  Future<Host> saveProxyConfig(String id, ProxyConfig config) async {
    config.validate();
    final session = _sessions?.findByHost(id, kind: SessionKind.dynamicProxy);
    final hotReload = session != null && session.phase.isAlive;
    if (hotReload) {
      if (session.phase != SessionPhase.ready ||
          _sessions!.proxyNeedsCleanup(session.id) ||
          !session.host.proxyConfig.sameListenerSettings(config)) {
        throw StateError('请先停止动态代理再编辑配置');
      }
      await _sessions.applyLiveProxyRouting(session.id, config);
    }
    try {
      final saved = await _treeRepository.saveProxyConfig(id, config);
      _sessions?.updateProxyHost(saved, allowReady: hotReload);
      return saved;
    } on Object {
      if (hotReload) {
        try {
          await _sessions!.applyLiveProxyRouting(
            session.id,
            session.host.proxyConfig,
          );
        } on Object {
          // 尽力回滚内存中的热更新规则。
        }
      }
      rethrow;
    }
  }

  /// 把主机移动到 [folderId]（null 表示根级/未分组）。
  ///
  /// 目标同级已有重名主机时抛 [ArgumentError]；拖拽端应先用
  /// [isNameTaken] 预判并拒绝放置。已在目标层级时为无操作。
  Future<void> moveToFolder(String id, String? folderId) async {
    final all = await _repository.getAll();
    for (final host in all) {
      if (host.id != id) continue;
      if (host.folderId == folderId) return;
      await _treeRepository.move(
        HostTreeItem.host(id),
        HostTreePlacement(parentId: folderId),
      );
      return;
    }
  }

  /// 递归删除文件夹时，沿用单项删除的密文及会话清理流程。
  Future<void> removeInFolders(Set<String> folderIds) async {
    final targets = (await _repository.getAll())
        .where((host) => folderIds.contains(host.folderId))
        .toList();
    for (final host in targets) {
      await remove(host.id);
    }
  }

  /// 删除主机时一并停止关联的后台端口转发并清掉其自有密文。
  Future<void> remove(String id) async {
    for (final handler in List<Future<void> Function(String)>.of(
      _hostRemovingHandlers,
    )) {
      await handler(id);
    }
    final host = await findSaved(id);
    await _changeSecrets({
      hostPasswordSecretRef(id): null,
      if (host?.sshAuth == SshServiceAuth.privateKey)
        servicePrivateKeySecretRef(id): null,
    }, () => _repository.remove(id));
  }

  /// 保存主机自有密码（覆盖旧值）。
  Future<void> savePassword(String hostId, String password) =>
      _secretStore.put(hostPasswordSecretRef(hostId), password);

  /// 读取主机自有密码；未保存时返回 null。
  Future<String?> passwordOf(String hostId) =>
      _secretStore.read(hostPasswordSecretRef(hostId));

  /// 清除主机自有密码（切换为凭证登录时调用）。
  Future<void> clearPassword(String hostId) =>
      _secretStore.delete(hostPasswordSecretRef(hostId));

  /// 计算当前所有服务中每个标签的使用台数（仅元数据统计，不触碰凭据）。
  Map<String, int> tagUsageCounts() {
    final counts = <String, int>{};
    for (final host in hosts) {
      final seen = <String>{};
      for (final raw in host.tags) {
        final tag = normalizeHostTagName(raw);
        if (tag.isEmpty || !seen.add(tag)) continue;
        counts[tag] = (counts[tag] ?? 0) + 1;
      }
    }
    return counts;
  }

  /// 返回全库已使用或已录入的全部标签（优先保留设置库顺序，其余按字母序追加）。
  List<String> knownTags(HostLabelCatalog catalog) {
    final seen = <String>{};
    final ordered = <String>[
      for (final entry in catalog.tags)
        if (seen.add(entry.name)) entry.name,
    ];
    final extra = <String>[];
    for (final host in hosts) {
      for (final raw in host.tags) {
        final tag = normalizeHostTagName(raw);
        if (tag.isNotEmpty && seen.add(tag)) extra.add(tag);
      }
    }
    extra.sort((a, b) => a.toLowerCase().compareTo(b.toLowerCase()));
    ordered.addAll(extra);
    return ordered;
  }

  /// 返回当前所有服务正在使用的规范化不透明色标集合。
  Set<int> usedColorValues() => {
    for (final host in hosts)
      if (host.colorValue != null) normalizeOpaqueArgb(host.colorValue!),
  };

  /// 全库重命名标签；若新名称在该服务上已存在则自动合并去重并保留原有相对顺序。
  Future<int> renameTagAcrossHosts(String oldTag, String newTag) async {
    final from = normalizeHostTagName(oldTag);
    final to = normalizeHostTagName(newTag);
    if (from.isEmpty || to.isEmpty || from == to) return 0;
    final all = await loadAll();
    var updatedCount = 0;
    for (final host in all) {
      if (!host.tags.any((raw) => normalizeHostTagName(raw) == from)) continue;
      final nextTags = <String>[];
      final seen = <String>{};
      for (final raw in host.tags) {
        final normalized = normalizeHostTagName(raw);
        if (normalized.isEmpty) continue;
        final mapped = normalized == from ? to : normalized;
        if (seen.add(mapped)) nextTags.add(mapped);
      }
      await save(host.copyWith(tags: nextTags));
      updatedCount++;
    }
    return updatedCount;
  }

  /// 从所有关联服务中移除指定标签。
  Future<int> removeTagAcrossHosts(String tag) async {
    final target = normalizeHostTagName(tag);
    if (target.isEmpty) return 0;
    final all = await loadAll();
    var updatedCount = 0;
    for (final host in all) {
      if (!host.tags.any((raw) => normalizeHostTagName(raw) == target)) {
        continue;
      }
      final nextTags = <String>[];
      final seen = <String>{};
      for (final raw in host.tags) {
        final normalized = normalizeHostTagName(raw);
        if (normalized.isEmpty || normalized == target) continue;
        if (seen.add(normalized)) nextTags.add(normalized);
      }
      await save(host.copyWith(tags: nextTags));
      updatedCount++;
    }
    return updatedCount;
  }

  /// 批量替换或清除使用指定色标的服务图标颜色（不触碰凭据与标签）。
  Future<int> replaceColorAcrossHosts(int oldColor, int? newColor) async {
    final normalizedOld = normalizeOpaqueArgb(oldColor);
    final normalizedNew = newColor == null
        ? null
        : normalizeOpaqueArgb(newColor);
    if (normalizedNew == normalizedOld) return 0;
    final all = await loadAll();
    var updatedCount = 0;
    for (final host in all) {
      final current = host.colorValue == null
          ? null
          : normalizeOpaqueArgb(host.colorValue!);
      if (current != normalizedOld) continue;
      await save(
        normalizedNew == null
            ? host.copyWith(clearColorValue: true)
            : host.copyWith(colorValue: normalizedNew),
      );
      updatedCount++;
    }
    return updatedCount;
  }

  /// 就地更新单台服务的标签和/或色标，不触碰密文与凭据。
  Future<Host?> updateHostLabels(
    String hostId, {
    List<String>? tags,
    int? colorValue,
    bool updateColor = false,
  }) async {
    final host = await findSaved(hostId);
    if (host == null) return null;
    List<String>? normalizedTags;
    if (tags != null) {
      final seen = <String>{};
      normalizedTags = [
        for (final raw in tags)
          if (normalizeHostTagName(raw) case final name
              when name.isNotEmpty && seen.add(name))
            name,
      ];
    }
    final normalizedColor = colorValue == null
        ? null
        : normalizeOpaqueArgb(colorValue);
    final updated = host.copyWith(
      tags: normalizedTags ?? host.tags,
      colorValue: updateColor ? normalizedColor : null,
      clearColorValue: updateColor && normalizedColor == null,
    );
    await save(updated);
    return updated;
  }
}
