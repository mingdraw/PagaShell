import 'package:collection/collection.dart' show ListEquality;

import '../entities/proxy_config.dart';

enum UpstreamProxyProtocol { http, socks5 }

class const UpstreamProxyEndpoint({
  required final UpstreamProxyProtocol protocol,
  required final String host,
  required final int port,
}) {
  String get address => host.contains(':') ? '[$host]:$port' : '$host:$port';

  String get displayLabel => switch (protocol) {
    UpstreamProxyProtocol.http => address,
    UpstreamProxyProtocol.socks5 => 'socks5://$address',
  };

  Map<String, Object?> toEngineJson() => {
    'protocol': protocol.name,
    'host': host,
    'port': port,
  };

  @override
  bool operator ==(Object other) =>
      other is UpstreamProxyEndpoint &&
      other.protocol == protocol &&
      other.host == host &&
      other.port == port;

  @override
  int get hashCode => Object.hash(protocol, host, port);
}

/// Active system proxy captured before takeover so unmatched requests continue
/// through the previous system proxy.
class const UpstreamProxyConfig({
  final UpstreamProxyEndpoint? http,
  final UpstreamProxyEndpoint? https,
  final UpstreamProxyEndpoint? socks5,
  final List<String> bypass = const [],
  final bool excludeSimpleHostnames = false,
}) {
  bool get hasEndpoint => http != null || https != null || socks5 != null;

  List<String> get hostnames => <String>{
    if (http case final ep?) ep.host,
    if (https case final ep?) ep.host,
    if (socks5 case final ep?) ep.host,
  }.toList(growable: false);

  String get displaySummary {
    final labels = <String>{
      if (http case final ep?) ep.displayLabel,
      if (https case final ep?) ep.displayLabel,
      if (socks5 case final ep?) ep.displayLabel,
    };
    return labels.join(', ');
  }

  Map<String, Object?> toEngineJson() => {
    if (http case final ep?) 'http': ep.toEngineJson(),
    if (https case final ep?) 'https': ep.toEngineJson(),
    if (socks5 case final ep?) 'socks5': ep.toEngineJson(),
    'bypass': bypass,
    'excludeSimpleHostnames': excludeSimpleHostnames,
  };

  @override
  bool operator ==(Object other) =>
      other is UpstreamProxyConfig &&
      other.http == http &&
      other.https == https &&
      other.socks5 == socks5 &&
      other.excludeSimpleHostnames == excludeSimpleHostnames &&
      const ListEquality<String>().equals(other.bypass, bypass);

  @override
  int get hashCode => Object.hash(
    http,
    https,
    socks5,
    excludeSimpleHostnames,
    Object.hashAll(bypass),
  );
}

/// User-session network proxy settings. No environment variables or TUN device.
abstract interface class SystemProxy {
  /// Inspects the active system proxy without modifying OS settings.
  Future<UpstreamProxyConfig?> inspectUpstream(ProxyConfig config);

  /// Create a handle before enabling so partial writes can always be restored.
  SystemProxyLease createLease(ProxyConfig config);
}

abstract interface class SystemProxyLease {
  Future<void> enable();

  /// The previously active system proxy chained as upstream after [enable], if any.
  UpstreamProxyConfig? get chainedUpstream;

  /// Restore only settings still owned by this handle. Safe to retry on error.
  Future<void> restore();
}

class const SystemProxyException(final String message) implements Exception {
  @override
  String toString() => message;
}
