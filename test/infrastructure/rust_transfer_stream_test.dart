import 'dart:async';

import 'package:flutter_rust_bridge/flutter_rust_bridge.dart'
    show AnyhowException;
import 'package:flutter_test/flutter_test.dart';
import 'package:pagashell/application/transfer/transfer_controller.dart';
import 'package:pagashell/domain/ssh/ssh_engine.dart';
import 'package:pagashell/infrastructure/ssh/rust_transfer_stream.dart';
import 'package:pagashell/src/rust/api/ssh.dart' as rust;

import '../support/fake_sftp_session.dart';

class _RustProgressSession extends FakeSftpSession {
  _RustProgressSession(this.progress);
  final Stream<rust.TransferProgress> progress;

  @override
  Stream<SftpTransferProgress> upload(String localPath, String remotePath) =>
      rustTransferStream(progress, cancel: () async {});
}

rust.TransferProgress progress(
  int bytes,
  int total, {
  bool completed = false,
  bool verifying = false,
}) => rust.TransferProgress(
  transferred: BigInt.from(bytes),
  total: BigInt.from(total),
  verifying: verifying,
  completed: completed,
);

void main() {
  test('预连接观察隐藏登记消息，直连断开时更新中转，结束不误报传输失败', () async {
    final routes = rustCopyRouteStream(
      open: () => Stream.fromIterable([
        null,
        rust.SftpCopyRoute.directPull,
        rust.SftpCopyRoute.relayInterrupted,
      ]),
      cancel: () async => fail('已结束的观察不应再次取消'),
    );
    expect(await routes.toList(), [
      SftpCopyRoute.directPull,
      SftpCopyRoute.relayInterrupted,
    ]);
  });

  test('服务切换发生在登记前，登记后释放原生观察，不接收迟到的状态', () async {
    final input = StreamController<rust.SftpCopyRoute?>();
    var cancelled = false;
    final events = <SftpCopyRoute>[];
    final sub = rustCopyRouteStream(
      open: () => input.stream,
      cancel: () async {
        cancelled = true;
      },
    ).listen(events.add);
    final stopping = sub.cancel();
    expect(cancelled, isFalse);
    input.add(null);
    input.add(rust.SftpCopyRoute.directPush);
    await stopping;
    expect(cancelled, isTrue);
    expect(events, isEmpty);
    expect(input.hasListener, isFalse);
    await input.close();
  });

  test('校验断点与传输使用独立进度，校验结束不等于写入完成', () async {
    final result = rustTransferStream(
      Stream.value(progress(20, 20, verifying: true, completed: true)),
      cancel: () async {},
    );
    await expectLater(
      result,
      emitsInOrder([
        isA<SftpTransferProgress>().having(
          (p) => p.verifying,
          'verifying',
          true,
        ),
        emitsError(isA<SshEngineException>()),
        emitsDone,
      ]),
    );
  });

  for (final bytes in [14, 20]) {
    test('仅进度流关闭不会把 $bytes/20 的未确认上传标记成功', () async {
      final engine = _RustProgressSession(Stream.value(progress(bytes, 20)));
      addTearDown(engine.close);
      final controller = TransferController();
      addTearDown(controller.onClose);
      final task = controller.startUpload(
        sessionId: 's1',
        engineSession: engine,
        localPath: '/source',
        remotePath: '/target',
      );
      await task.status.stream.firstWhere(
        (value) => value != TransferStatus.running,
      );
      expect(task.status.value, TransferStatus.failed);
      expect(task.error.value, '传输未完成，请检查连接后重试');
      expect(task.transferred.value, bytes);
      expect(controller.canRetry(task), isTrue);
    });
  }

  test('Rust 错误传递到进度流并保留原始失败原因', () async {
    final input = StreamController<rust.TransferProgress>();
    final stream = rustTransferStream(input.stream, cancel: () async {});
    final expected = expectLater(
      stream,
      emitsInOrder([
        isA<SftpTransferProgress>(),
        emitsError(
          isA<SshEngineException>().having(
            (error) => error.message,
            'message',
            '写入远程文件失败',
          ),
        ),
        emitsDone,
      ]),
    );
    input.add(progress(14, 20));
    input.addError(AnyhowException('写入远程文件失败\nChannel send error'));
    await input.close();
    await expected;
  });

  for (final total in [0, 20]) {
    test('完成标记后才允许成功，包括空文件 $total', () async {
      final result = await rustTransferStream(
        Stream.value(progress(total, total, completed: true)),
        cancel: () async {},
      ).toList();
      expect(result.single.transferred, total);
    });
  }

  test('无事件关闭或完成标记字节数不完整时失败', () async {
    for (final input in [
      const Stream<rust.TransferProgress>.empty(),
      Stream.value(progress(14, 20, completed: true)),
    ]) {
      await expectLater(
        rustTransferStream(input, cancel: () async {}).drain<void>(),
        throwsA(isA<SshEngineException>()),
      );
    }
  });

  test('取消监听时只调用一次 Rust 取消且不投递完成错误', () async {
    final input = StreamController<rust.TransferProgress>();
    var cancellations = 0;
    final sub = rustTransferStream(
      input.stream,
      cancel: () async {
        cancellations++;
      },
    ).listen((_) {});
    await sub.cancel();
    await input.close();
    expect(cancellations, 1);
  });

  test('服务间复制刚启动就取消，等待 Rust 登记任务再发出取消', () async {
    final input = StreamController<rust.TransferProgress>();
    var cancellations = 0;
    final observed = <Object>[];
    final sub = rustTransferStream(
      input.stream,
      waitForRegistration: true,
      cancel: () async {
        cancellations++;
      },
    ).listen(observed.add, onError: observed.add);
    final stopping = sub.cancel();
    await Future<void>.delayed(Duration.zero);
    expect(cancellations, 0);
    expect(input.hasListener, isTrue);
    input.add(progress(0, 0));
    await stopping;
    expect(cancellations, 1);
    expect(input.hasListener, isFalse);
    expect(observed, isEmpty);
    await input.close();
  });

  test('服务间传输隐藏登记消息，仍能确认空文件且启动失败不会卡住取消', () async {
    final empty = await rustTransferStream(
      Stream.fromIterable([progress(0, 0), progress(0, 0, completed: true)]),
      waitForRegistration: true,
      cancel: () async {},
    ).toList();
    expect(empty.single.total, 0);
    final input = StreamController<rust.TransferProgress>();
    final sub = rustTransferStream(
      input.stream,
      waitForRegistration: true,
      cancel: () async {},
    ).listen((_) {});
    final stopping = sub.cancel();
    input.addError(AnyhowException('连接已断开'));
    await stopping;
    await input.close();
  });

  test('取消等待原生确认期间保持进度端口打开并丢弃迟到的事件', () async {
    final input = StreamController<rust.TransferProgress>();
    final cleanup = Completer<void>();
    final observed = <Object>[];
    final subscription = rustTransferStream(
      input.stream,
      cancel: () => cleanup.future,
    ).listen(observed.add, onError: observed.add);
    final cancelled = subscription.cancel();
    expect(input.hasListener, isTrue);
    input.add(progress(3, 10));
    input.addError(AnyhowException('传输已取消'));
    await Future<void>.delayed(Duration.zero);
    expect(input.hasListener, isTrue);
    cleanup.complete();
    await cancelled;
    expect(input.hasListener, isFalse);
    expect(observed, isEmpty);
    await input.close();
  });

  test('原生取消失败时仍关闭订阅并保留错误', () async {
    final input = StreamController<rust.TransferProgress>();
    final failure = StateError('cancel failed');
    final subscription = rustTransferStream(
      input.stream,
      cancel: () async => throw failure,
    ).listen((_) {});
    await expectLater(subscription.cancel(), throwsA(same(failure)));
    expect(input.hasListener, isFalse);
    await input.close();
  });
}
