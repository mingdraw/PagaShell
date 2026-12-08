/// SSH 密钥算法规格。
enum SshKeyAlgorithm {
  ed25519(wireId: 'ed25519', label: 'Ed25519', defaultFileName: 'id_ed25519'),
  ecdsaP256(
    wireId: 'ecdsa_p256',
    label: 'ECDSA P-256',
    defaultFileName: 'id_ecdsa',
  ),
  ecdsaP384(
    wireId: 'ecdsa_p384',
    label: 'ECDSA P-384',
    defaultFileName: 'id_ecdsa_p384',
  ),
  rsa3072(wireId: 'rsa_3072', label: 'RSA 3072', defaultFileName: 'id_rsa'),
  rsa4096(
    wireId: 'rsa_4096',
    label: 'RSA 4096',
    defaultFileName: 'id_rsa_4096',
  );

  const SshKeyAlgorithm({
    required this.wireId,
    required this.label,
    required this.defaultFileName,
  });

  final String wireId;
  final String label;
  final String defaultFileName;

  static SshKeyAlgorithm? tryFromWireId(String value) {
    for (final algorithm in values) {
      if (algorithm.wireId == value) return algorithm;
    }
    return null;
  }
}

/// 本地生成的 SSH 密钥对（私钥仅存于内存，禁止序列化入日志或普通存储）。
class GeneratedSshKeyPair {
  const GeneratedSshKeyPair({
    required this.privateKeyPem,
    required this.publicKeyOpenSsh,
    required this.fingerprintSha256,
    required this.algorithm,
    this.comment = '',
  });

  final String privateKeyPem;
  final String publicKeyOpenSsh;
  final String fingerprintSha256;
  final String algorithm;
  final String comment;

  SshPublicKeyInfo get publicKeyInfo => SshPublicKeyInfo(
    publicKeyOpenSsh: publicKeyOpenSsh,
    fingerprintSha256: fingerprintSha256,
    algorithm: algorithm,
    comment: comment,
  );

  @override
  String toString() =>
      'GeneratedSshKeyPair('
      'algorithm: $algorithm, '
      'fingerprintSha256: $fingerprintSha256, '
      'comment: $comment'
      ')';
}

/// 由私钥派生或从 `.pub` 文件解析出的 SSH 公钥摘要。
class SshPublicKeyInfo {
  const SshPublicKeyInfo({
    required this.publicKeyOpenSsh,
    required this.fingerprintSha256,
    required this.algorithm,
    this.comment = '',
  });

  final String publicKeyOpenSsh;
  final String fingerprintSha256;
  final String algorithm;
  final String comment;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is SshPublicKeyInfo &&
          publicKeyOpenSsh == other.publicKeyOpenSsh &&
          fingerprintSha256 == other.fingerprintSha256 &&
          algorithm == other.algorithm &&
          comment == other.comment;

  @override
  int get hashCode =>
      Object.hash(publicKeyOpenSsh, fingerprintSha256, algorithm, comment);

  @override
  String toString() =>
      'SshPublicKeyInfo('
      'algorithm: $algorithm, '
      'fingerprintSha256: $fingerprintSha256, '
      'comment: $comment'
      ')';
}

/// 公钥部署到目标服务器 `authorized_keys` 的结果状态。
enum PublicKeyDeployStatus { deployed, alreadyPresent }

/// 远端主机 `~/.ssh/*.pub` 中的公钥条目（不含私钥内容）。
class RemotePublicKeyEntry {
  const RemotePublicKeyEntry({
    required this.fileName,
    required this.remotePath,
    required this.publicKeyOpenSsh,
    required this.fingerprintSha256,
    required this.algorithm,
    this.comment = '',
  });

  final String fileName;
  final String remotePath;
  final String publicKeyOpenSsh;
  final String fingerprintSha256;
  final String algorithm;
  final String comment;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is RemotePublicKeyEntry &&
          fileName == other.fileName &&
          remotePath == other.remotePath &&
          publicKeyOpenSsh == other.publicKeyOpenSsh &&
          fingerprintSha256 == other.fingerprintSha256 &&
          algorithm == other.algorithm &&
          comment == other.comment;

  @override
  int get hashCode => Object.hash(
    fileName,
    remotePath,
    publicKeyOpenSsh,
    fingerprintSha256,
    algorithm,
    comment,
  );

  @override
  String toString() =>
      'RemotePublicKeyEntry('
      'fileName: $fileName, '
      'remotePath: $remotePath, '
      'algorithm: $algorithm, '
      'fingerprintSha256: $fingerprintSha256, '
      'comment: $comment'
      ')';
}

/// 本地 SSH 密钥生成与公钥派生能力（不依赖网络连接）。
abstract interface class SshKeyGenerator {
  Future<GeneratedSshKeyPair> generateKeyPair({
    required SshKeyAlgorithm algorithm,
    String comment = '',
    String? passphrase,
  });

  Future<SshPublicKeyInfo> derivePublicKey(
    String privateKey, {
    String? passphrase,
  });
}

/// 已建立 SSH 会话的公钥部署与远端公钥管理可选能力。
abstract interface class PublicKeyDeploySession {
  Future<PublicKeyDeployStatus> deployPublicKey(String publicKey);

  Future<List<RemotePublicKeyEntry>> listRemotePublicKeys();

  Future<RemotePublicKeyEntry> generateRemoteKeyPair({
    required SshKeyAlgorithm algorithm,
    String? fileName,
    String comment = '',
  });

  Future<void> close();
}
