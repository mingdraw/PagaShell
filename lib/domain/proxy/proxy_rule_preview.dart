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

/// 每个键只保留首次出现的位置。多种规则都覆盖当前规则时，按网关和规则
/// 的原始顺序取最早的一条，不能按域名或网络前缀的长短决定优先级。
List<ProxyRuleConflict> detectGlobalProxyRuleConflicts(
  List<GlobalProxyGatewayRules> orderedGateways,
) {
  if (orderedGateways.length < 2) return const [];
  final conflicts = <ProxyRuleConflict>[];
  final sources = <(GlobalProxyGatewayRules, ProxyRule)>[];
  final exact = <String, int>{};
  final suffixes = <String, int>{};
  final prefixes = <int, Map<String, int>>{};
  final networks = <(int, int), Map<BigInt, int>>{};
  final trailingDots = RegExp(r'\.+$');
  for (final current in orderedGateways) {
    // 同一网关内的规则不会互相产生跨网关冲突。
    final start = sources.length;
    for (final (ruleIndex, rule) in current.rules.indexed) {
      var best = start;
      void consider(int? index) {
        if (index != null && index < best) best = index;
      }

      final order = sources.length;
      if (rule.type == ProxyRuleType.ip) {
        final cidr = _parseCidr(rule.value);
        if (cidr == null) continue;
        final size = cidr.bytes.length;
        final shift = size * 8 - cidr.prefix;
        final ip = cidr.bytes.fold(
          BigInt.zero,
          (v, b) => (v << 8) | BigInt.from(b),
        );
        for (final entry in networks.entries) {
          final (bytes, hostBits) = entry.key;
          if (bytes == size && hostBits >= shift) {
            consider(entry.value[ip >> hostBits]);
          }
        }
        (networks[(size, shift)] ??= {})[ip >> shift] ??= order;
      } else {
        final raw = rule.value.trim().toLowerCase();
        final domain = raw.replaceFirst(trailingDots, '');
        if (domain.isEmpty) continue;
        if (rule.type == ProxyRuleType.domainExact) consider(exact[domain]);
        if (rule.type != ProxyRuleType.domainPrefix && suffixes.isNotEmpty) {
          consider(suffixes[domain]);
          for (
            var dot = domain.indexOf('.');
            dot >= 0;
            dot = domain.indexOf('.', dot + 1)
          ) {
            consider(suffixes[domain.substring(dot + 1)]);
          }
        }
        if (rule.type != ProxyRuleType.domainSuffix) {
          final text = rule.type == ProxyRuleType.domainPrefix ? raw : domain;
          for (final entry in prefixes.entries) {
            if (text.length >= entry.key) {
              consider(entry.value[text.substring(0, entry.key)]);
            }
          }
        }
        switch (rule.type) {
          case ProxyRuleType.domainExact:
            exact[domain] ??= order;
          case ProxyRuleType.domainSuffix:
            suffixes[domain] ??= order;
          case ProxyRuleType.domainPrefix:
            (prefixes[raw.length] ??= {})[raw] ??= order;
          case ProxyRuleType.ip:
            break;
        }
      }
      sources.add((current, rule));
      if (best == start) continue;
      final (prior, priorRule) = sources[best];
      conflicts.add(
        ProxyRuleConflict(
          gatewayId: current.gatewayId,
          ruleIndex: ruleIndex,
          rule: rule,
          shadowedByGatewayId: prior.gatewayId,
          shadowedByGatewayName: prior.gatewayName,
          shadowedByRule: priorRule,
        ),
      );
    }
  }
  return List.unmodifiable(conflicts);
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
