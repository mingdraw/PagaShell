import '../entities/host.dart';
import 'host_key.dart';
import 'ssh_engine.dart';

/// Supported by the desktop file transport. Other SSH consumers keep their
/// own connection policy, including jump hosts and pre-resolved addresses.
abstract interface class FileSshEngine {
  Future<SshEngineSession> connectFile(
    Host host,
    SshCredentials credentials, {
    required HostKeyVerifier verifyHostKey,
    required Future<void> cancelled,
    String? requiredProfile,
  });
}

abstract interface class PagaLinkSession {
  String? get pagaLinkProfile;
}

String? fileProfile(SshEngineSession? session) => switch (session) {
  PagaLinkSession(:final pagaLinkProfile) => pagaLinkProfile,
  _ => null,
};

enum PagaLinkPath {
  ordinary,
  partial,
  fast;

  static PagaLinkPath between(SshEngineSession? left, SshEngineSession? right) {
    final a = fileProfile(left) != null;
    final b = fileProfile(right) != null;
    if (a && b) return fast;
    return a || b ? partial : ordinary;
  }
}

/// Key the known-hosts entry by the actual profile and original SSH host,
/// including when overlapping VPNs are online at different times. The
/// bracketed prefix cannot be a DNS name and is never used for dialing.
String fileTrustHostname(String hostname, String? profile) =>
    profile == null ? hostname : '[PagaLink $profile] $hostname';

/// One route per side and per tab. Once connected, a retry cannot move the
/// service to another VPN or silently upgrade a running ordinary transfer.
class FileSshRoute {
  (String, int, String?, GatewayType)? _destination;
  String? _profile;

  Future<SshEngineSession> connect(
    SshEngine engine,
    Host host,
    SshCredentials credentials, {
    required HostKeyVerifier verifyHostKey,
    required Future<void> cancelled,
    String? activeProfile,
    SshGateway? gateway,
  }) async {
    final destination = (
      host.hostname,
      host.port,
      host.gatewayId,
      host.gatewayType,
    );
    final same = _destination == destination;
    final pin = same ? _profile : activeProfile;
    final discover =
        (!same || pin != null) &&
        host.supportsSshChannels &&
        host.gatewayType == GatewayType.ssh &&
        host.gatewayId == null &&
        gateway == null;
    final SshEngineSession session;
    if (discover && engine is FileSshEngine) {
      session = await (engine as FileSshEngine).connectFile(
        host,
        credentials,
        verifyHostKey: verifyHostKey,
        cancelled: cancelled,
        requiredProfile: pin,
      );
    } else {
      if (pin != null) {
        throw const SshEngineException('PagaLink 快速链路不可用，请检查原 VPN 和访问权限');
      }
      session = await engine.connect(
        host,
        credentials,
        gateway: gateway,
        verifyHostKey: verifyHostKey,
        cancelled: cancelled,
      );
    }
    final selected = fileProfile(session);
    if (pin != null && pin != selected) {
      await session.close();
      throw const SshEngineException('PagaLink 路由已变化，请恢复原 VPN 后重试');
    }
    _destination = destination;
    _profile = selected;
    return session;
  }
}
