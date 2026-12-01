import '../entities/proxy_config.dart';

enum ProxyTunInstallation {
  unavailable,
  notInstalled,
  updateRequired,
  installed,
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
}

abstract interface class ProxyTunLease {
  /// Resolve the addresses that will keep their original route for this lease.
  Future<Map<String, List<String>>> prepareControlHosts(Iterable<String> hosts);

  Future<void> enable({required Future<void> cancelled});

  /// Completes if an enabled helper stops on its own.
  Future<void> get done;

  /// Stop routing to the proxy before the listener is closed. Safe to retry.
  Future<void> restore();
}
