import 'dart:io';

import '../proxy/system_proxy.dart';

enum ProxyMode { rule, global }

enum ProxyRuleType { ip, domainExact, domainPrefix, domainSuffix }

class ProxyRule {
  const ProxyRule({required this.type, required this.value});
  final ProxyRuleType type;
  final String value;

  /// 单行编辑仍可热更新。清空输入框和批量编辑也不能减少生效中的规则。
  static void checkRemoval(
    List<ProxyRule> active,
    List<ProxyRule> next, {
    bool batch = false,
  }) {
    if (active.isEmpty) return;
    // 批量替换时无法按行区分编辑和移除，要求原有规则仍在列表中。
    late final retained = {
      for (final rule in next) (rule.type, rule.value.trim().toLowerCase()),
    };
    if (next.length < active.length ||
        batch &&
            active.any(
              (rule) => !retained.contains((
                rule.type,
                rule.value.trim().toLowerCase(),
              )),
            )) {
      throw StateError('请先停用网关或停止代理再移除规则');
    }
  }

  static bool sameList(List<ProxyRule> a, List<ProxyRule> b) {
    if (identical(a, b)) return true;
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i].type != b[i].type || a[i].value != b[i].value) return false;
    }
    return true;
  }

  void validate() {
    final text = value.trim();
    if (type == ProxyRuleType.ip) {
      final parts = text.split('/');
      final ip = InternetAddress.tryParse(parts.first);
      final prefix = parts.length == 2 ? parts[1] : null;
      final bits = prefix != null && RegExp(r'^[0-9]{1,3}$').hasMatch(prefix)
          ? int.parse(prefix)
          : null;
      if (text.contains('%') ||
          parts.length > 2 ||
          ip == null ||
          (prefix != null &&
              (bits == null ||
                  (ip.type == InternetAddressType.IPv4 && prefix.length > 2) ||
                  bits > ip.rawAddress.length * 8))) {
        throw StateError('请填写有效的 IPv4、IPv6 或 CIDR');
      }
    } else if (text.isEmpty ||
        text.length > 253 ||
        !RegExp(r'^[a-zA-Z0-9_-]+(?:\.[a-zA-Z0-9_-]+)*\.?$').hasMatch(text) ||
        InternetAddress.tryParse(text) != null) {
      throw StateError('请填写域名，不包含协议、端口或通配符');
    }
  }

  Map<String, Object?> toJson() => {'type': type.name, 'value': value.trim()};
  factory ProxyRule.fromJson(Map<String, dynamic> json) => ProxyRule(
    type: ProxyRuleType.values.byName(json['type'] as String),
    value: json['value'] as String,
  );
}

/// 本机显式代理入口。HTTPS 表示 CONNECT 隧道，不终止网站 TLS。
class ProxyConfig {
  const ProxyConfig({
    this.mode = ProxyMode.global,
    this.httpEnabled = true,
    this.httpPort = 18080,
    this.httpsEnabled = true,
    this.httpsPort = 18080,
    this.socks5Enabled = false,
    this.socks5Port = 1080,
    this.autoSystemProxy = false,
    this.chainSystemProxy = true,
    this.tunEnabled = false,
    this.rules = const [],
  });

  final ProxyMode mode;
  final bool httpEnabled;
  final int httpPort;
  final bool httpsEnabled;
  final int httpsPort;
  final bool socks5Enabled;
  final int socks5Port;
  final bool autoSystemProxy;
  final bool chainSystemProxy;
  final bool tunEnabled;
  final List<ProxyRule> rules;

  bool get usesTun => tunEnabled;

  void validate({bool forStart = false}) {
    for (final port in [httpPort, httpsPort, socks5Port]) {
      if (port < 1 || port > 65535) {
        throw StateError('请填写有效的端口（1-65535）');
      }
    }
    if (forStart && !httpEnabled && !httpsEnabled && !socks5Enabled) {
      throw StateError('请至少启用一种代理协议');
    }
    if (forStart && usesTun && !httpsEnabled) {
      throw StateError('虚拟网卡模式需要启用 HTTP(S)');
    }
    if (rules.length > 10000) throw StateError('代理规则过多');
    for (final rule in rules) {
      rule.validate();
    }
  }

  bool sameListenerSettings(ProxyConfig other) =>
      httpEnabled == other.httpEnabled &&
      httpPort == other.httpPort &&
      httpsEnabled == other.httpsEnabled &&
      httpsPort == other.httpsPort &&
      socks5Enabled == other.socks5Enabled &&
      socks5Port == other.socks5Port &&
      autoSystemProxy == other.autoSystemProxy &&
      chainSystemProxy == other.chainSystemProxy &&
      tunEnabled == other.tunEnabled;

  /// Only listener/routing settings cross the strict Rust configuration boundary.
  Map<String, Object?> toEngineJson({
    UpstreamProxyConfig? upstream,
    Map<String, List<String>> tunControlAddresses = const {},
    List<String> tunLocalAddresses = const [],
  }) => {
    'mode': mode.name,
    'httpEnabled': httpEnabled,
    'httpPort': httpPort,
    'httpsEnabled': httpsEnabled,
    'httpsPort': httpsPort,
    'socks5Enabled': socks5Enabled,
    'socks5Port': socks5Port,
    'rules': rules.map((r) => r.toJson()).toList(),
    if (upstream != null && upstream.hasEndpoint)
      'upstream': upstream.toEngineJson(),
    if (usesTun && tunControlAddresses.isNotEmpty)
      'tunControlAddresses': tunControlAddresses,
    if (usesTun && tunLocalAddresses.isNotEmpty)
      'tunLocalAddresses': tunLocalAddresses,
  };

  Map<String, Object?> toJson() => {
    ...toEngineJson(),
    'autoSystemProxy': autoSystemProxy,
    'chainSystemProxy': chainSystemProxy,
    'tunEnabled': tunEnabled,
  };

  factory ProxyConfig.fromJson(Map<String, dynamic> json) {
    final mode = json['mode'] as String? ?? 'global';
    final result = ProxyConfig(
      // 兼容旧配置，直连模式归并到规则模式。
      mode: mode == 'direct' ? ProxyMode.rule : ProxyMode.values.byName(mode),
      httpEnabled: json['httpEnabled'] as bool? ?? true,
      httpPort: json['httpPort'] as int? ?? 18080,
      httpsEnabled: json['httpsEnabled'] as bool? ?? true,
      httpsPort: json['httpsPort'] as int? ?? 18080,
      socks5Enabled: json['socks5Enabled'] as bool? ?? false,
      socks5Port: json['socks5Port'] as int? ?? 1080,
      autoSystemProxy: json['autoSystemProxy'] as bool? ?? false,
      chainSystemProxy: json['chainSystemProxy'] as bool? ?? true,
      tunEnabled: json['tunEnabled'] as bool? ?? false,
      rules: List.unmodifiable(
        (json['rules'] as List<dynamic>? ?? []).map(
          (r) => ProxyRule.fromJson(r as Map<String, dynamic>),
        ),
      ),
    );
    result.validate();
    return result;
  }
}
