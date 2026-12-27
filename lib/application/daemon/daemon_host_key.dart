import '../../domain/daemon/daemon_client.dart';
import '../../domain/ssh/host_key.dart';

/// 只解码本地服务的 SSH 身份。确认、取消和落库策略由发起连接的控制器决定。
SshHostKey? decodeDaemonHostKey(Object? raw) {
  if (raw is! Map<String, dynamic>) return null;
  return switch (raw) {
    {
      'hostname': String hostname,
      'port': num port,
      'keyType': String keyType,
      'fingerprint': String fingerprint,
    } =>
      SshHostKey(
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
