import '../../domain/daemon/daemon_client.dart';
import '../../domain/ssh/host_key.dart';

/// 普通转发回调始终属于 SSH。只有项目连接还会发出节点的 TLS 核验。
SshHostKey? decodeDaemonHostKey(Object? raw, {bool project = false}) {
  if (raw is! Map<String, dynamic>) return null;
  final protocol = switch ((project, raw['protocol'])) {
    (false, _) || (true, null || 'ssh') => ServerIdentityProtocol.ssh,
    (true, 'pagacode') => ServerIdentityProtocol.pagacode,
    _ => null,
  };
  if (protocol == null) return null;
  return switch (raw) {
    {
      'hostname': String hostname,
      'port': num port,
      'keyType': String keyType,
      'fingerprint': String fingerprint,
    } =>
      SshHostKey(
        protocol: protocol,
        hostname: hostname,
        port: port.toInt(),
        keyType: keyType,
        fingerprint: fingerprint,
      ),
    _ => null,
  };
}

HostKeyReview? decodeDaemonHostKeyReview(Object? raw) {
  if (raw is! Map<String, dynamic>) return null;
  final presented = decodeDaemonHostKey(raw['presented']);
  if (presented == null) return null;
  return HostKeyReview(
    presented: presented,
    trusted: decodeDaemonHostKey(raw['trusted']),
  );
}

extension DaemonApproval on DaemonCallback {
  Future<void> replyApproval(DaemonClient daemon, bool approved) =>
      daemon.replyCallback(id, result: {'approved': approved});
}
