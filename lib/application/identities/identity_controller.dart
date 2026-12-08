import 'dart:async';

import 'package:get/get.dart';

import '../../domain/entities/host.dart';
import '../../domain/entities/identity.dart';
import '../../domain/repositories/identity_repository.dart';
import '../../domain/repositories/identity_tree_repository.dart';
import '../../domain/ssh/ssh_agent.dart';
import '../../domain/ssh/ssh_engine.dart';
import '../../domain/ssh/ssh_private_key_secret.dart';
import '../../domain/ssh/ssh_public_key.dart';
import '../../domain/vault/secret_store.dart';

/// 凭证控制器：管理可复用的密码、私钥或 SSH Agent 登录身份。
///
/// 密码、私钥及口令经 [SecretStore] 存取，实体上只保留引用；
/// 依赖通过构造函数显式注入（装配见 AppBinding）。
class IdentityController extends GetxController {
  IdentityController({
    required this._repository,
    required this._secretStore,
    this._privateKeyValidator,
    this._keyGenerator,
    this._treeRepository,
  });

  final IdentityRepository _repository;
  final SecretStore _secretStore;
  final PrivateKeyValidator? _privateKeyValidator;
  final SshKeyGenerator? _keyGenerator;
  final IdentityTreeRepository? _treeRepository;

  bool get canGenerateKeyPair => _keyGenerator != null;

  final RxList<Identity> identities = <Identity>[].obs;

  StreamSubscription<List<Identity>>? _subscription;
  static int _idSequence = 0;

  @override
  void onInit() {
    super.onInit();
    _subscription = _repository.watchAll().listen(identities.assignAll);
  }

  @override
  void onClose() {
    _subscription?.cancel();
    super.onClose();
  }

  List<Identity> get sorted {
    final result = List<Identity>.of(identities);
    result.sort((a, b) => a.name.compareTo(b.name));
    return result;
  }

  Identity? byId(String? id) {
    if (id == null) return null;
    for (final identity in identities) {
      if (identity.id == id) return identity;
    }
    return null;
  }

  /// 读仓库中的最新凭证，不依赖侧边栏订阅是否已完成首帧刷新。
  Future<Identity?> findSaved(String? id) async {
    if (id == null) return null;
    for (final identity in await _repository.getAll()) {
      if (identity.id == id) return identity;
    }
    return null;
  }

  bool isNameTaken(String name, {String? folderId, String? excludeId}) =>
      identities.any(
        (identity) =>
            identity.id != excludeId &&
            identity.folderId == folderId &&
            identity.name == name.trim(),
      );

  Future<Identity> _saveMetadata(Identity identity) async {
    final tree = _treeRepository;
    if (tree != null) return tree.saveIdentity(identity);
    await _repository.upsert(identity);
    return identity;
  }

  /// 新建密码凭证：密码入 SecretStore，元数据入仓库。返回创建的凭证。
  Future<Identity> saveWithPassword({
    required String name,
    required String username,
    required String password,
    String? folderId,
    ServiceType serviceType = ServiceType.ssh,
    String? rdpDomain,
  }) async {
    return _save(
      name,
      username,
      AuthType.password,
      password,
      folderId,
      serviceType,
      rdpDomain: rdpDomain,
    );
  }

  /// 私钥与口令一起保存到系统钥匙串，普通存储仅保存引用。
  Future<Identity> saveWithPrivateKey({
    required String name,
    required String username,
    required String privateKey,
    String? passphrase,
    String? folderId,
  }) async {
    final secret = await _encodePrivateKey(privateKey, passphrase);
    return _save(
      name,
      username,
      AuthType.privateKey,
      secret,
      folderId,
      ServiceType.ssh,
    );
  }

  Future<Identity> saveWithAgent({
    required String name,
    required String username,
    String? agentFingerprint,
    String? folderId,
  }) => _saveMetadata(
    Identity(
      id: _newId(),
      name: name.trim(),
      username: username,
      authType: AuthType.agent,
      folderId: folderId,
      agentFingerprint: _normalizeAgentFingerprint(agentFingerprint),
    ),
  );

  String _newId() =>
      'idn-${DateTime.now().microsecondsSinceEpoch}-${++_idSequence}';

  String? _normalizeAgentFingerprint(String? value) {
    final fingerprint = value?.trim();
    if (fingerprint == null || fingerprint.isEmpty) return null;
    if (!isSshAgentFingerprint(fingerprint)) {
      throw const SshEngineException('请输入有效的 SHA256 公钥指纹');
    }
    return fingerprint;
  }

  /// 在本地离线生成新的 SSH 密钥对（私钥仅存于内存，由调用方决定是否保存为凭证）。
  Future<GeneratedSshKeyPair> generateKeyPair({
    required SshKeyAlgorithm algorithm,
    String comment = '',
    String? passphrase,
  }) async {
    final generator = _keyGenerator;
    if (generator == null) {
      throw const SshEngineException('当前引擎不支持生成 SSH 密钥对');
    }
    final normalizedPassphrase = passphrase == null || passphrase.isEmpty
        ? null
        : passphrase;
    return generator.generateKeyPair(
      algorithm: algorithm,
      comment: comment.trim(),
      passphrase: normalizedPassphrase,
    );
  }

  /// 从私钥内容离线派生 OpenSSH 公钥与指纹摘要（不返回私钥原文）。
  Future<SshPublicKeyInfo> derivePublicKey(
    String privateKey, {
    String? passphrase,
  }) async {
    final generator = _keyGenerator;
    if (generator == null) {
      throw const SshEngineException('当前引擎不支持解析 SSH 公钥');
    }
    final key = privateKey.trim();
    if (key.isEmpty) {
      throw const SshEngineException('请导入或粘贴私钥');
    }
    final normalizedPassphrase = passphrase == null || passphrase.isEmpty
        ? null
        : passphrase;
    return generator.derivePublicKey(key, passphrase: normalizedPassphrase);
  }

  /// 读取已保存的 SSH 私钥凭证并离线派生公钥摘要；不向调用方返回私钥内容。
  Future<SshPublicKeyInfo> derivePublicKeyOf(Identity identity) async {
    if (identity.serviceType != ServiceType.ssh ||
        identity.authType != AuthType.privateKey) {
      throw const SshEngineException('仅 SSH 私钥凭证支持查看或部署公钥');
    }
    if (_keyGenerator == null) {
      throw const SshEngineException('当前引擎不支持解析 SSH 公钥');
    }
    final credentials = await credentialsOf(identity);
    final privateKey = credentials?.privateKey;
    if (credentials == null ||
        credentials.authType != AuthType.privateKey ||
        privateKey == null ||
        privateKey.trim().isEmpty) {
      throw const SshEngineException('所选私钥凭证的密文缺失，请重新编辑并导入私钥');
    }
    return derivePublicKey(privateKey, passphrase: credentials.passphrase);
  }

  Future<String> _encodePrivateKey(String privateKey, String? passphrase) =>
      SshPrivateKeySecret.validateAndEncode(
        privateKey,
        passphrase,
        _privateKeyValidator,
      );

  Future<Identity> _save(
    String name,
    String username,
    AuthType type,
    String secret,
    String? folderId,
    ServiceType serviceType, {
    String? rdpDomain,
  }) async {
    final id = _newId();
    final secretRef = 'sec-$id';
    await _secretStore.put(secretRef, secret);
    final identity = Identity(
      id: id,
      name: name.trim(),
      username: username,
      authType: type,
      secretRef: secretRef,
      folderId: folderId,
      serviceType: serviceType,
      rdpDomain: _normalizeRdpDomain(serviceType, rdpDomain),
    );
    try {
      return await _saveMetadata(identity);
    } on Object {
      await _restoreSecret(secretRef, null);
      rethrow;
    }
  }

  Future<void> _restoreSecret(String ref, String? previous) async {
    try {
      if (previous == null) {
        await _secretStore.delete(ref);
      } else {
        await _secretStore.put(ref, previous);
      }
    } on Object {
      throw const SecretStoreException('凭证信息保存失败，系统钥匙串恢复失败，请解锁后重新保存凭证');
    }
  }

  /// 未提供新密文或域时保留原值；域传空字符串可清空。
  /// 认证方式不可更换，需新建对应类型的凭证。
  Future<void> updateIdentity({
    required String id,
    required String name,
    required String username,
    String? password,
    AuthType? authType,
    String? privateKey,
    String? passphrase,
    String? rdpDomain,
    String? agentFingerprint,
  }) async {
    final existing = byId(id);
    if (existing == null) return;
    final type = authType ?? existing.authType;
    if (type != existing.authType) {
      throw const SshEngineException('请新建对应认证方式的凭证');
    }
    String? secret;
    switch (type) {
      case AuthType.password:
        if (password != null && password.isNotEmpty) secret = password;
      case AuthType.privateKey:
        if (privateKey != null && privateKey.trim().isNotEmpty) {
          secret = await _encodePrivateKey(privateKey, passphrase);
        } else if (passphrase != null && passphrase.isNotEmpty) {
          throw const SshEngineException('更换私钥口令时请重新导入私钥');
        }
      case AuthType.agent:
        if (existing.serviceType != ServiceType.ssh) {
          throw const SshEngineException('SSH Agent 仅支持 SSH 登录');
        }
        await _saveMetadata(
          existing.copyWith(
            name: name.trim(),
            username: username,
            agentFingerprint: agentFingerprint == null
                ? existing.agentFingerprint
                : _normalizeAgentFingerprint(agentFingerprint),
          ),
        );
        return;
      default:
        throw const SshEngineException('暂不支持此认证方式');
    }
    var secretRef = existing.secretRef;
    String? previousSecret;
    if (secret != null) {
      final shared =
          secretRef != null &&
          (await _repository.getAll()).any(
            (i) => i.id != id && i.secretRef == secretRef,
          );
      if (shared) {
        secretRef = 'sec-$id-${DateTime.now().microsecondsSinceEpoch}';
      }
      secretRef ??= 'sec-$id';
      previousSecret = await _secretStore.read(secretRef);
      await _secretStore.put(secretRef, secret);
    }
    try {
      await _saveMetadata(
        existing.copyWith(
          name: name.trim(),
          username: username,
          secretRef: secretRef,
          rdpDomain: rdpDomain == null
              ? existing.rdpDomain
              : _normalizeRdpDomain(existing.serviceType, rdpDomain),
        ),
      );
    } on Object {
      if (secret != null) await _restoreSecret(secretRef!, previousSecret);
      rethrow;
    }
  }

  /// 解出凭证对应的密码；凭证无密文引用或密文缺失时返回 null。
  Future<String?> passwordOf(Identity identity) {
    final ref = identity.secretRef;
    if (ref == null || identity.authType != AuthType.password) {
      return Future.value();
    }
    return _secretStore.read(ref);
  }

  Future<SshCredentials?> credentialsOf(Identity identity) async {
    if (identity.authType == AuthType.agent) {
      if (identity.serviceType != ServiceType.ssh) {
        throw const SshEngineException('SSH Agent 仅支持 SSH 登录');
      }
      return SshCredentials.agent(
        username: identity.username,
        agentFingerprint: identity.agentFingerprint,
      );
    }
    final ref = identity.secretRef;
    if (ref == null) return null;
    if (identity.authType != AuthType.password &&
        identity.authType != AuthType.privateKey) {
      throw const SshEngineException('暂不支持此认证方式');
    }
    final secret = await _secretStore.read(ref);
    if (secret == null) return null;
    if (identity.authType == AuthType.password) {
      return SshCredentials.password(
        secret,
        username: identity.username,
        rdpDomain: _normalizeRdpDomain(
          identity.serviceType,
          identity.rdpDomain,
        ),
      );
    }
    try {
      final key = SshPrivateKeySecret.decode(secret);
      return SshCredentials.privateKey(
        key.key,
        passphrase: key.passphrase,
        username: identity.username,
      );
    } on Object {
      throw const SecretStoreException('已保存的私钥凭证无法读取，请重新编辑并导入私钥');
    }
  }

  String? _normalizeRdpDomain(ServiceType type, String? value) {
    if (type != ServiceType.rdp) return null;
    final domain = value?.trim();
    return domain == null || domain.isEmpty ? null : domain;
  }

  /// 整组检查引用后再删除；共享密文继续由单项删除判断是否仍被保留的凭证使用。
  Future<void> removeInFolders(Set<String> folderIds) async {
    final targets = (await _repository.getAll())
        .where((identity) => folderIds.contains(identity.folderId))
        .toList();
    for (final identity in targets) {
      if (await _repository.isReferenced(identity.id)) {
        throw StateError('凭证正在被网关或服务使用，请先修改对应的凭证配置');
      }
    }
    for (final identity in targets) {
      await remove(identity.id);
    }
  }

  /// 仅删除未被服务或网关引用的凭证及其密文。
  Future<void> remove(String id) async {
    if (await _repository.isReferenced(id)) {
      throw StateError('凭证正在被网关或服务使用，请先修改对应的凭证配置');
    }
    final all = await _repository.getAll();
    final identity = all.firstWhereOrNull((identity) => identity.id == id);
    final ref = identity?.secretRef;
    final ownsSecret =
        ref != null && !all.any((i) => i.id != id && i.secretRef == ref);
    final secret = !ownsSecret ? null : await _secretStore.read(ref);
    if (ownsSecret) await _secretStore.delete(ref);
    try {
      // 仓库会复查引用；检查后被绑定或删除失败时，恢复原密文。
      await _repository.remove(id);
    } on Object {
      if (ownsSecret && secret != null) {
        try {
          await _secretStore.put(ref, secret);
        } on Object {
          throw const SecretStoreException('凭证删除失败，系统钥匙串恢复失败，请解锁后重新保存凭证');
        }
      }
      rethrow;
    }
  }
}
