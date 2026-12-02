import 'dart:io';

import '../entities/proxy_config.dart';

enum ProxyPreviewRoute { gateway, direct, needsDns }

typedef ProxyRulePreview = ({ProxyPreviewRoute route, ProxyRule? rule});

class GlobalProxyGatewayRules {
  const GlobalProxyGatewayRules({
    required this.gatewayId,
    required this.gatewayName,
    required this.rules,
    this.available = true,
  });

  final String gatewayId;
  final String gatewayName;
  final List<ProxyRule> rules;
  final bool available;
}

class GlobalProxyRulePreview {
  const GlobalProxyRulePreview({
    required this.route,
    this.gatewayId,
    this.gatewayName,
    this.rule,
    this.gatewayUnavailable = false,
  });

  final ProxyPreviewRoute route;
  final String? gatewayId;
  final String? gatewayName;
  final ProxyRule? rule;
  final bool gatewayUnavailable;
}

class ProxyRuleConflict {
  const ProxyRuleConflict({
    required this.gatewayId,
    required this.ruleIndex,
    required this.rule,
    required this.shadowedByGatewayId,
    required this.shadowedByGatewayName,
    required this.shadowedByRule,
  });

  final String gatewayId;
  final int ruleIndex;
  final ProxyRule rule;
  final String shadowedByGatewayId;
  final String shadowedByGatewayName;
  final ProxyRule shadowedByRule;
}

/// Mirrors the Rust router. Domain rules precede IP rules for a hostname.
/// DNS answers are supplied by the caller; a preview never makes a request.
ProxyRulePreview previewProxyRules(
  ProxyConfig config,
  String target, {
  Iterable<String> dnsAddresses = const [],
}) {
  final result = previewGlobalProxyRules(
    mode: config.mode,
    globalGatewayId: 'default',
    gateways: [
      GlobalProxyGatewayRules(
        gatewayId: 'default',
        gatewayName: '',
        rules: config.rules,
      ),
    ],
    target: target,
    dnsAddresses: dnsAddresses,
  );
  return (route: result.route, rule: result.rule);
}

/// 模拟 Rust 多网关路由器选路：按网关优先级依次先匹配域名规则，再匹配 IP/CIDR 规则。
GlobalProxyRulePreview previewGlobalProxyRules({
  required ProxyMode mode,
  String? globalGatewayId,
  required List<GlobalProxyGatewayRules> gateways,
  required String target,
  Iterable<String> dnsAddresses = const [],
}) {
  final normalized = target.trim().toLowerCase().replaceFirst(
    RegExp(r'\.+$'),
    '',
  );
  final ip = _address(normalized);
  if (ip == null) {
    ProxyRule(type: ProxyRuleType.domainExact, value: normalized).validate();
  }
  if (mode == ProxyMode.global) {
    final selected = gateways.cast<GlobalProxyGatewayRules?>().firstWhere(
      (g) => g!.gatewayId == globalGatewayId,
      orElse: () => gateways.length == 1 ? gateways.first : null,
    );
    return GlobalProxyRulePreview(
      route: ProxyPreviewRoute.gateway,
      gatewayId: selected?.gatewayId ?? globalGatewayId,
      gatewayName: selected?.gatewayName,
      gatewayUnavailable: selected == null || !selected.available,
    );
  }
  if (ip == null) {
    for (final gateway in gateways) {
      for (final rule in gateway.rules) {
        if (rule.type == ProxyRuleType.ip) continue;
        if (_domainRuleMatches(rule, normalized)) {
          return GlobalProxyRulePreview(
            route: ProxyPreviewRoute.gateway,
            gatewayId: gateway.gatewayId,
            gatewayName: gateway.gatewayName,
            rule: rule,
            gatewayUnavailable: !gateway.available,
          );
        }
      }
    }
  }
  final hasIpRules = gateways.any(
    (g) => g.rules.any((rule) => rule.type == ProxyRuleType.ip),
  );
  if (!hasIpRules) {
    return const GlobalProxyRulePreview(route: ProxyPreviewRoute.direct);
  }
  final List<InternetAddress> targets;
  if (ip != null) {
    targets = [ip];
  } else {
    targets = [];
    for (final address in dnsAddresses) {
      final value = _address(address.trim());
      if (value == null) throw StateError('请填写有效的 DNS 解析 IP 地址');
      targets.add(value);
    }
    if (targets.isEmpty) {
      return const GlobalProxyRulePreview(route: ProxyPreviewRoute.needsDns);
    }
  }
  for (final gateway in gateways) {
    for (final rule in gateway.rules) {
      if (rule.type != ProxyRuleType.ip) continue;
      rule.validate();
      if (_ipRuleMatchesAny(rule, targets)) {
        return GlobalProxyRulePreview(
          route: ProxyPreviewRoute.gateway,
          gatewayId: gateway.gatewayId,
          gatewayName: gateway.gatewayName,
          rule: rule,
          gatewayUnavailable: !gateway.available,
        );
      }
    }
  }
  return const GlobalProxyRulePreview(route: ProxyPreviewRoute.direct);
}

/// 检测多网关间被更高优先级网关规则完全覆盖的冲突项。
List<ProxyRuleConflict> detectGlobalProxyRuleConflicts(
  List<GlobalProxyGatewayRules> orderedGateways,
) {
  final conflicts = <ProxyRuleConflict>[];
  for (var i = 1; i < orderedGateways.length; i++) {
    final current = orderedGateways[i];
    for (var ruleIndex = 0; ruleIndex < current.rules.length; ruleIndex++) {
      final rule = current.rules[ruleIndex];
      ProxyRuleConflict? hit;
      for (var priorIndex = 0; priorIndex < i && hit == null; priorIndex++) {
        final prior = orderedGateways[priorIndex];
        for (final priorRule in prior.rules) {
          if (_ruleShadows(priorRule, rule)) {
            hit = ProxyRuleConflict(
              gatewayId: current.gatewayId,
              ruleIndex: ruleIndex,
              rule: rule,
              shadowedByGatewayId: prior.gatewayId,
              shadowedByGatewayName: prior.gatewayName,
              shadowedByRule: priorRule,
            );
            break;
          }
        }
      }
      if (hit != null) conflicts.add(hit);
    }
  }
  return List.unmodifiable(conflicts);
}

bool _ruleShadows(ProxyRule higher, ProxyRule lower) {
  if (higher.type == ProxyRuleType.ip && lower.type == ProxyRuleType.ip) {
    final a = _parseCidr(higher.value);
    final b = _parseCidr(lower.value);
    if (a == null || b == null) return false;
    return a.bytes.length == b.bytes.length &&
        a.prefix <= b.prefix &&
        _prefixMatches(a.bytes, b.bytes, a.prefix);
  }
  if (higher.type == ProxyRuleType.ip || lower.type == ProxyRuleType.ip) {
    return false;
  }
  final hRaw = higher.value.trim().toLowerCase();
  final lRaw = lower.value.trim().toLowerCase();
  final hDom = hRaw.replaceFirst(RegExp(r'\.+$'), '');
  final lDom = lRaw.replaceFirst(RegExp(r'\.+$'), '');
  if (hDom.isEmpty || lDom.isEmpty) return false;
  return switch ((higher.type, lower.type)) {
    (ProxyRuleType.domainExact, ProxyRuleType.domainExact) => hDom == lDom,
    (ProxyRuleType.domainSuffix, ProxyRuleType.domainExact) ||
    (
      ProxyRuleType.domainSuffix,
      ProxyRuleType.domainSuffix,
    ) => lDom == hDom || lDom.endsWith('.$hDom'),
    (ProxyRuleType.domainPrefix, ProxyRuleType.domainExact) => lDom.startsWith(
      hRaw,
    ),
    (ProxyRuleType.domainPrefix, ProxyRuleType.domainPrefix) => lRaw.startsWith(
      hRaw,
    ),
    _ => false,
  };
}

bool _domainRuleMatches(ProxyRule rule, String normalized) {
  final raw = rule.value.trim().toLowerCase();
  final domain = raw.replaceFirst(RegExp(r'\.+$'), '');
  return switch (rule.type) {
    ProxyRuleType.domainExact => normalized == domain,
    ProxyRuleType.domainPrefix => normalized.startsWith(raw),
    ProxyRuleType.domainSuffix =>
      normalized == domain || normalized.endsWith('.$domain'),
    ProxyRuleType.ip => false,
  };
}

bool _ipRuleMatchesAny(ProxyRule rule, List<InternetAddress> targets) {
  final parsed = _parseCidr(rule.value);
  if (parsed == null) return false;
  return targets.any(
    (address) =>
        address.rawAddress.length == parsed.bytes.length &&
        _prefixMatches(parsed.bytes, address.rawAddress, parsed.prefix),
  );
}

({List<int> bytes, int prefix})? _parseCidr(String value) {
  final parts = value.trim().split('/');
  if (parts.length > 2) return null;
  final ip = InternetAddress.tryParse(parts.first);
  if (ip == null) return null;
  final bytes = ip.rawAddress;
  final prefix = parts.length == 2 ? int.tryParse(parts[1]) : bytes.length * 8;
  if (prefix == null || prefix < 0 || prefix > bytes.length * 8) return null;
  return (bytes: bytes, prefix: prefix);
}

bool _prefixMatches(List<int> network, List<int> candidate, int prefix) {
  for (var bit = 0; bit < prefix; bit += 8) {
    final shift = (bit + 8 - prefix).clamp(0, 8);
    final index = bit ~/ 8;
    if (candidate[index] >> shift != network[index] >> shift) return false;
  }
  return true;
}

InternetAddress? _address(String value) {
  if (value.contains('%')) return null;
  if (value.startsWith('[') && value.endsWith(']')) {
    final ip = InternetAddress.tryParse(value.substring(1, value.length - 1));
    return ip?.type == InternetAddressType.IPv6 ? ip : null;
  }
  return InternetAddress.tryParse(value);
}
