import 'package:flutter_test/flutter_test.dart';
import 'package:pagashell/domain/ssh/ssh_public_key.dart';

void main() {
  group('SshKeyAlgorithm', () {
    test('exposes expected wireId, label, and defaultFileName', () {
      expect(SshKeyAlgorithm.ed25519.wireId, 'ed25519');
      expect(SshKeyAlgorithm.ed25519.label, 'Ed25519');
      expect(SshKeyAlgorithm.ed25519.defaultFileName, 'id_ed25519');

      expect(SshKeyAlgorithm.ecdsaP256.wireId, 'ecdsa_p256');
      expect(SshKeyAlgorithm.ecdsaP256.label, 'ECDSA P-256');
      expect(SshKeyAlgorithm.ecdsaP256.defaultFileName, 'id_ecdsa');

      expect(SshKeyAlgorithm.ecdsaP384.wireId, 'ecdsa_p384');
      expect(SshKeyAlgorithm.ecdsaP384.label, 'ECDSA P-384');
      expect(SshKeyAlgorithm.ecdsaP384.defaultFileName, 'id_ecdsa_p384');

      expect(SshKeyAlgorithm.rsa3072.wireId, 'rsa_3072');
      expect(SshKeyAlgorithm.rsa3072.label, 'RSA 3072');
      expect(SshKeyAlgorithm.rsa3072.defaultFileName, 'id_rsa');

      expect(SshKeyAlgorithm.rsa4096.wireId, 'rsa_4096');
      expect(SshKeyAlgorithm.rsa4096.label, 'RSA 4096');
      expect(SshKeyAlgorithm.rsa4096.defaultFileName, 'id_rsa_4096');
    });

    test(
      'tryFromWireId resolves known wire IDs and returns null otherwise',
      () {
        for (final algorithm in SshKeyAlgorithm.values) {
          expect(SshKeyAlgorithm.tryFromWireId(algorithm.wireId), algorithm);
        }
        expect(SshKeyAlgorithm.tryFromWireId('unknown'), isNull);
        expect(SshKeyAlgorithm.tryFromWireId(''), isNull);
      },
    );
  });

  group('GeneratedSshKeyPair', () {
    test('toString never leaks privateKeyPem', () {
      const secretPem =
          '-----BEGIN OPENSSH PRIVATE KEY-----\n'
          'SECRET-MATERIAL-DO-NOT-LOG\n'
          '-----END OPENSSH PRIVATE KEY-----';
      const pair = GeneratedSshKeyPair(
        privateKeyPem: secretPem,
        publicKeyOpenSsh:
            'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIexample alice@host',
        fingerprintSha256: 'SHA256:abcdef123456',
        algorithm: 'Ed25519',
        comment: 'alice@host',
      );

      final text = pair.toString();
      expect(text, isNot(contains(secretPem)));
      expect(text, isNot(contains('SECRET-MATERIAL-DO-NOT-LOG')));
      expect(text, isNot(contains('BEGIN OPENSSH PRIVATE KEY')));
      expect(text, contains('Ed25519'));
      expect(text, contains('SHA256:abcdef123456'));
      expect(text, contains('alice@host'));

      expect(
        pair.publicKeyInfo,
        const SshPublicKeyInfo(
          publicKeyOpenSsh:
              'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIexample alice@host',
          fingerprintSha256: 'SHA256:abcdef123456',
          algorithm: 'Ed25519',
          comment: 'alice@host',
        ),
      );
    });
  });

  group('SshPublicKeyInfo & RemotePublicKeyEntry', () {
    test('value equality and defaults work for SshPublicKeyInfo', () {
      const a = SshPublicKeyInfo(
        publicKeyOpenSsh: 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIexample',
        fingerprintSha256: 'SHA256:fp1',
        algorithm: 'Ed25519',
      );
      const b = SshPublicKeyInfo(
        publicKeyOpenSsh: 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIexample',
        fingerprintSha256: 'SHA256:fp1',
        algorithm: 'Ed25519',
        comment: '',
      );
      const c = SshPublicKeyInfo(
        publicKeyOpenSsh: 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIexample',
        fingerprintSha256: 'SHA256:fp2',
        algorithm: 'Ed25519',
      );

      expect(a, equals(b));
      expect(a.hashCode, equals(b.hashCode));
      expect(a, isNot(equals(c)));
      expect(a.toString(), contains('SHA256:fp1'));
    });

    test('value equality and defaults work for RemotePublicKeyEntry', () {
      const a = RemotePublicKeyEntry(
        fileName: 'id_ed25519.pub',
        remotePath: '/home/deploy/.ssh/id_ed25519.pub',
        publicKeyOpenSsh:
            'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIexample deploy@srv',
        fingerprintSha256: 'SHA256:fp1',
        algorithm: 'Ed25519',
        comment: 'deploy@srv',
      );
      const b = RemotePublicKeyEntry(
        fileName: 'id_ed25519.pub',
        remotePath: '/home/deploy/.ssh/id_ed25519.pub',
        publicKeyOpenSsh:
            'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIexample deploy@srv',
        fingerprintSha256: 'SHA256:fp1',
        algorithm: 'Ed25519',
        comment: 'deploy@srv',
      );

      expect(a, equals(b));
      expect(a.hashCode, equals(b.hashCode));
      expect(a.toString(), contains('id_ed25519.pub'));
      expect(PublicKeyDeployStatus.values, [
        PublicKeyDeployStatus.deployed,
        PublicKeyDeployStatus.alreadyPresent,
      ]);
    });
  });
}
