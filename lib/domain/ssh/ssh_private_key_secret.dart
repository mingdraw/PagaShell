import 'dart:convert';

import 'ssh_engine.dart';

/// A private key and its optional passphrase as stored in the vault.
class SshPrivateKeySecret {
  const SshPrivateKeySecret(this.key, this.passphrase);

  static const maxKeyBytes = 1024 * 1024;

  final String key;
  final String? passphrase;

  static Future<String> validateAndEncode(
    String privateKey,
    String? passphrase,
    PrivateKeyValidator? validator,
  ) async {
    final key = privateKey.trim();
    if (key.isEmpty) throw const SshEngineException('请导入或粘贴私钥');
    if (utf8.encode(key).length > maxKeyBytes) {
      throw const SshEngineException('私钥内容不能超过 1 MiB');
    }
    if (validator == null) throw const SshEngineException('未配置私钥校验器，无法保存');
    final phrase = passphrase == '' ? null : passphrase;
    await validator.validatePrivateKey(key, passphrase: phrase);
    return jsonEncode({'version': 1, 'privateKey': key, 'passphrase': phrase});
  }

  factory SshPrivateKeySecret.decode(String secret) {
    final Object? decoded;
    try {
      decoded = jsonDecode(secret);
    } on FormatException {
      // A JSON parse error may include a fragment of the vault value.
      throw const FormatException();
    }
    if (decoded is! Map<String, dynamic> || decoded['version'] != 1) {
      throw const FormatException();
    }
    final Object? key = decoded['privateKey'];
    final Object? phrase = decoded['passphrase'];
    if (key is! String ||
        key.trim().isEmpty ||
        utf8.encode(key).length > maxKeyBytes ||
        (phrase != null && phrase is! String)) {
      throw const FormatException();
    }
    return SshPrivateKeySecret(key, phrase as String?);
  }
}
