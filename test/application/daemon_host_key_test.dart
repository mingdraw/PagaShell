import 'package:flutter_test/flutter_test.dart';
import 'package:pagashell/application/daemon/daemon_host_key.dart';
import 'package:pagashell/domain/ssh/host_key.dart';

void main() {
  const presented = {
    'hostname': 'gateway',
    'port': 2222.0,
    'keyType': 'ssh-ed25519',
    'fingerprint': 'new',
  };

  test('daemon SSH keys require typed fields and keep the SSH namespace', () {
    final key = decodeDaemonHostKey({...presented, 'protocol': 'rdp'})!;
    expect(key.hostname, 'gateway');
    expect(key.port, 2222);
    expect(key.protocol, ServerIdentityProtocol.ssh);
    for (final field in presented.keys) {
      expect(decodeDaemonHostKey({...presented}..remove(field)), isNull);
      expect(decodeDaemonHostKey({...presented, field: false}), isNull);
    }
    expect(decodeDaemonHostKey({...presented, 'port': '2222'}), isNull);
    expect(decodeDaemonHostKey(null), isNull);
    expect(decodeDaemonHostKey([presented]), isNull);
  });

  test('only project callbacks can select PagaCode TLS', () {
    final node = {...presented, 'protocol': 'pagacode'};
    expect(decodeDaemonHostKey(node)!.protocol, ServerIdentityProtocol.ssh);
    expect(
      decodeDaemonHostKey(node, project: true)!.protocol,
      ServerIdentityProtocol.pagacode,
    );
    expect(
      decodeDaemonHostKey(presented, project: true)!.protocol,
      ServerIdentityProtocol.ssh,
    );
    expect(
      decodeDaemonHostKey({...presented, 'protocol': 'rdp'}, project: true),
      isNull,
    );
  });

  test(
    'a review requires the presented key and compares valid trusted keys',
    () {
      expect(decodeDaemonHostKeyReview({'trusted': presented}), isNull);
      expect(
        decodeDaemonHostKeyReview({'presented': <String, Object>{}}),
        isNull,
      );
      HostKeyReview review(Object? trusted) => decodeDaemonHostKeyReview({
        'presented': presented,
        'trusted': trusted,
      })!;
      expect(review(null).trusted, isNull);
      expect(review({'port': 22}).trusted, isNull);
      expect(review(presented).hasChanged, isFalse);
      expect(review({...presented, 'fingerprint': 'old'}).hasChanged, isTrue);
      expect(review({...presented, 'keyType': 'ssh-rsa'}).hasChanged, isTrue);
    },
  );
}
