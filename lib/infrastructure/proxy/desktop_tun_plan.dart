import 'dart:io';
import 'dart:typed_data';

import '../../domain/entities/proxy_config.dart';
import '../../domain/proxy/proxy_tun.dart';
import '../../domain/proxy/system_proxy.dart';

/// Split routes and DNS policy for a single explicit proxy listener.
/// Keep the original host in FakeIP mappings so Rust can apply its usual rules.
class DesktopTunPlan {
  DesktopTunPlan._(
    this.port,
    this.global,
    this.exact,
    this.suffix,
    this._networks,
    this.standaloneRules,
  );

  factory DesktopTunPlan.fromConfig(
    ProxyConfig config, {
    required bool exactDns,
  }) {
    config.validate(forStart: true);
    return DesktopTunPlan.fromSpec(
      TunRoutingSpec(
        port: config.httpsPort,
        global: config.mode == ProxyMode.global,
        systemProxyEnabled: config.autoSystemProxy,
        gateways: [
          TunGatewayRules(
            gatewayId: 'default',
            gatewayName: '',
            rules: config.rules,
          ),
        ],
      ),
      exactDns: exactDns,
    );
  }

  factory DesktopTunPlan.fromSpec(
    TunRoutingSpec spec, {
    required bool exactDns,
  }) {
    if (spec.port < 1 || spec.port > 65535) {
      throw const SystemProxyException('请填写有效的端口（1-65535）');
    }
    final exact = <String>{};
    final suffix = <String>{};
    final networks = <String, _Network>{};

    String withGateway(String gatewayName, String message) =>
        gatewayName.isEmpty ? message : '网关「$gatewayName」：$message';

    for (final gateway in spec.gateways) {
      for (final rule in gateway.rules) {
        try {
          rule.validate();
        } on StateError catch (error) {
          throw SystemProxyException(
            withGateway(gateway.gatewayName, error.message),
          );
        }
        final value = _normalize(rule.value);
        if ((rule.type == ProxyRuleType.domainExact ||
                rule.type == ProxyRuleType.domainSuffix) &&
            !_validDnsNamespace(value)) {
          throw SystemProxyException(
            withGateway(gateway.gatewayName, '虚拟网卡需要完整域名，不支持本地或反向解析域'),
          );
        }
        switch (rule.type) {
          case ProxyRuleType.domainExact:
            if (!exactDns) {
              throw SystemProxyException(
                withGateway(gateway.gatewayName, '当前平台的虚拟网卡暂仅支持域名后缀规则'),
              );
            }
            exact.add(value);
          case ProxyRuleType.domainSuffix:
            suffix.add(value);
          case ProxyRuleType.domainPrefix:
            throw SystemProxyException(
              withGateway(gateway.gatewayName, '虚拟网卡暂不支持域名前缀规则'),
            );
          case ProxyRuleType.ip:
            if (spec.global) continue;
            final network = _Network.parse(value);
            if (network.bits == 0 ||
                _reserved.any((reserved) => network.overlaps(reserved))) {
              throw SystemProxyException(
                withGateway(
                  gateway.gatewayName,
                  '虚拟网卡的 IP 规则不能使用全地址段、回环、链路本地或组播地址',
                ),
              );
            }
            networks[network.cidr] = network;
        }
      }
    }
    final count = exact.length + suffix.length + networks.length;
    if (count > 256) {
      throw const SystemProxyException('虚拟网卡模式最多支持 256 条代理规则');
    }
    return DesktopTunPlan._(
      spec.port,
      spec.global,
      List.unmodifiable(exact),
      List.unmodifiable(suffix),
      List.unmodifiable(networks.values),
      !spec.global && !spec.systemProxyEnabled,
    );
  }

  final int port;
  final bool global;
  final List<String> exact;
  final List<String> suffix;
  final List<_Network> _networks;
  final bool standaloneRules;
  static final _reserved = [
    for (final cidr in [
      '0.0.0.0/8',
      '127.0.0.0/8',
      '169.254.0.0/16',
      '224.0.0.0/3',
      '::/127',
      '::ffff:0:0/96',
      'fe80::/10',
      'ff00::/8',
    ])
      _Network.parse(cidr),
  ];

  static String _normalize(String value) =>
      value.trim().toLowerCase().replaceFirst(RegExp(r'\.$'), '');

  static bool _validDnsNamespace(String name) {
    final labels = name.split('.');
    return name.length <= 253 &&
        labels.length >= 2 &&
        labels.every((label) => label.length <= 63) &&
        !const [
          'invalid',
          'localhost',
          'local',
          'in-addr.arpa',
          'ip6.arpa',
        ].any((reserved) => name == reserved || name.endsWith('.$reserved'));
  }

  List<String> get routes => [for (final network in _networks) network.cidr];

  bool captures(String host) {
    final name = _normalize(host);
    final ip = InternetAddress.tryParse(name);
    if (ip != null) {
      return _networks.any((network) => network.contains(ip.rawAddress));
    }
    return exact.contains(name) ||
        suffix.any((domain) => name == domain || name.endsWith('.$domain'));
  }
}

class _Network {
  _Network(this.bytes, this.bits);

  factory _Network.parse(String cidr) {
    final pieces = cidr.split('/');
    final bytes = InternetAddress(pieces.first).rawAddress;
    final bits = pieces.length == 1 ? bytes.length * 8 : int.parse(pieces[1]);
    for (var i = 0; i < bytes.length; i++) {
      bytes[i] &= _mask(bits - 8 * i);
    }
    return _Network(bytes, bits);
  }

  final Uint8List bytes;
  final int bits;

  String get cidr => '${InternetAddress.fromRawAddress(bytes).address}/$bits';

  static int _mask(int bits) => bits <= 0
      ? 0
      : bits >= 8
      ? 255
      : (255 << (8 - bits)) & 255;

  bool _matches(List<int> address, int prefix) {
    if (bytes.length != address.length) return false;
    for (var i = 0; i < bytes.length; i++) {
      if ((bytes[i] ^ address[i]) & _mask(prefix - 8 * i) != 0) return false;
    }
    return true;
  }

  bool contains(List<int> address) => _matches(address, bits);

  bool overlaps(_Network other) =>
      _matches(other.bytes, bits < other.bits ? bits : other.bits);
}
