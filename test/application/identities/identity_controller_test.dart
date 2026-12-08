import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:pagashell/application/identities/identity_controller.dart';
import 'package:pagashell/application/identities/public_key_deploy_controller.dart';
import 'package:pagashell/domain/entities/host.dart';
import 'package:pagashell/domain/entities/identity.dart';
import 'package:pagashell/domain/ssh/ssh_engine.dart';
import 'package:pagashell/domain/ssh/ssh_public_key.dart';
import 'package:pagashell/domain/vault/secret_store.dart';
import 'package:pagashell/infrastructure/db/in_memory_identity_repository.dart';
import 'package:pagashell/infrastructure/vault/in_memory_secret_store.dart';

import '../../support/fake_private_key_validator.dart';
import '../../support/in_memory_binding.dart';

class _FakeKeyGenerator implements SshKeyGenerator {
  final List<({SshKeyAlgorithm algorithm, String comment, String? passphrase})>
  generateCalls = [];
  final List<({String privateKey, String? passphrase})> deriveCalls = [];

  GeneratedSshKeyPair? nextKeyPair;
  SshPublicKeyInfo? nextPublicKey;
  Object? error;

  @override
  Future<GeneratedSshKeyPair> generateKeyPair({
    required SshKeyAlgorithm algorithm,
    String comment = '',
    String? passphrase,
  }) async {
    generateCalls.add((
      algorithm: algorithm,
      comment: comment,
      passphrase: passphrase,
    ));
    if (error != null) throw error!;
    return nextKeyPair ??
        GeneratedSshKeyPair(
          privateKeyPem: '-----BEGIN OPENSSH PRIVATE KEY-----\nSECRET_KEY_MATERIAL\n-----END OPENSSH PRIVATE KEY-----',
          publicKeyOpenSsh:
              'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAITestGeneratedKey $comment'
                  .trim(),
          fingerprintSha256: 'SHA256:generatedFingerprint123',
          algorithm: algorithm.label,
          comment: comment,
        );
  }

  @override
  Future<SshPublicKeyInfo> derivePublicKey(
    String privateKey, {
    String? passphrase,
  }) async {
    deriveCalls.add((privateKey: privateKey, passphrase: passphrase));
    if (error != null) throw error!;
    return nextPublicKey ??
        const SshPublicKeyInfo(
          publicKeyOpenSsh:
              'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDerivedKey deploy@host',
          fingerprintSha256: 'SHA256:derivedFingerprint456',
          algorithm: 'Ed25519',
          comment: 'deploy@host',
        );
  }
}

void main() {
  group('IdentityController SSH key generation & public key derivation', () {
    late InMemoryIdentityRepository repo;
    late InMemorySecretStore secrets;
    late FakePrivateKeyValidator validator;
    late _FakeKeyGenerator generator;
    late IdentityController controller;

    setUp(() {
      repo = InMemoryIdentityRepository();
      secrets = InMemorySecretStore();
      validator = FakePrivateKeyValidator();
      generator = _FakeKeyGenerator();
      controller = IdentityController(
        repository: repo,
        secretStore: secrets,
        privateKeyValidator: validator,
        keyGenerator: generator,
      )..onInit();
    });

    tearDown(() {
      controller.onClose();
      repo.dispose();
    });

    test('canGenerateKeyPair 反映是否注入了 SshKeyGenerator', () {
      expect(controller.canGenerateKeyPair, isTrue);

      final withoutGenerator = IdentityController(
        repository: repo,
        secretStore: secrets,
        privateKeyValidator: validator,
      );
      expect(withoutGenerator.canGenerateKeyPair, isFalse);
    });

    test('generateKeyPair 透传算法、裁剪备注并归一空口令，不泄露私钥到 toString', () async {
      final pair = await controller.generateKeyPair(
        algorithm: SshKeyAlgorithm.ed25519,
        comment: '  root@pagashell  ',
        passphrase: '',
      );

      expect(generator.generateCalls, hasLength(1));
      expect(generator.generateCalls.single.algorithm, SshKeyAlgorithm.ed25519);
      expect(generator.generateCalls.single.comment, 'root@pagashell');
      expect(generator.generateCalls.single.passphrase, isNull);
      expect(pair.publicKeyOpenSsh, startsWith('ssh-ed25519 '));
      expect(pair.toString(), isNot(contains('SECRET_KEY_MATERIAL')));

      await controller.generateKeyPair(
        algorithm: SshKeyAlgorithm.rsa4096,
        comment: 'prod',
        passphrase: ' keep spaces ',
      );
      expect(generator.generateCalls.last.algorithm, SshKeyAlgorithm.rsa4096);
      expect(generator.generateCalls.last.passphrase, ' keep spaces ');
    });

    test('未注入密钥生成器时 generateKeyPair 与 derivePublicKey 抛出明确异常', () async {
      final unconfigured = IdentityController(
        repository: repo,
        secretStore: secrets,
        privateKeyValidator: validator,
      );

      await expectLater(
        unconfigured.generateKeyPair(algorithm: SshKeyAlgorithm.ed25519),
        throwsA(
          isA<SshEngineException>().having(
            (e) => e.message,
            'message',
            '当前引擎不支持生成 SSH 密钥对',
          ),
        ),
      );
      await expectLater(
        unconfigured.derivePublicKey('private-key'),
        throwsA(
          isA<SshEngineException>().having(
            (e) => e.message,
            'message',
            '当前引擎不支持解析 SSH 公钥',
          ),
        ),
      );
    });

    test('derivePublicKey 拒绝空白私钥并正确传递口令', () async {
      await expectLater(
        controller.derivePublicKey('   \n  '),
        throwsA(
          isA<SshEngineException>().having(
            (e) => e.message,
            'message',
            '请导入或粘贴私钥',
          ),
        ),
      );
      expect(generator.deriveCalls, isEmpty);

      final info = await controller.derivePublicKey(
        '  PRIVATE_KEY_BODY  ',
        passphrase: 'pass phrase',
      );
      expect(generator.deriveCalls, [
        (privateKey: 'PRIVATE_KEY_BODY', passphrase: 'pass phrase'),
      ]);
      expect(info.fingerprintSha256, 'SHA256:derivedFingerprint456');
      expect(info.toString(), isNot(contains('PRIVATE_KEY_BODY')));
    });

    test('derivePublicKeyOf 从已保存的 SSH 私钥凭证派生公钥且不泄露私钥原文', () async {
      final identity = await controller.saveWithPrivateKey(
        name: 'deploy-key',
        username: 'deploy',
        privateKey: 'SUPER_SECRET_PRIVATE_KEY_DATA',
        passphrase: 'my-secret-passphrase',
      );

      final info = await controller.derivePublicKeyOf(identity);

      expect(generator.deriveCalls, [
        (
          privateKey: 'SUPER_SECRET_PRIVATE_KEY_DATA',
          passphrase: 'my-secret-passphrase',
        ),
      ]);
      expect(info.publicKeyOpenSsh, contains('ssh-ed25519'));
      expect(info.toString(), isNot(contains('SUPER_SECRET_PRIVATE_KEY_DATA')));
      expect(info.toString(), isNot(contains('my-secret-passphrase')));
    });

    test('derivePublicKeyOf 拒绝密码凭证、桌面凭证、缺失密文和损坏密文', () async {
      final sshPassword = await controller.saveWithPassword(
        name: 'ssh-pwd',
        username: 'root',
        password: 'pw',
      );
      final rdpIdentity = await controller.saveWithPassword(
        name: 'rdp-pwd',
        username: 'administrator',
        password: 'pw',
        serviceType: ServiceType.rdp,
      );

      for (final invalid in [sshPassword, rdpIdentity]) {
        await expectLater(
          controller.derivePublicKeyOf(invalid),
          throwsA(
            isA<SshEngineException>().having(
              (e) => e.message,
              'message',
              '仅 SSH 私钥凭证支持查看或部署公钥',
            ),
          ),
        );
      }

      const missingSecret = Identity(
        id: 'missing',
        name: 'missing-key',
        username: 'root',
        authType: AuthType.privateKey,
        secretRef: 'sec-missing',
      );
      await expectLater(
        controller.derivePublicKeyOf(missingSecret),
        throwsA(
          isA<SshEngineException>().having(
            (e) => e.message,
            'message',
            '所选私钥凭证的密文缺失，请重新编辑并导入私钥',
          ),
        ),
      );

      await secrets.put('sec-corrupt', 'RAW_SECRET_PAYLOAD_SHOULD_NOT_LEAK');
      const corruptSecret = Identity(
        id: 'corrupt',
        name: 'corrupt-key',
        username: 'root',
        authType: AuthType.privateKey,
        secretRef: 'sec-corrupt',
      );
      await expectLater(
        controller.derivePublicKeyOf(corruptSecret),
        throwsA(
          isA<SecretStoreException>().having(
            (e) => e.message,
            'message',
            isNot(contains('RAW_SECRET_PAYLOAD_SHOULD_NOT_LEAK')),
          ),
        ),
      );
      expect(generator.deriveCalls, isEmpty);
    });

    test('InMemoryBinding 正确装配 keyGenerator 与 PublicKeyDeployController', () {
      Get.testMode = true;
      addTearDown(Get.reset);

      InMemoryBinding(sshKeyGenerator: generator).dependencies();

      final wiredIdentities = Get.find<IdentityController>();
      expect(wiredIdentities.canGenerateKeyPair, isTrue);
      expect(Get.isRegistered<PublicKeyDeployController>(), isTrue);
    });
  });
}
