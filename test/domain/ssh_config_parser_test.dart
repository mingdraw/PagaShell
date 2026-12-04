import 'package:flutter_test/flutter_test.dart';
import 'package:pagashell/domain/import/ssh_config_parser.dart';

void main() {
  const parser = SshConfigParser(localUsername: 'local-user');

  test(
    'uses ordered OpenSSH defaults, negation, and additive identity files',
    () {
      final result = parser.parse('''
Host api cache
  HostName = "example.test" # an inline comment
  IdentityFile "~/.ssh/work key#1"
Host a?i !cache
  Port 2201
  IdentityFile ~/.ssh/shared
Host *
  User deploy
  Port 22
  IdentityFile ~/.ssh/shared
''');
      expect(result.entries.map((entry) => entry.alias), ['api', 'cache']);
      final api = result.entries.first.endpoint!;
      final cache = result.entries.last.endpoint!;
      expect(api.address, 'deploy@example.test:2201');
      expect(cache.address, 'deploy@example.test:22');
      expect(api.identityFiles, ['~/.ssh/work key#1', '~/.ssh/shared']);
    },
  );

  test(
    'resolves one jump and never downgrades invalid or nested proxy routes',
    () {
      final result = parser.parse('''
Include parts/*.conf
Host server
  ProxyJump admin@BASTION:2200
Host ipv6
  ProxyJump ssh://root@[2001:db8::1]:2222
Host bastion
  HostName bastion.test
  IdentityFile ~/.ssh/hop
Host multi
  ProxyJump bastion,another
Host nested
  ProxyJump server
Host unsafe
  ProxyCommand arbitrary arguments
Host invalid
  Port not-a-port
Match exec "custom program"
  User invalid-user
Host direct
  ProxyJump none
''');
      final entries = {for (final entry in result.entries) entry.alias: entry};
      expect(result.hasUnsupportedSections, isTrue);
      final jump = entries['server']!.jump!;
      expect(jump.address, 'admin@bastion.test:2200');
      expect(jump.identityFiles, ['~/.ssh/hop']);
      expect(entries['ipv6']!.jump!.address, 'root@[2001:db8::1]:2222');
      for (final alias in ['multi', 'nested', 'unsafe']) {
        expect(entries[alias]!.issue, SshConfigIssue.unsupportedProxy);
      }
      expect(entries['invalid']!.issue, SshConfigIssue.invalidEndpoint);
      expect(entries['direct']!.endpoint!.username, 'local-user');
      expect(entries['direct']!.jump, isNull);
    },
  );
}
