import 'package:flutter_test/flutter_test.dart';
import 'package:pagashell/domain/entities/host.dart';
import 'package:pagashell/domain/gateways/gateway_chain.dart';
import 'package:pagashell/domain/ssh/ssh_engine.dart';

Host _ssh(String id, {String? name, String? parentId}) => Host(
  id: id,
  name: name ?? id.toUpperCase(),
  hostname: '$id.test',
  gatewayId: parentId,
);

Host _page(String id, {String? name, String? parentId}) => Host(
  id: id,
  name: name ?? id.toUpperCase(),
  hostname: '$id.test',
  port: 443,
  gatewayType: GatewayType.page,
  gatewayId: parentId,
  pageClientId: 'client-$id',
  pageServerFingerprint: 'a' * 64,
);

const _creds = SshCredentials.password('test-only');

Matcher _sshError(String message) => throwsA(
  isA<SshEngineException>().having((e) => e.message, 'message', message),
);

Matcher _stateError(String message) =>
    throwsA(isA<StateError>().having((e) => e.message, 'message', message));

void main() {
  group('resolveGatewayChain', () {
    test('按最外层优先解析单跳与多跳（含 Page 首跳及 5 级上限）', () {
      final page = _page('p1', name: 'Page');
      final g1 = _ssh('g1', name: 'Hop1', parentId: 'p1');
      final g2 = _ssh('g2', name: 'Hop2', parentId: 'g1');
      final g3 = _ssh('g3', name: 'Hop3', parentId: 'g2');
      final g4 = _ssh('g4', name: 'Hop4', parentId: 'g3');
      final all = [g4, g2, page, g3, g1];

      expect(resolveGatewayChain('p1', all).map((h) => h.id), ['p1']);
      expect(resolveGatewayChain('g1', all).map((h) => h.id), ['p1', 'g1']);
      expect(resolveGatewayChain('g4', all).map((h) => h.id), [
        'p1',
        'g1',
        'g2',
        'g3',
        'g4',
      ]);
      expect(maxGatewayChainLength, 5);
    });

    test('缺失节点、循环引用、超 5 级和非首跳 Page 均抛出明确异常', () {
      expect(
        () => resolveGatewayChain('missing', [_ssh('g1')]),
        _sshError('所选网关已不存在'),
      );
      expect(
        () => resolveGatewayChain('g2', [_ssh('g2', parentId: 'missing')]),
        _sshError('网关链路中的上级网关已不存在，请检查网关配置'),
      );
      expect(
        () => resolveGatewayChain('g1', [_ssh('g1', parentId: 'g1')]),
        _sshError('网关链路存在循环引用，请检查上级网关配置'),
      );
      expect(
        () => resolveGatewayChain('g2', [
          _ssh('g1', parentId: 'g2'),
          _ssh('g2', parentId: 'g1'),
        ]),
        _sshError('网关链路存在循环引用，请检查上级网关配置'),
      );

      final sixHops = [
        _ssh('g1'),
        _ssh('g2', parentId: 'g1'),
        _ssh('g3', parentId: 'g2'),
        _ssh('g4', parentId: 'g3'),
        _ssh('g5', parentId: 'g4'),
        _ssh('g6', parentId: 'g5'),
      ];
      expect(
        () => resolveGatewayChain('g6', sixHops),
        _sshError('跳板网关链路最多支持 5 级'),
      );

      expect(
        () => resolveGatewayChain('p2', [
          _ssh('g1'),
          _page('p2', parentId: 'g1'),
        ]),
        _sshError('Page 网关不支持配置上级网关，仅可作为首跳使用'),
      );
      expect(
        () => resolveGatewayChain('g3', [
          _ssh('g1'),
          _page('p2', parentId: 'g1'),
          _ssh('g3', parentId: 'p2'),
        ]),
        _sshError('Page 网关不支持配置上级网关，仅可作为首跳使用'),
      );
    });
  });

  group('validateGatewayParent', () {
    test('无上级或合法 SSH/Page 链路通过校验', () {
      final page = _page('p1');
      final g1 = _ssh('g1', parentId: 'p1');
      final g2 = _ssh('g2', parentId: 'g1');

      expect(
        () => validateGatewayParent(gateway: page, allGateways: const []),
        returnsNormally,
      );
      expect(
        () => validateGatewayParent(gateway: g1, allGateways: [page]),
        returnsNormally,
      );
      expect(
        () => validateGatewayParent(gateway: g2, allGateways: [page, g1]),
        returnsNormally,
      );
    });

    test('拒绝 Page 配置上级、自引用、上级缺失、环路以及超过 5 级（含子孙超限）', () {
      final g1 = _ssh('g1');
      final g2 = _ssh('g2', parentId: 'g1');
      final g3 = _ssh('g3', parentId: 'g2');

      expect(
        () => validateGatewayParent(
          gateway: _page('p1', parentId: 'g1'),
          allGateways: [g1],
        ),
        _stateError('Page 网关不支持配置上级网关，仅可作为首跳使用'),
      );
      expect(
        () => validateGatewayParent(
          gateway: _ssh('g1', parentId: 'g1'),
          allGateways: [g1],
        ),
        _stateError('网关不能将自身设为上级网关'),
      );
      expect(
        () => validateGatewayParent(
          gateway: _ssh('g2', parentId: 'missing'),
          allGateways: [g1],
        ),
        _stateError('所选网关不可用，请检查网关配置'),
      );
      expect(
        () => validateGatewayParent(
          gateway: g1.copyWith(gatewayId: 'g3'),
          allGateways: [g1, g2, g3],
        ),
        _stateError('网关链路存在循环引用，请检查上级网关配置'),
      );

      // A -> B -> C (3 级) 与 D -> E -> F (3 级)：把 D 挂到 C 会让 F 变成 6 级。
      final d = _ssh('d');
      final e = _ssh('e', parentId: 'd');
      final f = _ssh('f', parentId: 'e');
      final all = [g1, g2, g3, d, e, f];
      expect(
        () => validateGatewayParent(
          gateway: d.copyWith(gatewayId: 'g3'),
          allGateways: all,
        ),
        _stateError('跳板网关链路最多支持 5 级'),
      );
      // 把 D 挂到 g2 时 F 刚好 5 级，允许保存。
      expect(
        () => validateGatewayParent(
          gateway: d.copyWith(gatewayId: 'g2'),
          allGateways: all,
        ),
        returnsNormally,
      );
    });
  });

  group('disallowedParentGatewayIds', () {
    test('新建与编辑时正确排除自身、子孙与会导致超 5 级的候选网关', () {
      final p1 = _page('p1');
      final g1 = _ssh('g1', parentId: 'p1');
      final g2 = _ssh('g2', parentId: 'g1');
      final g3 = _ssh('g3', parentId: 'g2');
      final g4 = _ssh('g4', parentId: 'g3');
      final d = _ssh('d');
      final e = _ssh('e', parentId: 'd');
      final all = [p1, g1, g2, g3, g4, d, e];

      // 新建网关：深度 5 的 g4 不可选，其余（含 Page 网关 p1）均可选。
      expect(
        disallowedParentGatewayIds(editingGatewayId: null, allGateways: all),
        {'g4'},
      );

      // 编辑 d（其自身+子孙 e 高度为 2）：只能选深度 <= 3 的候选，且排除自身与 e。
      expect(
        disallowedParentGatewayIds(editingGatewayId: 'd', allGateways: all),
        {'d', 'e', 'g3', 'g4'},
      );

      // 编辑 g1（其自身+子孙 g2,g3,g4 高度为 4）：仅深度 1 的 p1 和 d 可选。
      expect(
        disallowedParentGatewayIds(editingGatewayId: 'g1', allGateways: all),
        {'g1', 'g2', 'g3', 'g4', 'e'},
      );
    });
  });

  group('describeGatewayChain 与 sortGatewaysParentsFirst', () {
    test('展示完整链路并用明确的错误替代无效链路', () {
      final p1 = _page('p1', name: 'Page');
      final g1 = _ssh('g1', name: '跳板 A', parentId: 'p1');
      final g2 = _ssh('g2', name: '跳板 B', parentId: 'g1');
      final all = [g2, p1, g1];

      expect(describeGatewayChain('p1', all), (label: 'Page', error: null));
      expect(describeGatewayChain('g2', all), (
        label: 'Page → 跳板 A → 跳板 B',
        error: null,
      ));
      expect(
        describeGatewayChain('g2', all, upstreamOnly: true).label,
        'Page → 跳板 A',
      );
      expect(describeGatewayChain('missing', all).error, '所选网关已不存在');
      expect(
        describeGatewayChain('broken', [
          _ssh('broken', name: '孤立跳板', parentId: 'missing'),
        ]),
        (label: '', error: '网关链路中的上级网关已不存在，请检查网关配置'),
      );
      expect(
        describeGatewayChain('b', [
          _ssh('a', name: 'A', parentId: 'b'),
          _ssh('b', name: 'B', parentId: 'a'),
        ]),
        (label: '', error: '网关链路存在循环引用，请检查上级网关配置'),
      );
    });

    test('拓扑排序始终把上级排在子级之前', () {
      final g1 = _ssh('g1');
      final g2 = _ssh('g2', parentId: 'g1');
      final g3 = _ssh('g3', parentId: 'g2');
      final g4 = _ssh('g4', parentId: 'g3');
      final ordered = sortGatewaysParentsFirst([g4, g2, g3, g1]);
      expect(ordered.map((g) => g.id), ['g1', 'g2', 'g3', 'g4']);
    });
  });

  group('SshGateway.chain', () {
    test('按最外层优先展开链路并校验环路、级数上限和 Page 位置', () {
      final page = SshGateway.page(host: _page('p1'), token: 'tok');
      expect(page.gateway, isNull);
      expect(page.chain.map((h) => h.host.id), ['p1']);

      final hop1 = SshGateway(
        host: _ssh('g1', parentId: 'p1'),
        credentials: _creds,
        gateway: page,
      );
      final hop2 = SshGateway(
        host: _ssh('g2', parentId: 'g1'),
        credentials: _creds,
        gateway: hop1,
      );
      expect(hop2.chain.map((h) => h.host.id), ['p1', 'g1', 'g2']);

      // 5 级合法，6 级拒绝。
      var current = SshGateway(host: _ssh('h1'), credentials: _creds);
      for (var i = 2; i <= 5; i++) {
        current = SshGateway(
          host: _ssh('h$i', parentId: 'h${i - 1}'),
          credentials: _creds,
          gateway: current,
        );
      }
      expect(current.chain.map((h) => h.host.id), [
        'h1',
        'h2',
        'h3',
        'h4',
        'h5',
      ]);
      final sixth = SshGateway(
        host: _ssh('h6', parentId: 'h5'),
        credentials: _creds,
        gateway: current,
      );
      expect(() => sixth.chain, _sshError('跳板网关链路最多支持 5 级'));

      // 重复 ID 环路。
      final dup = SshGateway(
        host: _ssh('dup'),
        credentials: _creds,
        gateway: SshGateway(host: _ssh('dup'), credentials: _creds),
      );
      expect(() => dup.chain, _sshError('网关链路存在循环引用，请检查上级网关配置'));

      // 非首跳 Page 拒绝。
      final badPage = SshGateway(
        host: _page('p2', parentId: 'g1'),
        credentials: _creds,
        gateway: SshGateway(host: _ssh('g1'), credentials: _creds),
      );
      expect(() => badPage.chain, _sshError('Page 网关不支持配置上级网关，仅可作为首跳使用'));
    });
  });
}
