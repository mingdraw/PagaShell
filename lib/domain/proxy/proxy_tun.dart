import '../entities/host.dart';
import '../entities/proxy_config.dart';
import '../ssh/ssh_engine.dart';
import 'system_proxy.dart';

enum ProxyTunInstallation {
  unavailable,
  notInstalled,
  updateRequired,
  installed,
}

enum TunInstallationAction { install, update, uninstall }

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
    this.keepControlAddresses = false,
    this.systemProxyEnabled = false,
  });

  final int port;
  final bool global;
  final List<TunGatewayRules> gateways;

  /// 发布分流规则时沿用本次连接已放行的首跳地址，避免再次解析后与代理绑定不一致。
  final bool keepControlAddresses;

  /// 系统代理由 PagaShell 接管时，不再为其他代理添加临时绕过项。
  final bool systemProxyEnabled;
}

String normalizeTunControlHostname(String raw) {
  final host = raw.trim().toLowerCase().replaceFirst(RegExp(r'\.$'), '');
  return host.startsWith('[') && host.endsWith(']')
      ? host.substring(1, host.length - 1)
      : host;
}

/// 解析网关实际出本机网卡的首跳主机名（用于虚拟网卡防回环放行）。
///
/// 若网关配置了上级跳板链，返回最外层首跳的主机名；链路缺失或存在环路时回退至
/// [gateway.hostname]。
String resolveTunControlHostname(Host gateway, Iterable<Host> allGateways) {
  if (gateway.gatewayId == null) return gateway.hostname;
  final byId = {for (final item in allGateways) item.id: item};
  var current = gateway;
  final visited = <String>{gateway.id};
  while (true) {
    final parentId = current.gatewayId;
    if (parentId == null) return current.hostname;
    if (!visited.add(parentId)) return gateway.hostname;
    final parent = byId[parentId];
    if (parent == null) return gateway.hostname;
    current = parent;
  }
}

/// 从已解析的 [SshGateway] 链路中提取首跳主机名（最外层出本机连接地址）。
String tunControlHostnameForGateway(SshGateway gateway) {
  var current = gateway;
  final visited = <String>{current.host.id};
  while (true) {
    final parent = current.gateway;
    if (parent == null || !visited.add(parent.host.id)) break;
    current = parent;
  }
  return current.host.hostname;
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

/// System proxy and adapter operations share a single installed component.
abstract interface class SharedNetworkHelper implements ProxyTun {}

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

/// A platform may share one authorization when both leases start together.
abstract interface class TunAwareSystemProxyLease implements SystemProxyLease {
  Future<void> enableWithTun(ProxyTunLease pendingTun);
}

extension SystemProxyStartup on SystemProxyLease {
  Future<void> enableBeforeTun(ProxyTunLease? pendingTun) {
    final lease = this;
    if (pendingTun != null && lease is TunAwareSystemProxyLease) {
      return lease.enableWithTun(pendingTun);
    }
    return enable();
  }
}
