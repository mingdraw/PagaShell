import 'package:flutter_test/flutter_test.dart';
import 'package:pagashell/domain/entities/host.dart';

class _HostWithLazyFolder extends Host {
  const _HostWithLazyFolder()
    : super(id: 'lazy', name: 'Lazy', hostname: 'test');

  @override
  String? get folderId => throw StateError('folder unavailable');
}

void main() {
  const host = Host(
    id: 'h1',
    name: 'web-01',
    hostname: '10.0.0.5',
    username: 'deploy',
    tags: ['prod'],
  );

  group('Host', () {
    test('默认端口 22 时地址不显示端口', () {
      expect(host.address, 'deploy@10.0.0.5');
    });

    test('非默认端口显示在地址中', () {
      expect(host.copyWith(port: 2222).address, 'deploy@10.0.0.5:2222');
    });

    test('searchText 覆盖名称、地址、用户名与标签', () {
      expect(host.searchText, contains('web-01'));
      expect(host.searchText, contains('10.0.0.5'));
      expect(host.searchText, contains('deploy'));
      expect(host.searchText, contains('prod'));
    });

    test('copyWith 不改变 id，相等性按 id 判断', () {
      final renamed = host.copyWith(name: 'renamed');
      expect(renamed.id, host.id);
      expect(renamed, equals(host));
    });

    test('copyWith 可绑定与显式清除凭证', () {
      final bound = host.copyWith(identityId: 'idn-1');
      expect(bound.identityId, 'idn-1');
      // 不传参数时保持原值。
      expect(bound.copyWith(name: 'x').identityId, 'idn-1');
      // 显式传 null 清除绑定。
      expect(bound.copyWith(identityId: null).identityId, isNull);
    });

    test('copyWith 提供了新值时不会访问被覆盖的旧字段', () {
      const lazy = _HostWithLazyFolder();
      expect(lazy.copyWith(folderId: 'new').folderId, 'new');
      expect(lazy.copyWith(folderId: null).folderId, isNull);
      expect(() => lazy.copyWith(), throwsStateError);
    });

    test('copyWith 区分未传、显式清空和非法类型，并保留 Mosh 与颜色的独立规则', () {
      final configured = host.copyWith(
        folderId: 'folder',
        gatewayId: 'gateway',
        sshAuth: SshServiceAuth.agent,
        sshAgentFingerprint: 'fingerprint',
        moshEnabled: true,
        moshUdpPorts: '62000',
        colorValue: 7,
      );
      final preserved = configured.copyWith(name: 'other');
      expect(preserved.folderId, 'folder');
      expect(preserved.gatewayId, 'gateway');
      expect(preserved.sshAuth, SshServiceAuth.agent);
      expect(preserved.sshAgentFingerprint, 'fingerprint');
      expect(preserved.moshUdpPorts, '62000');
      expect(preserved.colorValue, 7);
      final cleared = configured.copyWith(
        folderId: null,
        gatewayId: null,
        sshAuth: null,
        sshAgentFingerprint: null,
        moshEnabled: false,
        clearColorValue: true,
      );
      expect(cleared.folderId, isNull);
      expect(cleared.gatewayId, isNull);
      expect(cleared.sshAuth, isNull);
      expect(cleared.sshAgentFingerprint, isNull);
      expect(cleared.moshUdpPorts, isNull);
      expect(cleared.colorValue, isNull);
      expect(() => host.copyWith(sshAuth: 'agent'), throwsA(isA<TypeError>()));
      expect(() => host.copyWith(folderId: 12), throwsA(isA<TypeError>()));
    });
  });
}
