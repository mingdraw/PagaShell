import '../entities/proxy_config.dart';

enum ProxyTunInstallation {
  unavailable,
  notInstalled,
  updateRequired,
  installed,
}

/// 单个网关贡献给全局虚拟网卡的规则集合，携带网关名称以便精确定位校验错误。
class TunGatewayRules {
  const TunGatewayRules({
    required this.gatewayId,
    required this.gatewayName,
    required this.rules,
  });

  final String gatewayId;
  final String gatewayName;
  final List<ProxyRule> rules;
}

/// 全局虚拟网卡路由与分域 DNS 规格。
class TunRoutingSpec {
  const TunRoutingSpec({
    required this.port,
    required this.global,
    this.gateways = const [],
  });

  final int port;
  final bool global;
  final List<TunGatewayRules> gateways;
}

String normalizeTunControlHostname(String raw) {
  final host = raw.trim().toLowerCase().replaceFirst(RegExp(r'\.$'), '');
  return host.startsWith('[') && host.endsWith(']')
      ? host.substring(1, host.length - 1)
      : host;
}

abstract interface class ProxyTun {
  Future<ProxyTunInstallation> inspectInstallation();

  Future<void> install();

  Future<void> uninstall();

  /// Verify the configuration and find the local helper before any OS changes.
  Future<ProxyTunLease> prepare(ProxyConfig config);

  /// Verify the aggregated multi-gateway routing spec and find the local helper.
  Future<ProxyTunLease> prepareGlobal(TunRoutingSpec spec);
}

abstract interface class ProxyTunLease {
  /// Resolve the addresses that will keep their original route for this lease.
  Future<Map<String, List<String>>> prepareControlHosts(Iterable<String> hosts);

  Future<void> enable({required Future<void> cancelled});

  /// Hot-updates routes, split DNS and control bypass IPs on the running helper
  /// without re-prompting for administrator elevation.
  Future<Map<String, List<String>>> reconfigure(
    TunRoutingSpec spec, {
    required Iterable<String> controlHosts,
  });

  /// Completes if an enabled helper stops on its own.
  Future<void> get done;

  /// Stop routing to the proxy before the listener is closed. Safe to retry.
  Future<void> restore();
}
