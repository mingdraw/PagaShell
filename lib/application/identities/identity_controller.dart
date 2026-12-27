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
import '../folders/directory_controller.dart';

/// 凭证控制器：管理可复用的密码、私钥或 SSH Agent 登录身份。
///
/// 密码、私钥及口令经 [SecretStore] 存取，实体上只保留引用；
/// 依赖通过构造函数显式注入（装配见 AppBinding）。
class IdentityController extends DirectoryController<Identity> {
  IdentityController({
    required this._repository,
    required this._secretStore,
    this._privateKeyValidator,
    this._keyGenerator,
    this._treeRepository,
  }) : super(_repository.watchAll);

  final IdentityRepository _repository;
  final SecretStore _secretStore;
  final PrivateKeyValidator? _privateKeyValidator;
  final SshKeyGenerator? _keyGenerator;
  final IdentityTreeRepository? _treeRepository;

  bool get canGenerateKeyPair => _keyGenerator != null;

  RxList<Identity> get identities => entries;
  static int _idSequence = 0;

  /// 读仓库中的最新凭证，不依赖侧边栏订阅是否已完成首帧刷新。
  Future<Identity?> findSaved(String? id) =>
      id == null ? Future.value() : _repository.getById(id);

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
  }) async => _save(
    name,
    username,
    AuthType.password,
    password,
    folderId,
    serviceType,
    rdpDomain: rdpDomain,
  );

  /// 私钥与口令一起保存到系统钥匙串，普通存储仅保存引用。
  Future<Identity> saveWithPrivateKey({
    required String name,
    required String username,
    required String privateKey,
    String? passphrase,
    String? folderId,
  }) async => _save(
    name,
    username,
    AuthType.privateKey,
    await _encodePrivateKey(privateKey, passphrase),
    folderId,
    ServiceType.ssh,
  );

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
    return generator.generateKeyPair(
      algorithm: algorithm,
      comment: comment.trim(),
      passphrase: _passphrase(passphrase),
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
    return generator.derivePublicKey(key, passphrase: _passphrase(passphrase));
  }

  String? _passphrase(String? value) => value == '' ? null : value;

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
    return _withSecret(
      secretRef,
      secret,
      null,
      () => _saveMetadata(
        Identity(
          id: id,
          name: name.trim(),
          username: username,
          authType: type,
          secretRef: secretRef,
          folderId: folderId,
          serviceType: serviceType,
          rdpDomain: _normalizeRdpDomain(serviceType, rdpDomain),
        ),
      ),
    );
  }

  // 单个凭证只有密文写入成功、后续仓库操作失败时才回滚。
  Future<T> _withSecret<T>(
    String ref,
    String? value,
    String? previous,
    Future<T> Function() commit,
  ) async {
    Future<void> write(String? next) =>
        next == null ? _secretStore.delete(ref) : _secretStore.put(ref, next);
    await write(value);
    try {
      return await commit();
    } on Object {
      if (previous != null || value != null) {
        try {
          await write(previous);
        } on Object {
          throw value == null
              ? const SecretStoreException('凭证删除失败，系统钥匙串恢复失败，请解锁后重新保存凭证')
              : const SecretStoreException('凭证信息保存失败，系统钥匙串恢复失败，请解锁后重新保存凭证');
        }
      }
      rethrow;
    }
  }

  bool _shared(List<Identity> all, String id, String ref) =>
      all.any((i) => i.id != id && i.secretRef == ref);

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
    final ref = existing.secretRef;
    Future<Identity> save(String? target) => _saveMetadata(
      existing.copyWith(
        name: name.trim(),
        username: username,
        secretRef: target,
        rdpDomain: rdpDomain == null
            ? existing.rdpDomain
            : _normalizeRdpDomain(existing.serviceType, rdpDomain),
      ),
    );
    if (secret == null) {
      await save(ref);
      return;
    }
    final target = ref != null && _shared(await _repository.getAll(), id, ref)
        ? 'sec-$id-${DateTime.now().microsecondsSinceEpoch}'
        : ref ?? 'sec-$id';
    await _withSecret(
      target,
      secret,
      await _secretStore.read(target),
      () => save(target),
    );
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
      await _checkRemoval(identity.id);
    }
    for (final identity in targets) {
      await remove(identity.id);
    }
  }

  Future<void> _checkRemoval(String id) async {
    if (await _repository.isReferenced(id)) {
      throw StateError('凭证正在被网关或服务使用，请先修改对应的凭证配置');
    }
  }

  /// 仅删除未被服务或网关引用的凭证及其密文。
  Future<void> remove(String id) async {
    await _checkRemoval(id);
    final all = await _repository.getAll();
    final ref = all.firstWhereOrNull((item) => item.id == id)?.secretRef;
    Future<void> commit() => _repository.remove(id);
    if (ref == null || _shared(all, id, ref)) return commit();
    // 仓库会复查引用；检查后被绑定或删除失败时，恢复原密文。
    return _withSecret(ref, null, await _secretStore.read(ref), commit);
  }
}
