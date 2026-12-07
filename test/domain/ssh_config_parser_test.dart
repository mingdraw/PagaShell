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

  test('resolves single, comma-separated, and recursive jumps while rejecting unsupported proxies', () {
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
    expect(entries['server']!.jumps.map((h) => h.address), [
      'admin@bastion.test:2200',
    ]);

    expect(entries['ipv6']!.jump!.address, 'root@[2001:db8::1]:2222');

    final multi = entries['multi']!;
    expect(multi.issue, isNull);
    expect(multi.jumps.map((h) => h.address), [
      'local-user@bastion.test:22',
      'local-user@another:22',
    ]);
    expect(multi.jumps.first.identityFiles, ['~/.ssh/hop']);
    expect(multi.jump!.address, 'local-user@another:22');

    final nested = entries['nested']!;
    expect(nested.issue, isNull);
    expect(nested.jumps.map((h) => h.address), [
      'admin@bastion.test:2200',
      'local-user@server:22',
    ]);
    expect(nested.jumps.first.identityFiles, ['~/.ssh/hop']);
    expect(nested.jump!.address, 'local-user@server:22');

    expect(entries['unsafe']!.issue, SshConfigIssue.unsupportedProxy);
    expect(entries['invalid']!.issue, SshConfigIssue.invalidEndpoint);
    expect(entries['direct']!.endpoint!.username, 'local-user');
    expect(entries['direct']!.jumps, isEmpty);
    expect(entries['direct']!.jump, isNull);
  });

  test('supports combined recursive + comma-separated chains up to 5 hops and honors OpenSSH first-hop override semantics', () {
    final result = parser.parse('''
Host h1
  HostName 10.0.0.1
  User u1
  Port 2201
  IdentityFile ~/.ssh/k1
  ProxyJump none
Host h2
  HostName 10.0.0.2
  User u2
  IdentityFile ~/.ssh/k2
  ProxyJump h1
Host h3
  HostName 10.0.0.3
  User u3
  ProxyJump h2
Host h4
  HostName 10.0.0.4
  User u4
  ProxyJump h3
Host h5
  HostName 10.0.0.5
  User u5
  ProxyJump h4
Host deep-five
  HostName 10.0.0.99
  ProxyJump h5
Host comma-five
  HostName 10.0.0.98
  ProxyJump h1,h2,h3,h4,h5
Host mixed-chain
  HostName 10.0.0.97
  ProxyJump h2,u3@10.0.0.3:2203,ssh://u4@[2001:db8::4]:2204
Host same-ip-diff-ports
  HostName 10.0.0.96
  ProxyJump 127.0.0.1:2201,127.0.0.1:2202
Host *
  ProxyJump h1
''');
    final entries = {for (final entry in result.entries) entry.alias: entry};

    expect(entries['deep-five']!.issue, isNull);
    expect(entries['deep-five']!.jumps.map((h) => h.alias), [
      'h1',
      'h2',
      'h3',
      'h4',
      'h5',
    ]);
    expect(entries['deep-five']!.jumps.first.address, 'u1@10.0.0.1:2201');
    expect(entries['deep-five']!.jumps.first.identityFiles, ['~/.ssh/k1']);
    expect(entries['deep-five']!.jumps[1].identityFiles, ['~/.ssh/k2']);

    // OpenSSH -J h1,h2,... overrides ProxyJump on non-first hops, so h2..h5
    // do not duplicate h1 in comma-five.
    expect(entries['comma-five']!.issue, isNull);
    expect(entries['comma-five']!.jumps.map((h) => h.alias), [
      'h1',
      'h2',
      'h3',
      'h4',
      'h5',
    ]);

    // First hop h2 honors its own ProxyJump h1; subsequent hops append cleanly.
    expect(entries['mixed-chain']!.issue, isNull);
    expect(entries['mixed-chain']!.jumps.map((h) => h.address), [
      'u1@10.0.0.1:2201',
      'u2@10.0.0.2:22',
      'u3@10.0.0.3:2203',
      'u4@[2001:db8::4]:2204',
    ]);

    // Distinct ports on the same host are allowed as sequential hops.
    expect(entries['same-ip-diff-ports']!.issue, isNull);
    expect(entries['same-ip-diff-ports']!.jumps.map((h) => h.address), [
      'u1@10.0.0.1:2201',
      'local-user@127.0.0.1:2201',
      'local-user@127.0.0.1:2202',
    ]);
  });

  test(
    'rejects ProxyJump cycles, chains longer than 5 hops, and malformed hops',
    () {
      final result = parser.parse('''
Host self-loop
  HostName 10.1.0.1
  ProxyJump self-loop
Host cyc-a
  HostName 10.1.0.2
  ProxyJump cyc-b
Host cyc-b
  HostName 10.1.0.3
  ProxyJump cyc-a
Host via-cycle
  HostName 10.1.0.4
  ProxyJump cyc-a
Host back-to-target
  HostName 10.1.0.5
  ProxyJump ok1,back-to-target
Host dup-hop
  HostName 10.1.0.6
  ProxyJump ok1,ok1
Host ok1
  HostName 10.2.0.1
Host ok2
  HostName 10.2.0.2
  ProxyJump ok1
Host ok3
  HostName 10.2.0.3
  ProxyJump ok2
Host ok4
  HostName 10.2.0.4
  ProxyJump ok3
Host ok5
  HostName 10.2.0.5
  ProxyJump ok4
Host ok6
  HostName 10.2.0.6
  ProxyJump ok5
Host too-deep-recursive
  HostName 10.2.0.99
  ProxyJump ok6
Host too-deep-comma
  HostName 10.2.0.98
  ProxyJump ok1,ok2,ok3,ok4,ok5,ok6
Host trailing-comma
  HostName 10.2.0.97
  ProxyJump ok1,
Host none-in-list
  HostName 10.2.0.96
  ProxyJump ok1,none
Host proxy-cmd-hop
  HostName 10.2.0.95
  ProxyCommand nc %h %p
Host via-proxy-cmd
  HostName 10.2.0.94
  ProxyJump ok1,proxy-cmd-hop
Host loop-through-first
  HostName 10.2.0.93
  ProxyJump ok2,ok1
''');
      final entries = {for (final entry in result.entries) entry.alias: entry};
      for (final alias in [
        'self-loop',
        'cyc-a',
        'cyc-b',
        'via-cycle',
        'back-to-target',
        'dup-hop',
        'too-deep-recursive',
        'too-deep-comma',
        'trailing-comma',
        'none-in-list',
        'via-proxy-cmd',
        'loop-through-first',
      ]) {
        expect(
          entries[alias]!.issue,
          SshConfigIssue.unsupportedProxy,
          reason: '$alias should be rejected as unsupportedProxy',
        );
        expect(entries[alias]!.jumps, isEmpty, reason: alias);
      }
    },
  );

  test('rejects resolved self jumps without blocking different SSH logins', () {
    final result = parser.parse('''
Host literal-loop
  HostName db.example.test
  ProxyJump db.example.test
Host alias-loop
  HostName db.example.test
  ProxyJump same-server
Host nested-loop
  HostName internal.example.test
  ProxyJump alias-loop
Host same-server
  HostName DB.example.test
Host different-login
  HostName db.example.test
  ProxyJump jump-user@db.example.test
Host different-port
  HostName db.example.test
  ProxyJump db.example.test:2222
''');
    final entries = {for (final entry in result.entries) entry.alias: entry};
    for (final alias in ['literal-loop', 'alias-loop', 'nested-loop']) {
      expect(
        entries[alias]!.issue,
        SshConfigIssue.unsupportedProxy,
        reason: alias,
      );
      expect(entries[alias]!.jumps, isEmpty);
    }
    expect(entries['different-login']!.jump!.username, 'jump-user');
    expect(entries['different-port']!.jump!.port, 2222);
  });
}
