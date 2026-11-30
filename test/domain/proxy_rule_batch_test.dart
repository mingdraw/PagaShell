import 'package:flutter_test/flutter_test.dart';
import 'package:pagashell/domain/entities/proxy_config.dart';
import 'package:pagashell/domain/proxy/proxy_rule_batch.dart';

void main() {
  test('批量规则解析自动识别 IP/CIDR 与精确域名，支持前 * 后缀、后 * 前缀、注释与去重', () {
    const input = '''
# 内网服务
10.110.167.11
10.0.0.0/16
2001:db8::/32
*.sslip.io
*dev.local
api.example.com
internal.*
app*
exact:Exact.Example.com
prefix:PRE.
suffix:corp.local
ip:192.168.1.1

# 重复项应按类型和大小写不敏感去重
*SSLIP.IO
*.dev.local
API.EXAMPLE.COM
INTERNAL.*
10.110.167.11
''';
    final rules = parseProxyRulesBatch(input);
    expect(rules.map((r) => (r.type, r.value)).toList(), [
      (ProxyRuleType.ip, '10.110.167.11'),
      (ProxyRuleType.ip, '10.0.0.0/16'),
      (ProxyRuleType.ip, '2001:db8::/32'),
      (ProxyRuleType.domainSuffix, 'sslip.io'),
      (ProxyRuleType.domainSuffix, 'dev.local'),
      (ProxyRuleType.domainExact, 'api.example.com'),
      (ProxyRuleType.domainPrefix, 'internal.'),
      (ProxyRuleType.domainPrefix, 'app'),
      (ProxyRuleType.domainExact, 'Exact.Example.com'),
      (ProxyRuleType.domainPrefix, 'PRE.'),
      (ProxyRuleType.domainSuffix, 'corp.local'),
      (ProxyRuleType.ip, '192.168.1.1'),
    ]);
  });

  test('批量规则格式化与解析可无损往返四类规则（精确域名无符号，后缀前 *.，前缀后 *）', () {
    const original = [
      ProxyRule(type: ProxyRuleType.ip, value: '10.74.20.125'),
      ProxyRule(type: ProxyRuleType.domainSuffix, value: 'sslip.io'),
      ProxyRule(type: ProxyRuleType.domainExact, value: 'git.corp.local'),
      ProxyRule(type: ProxyRuleType.domainPrefix, value: 'k8s.'),
      ProxyRule(type: ProxyRuleType.domainPrefix, value: 'dev'),
    ];
    final formatted = formatProxyRulesBatch(original);
    expect(formatted, '10.74.20.125\n*.sslip.io\ngit.corp.local\nk8s.*\ndev*');
    final parsed = parseProxyRulesBatch(formatted);
    expect(
      parsed.map((r) => (r.type, r.value)).toList(),
      original.map((r) => (r.type, r.value)).toList(),
    );
  });

  test('非法规则返回准确行号与校验原因', () {
    expect(
      () => parseProxyRulesBatch('10.0.0.1\n\nhttps://bad.example.com\n'),
      throwsA(
        isA<ProxyRuleBatchException>()
            .having((e) => e.line, 'line', 3)
            .having((e) => e.message, 'message', '请填写域名，不包含协议、端口或通配符'),
      ),
    );
    expect(
      () => parseProxyRulesBatch('*.'),
      throwsA(
        isA<ProxyRuleBatchException>()
            .having((e) => e.line, 'line', 1)
            .having((e) => e.message, 'message', '请填写域名，不包含协议、端口或通配符'),
      ),
    );
    expect(
      () => parseProxyRulesBatch('*both*'),
      throwsA(
        isA<ProxyRuleBatchException>()
            .having((e) => e.line, 'line', 1)
            .having((e) => e.message, 'message', '请填写域名，不包含协议、端口或通配符'),
      ),
    );
    expect(
      () => parseProxyRulesBatch('ip:not-an-ip'),
      throwsA(
        isA<ProxyRuleBatchException>()
            .having((e) => e.line, 'line', 1)
            .having((e) => e.message, 'message', '请填写有效的 IPv4、IPv6 或 CIDR'),
      ),
    );
  });
}
