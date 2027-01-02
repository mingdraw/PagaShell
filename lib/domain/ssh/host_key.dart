enum ServerIdentityProtocol { ssh, rdp, pagacode }

/// 协议独立区分同一地址上的 SSH 密钥、RDP 和 PagaCode 证书。
class SshHostKey {
  const SshHostKey({
    required this.hostname,
    required this.port,
    required this.keyType,
    required this.fingerprint,
    this.protocol = ServerIdentityProtocol.ssh,
    this.certificateError,
  });

  final String hostname;
  final int port;
  final String keyType;
  final String fingerprint;
  final ServerIdentityProtocol protocol;

  /// RDP PKI verification failure code; never persisted as a trust decision.
  final String? certificateError;
  bool get isRdp => protocol == ServerIdentityProtocol.rdp;
  bool get isPagaCode => protocol == ServerIdentityProtocol.pagacode;

  bool matches(SshHostKey other) =>
      protocol == other.protocol &&
      keyType == other.keyType &&
      fingerprint == other.fingerprint;
}

/// 待用户核验的身份；RDP 可明确确认本次例外，SSH 变更仍拒绝。
class const HostKeyReview({
  required final SshHostKey presented,
  final SshHostKey? trusted,
}) {
  bool get hasChanged => trusted != null && !trusted!.matches(presented);
}

typedef HostKeyVerifier = Future<bool> Function(SshHostKey key);
