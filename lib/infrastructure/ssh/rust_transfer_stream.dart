import 'dart:async';

import 'package:flutter_rust_bridge/flutter_rust_bridge.dart'
    show AnyhowException;

import '../../domain/ssh/ssh_engine.dart';
import '../../src/rust/api/ssh.dart' as rust;

SftpCopyRoute rustCopyRoute(rust.SftpCopyRoute route) => switch (route) {
  rust.SftpCopyRoute.directPush => SftpCopyRoute.directPush,
  rust.SftpCopyRoute.directPull => SftpCopyRoute.directPull,
  rust.SftpCopyRoute.relayUnsupported => SftpCopyRoute.relayUnsupported,
  rust.SftpCopyRoute.relayUnreachable => SftpCopyRoute.relayUnreachable,
  rust.SftpCopyRoute.relayInterrupted => SftpCopyRoute.relayInterrupted,
  rust.SftpCopyRoute.relayManual => SftpCopyRoute.relayManual,
};

/// 进度流关闭不代表远端写入成功，必须收到 Rust 在最终确认后发出的完成标记。
Stream<SftpTransferProgress> rustTransferStream(
  Stream<rust.TransferProgress> inner, {
  required Future<void> Function() cancel,
  bool waitForRegistration = false,
}) => _rustSftpStream(
  open: () => inner,
  cancel: cancel,
  waitForRegistration: waitForRegistration,
  confirmed: (progress) =>
      !progress.verifying &&
      progress.completed &&
      (progress.total == BigInt.zero || progress.transferred == progress.total),
  convert: (progress) => SftpTransferProgress(
    transferred: progress.transferred.toInt(),
    total: progress.total.toInt(),
    verifying: progress.verifying,
    route: switch (progress.route) {
      final route? => rustCopyRoute(route),
      null => null,
    },
  ),
);

/// 路径观察也要显式撤销，否则空闲的原生流会一直等下一次断开事件。
Stream<SftpCopyRoute> rustCopyRouteStream({
  required Stream<rust.SftpCopyRoute?> Function() open,
  required Future<void> Function() cancel,
}) => _rustSftpStream(
  open: open,
  cancel: cancel,
  waitForRegistration: true,
  convert: (route) => rustCopyRoute(route!),
);

Stream<T> _rustSftpStream<R, T>({
  required Stream<R> Function() open,
  required Future<void> Function() cancel,
  required bool waitForRegistration,
  required T Function(R) convert,
  bool Function(R)? confirmed,
}) {
  final controller = StreamController<T>();
  StreamSubscription<R>? sub;
  // 服务间传输在登记任务后先发一个空进度。即时取消时等它到达，
  // 避免另一条 FRB 调用先完成，导致 Rust 继续写入已取消的目标。
  var registration = waitForRegistration ? Completer<void>() : null;
  void registered() {
    registration?.complete();
    registration = null;
  }

  var finished = false;
  var complete = confirmed == null;
  controller.onListen = () {
    sub = open().listen(
      (progress) {
        if (registration != null) {
          registered();
          return;
        }
        if (finished) return;
        complete = confirmed?.call(progress) ?? true;
        controller.add(convert(progress));
      },
      onError: (Object error, StackTrace stack) {
        registered();
        if (finished) return;
        finished = true;
        controller.addError(
          error is AnyhowException
              ? SshEngineException(error.message.split('\n').first, error)
              : error,
          stack,
        );
        unawaited(controller.close());
      },
      onDone: () {
        registered();
        if (!finished && !complete) {
          controller.addError(const SshEngineException('传输未完成，请检查连接后重试'));
        }
        finished = true;
        unawaited(controller.close());
      },
    );
  };
  controller.onCancel = () async {
    // 先停止向 UI 转发，保留接收端直到 Rust 发完最后一条消息并确认清理。
    try {
      if (!finished) {
        finished = true;
        if (registration case final pending?) await pending.future;
        await cancel();
      }
    } finally {
      await sub?.cancel();
    }
  };
  return controller.stream;
}
