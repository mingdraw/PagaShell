import 'dart:io';

import '../entities/proxy_config.dart';

class ProxyRuleBatchException implements Exception {
  const ProxyRuleBatchException({required this.line, required this.message});

  final int line;
  final String message;

  @override
  String toString() => 'Line $line: $message';
}

/// 将代理规则格式化为每行一条的可编辑文本，保持四类规则无损往返。
String formatProxyRulesBatch(Iterable<ProxyRule> rules) => rules
    .map(
      (rule) => switch (rule.type) {
        ProxyRuleType.ip || ProxyRuleType.domainExact => rule.value.trim(),
        ProxyRuleType.domainSuffix => '*.${rule.value.trim()}',
        ProxyRuleType.domainPrefix => '${rule.value.trim()}*',
      },
    )
    .where((line) => line.isNotEmpty)
    .join('\n');

/// 解析批量文本为代理规则列表：
/// - 空行与 `#` 注释自动忽略；
/// - 支持 `*.` / `*` / `suffix:`（域名后缀）、末尾 `*` / `prefix:`（域名前缀）、
///   `exact:`（域名全匹配）、`ip:`（IP / CIDR）；
/// - 无前缀时自动识别 IPv4 / IPv6 / CIDR，其余域名按域名全匹配处理；
/// - 按 `(type, value.toLowerCase())` 去重并保持首次出现顺序。
List<ProxyRule> parseProxyRulesBatch(String text) {
  final rules = <ProxyRule>[];
  final seen = <(ProxyRuleType, String)>{};
  final lines = text.split(RegExp(r'\r?\n'));
  for (var index = 0; index < lines.length; index++) {
    final trimmed = lines[index].trim();
    if (trimmed.isEmpty || trimmed.startsWith('#')) continue;
    final rule = _parseLine(trimmed);
    try {
      rule.validate();
    } on StateError catch (error) {
      throw ProxyRuleBatchException(
        line: index + 1,
        message: error.message.toString(),
      );
    }
    final key = (rule.type, rule.value.trim().toLowerCase());
    if (seen.add(key)) {
      rules.add(ProxyRule(type: rule.type, value: rule.value.trim()));
    }
  }
  if (rules.length > 10000) {
    throw const ProxyRuleBatchException(line: 10001, message: '代理规则过多');
  }
  return List.unmodifiable(rules);
}

ProxyRule _parseLine(String line) {
  if (line.startsWith('*.')) {
    return ProxyRule(
      type: ProxyRuleType.domainSuffix,
      value: line.substring(2).trim(),
    );
  }
  if (line.startsWith('*')) {
    return ProxyRule(
      type: ProxyRuleType.domainSuffix,
      value: line.substring(1).trim(),
    );
  }
  if (line.endsWith('*')) {
    return ProxyRule(
      type: ProxyRuleType.domainPrefix,
      value: line.substring(0, line.length - 1).trim(),
    );
  }
  if (line.startsWith('=')) {
    return ProxyRule(
      type: ProxyRuleType.domainExact,
      value: line.substring(1).trim(),
    );
  }
  if (line.startsWith('^')) {
    return ProxyRule(
      type: ProxyRuleType.domainPrefix,
      value: line.substring(1).trim(),
    );
  }
  final lower = line.toLowerCase();
  if (lower.startsWith('exact:')) {
    return ProxyRule(
      type: ProxyRuleType.domainExact,
      value: line.substring(6).trim(),
    );
  }
  if (lower.startsWith('prefix:')) {
    return ProxyRule(
      type: ProxyRuleType.domainPrefix,
      value: line.substring(7).trim(),
    );
  }
  if (lower.startsWith('suffix:')) {
    return ProxyRule(
      type: ProxyRuleType.domainSuffix,
      value: line.substring(7).trim(),
    );
  }
  if (lower.startsWith('ip:')) {
    return ProxyRule(type: ProxyRuleType.ip, value: line.substring(3).trim());
  }
  final hostPart = line.split('/').first.trim();
  final type = InternetAddress.tryParse(hostPart) != null
      ? ProxyRuleType.ip
      : ProxyRuleType.domainExact;
  return ProxyRule(type: type, value: line);
}
