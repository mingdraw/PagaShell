import 'system_proxy.dart';

/// 原生平台接受协议别名和整数端口，后台服务发送枚举名和 JSON 数字。
UpstreamProxyConfig? decodeUpstreamProxy(
  Object? raw, {
  required bool fromDaemon,
}) {
  if (raw is! Map<Object?, Object?>) return null;
  UpstreamProxyEndpoint? endpoint(Object? value) {
    if (value is! Map<Object?, Object?>) return null;
    final name = value['protocol'];
    final host = value['host'];
    final port = value['port'];
    if (name is! String ||
        host is! String ||
        port is! num ||
        (!fromDaemon && port is! int)) {
      return null;
    }
    final trimmedHost = host.trim();
    final number = port.toInt();
    if (trimmedHost.isEmpty || number < 1 || number > 65535) return null;
    final protocol = switch (fromDaemon ? name : name.toLowerCase()) {
      'http' => UpstreamProxyProtocol.http,
      'socks5' => UpstreamProxyProtocol.socks5,
      'https' when !fromDaemon => UpstreamProxyProtocol.http,
      'socks' when !fromDaemon => UpstreamProxyProtocol.socks5,
      _ => null,
    };
    if (protocol == null) return null;
    return UpstreamProxyEndpoint(
      protocol: protocol,
      host: trimmedHost,
      port: number,
    );
  }

  final http = endpoint(raw['http']);
  final https = endpoint(raw['https']);
  final socks5 = endpoint(raw['socks5']);
  if (http == null && https == null && socks5 == null) return null;
  final rawBypass = raw['bypass'];
  final bypass = <String>[
    if (rawBypass is List<Object?>)
      for (final item in rawBypass)
        if (item is String && item.trim().isNotEmpty) item.trim(),
  ];
  return UpstreamProxyConfig(
    http: http,
    https: https,
    socks5: socks5,
    bypass: List.unmodifiable(bypass),
    excludeSimpleHostnames: raw['excludeSimpleHostnames'] == true,
  );
}
