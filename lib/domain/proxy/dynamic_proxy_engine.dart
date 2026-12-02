import '../entities/global_dynamic_proxy_config.dart';
import '../entities/proxy_config.dart';
import '../ssh/host_key.dart';
import '../ssh/ssh_engine.dart';
import 'system_proxy.dart';

abstract interface class DynamicProxyEngine {
  /// Binds all enabled listeners atomically through the selected gateway.
  Future<DynamicProxySession> startProxy(
    ProxyConfig config, {
    SshGateway? gateway,
    UpstreamProxyConfig? upstream,
    Map<String, List<String>> tunControlAddresses = const {},
    HostKeyVerifier? verifyHostKey,
    Future<void>? cancelled,
  });
}

abstract interface class DynamicProxySession {
  /// Completes when listeners end, with an error for unexpected termination.
  Future<void> get done;
  Future<void> close();
}

typedef ProxyTraffic = ({int sent, int received});

abstract interface class DynamicProxyTrafficSource {
  Future<ProxyTraffic?> readTraffic();
}

abstract interface class DynamicProxyHotReload {
  /// 热更新运行中动态代理的模式与规则，不重建本地监听端口，不中断已有隧道。
  Future<void> updateRouting(
    ProxyConfig config, {
    UpstreamProxyConfig? upstream,
  });
}

/// 专用于多网关动态代理的一条底层 SSH 网关连接，带断线通知。
abstract interface class ProxyGatewaySession {
  /// 底层 SSH 连接意外断开时完成（可带错误）；主动 [close] 后正常完成。
  Future<void> get done;

  Future<void> close();
}

/// 单个逻辑网关在多网关全局代理中的路由与活体连接绑定。
///
/// [sshSession] 与 [pageGateway] 均为空时，Rust 侧保留该网关的规则并标记为
/// 不可用（失败封闭：命中规则返回错误，绝不回退直连）。
class ProxyGatewayRoute {
  const ProxyGatewayRoute({
    required this.gatewayId,
    required this.rules,
    this.sshSession,
    this.pageGateway,
  });

  final String gatewayId;
  final List<ProxyRule> rules;
  final ProxyGatewaySession? sshSession;
  final SshGateway? pageGateway;
}

class ProxyGatewayTrafficSnapshot {
  const ProxyGatewayTrafficSnapshot({
    required this.gatewayId,
    required this.sent,
    required this.received,
  });

  final String gatewayId;
  final int sent;
  final int received;
}

class ProxyTrafficSnapshot {
  const ProxyTrafficSnapshot({
    required this.sent,
    required this.received,
    this.gateways = const [],
  });

  final int sent;
  final int received;
  final List<ProxyGatewayTrafficSnapshot> gateways;
}

/// 全局多网关动态代理引擎：管理单一本地入口与多条独立网关隧道。
abstract interface class GlobalDynamicProxyEngine {
  /// 为指定 SSH 网关建立独立底层会话（支持在 TUN 运行时绑定原网络控制地址）。
  Future<ProxyGatewaySession> connectSshGateway(
    SshGateway gateway, {
    List<String> directAddresses = const [],
    HostKeyVerifier? verifyHostKey,
    Future<void>? cancelled,
  });

  /// 启动全应用唯一的本地动态代理入口并加载初始多网关路由表。
  Future<GlobalDynamicProxySession> startGlobalProxy(
    GlobalDynamicProxyConfig config, {
    required List<ProxyGatewayRoute> gateways,
    UpstreamProxyConfig? upstream,
    bool tunActive = false,
    Map<String, List<String>> tunControlAddresses = const {},
  });
}

abstract interface class GlobalDynamicProxySession {
  /// 监听意外终止时带错误完成；主动关闭时正常完成。
  Future<void> get done;

  Future<ProxyTrafficSnapshot?> readTraffic();

  /// 原子热更新多网关规则、优先级、串联上游、TUN 控制地址及网关活体绑定。
  Future<void> updateRoutes(
    GlobalDynamicProxyConfig config, {
    required List<ProxyGatewayRoute> gateways,
    UpstreamProxyConfig? upstream,
    bool tunActive = false,
    Map<String, List<String>> tunControlAddresses = const {},
  });

  Future<void> close();
}
