import '../../domain/entities/host.dart';
import '../../domain/entities/identity.dart';
import '../../domain/ssh/ssh_engine.dart';

/// 将目标主机凭据与跳板链路编码为进程内临时连接参数。
Map<String, Object?> encodeDaemonConnectOverride(
  Host host,
  SshCredentials credentials,
  SshGateway? gateway,
) {
  return {
    'target': _encodeEndpoint(host, credentials),
    'gateways': [
      for (final hop in gateway?.chain ?? const <SshGateway>[])
        _encodeEndpoint(hop.host, hop.credentials),
    ],
  };
}

/// 将已解析的全局动态代理网关（SSH 多级跳板或 Page 网关）编码为本地服务瞬时连接参数。
Map<String, Object?> encodeDaemonGatewayOverride(SshGateway gateway) =>
    encodeDaemonConnectOverride(
      gateway.host,
      gateway.credentials,
      gateway.gateway,
    );

Map<String, Object?> _encodeEndpoint(Host host, SshCredentials credentials) {
  final effectiveUser = credentials.username ?? host.username;
  if (host.gatewayType == GatewayType.page) {
    return {
      'hostId': host.id,
      'hostname': host.hostname,
      'port': host.port,
      'username': effectiveUser,
      'gatewayType': GatewayType.page.name,
      'pageGateway': {
        'serverHost': host.hostname,
        'serverPort': host.port,
        'clientId': host.pageClientId,
        'token': credentials.password ?? '',
        'serverFingerprint': host.pageServerFingerprint,
      },
    };
  }
  return {
    'hostId': host.id,
    'hostname': host.hostname,
    'port': host.port,
    'username': effectiveUser,
    'gatewayType': host.gatewayType.name,
    'auth': _encodeAuth(credentials),
  };
}

Map<String, Object?> _encodeAuth(
  SshCredentials credentials,
) => switch (credentials.authType) {
  AuthType.password => {
    'type': 'password',
    'password': credentials.password ?? '',
  },
  AuthType.privateKey => {
    'type': 'privateKey',
    // Rust 的枚举名称用驼峰，枚举内的凭据字段用下划线。
    'private_key': credentials.privateKey ?? '',
    if (credentials.passphrase != null) 'passphrase': credentials.passphrase,
  },
  AuthType.agent => {
    'type': 'agent',
    if (credentials.agentFingerprint != null)
      'key_fingerprint': credentials.agentFingerprint,
  },
  AuthType.keyboardInteractive => {
    'type': 'password',
    'password': credentials.password ?? '',
  },
};
