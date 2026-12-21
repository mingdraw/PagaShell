import '../../domain/entities/host.dart';
import '../../domain/entities/identity.dart';
import '../../domain/ssh/ssh_engine.dart';

/// 将 UI 交互解析得到的目标主机凭据与跳板链路编码为守护进程瞬时连接参数（仅存内存 IPC 传输）。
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

/// 将已解析的全局动态代理网关（SSH 多级跳板或 Page 网关）编码为守护进程瞬时连接参数。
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

Map<String, Object?> _encodeAuth(SshCredentials credentials) =>
    switch (credentials.authType) {
      AuthType.password => {
        'type': 'password',
        'password': credentials.password ?? '',
      },
      AuthType.privateKey => {
        'type': 'privateKey',
        'privateKey': credentials.privateKey ?? '',
        if (credentials.passphrase != null)
          'passphrase': credentials.passphrase,
      },
      AuthType.agent => {
        'type': 'agent',
        if (credentials.agentFingerprint != null)
          'keyFingerprint': credentials.agentFingerprint,
      },
      AuthType.keyboardInteractive => {
        'type': 'password',
        'password': credentials.password ?? '',
      },
    };
