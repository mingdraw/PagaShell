import 'package:flutter_test/flutter_test.dart';
import 'package:pagashell/domain/entities/proxy_config.dart';
import 'package:pagashell/domain/proxy/proxy_tun.dart';
import 'package:pagashell/domain/proxy/system_proxy.dart';
import 'package:pagashell/infrastructure/proxy/desktop_tun_plan.dart';

ProxyConfig config(List<ProxyRule> rules) => ProxyConfig(
  autoSystemProxy: true,
  tunEnabled: true,
  mode: ProxyMode.rule,
  rules: rules,
);

void main() {
  test('只开启规则分流网卡时才沿用原网络和手动代理例外', () {
    for (final global in [true, false]) {
      for (final system in [true, false]) {
        final config = ProxyConfig(
          mode: global ? ProxyMode.global : ProxyMode.rule,
          autoSystemProxy: system,
          tunEnabled: true,
        );
        final single = DesktopTunPlan.fromConfig(config, exactDns: false);
        final multi = DesktopTunPlan.fromSpec(
          TunRoutingSpec(
            port: 18080,
            global: global,
            systemProxyEnabled: system,
          ),
          exactDns: false,
        );
        expect(single.standaloneRules, !global && !system);
        expect(multi.standaloneRules, single.standaloneRules);
      }
    }
  });

  test('旧配置默认关闭，保存 TUN 偏好但不发送给 Rust', () {
    final old = ProxyConfig.fromJson({});
    expect(old.tunEnabled, isFalse);
    final enabled = config([]);
    expect(ProxyConfig.fromJson(enabled.toJson()).usesTun, isTrue);
    expect(enabled.toEngineJson().containsKey('tunEnabled'), isFalse);
    expect(enabled.sameListenerSettings(old), isFalse);
    const withoutSystemProxy = ProxyConfig(tunEnabled: true);
    expect(withoutSystemProxy.toJson()['tunEnabled'], isTrue);
    expect(withoutSystemProxy.usesTun, isTrue);
    const addresses = {
      'gateway.test': ['192.0.2.21'],
    };
    expect(
      withoutSystemProxy.toEngineJson(
        tunControlAddresses: addresses,
      )['tunControlAddresses'],
      addresses,
    );
  });

  test('旧配置中的 UDP 字段会被忽略，全局虚拟网卡仍可用', () {
    final config = ProxyConfig.fromJson({
      'autoSystemProxy': true,
      'tunEnabled': true,
      'tunUdpEnabled': true,
      'tunUdpRelayPort': 0,
    });
    final plan = DesktopTunPlan.fromConfig(config, exactDns: true);
    expect(plan.global, isTrue);
    expect(config.toJson().containsKey('tunUdpEnabled'), isFalse);
    expect(config.toJson().containsKey('tunUdpRelayPort'), isFalse);
    expect(config.toEngineJson().containsKey('tunUdpRelayPort'), isFalse);
    expect(ProxyConfig.fromJson(config.toJson()).usesTun, isTrue);
  });

  test('网关和上游端点按相同的域名及 IPv4/IPv6 网段匹配', () {
    final plan = DesktopTunPlan.fromConfig(
      config([
        const ProxyRule(
          type: ProxyRuleType.domainSuffix,
          value: 'Example.test',
        ),
        const ProxyRule(type: ProxyRuleType.ip, value: '10.20.1.5/16'),
        const ProxyRule(type: ProxyRuleType.ip, value: '2001:db8::8/32'),
      ]),
      exactDns: true,
    );
    expect(plan.routes, ['10.20.0.0/16', '2001:db8::/32']);
    expect(plan.captures('git.example.test.'), isTrue);
    expect(plan.captures('notexample.test'), isFalse);
    expect(plan.captures('10.20.0.7'), isTrue);
    expect(plan.captures('2001:db8:ffff::c'), isTrue);
  });

  test('拒绝默认路由、回环和后端无法精确安装的域名规则', () {
    final invalid = [
      const ProxyRule(type: ProxyRuleType.ip, value: '0.0.0.0/0'),
      const ProxyRule(type: ProxyRuleType.ip, value: '127.0.0.1'),
      const ProxyRule(type: ProxyRuleType.domainPrefix, value: 'git.'),
      const ProxyRule(
        type: ProxyRuleType.domainExact,
        value: 'git.example.test',
      ),
      const ProxyRule(type: ProxyRuleType.domainSuffix, value: 'example.local'),
    ];
    for (final rule in invalid) {
      expect(
        () => DesktopTunPlan.fromConfig(config([rule]), exactDns: false),
        throwsA(isA<SystemProxyException>()),
      );
    }
  });

  test('多网关汇总去重并精确指明不支持规则所属的网关', () {
    final merged = DesktopTunPlan.fromSpec(
      const TunRoutingSpec(
        port: 18080,
        global: false,
        gateways: [
          TunGatewayRules(
            gatewayId: 'gw-a',
            gatewayName: '华星开发机',
            rules: [
              ProxyRule(type: ProxyRuleType.domainSuffix, value: 'csot.test'),
              ProxyRule(type: ProxyRuleType.ip, value: '10.74.20.125'),
            ],
          ),
          TunGatewayRules(
            gatewayId: 'gw-b',
            gatewayName: '格创武汉UAT',
            rules: [
              ProxyRule(type: ProxyRuleType.domainSuffix, value: 'csot.test'),
              ProxyRule(type: ProxyRuleType.domainSuffix, value: 'uat.test'),
              ProxyRule(type: ProxyRuleType.ip, value: '10.200.0.0/16'),
            ],
          ),
        ],
      ),
      exactDns: false,
    );
    expect(merged.suffix, ['csot.test', 'uat.test']);
    expect(merged.routes, ['10.74.20.125/32', '10.200.0.0/16']);
    expect(merged.captures('api.uat.test'), isTrue);
    expect(merged.captures('10.200.1.8'), isTrue);

    expect(
      () => DesktopTunPlan.fromSpec(
        const TunRoutingSpec(
          port: 18080,
          global: false,
          gateways: [
            TunGatewayRules(
              gatewayId: 'gw-a',
              gatewayName: '华星开发机',
              rules: [
                ProxyRule(type: ProxyRuleType.domainPrefix, value: 'dev.'),
              ],
            ),
          ],
        ),
        exactDns: false,
      ),
      throwsA(
        isA<SystemProxyException>().having(
          (e) => e.message,
          'message',
          allOf(contains('华星开发机'), contains('域名前缀')),
        ),
      ),
    );
  });
}
