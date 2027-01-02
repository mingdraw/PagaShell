import '../../domain/daemon/daemon_client.dart';

/// 应用由 DaemonSyncService 统一应答，独立运行的控制器复用相同的回调协议。
Future<void> replyHostSecrets(
  DaemonClient daemon,
  DaemonCallback callback,
  Future<void> Function(String hostId) sync, {
  String idField = 'hostId',
}) async {
  final hostId = callback.params[idField];
  String? errorCode;
  String? errorMessage;
  if (hostId is! String || hostId.trim().isEmpty) {
    errorCode = 'invalid_params';
    errorMessage = '缺少 $idField';
  } else {
    try {
      await sync(hostId);
    } on Object {
      // 保险库或存储异常可能带有敏感信息。
      errorCode = 'resolve_secrets_failed';
      errorMessage = '同步主机凭据失败';
    }
  }
  try {
    await daemon.replyCallback(
      callback.id,
      result: errorCode == null ? const {'ok': true} : null,
      errorCode: errorCode,
      errorMessage: errorMessage,
    );
  } on DaemonException {
    // 连接可能在等待保险库期间断开，不能向新连接重发旧回调。
  }
}
