import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:pagashell/application/transfer/directory_transfer.dart';
import 'package:pagashell/application/transfer/transfer_controller.dart';
import 'package:pagashell/domain/ssh/ssh_engine.dart';
import 'package:path/path.dart' as p;

/// 进度流可控的假引擎会话（每个实例承载一次传输）。
class _FakeTransferSession implements SshEngineSession, ResumableSftpSession {
  final StreamController<SftpTransferProgress> progress =
      StreamController<SftpTransferProgress>();
  String? lastRemotePath;
  String? lastLocalPath;

  /// 测试收尾：关闭进度流。未被监听的 controller 的 close future
  /// 不会完成，因此不 await。
  void dispose() {
    unawaited(progress.close());
  }

  @override
  Stream<SftpTransferProgress> download(String remotePath, String localPath) {
    lastRemotePath = remotePath;
    lastLocalPath = localPath;
    return progress.stream;
  }

  @override
  Stream<SftpTransferProgress> upload(String localPath, String remotePath) {
    lastRemotePath = remotePath;
    lastLocalPath = localPath;
    return progress.stream;
  }

  @override
  Stream<SftpTransferProgress> downloadResuming(
    String remotePath,
    String localPath,
  ) => download(remotePath, localPath);

  @override
  Stream<SftpTransferProgress> uploadResuming(
    String localPath,
    String remotePath,
  ) => upload(localPath, remotePath);

  @override
  void write(String data) {}

  @override
  void resizeTerminal(int width, int height) {}

  @override
  Future<List<SftpDirEntry>> listDir(String path) async => const [];

  @override
  Future<String> canonicalize(String path) async => '/';

  @override
  Future<void> createDir(String path) async {}

  @override
  Future<void> rename(String oldPath, String newPath) async {}

  @override
  Future<void> remove(String path, {required bool isDir}) async {}

  @override
  Future<void> close() async {}
}

class _RetrySession extends _FakeTransferSession {
  final attempts = <StreamController<SftpTransferProgress>>[];
  final targets = <(String, String)>[];
  final resumes = <bool>[];

  Stream<SftpTransferProgress> _open(
    String local,
    String remote, {
    bool resume = false,
  }) {
    targets.add((local, remote));
    resumes.add(resume);
    final attempt = StreamController<SftpTransferProgress>();
    attempts.add(attempt);
    return attempt.stream;
  }

  @override
  Stream<SftpTransferProgress> upload(String localPath, String remotePath) =>
      _open(localPath, remotePath);

  @override
  Stream<SftpTransferProgress> download(String remotePath, String localPath) =>
      _open(localPath, remotePath);

  @override
  Stream<SftpTransferProgress> uploadResuming(
    String localPath,
    String remotePath,
  ) => _open(localPath, remotePath, resume: true);

  @override
  Stream<SftpTransferProgress> downloadResuming(
    String remotePath,
    String localPath,
  ) => _open(localPath, remotePath, resume: true);

  @override
  void dispose() {
    for (final attempt in attempts) {
      unawaited(attempt.close());
    }
    super.dispose();
  }
}

class _DisconnectOnOpen extends _RetrySession {
  @override
  Stream<SftpTransferProgress> download(String remotePath, String localPath) {
    if (remotePath == '/lost') {
      throw const SshEngineException(
        SshEngineException.connectionClosedMessage,
      );
    }
    return super.download(remotePath, localPath);
  }
}

void main() {
  test('中转取消后同路径上传保留待确认原因，不暂停其他路径的上传', () async {
    final controller = TransferController(maxConcurrentFiles: 1);
    final session = _RetrySession();
    addTearDown(controller.onClose);
    addTearDown(session.dispose);
    TransferTask upload(String name) => controller.startUpload(
      sessionId: 's1',
      engineSession: session,
      localPath: '/local/$name',
      remotePath: '/remote/$name',
    );
    final blocked = upload('blocked');
    final other = upload('other');
    final reason = SftpCopyInterruption.targetUnconfirmed.message;
    session.attempts.single.addError(SshEngineException(reason));
    await Future<void>.delayed(Duration.zero);
    expect(blocked.status.value, TransferStatus.failed);
    expect(blocked.error.value, reason);
    expect(blocked.connectionInterrupted, isTrue);
    expect(session.targets.last, ('/local/other', '/remote/other'));
    await session.attempts.last.close();
    expect(other.status.value, TransferStatus.done);
  });

  for (final upload in [true, false]) {
    test('${upload ? '上传' : '下载'}重连等待旧任务收尾，再用新连接续传原任务', () async {
      final controller = TransferController();
      final old = _RetrySession();
      final replacement = _RetrySession();
      final other = _RetrySession();
      addTearDown(controller.onClose);
      addTearDown(old.dispose);
      addTearDown(replacement.dispose);
      addTearDown(other.dispose);
      final cleanup = Completer<void>();
      final task = upload
          ? controller.startUpload(
              sessionId: 's1',
              engineSession: old,
              localPath: '/local/a',
              remotePath: '/remote/a',
              releaseSource: () => cleanup.future,
            )
          : controller.startDownload(
              sessionId: 's1',
              engineSession: old,
              localPath: '/local/a',
              remotePath: '/remote/a',
            );
      final otherTask = controller.startUpload(
        sessionId: 's2',
        engineSession: other,
        localPath: '/local/b',
        remotePath: '/remote/b',
      );
      old.attempts.single.onCancel = () => cleanup.future;
      old.attempts.single.add(
        const SftpTransferProgress(transferred: 20, total: 100),
      );
      await Future<void>.delayed(Duration.zero);
      var finished = false;
      final interrupted = controller.interruptSession('s1').then((_) {
        finished = true;
      });
      await Future<void>.delayed(Duration.zero);
      expect(task.status.value, TransferStatus.failed);
      expect(task.error.value, SshEngineException.connectionClosedMessage);
      expect(controller.summaryOf('s1').failed, [task]);
      expect(controller.summaryOf('s2').running, [otherTask]);
      expect(otherTask.status.value, TransferStatus.running);
      expect(controller.canRetry(task), isFalse);
      await controller.retry(task.id);
      expect(old.attempts, hasLength(1));
      expect(finished, isFalse);
      cleanup.complete();
      await interrupted;
      controller.bindSession('s1', replacement);
      await Future<void>.delayed(Duration.zero);
      expect(replacement.targets, [('/local/a', '/remote/a')]);
      expect(replacement.resumes, [true]);
      expect(old.attempts, hasLength(1));
      expect(task.status.value, TransferStatus.running);
      expect(task.transferred.value, 20);
      expect(task.total.value, 100);
      expect(task.verifyingResume.value, isTrue);
      expect(controller.summaryOf('s1').fraction, 0.2);
      expect(controller.summaryOf('s1').failed, isEmpty);
      for (final checked in [5, 15]) {
        replacement.attempts.single.add(
          SftpTransferProgress(
            transferred: checked,
            total: 25,
            verifying: true,
          ),
        );
        await Future<void>.delayed(Duration.zero);
        expect(task.verifyingResume.value, isTrue);
        expect(task.verification.value?.transferred, checked);
        expect(task.transferred.value, 20);
        expect(task.total.value, 100);
        expect(task.bytesPerSecond.value, 0);
        expect(controller.summaryOf('s1').fraction, 0.2);
      }
      replacement.attempts.single.add(
        const SftpTransferProgress(transferred: 25, total: 100),
      );
      await Future<void>.delayed(Duration.zero);
      expect(task.transferred.value, 25);
      expect(task.verifyingResume.value, isFalse);
      expect(task.verification.value, isNull);
      expect(task.bytesPerSecond.value, 0);
      await replacement.attempts.single.close();
      await Future<void>.delayed(Duration.zero);
      expect(task.status.value, TransferStatus.done);
      expect(controller.summaryOf('s1').running, isEmpty);
      expect(controller.summaryOf('s1').count, 1);
    });

    test('${upload ? '上传' : '下载'}失败后原任务重试，保留进度且连点只启动一次', () async {
      final controller = TransferController();
      final session = _RetrySession();
      addTearDown(controller.onClose);
      addTearDown(session.dispose);
      final task = upload
          ? controller.startUpload(
              sessionId: 's1',
              engineSession: session,
              localPath: '/local/a',
              remotePath: '/remote/a',
            )
          : controller.startDownload(
              sessionId: 's1',
              engineSession: session,
              localPath: '/local/a',
              remotePath: '/remote/a',
            );
      session.attempts.first.add(
        const SftpTransferProgress(transferred: 20, total: 100),
      );
      session.attempts.first.addError(const SshEngineException('failed'));
      await Future<void>.delayed(Duration.zero);
      expect(task.status.value, TransferStatus.failed);
      expect(task.transferred.value, 20);
      await Future.wait([controller.retry(task.id), controller.retry(task.id)]);
      expect(controller.tasks, [task]);
      expect(session.targets, [
        ('/local/a', '/remote/a'),
        ('/local/a', '/remote/a'),
      ]);
      expect(session.resumes, [false, true]);
      expect(task.status.value, TransferStatus.running);
      expect(task.error.value, isNull);
      expect(task.transferred.value, 20);
      expect(task.total.value, 100);
      expect(task.bytesPerSecond.value, 0);
      session.attempts.last.add(
        const SftpTransferProgress(transferred: 100, total: 100),
      );
      await session.attempts.last.close();
      await Future<void>.delayed(Duration.zero);
      expect(task.status.value, TransferStatus.done);
      await controller.retry(task.id);
      expect(session.attempts, hasLength(2));
    });
  }

  test('首次等待的任务只计数，失败后排队续传的任务仍计入总进度', () async {
    final controller = TransferController(maxConcurrentFiles: 1);
    final session = _RetrySession();
    addTearDown(session.dispose);
    addTearDown(controller.onClose);
    TransferTask upload(String name) => controller.startUpload(
      sessionId: 's',
      engineSession: session,
      localPath: '/local/$name',
      remotePath: '/remote/$name',
    );

    final retry = upload('a');
    final running = upload('b');
    session.attempts.first
      ..add(const SftpTransferProgress(transferred: 20, total: 100))
      ..addError(const SshEngineException('failed'));
    await Future<void>.delayed(Duration.zero);
    expect(retry.status.value, TransferStatus.failed);
    expect(running.status.value, TransferStatus.running);
    await controller.retry(retry.id);
    final waiting = upload('c');
    session.attempts.last.add(
      const SftpTransferProgress(transferred: 15, total: 50),
    );
    await Future<void>.delayed(Duration.zero);
    expect(retry.status.value, TransferStatus.queued);
    expect(waiting.status.value, TransferStatus.queued);
    final summary = controller.summaryOf('s');
    expect(summary.queued, 2);
    expect(summary.fraction, 35 / 150);
    await session.attempts.last.close();
    await Future<void>.delayed(Duration.zero);
    expect(session.resumes, [false, false, true]);
    expect(controller.summaryOf('s').running, [retry]);
    expect(controller.summaryOf('s').fraction, .2);
    await controller.cancelSession('s');
  });

  test('传输显示名支持混合分隔符、末尾目录分隔符和仅有根路径', () async {
    final controller = TransferController();
    final session = _RetrySession();
    addTearDown(session.dispose);
    addTearDown(controller.onClose);
    for (final (path, name) in [
      (r'C:\目录/子目录\数据📄.txt', '数据📄.txt'),
      (r'/a/资料\/', '资料'),
      ('///', '///'),
      ('', ''),
      ('单文件', '单文件'),
    ]) {
      final task = controller.startUpload(
        sessionId: 's',
        engineSession: session,
        localPath: path,
        remotePath: '/remote/$name',
      );
      expect(task.fileName, name);
    }
    await controller.cancelSession('s');
  });

  test('汇总保留重试顺序和历史总数，交错结束、清理及替换时不会沿用旧任务', () {
    final controller = TransferController();
    addTearDown(controller.onClose);
    TransferTask task(int index, [String sessionId = 's']) => TransferTask(
      id: 'id-$index',
      sessionId: sessionId,
      kind: TransferKind.download,
      fileName: '$index',
      localPath: '/a/$index',
      remotePath: '/b/$index',
    );
    final tasks = List.generate(100, task);
    final other = task(100, 'other');
    controller.tasks.addAll([...tasks, other]);
    expect(controller.summaryOf('s').running, tasks);
    for (var i = 0; i < tasks.length; i++) {
      tasks[i].status.value = TransferStatus.values[i % 5];
    }
    final summary = controller.summaryOf('s');
    expect(summary.count, 100);
    expect(summary.queued, 20);
    expect(
      summary.running,
      tasks.where((t) => t.status.value == TransferStatus.running),
    );
    expect(
      summary.failed,
      tasks.where((t) => t.status.value == TransferStatus.failed),
    );
    expect(controller.summaryOf('s').failed, summary.failed);
    controller.clearFinished(sessionId: 's');
    expect(controller.summaryOf('s').count, 40);
    expect(controller.summaryOf('other').running, [other]);
    final replacement = task(0);
    controller.tasks[0] = replacement;
    expect(controller.summaryOf('s').running.first, same(replacement));
    controller.tasks.clear();
    expect(controller.summaryOf('s').count, 0);
    expect(controller.summaryOf('other').running, isEmpty);
  });

  test('每个会话限制并发，排队任务可取消并在关闭时释放权限', () async {
    final controller = TransferController(maxConcurrentFiles: 2);
    final session = _RetrySession();
    final other = _RetrySession();
    addTearDown(controller.onClose);
    addTearDown(session.dispose);
    addTearDown(other.dispose);
    var releases = 0;
    var acquisitions = 0;
    TransferTask start(String name, {bool withAccess = false}) =>
        controller.startUpload(
          sessionId: 's1',
          engineSession: session,
          localPath: '/local/$name',
          remotePath: '/remote/$name',
          releaseSource: withAccess ? () async => releases++ : null,
          acquireSource: withAccess
              ? () async {
                  acquisitions++;
                  return () async {
                    releases++;
                  };
                }
              : null,
        );
    final first = start('a');
    final second = start('b');
    final queued = start('c', withAccess: true);
    final fourth = start('d');
    final waiting = start('e');
    final isolated = controller.startUpload(
      sessionId: 's2',
      engineSession: other,
      localPath: '/local/other',
      remotePath: '/remote/other',
    );
    expect(session.attempts, hasLength(2));
    expect(first.status.value, TransferStatus.running);
    expect(second.status.value, TransferStatus.running);
    expect(queued.status.value, TransferStatus.queued);
    expect(fourth.status.value, TransferStatus.queued);
    expect(isolated.status.value, TransferStatus.running);
    final initial = controller.summaryOf('s1');
    expect(initial.running, [second, first]);
    expect(initial.queued, 3);
    expect(initial.fraction, isNull);
    expect(initial.bytesPerSecond, 0);
    expect(queued.currentPath.value, '/local/c');
    expect(queued.verifyingResume.value, isFalse);
    expect(queued.error.value, isNull);
    controller.clearFinished(sessionId: 's1');
    expect(controller.tasksOf('s1'), hasLength(5));
    await controller.cancel(queued.id);
    expect(queued.status.value, TransferStatus.cancelled);
    expect(controller.summaryOf('s1').queued, 2);
    expect(releases, 1);
    await controller.retry(queued.id);
    expect(acquisitions, 0);
    expect(queued.status.value, TransferStatus.cancelled);
    expect(session.attempts, hasLength(2));
    session.attempts.first.add(
      const SftpTransferProgress(transferred: 1, total: 1),
    );
    await session.attempts.first.close();
    await Future<void>.delayed(Duration.zero);
    expect(session.targets.last, ('/local/d', '/remote/d'));
    expect(fourth.status.value, TransferStatus.running);
    expect(waiting.status.value, TransferStatus.queued);
    await controller.cancelSession('s1');
    expect(session.attempts, hasLength(3));
    expect(queued.status.value, TransferStatus.cancelled);
    expect(releases, 1);
    expect(isolated.status.value, TransferStatus.running);
  });

  test('取消队中多项不占名额，剩余任务按原顺序开始，全部取消不再启动等待项', () async {
    final controller = TransferController(maxConcurrentFiles: 1);
    final engine = _RetrySession();
    addTearDown(controller.onClose);
    addTearDown(engine.dispose);
    final tasks = [
      for (var i = 0; i < 64; i++)
        controller.startDownload(
          sessionId: 's1',
          engineSession: engine,
          remotePath: '/remote/$i',
          localPath: '/local/$i',
        ),
    ];
    for (var i = 63; i > 0; i -= 2) {
      await controller.cancel(tasks[i].id);
    }
    expect(engine.attempts, hasLength(1));
    await engine.attempts.single.close();
    await Future<void>.delayed(Duration.zero);
    expect(engine.targets.last, ('/local/2', '/remote/2'));
    expect(tasks[2].status.value, TransferStatus.running);
    await Future.wait([
      for (final task in controller.tasksOf('s1'))
        if (task.status.value.active) controller.cancel(task.id),
    ]);
    expect(engine.attempts, hasLength(2));
    expect(
      tasks
          .skip(1)
          .every((task) => task.status.value == TransferStatus.cancelled),
      isTrue,
    );
  });

  test('跨多次扩容、清理再入队，每次只发布一次完整的新任务顺序', () async {
    final controller = TransferController(maxConcurrentFiles: 1);
    final session = _RetrySession();
    addTearDown(controller.onClose);
    addTearDown(session.dispose);
    final expected = <TransferTask>[];
    final updates = <List<TransferTask>>[];
    final sub = controller.tasks.listen((rows) => updates.add(rows.toList()));
    addTearDown(sub.cancel);
    for (var i = 0; i < 80; i++) {
      final task = controller.startUpload(
        sessionId: 's',
        engineSession: session,
        localPath: i.isEven ? 'C:\\目录\\$i.txt' : '/tmp/$i.txt///',
        remotePath: '/dest/$i.txt',
      );
      expected.insert(0, task);
      expect(task.fileName, '$i.txt');
      expect(updates.single, expected);
      updates.clear();
      if (i == 45) {
        for (final item in expected.take(20)) {
          await controller.cancel(item.id);
        }
        controller.clearFinished();
        expected.removeRange(0, 20);
        expect(updates.single, expected);
        updates.clear();
      }
    }
    expect(controller.tasksOf('s'), expected);
    expect(controller.summaryOf('s').queued, expected.length - 1);
    await controller.cancelSession('s');
    expect(session.attempts, hasLength(1));
  });

  test('排队文件出队时同步取消，不打开该文件或重复释放并发名额', () async {
    final controller = TransferController(maxConcurrentFiles: 1);
    final session = _RetrySession();
    addTearDown(controller.onClose);
    addTearDown(session.dispose);
    TransferTask start(String path) => controller.startDownload(
      sessionId: 's',
      engineSession: session,
      remotePath: path,
      localPath: path,
    );
    start('/a');
    final queued = start('/b');
    final next = start('/c');
    final last = start('/d');
    final sub = queued.status.listen((status) {
      if (status == TransferStatus.running) {
        unawaited(controller.cancel(queued.id));
      }
    });
    addTearDown(sub.cancel);
    await session.attempts.single.close();
    await Future<void>.delayed(Duration.zero);
    expect(queued.status.value, TransferStatus.cancelled);
    expect(session.targets, [('/a', '/a'), ('/c', '/c')]);
    expect(next.status.value, TransferStatus.running);
    expect(last.status.value, TransferStatus.queued);
    await controller.cancelSession('s');
  });

  test('建立订阅时同步取消，等待引擎收尾后才释放源权限并启动下一项', () async {
    final controller = TransferController(maxConcurrentFiles: 1);
    final session = _FakeTransferSession(), next = _RetrySession();
    addTearDown(controller.onClose);
    addTearDown(session.dispose);
    addTearDown(next.dispose);
    final stopped = Completer<void>();
    final gate = Completer<void>();
    late Future<void> cancellation;
    var releases = 0;
    session.progress.onListen = () {
      cancellation = controller.cancel(controller.tasks.first.id);
      session.progress.add(
        const SftpTransferProgress(transferred: 1, total: 1),
      );
    };
    session.progress.onCancel = () {
      stopped.complete();
      return gate.future;
    };
    final first = controller.startUpload(
      sessionId: 's',
      engineSession: session,
      localPath: '/a',
      remotePath: '/a',
      releaseSource: () async => releases++,
    );
    final second = controller.startDownload(
      sessionId: 's',
      engineSession: next,
      localPath: '/b',
      remotePath: '/b',
    );
    await stopped.future;
    expect(first.status.value, TransferStatus.cancelled);
    expect(first.transferred.value, 0);
    expect(second.status.value, TransferStatus.queued);
    expect(next.attempts, isEmpty);
    expect(releases, 0);
    gate.complete();
    await cancellation;
    expect(next.attempts, hasLength(1));
    expect(releases, 1);
    await controller.cancelSession('s');
    expect(releases, 1);
  });

  test('清空传输历史后关闭仍释放暂停的限流器和断线状态', () async {
    final controller = TransferController(maxConcurrentFiles: 1);
    final session = _RetrySession();
    addTearDown(controller.onClose);
    addTearDown(session.dispose);
    TransferTask start() => controller.startDownload(
      sessionId: 's',
      engineSession: session,
      remotePath: '/a',
      localPath: '/a',
    );
    start();
    await session.attempts.single.close();
    await Future<void>.delayed(Duration.zero);
    controller.clearFinished(sessionId: 's');
    expect(controller.tasks, isEmpty);
    await controller.interruptSession('s');
    await controller.cancelSession('s');

    final next = start();
    expect(next.status.value, TransferStatus.running);
    expect(session.attempts, hasLength(2));
    session.attempts.last.addError(const SshEngineException('传输失败'));
    await Future<void>.delayed(Duration.zero);
    expect(controller.canRetry(next), isTrue);
    await controller.cancelSession('s');
  });

  test('出队时同步抛出断线错误，后续文件等待重连并继续原任务', () async {
    final controller = TransferController(maxConcurrentFiles: 1);
    final session = _DisconnectOnOpen(), replacement = _RetrySession();
    addTearDown(controller.onClose);
    addTearDown(session.dispose);
    addTearDown(replacement.dispose);
    TransferTask start(String path) => controller.startDownload(
      sessionId: 's',
      engineSession: session,
      remotePath: path,
      localPath: path,
    );
    start('/a');
    final lost = start('/lost');
    final last = start('/last');
    await session.attempts.single.close();
    await Future<void>.delayed(Duration.zero);
    expect(lost.status.value, TransferStatus.failed);
    expect(lost.connectionInterrupted, isTrue);
    expect(last.status.value, TransferStatus.queued);
    expect(session.attempts, hasLength(1));
    await controller.interruptSession('s');
    controller.bindSession('s', replacement);
    await Future<void>.delayed(Duration.zero);
    expect(replacement.targets, [('/lost', '/lost')]);
    expect(controller.summaryOf('s').running, [lost]);
    await replacement.attempts.single.close();
    await Future<void>.delayed(Duration.zero);
    expect(replacement.targets.last, ('/last', '/last'));
    expect(replacement.resumes, [true, false]);
    expect(controller.summaryOf('s').running, [last]);
    await controller.cancelSession('s');
  });

  test('单项取消等待出队时尚未取得的源权限释放，期间不打开源文件', () async {
    final controller = TransferController(maxConcurrentFiles: 1);
    final session = _RetrySession();
    addTearDown(controller.onClose);
    addTearDown(session.dispose);
    final started = Completer<void>();
    final acquired = Completer<Future<void> Function()>();
    final release = Completer<void>();
    var released = 0;
    controller.startUpload(
      sessionId: 's',
      engineSession: session,
      localPath: '/a',
      remotePath: '/a',
    );
    final task = controller.startUpload(
      sessionId: 's',
      engineSession: session,
      localPath: '/b',
      remotePath: '/b',
      releaseSource: () async => released++,
      acquireSource: () {
        started.complete();
        return acquired.future;
      },
    );
    await session.attempts.first.close();
    await started.future;
    var finished = false;
    final cancellation = controller
        .cancel(task.id)
        .then((_) => finished = true);
    await Future<void>.delayed(Duration.zero);
    expect(finished, isFalse);
    expect(released, 1);
    acquired.complete(() {
      released++;
      return release.future;
    });
    await Future<void>.delayed(Duration.zero);
    expect(released, 2);
    expect(finished, isFalse);
    release.complete();
    await cancellation;
    expect(task.status.value, TransferStatus.cancelled);
    expect(session.attempts, hasLength(1));
    expect(released, 2);
  });

  test('重连后仅续传已启动的文件，排队未启动的文件从头开始', () async {
    final controller = TransferController(maxConcurrentFiles: 1);
    final old = _RetrySession();
    final replacement = _RetrySession();
    addTearDown(controller.onClose);
    addTearDown(old.dispose);
    addTearDown(replacement.dispose);
    final failed = controller.startDownload(
      sessionId: 's',
      engineSession: old,
      localPath: '/local/denied',
      remotePath: '/remote/denied',
    );
    old.attempts.single.addError(const SshEngineException('没有访问权限'));
    await Future<void>.delayed(Duration.zero);
    expect(failed.status.value, TransferStatus.failed);
    final first = controller.startDownload(
      sessionId: 's',
      engineSession: old,
      localPath: '/local/a',
      remotePath: '/remote/a',
    );
    final queued = controller.startDownload(
      sessionId: 's',
      engineSession: old,
      localPath: '/local/b',
      remotePath: '/remote/b',
    );
    expect(old.attempts, hasLength(2));
    expect(queued.status.value, TransferStatus.queued);
    await controller.interruptSession('s');
    expect(first.status.value, TransferStatus.failed);
    expect(queued.status.value, TransferStatus.failed);
    controller.bindSession('s', replacement);
    await Future<void>.delayed(Duration.zero);
    expect(replacement.resumes, [true]);
    expect(first.status.value, TransferStatus.running);
    expect(queued.status.value, TransferStatus.queued);
    replacement.attempts.first.add(
      const SftpTransferProgress(transferred: 1, total: 1),
    );
    await replacement.attempts.first.close();
    await Future<void>.delayed(Duration.zero);
    expect(replacement.resumes, [true, false]);
    expect(queued.status.value, TransferStatus.running);
    expect(queued.transferred.value, 0);
    expect(queued.total.value, 0);
    expect(failed.status.value, TransferStatus.failed);
    expect(failed.error.value, '没有访问权限');
  });

  test('排队上传的权限只在获得并发位置时重新获取', () async {
    final controller = TransferController(maxConcurrentFiles: 1);
    final session = _RetrySession();
    addTearDown(controller.onClose);
    addTearDown(session.dispose);
    var acquired = 0;
    var released = 0;
    controller.startUpload(
      sessionId: 's',
      engineSession: session,
      localPath: '/local/a',
      remotePath: '/remote/a',
    );
    final queued = controller.startUpload(
      sessionId: 's',
      engineSession: session,
      localPath: '/local/b',
      remotePath: '/remote/b',
      releaseSource: () async {
        released++;
      },
      acquireSource: () async {
        acquired++;
        return () async {
          released++;
        };
      },
    );
    await Future<void>.delayed(Duration.zero);
    expect(queued.status.value, TransferStatus.queued);
    expect(released, 1);
    expect(acquired, 0);
    session.attempts.first.add(
      const SftpTransferProgress(transferred: 1, total: 1),
    );
    await session.attempts.first.close();
    await Future<void>.delayed(Duration.zero);
    expect(acquired, 1);
    expect(session.targets.last, ('/local/b', '/remote/b'));
    await controller.cancel(queued.id);
    expect(released, 2);
  });

  test('目录取消决定等待所有文件流结束后退出且保留取消状态', () async {
    // 目录级并发取消行为由 directory_transfer_test 覆盖；此处校验错误分支。
    final controller = TransferController();
    final session = _RetrySession();
    addTearDown(controller.onClose);
    addTearDown(session.dispose);
    final task = controller.startUpload(
      sessionId: 's',
      engineSession: session,
      localPath: '/local/a',
      remotePath: '/remote/a',
    );
    session.attempts.first.addError(const DirectoryTransferCancelled());
    await Future<void>.delayed(Duration.zero);
    expect(task.status.value, TransferStatus.cancelled);
    expect(controller.canRetry(task), isFalse);
  });

  test('重试等待前次取消清理并重新获得源权限，关闭标签时迟到的权限会释放', () async {
    final controller = TransferController();
    final session = _RetrySession();
    addTearDown(controller.onClose);
    addTearDown(session.dispose);
    final cleanup = Completer<void>();
    final acquired = Completer<Future<void> Function()>();
    var acquireCount = 0;
    var releaseCount = 0;
    final task = controller.startUpload(
      sessionId: 's1',
      engineSession: session,
      localPath: '/local/a',
      remotePath: '/remote/a',
      releaseSource: () => cleanup.future,
      acquireSource: () {
        acquireCount++;
        return acquired.future;
      },
    );
    session.attempts.first.addError(const SshEngineException('failed'));
    await Future<void>.delayed(Duration.zero);
    final retry = controller.retry(task.id);
    await Future<void>.delayed(Duration.zero);
    expect(acquireCount, 0);
    cleanup.complete();
    await Future<void>.delayed(Duration.zero);
    expect(acquireCount, 1);
    controller.clearFinished();
    expect(controller.tasks, [task]);
    await controller.cancelSession('s1');
    acquired.complete(() async {
      releaseCount++;
    });
    await retry;
    expect(session.attempts, hasLength(1));
    expect(releaseCount, 1);
    expect(task.retrying.value, isFalse);
  });

  test('已建索引时添加运行和排队任务，取消立即解除对应占用', () async {
    final controller = TransferController(maxConcurrentFiles: 1);
    final session = _RetrySession();
    addTearDown(controller.onClose);
    addTearDown(session.dispose);
    bool busy(String target) =>
        controller.pathBusy(TransferPath.uploadTarget, target, sessionId: 's');
    bool folder({String? except}) => controller.pathBusy(
      TransferPath.uploadTarget,
      '/out',
      sessionId: 's',
      isDirectory: true,
      exceptId: except,
    );
    TransferTask upload(String target) => controller.startUpload(
      sessionId: 's',
      engineSession: session,
      localPath: '/src',
      remotePath: target,
    );
    expect(busy('/out/1'), isFalse);
    final first = upload('/out/1');
    expect(busy('/out/1'), isTrue);
    for (var i = 0; i < 3; i++) {
      expect(folder(), isTrue);
      expect(folder(except: first.id), isFalse);
    }
    final queued = upload('/out/2');
    expect(busy('/out/./1'), isTrue);
    expect(queued.status.value, TransferStatus.queued);
    expect(busy('/out/2'), isTrue);
    expect(folder(except: first.id), isTrue);
    await controller.cancel(queued.id);
    expect(busy('/out/2'), isFalse);
    expect(folder(except: first.id), isFalse);
    expect(busy('/out/1'), isTrue);
    await controller.cancel(first.id);
    expect(busy('/out/1'), isFalse);
    expect(folder(), isFalse);
  });

  test('移动和编辑同时检查传输源与目标，本地跨会话，远程只限当前会话', () {
    final controller = TransferController();
    addTearDown(controller.onClose);
    bool busy(
      TransferPath side,
      String path, {
      bool dir = false,
      String id = 's',
    }) => controller.pathBusy(side, path, sessionId: id, isDirectory: dir);
    const local = TransferPath.local, remote = TransferPath.remote;
    final upload = TransferTask(
      id: 'a',
      sessionId: 's',
      kind: TransferKind.upload,
      fileName: 'a',
      localPath: '/src/a',
      remotePath: '/dest/a',
    )..status.value = TransferStatus.queued;
    final download = TransferTask(
      id: 'b',
      sessionId: 'other',
      kind: TransferKind.download,
      fileName: 'b',
      localPath: '/dest/b',
      remotePath: '/src/b',
      isDirectory: true,
    );
    controller.tasks.addAll([upload, download]);
    expect(busy(local, '/src/./a', id: 'other'), isTrue);
    expect(busy(local, '/src', dir: true), isTrue);
    expect(busy(local, '/dest/b/child'), isTrue);
    expect(busy(local, '/dest/b2'), isFalse);
    expect(busy(remote, '/dest/a'), isTrue);
    expect(busy(remote, '/src/b/child'), isFalse);
    expect(busy(remote, '/src/b/child', id: 'other'), isTrue);
    expect(busy(remote, '/src', dir: true), isFalse);
    expect(busy(TransferPath.downloadTarget, '/src/a'), isFalse);
    expect(busy(TransferPath.uploadTarget, '/src/b', id: 'other'), isFalse);
    upload.status.value = TransferStatus.failed;
    expect(busy(local, '/src/a'), isFalse);
    upload.retrying.value = true;
    expect(busy(remote, '/dest/a'), isTrue);
    controller.tasks.remove(upload);
    expect(busy(local, '/src/a'), isFalse);
    expect(busy(remote, '/dest/a'), isFalse);
  });

  test('本地接收路径跨会话共享，目标索引区分方向并支持目录、路径等价和任务列表替换', () {
    final controller = TransferController();
    addTearDown(controller.onClose);
    TransferTask task(String path, {bool directory = false}) => TransferTask(
      id: path,
      sessionId: 's',
      kind: TransferKind.download,
      fileName: 'a',
      localPath: path,
      remotePath: '/src',
      isDirectory: directory,
    );
    bool busy(
      String path, {
      bool directory = false,
      bool replaceFile = false,
      String id = 's',
      TransferKind kind = TransferKind.download,
    }) => controller.pathBusy(
      kind == TransferKind.upload
          ? TransferPath.uploadTarget
          : TransferPath.downloadTarget,
      kind == TransferKind.upload ? '/src' : path,
      sessionId: id,
      isDirectory: directory,
      replaceFile: replaceFile,
    );
    expect(busy('/a/b'), isFalse);
    final first = task('/a/b');
    final windows = task(r'C:\Temp\File');
    controller.tasks.addAll([first, windows, task('/d', directory: true)]);
    expect(busy('/a/./b'), isTrue);
    expect(busy('/a/b', id: 'other'), isTrue);
    expect(busy('/a/b', replaceFile: true), isFalse);
    expect(busy('/a', directory: true, replaceFile: true), isTrue);
    expect(busy('/d/x/y', replaceFile: true), isTrue);
    expect(busy('/a/b', kind: TransferKind.upload), isFalse);
    expect(busy('/ab'), isFalse);
    expect(busy('/a', directory: true), isTrue);
    expect(busy('/d/x/y'), isTrue);
    expect(busy('/dd/x/y'), isFalse);
    expect(busy('c:/temp/FILE'), isTrue);
    first.status.value = TransferStatus.failed;
    expect(busy('/a/b'), isFalse);
    first.retrying.value = true;
    expect(busy('/a/b'), isTrue);
    controller.tasks[0] = task('/a/c');
    expect(busy('/a/b'), isFalse);
    expect(busy('/a/c'), isTrue);
    windows.status.value = TransferStatus.done;
    controller.clearFinished();
    expect(busy('c:/temp/FILE'), isFalse);
  });

  test('目录占用核对真实层级，保留跨平台路径、重试和列表清空语义', () {
    final controller = TransferController();
    addTearDown(controller.onClose);
    TransferTask task(String path, {bool directory = false}) => TransferTask(
      id: path,
      sessionId: 's',
      kind: TransferKind.download,
      fileName: 'value',
      localPath: path,
      remotePath: '/source',
      isDirectory: directory,
    );
    bool busy(String path, {bool directory = true, String? except}) =>
        controller.pathBusy(
          TransferPath.downloadTarget,
          path,
          sessionId: 's',
          isDirectory: directory,
          exceptId: except,
        );
    final failed = task(r'\\Server\Share\Dir', directory: true)
      ..status.value = TransferStatus.failed;
    final deep = '/deep/${List.filled(50, 'folder').join('/')}';
    controller.tasks.addAll([
      task('/x/a/b/c'),
      task(r'C:\Root\Nested\file.txt'),
      task('./rel/nested', directory: true),
      task('/path/../dest/item'),
      task('$deep/item'),
      failed,
    ]);
    for (var i = 0; i < 3; i++) {
      expect(busy('/x/ab'), isFalse);
      expect(busy('/x/abc', directory: false), isFalse);
      expect(busy('/x/a/b'), isTrue);
      expect(busy('/x/a', except: '/x/a/b/c'), isFalse);
      expect(busy('c:/ROOT'), isTrue);
      expect(busy(r'C:\root\nest'), isFalse);
      expect(busy('rel'), isTrue);
      expect(busy('rel/nested/child', directory: false), isTrue);
      expect(busy('/dest'), isTrue);
      expect(busy('/deep'), isTrue);
      expect(busy(deep), isTrue);
      expect(busy(r'\\Server\Share'), isFalse);
    }
    failed.retrying.value = true;
    expect(busy(r'\\Server\Share'), isTrue);
    expect(busy(r'\\Server\Share\DIR\file', directory: false), isTrue);
    expect(busy(r'\\Server\Share\DIR\file', except: failed.id), isFalse);
    controller.tasks.clear();
    expect(busy('rel'), isFalse);
    expect(busy(r'\\Server\Share'), isFalse);
    expect(busy('/dest'), isFalse);
  });

  test('父目录分量按原始路径比较，跨根目录不会因计算哈希而报错', () {
    final controller = TransferController();
    addTearDown(controller.onClose);
    controller.tasks.add(
      TransferTask(
        id: 'root',
        sessionId: 's',
        kind: TransferKind.upload,
        fileName: 'dir',
        localPath: '/local',
        remotePath: '/a/.',
        isDirectory: true,
      ),
    );
    bool busy(String path) =>
        controller.pathBusy(TransferPath.remote, path, sessionId: 's');
    expect(busy('/a/child'), isTrue);
    expect(busy('/a/b/../child'), isTrue);
    expect(busy('/a/..'), p.posix.equals('/a/.', '/a/..'));
    expect(busy('/../../other'), isFalse);
  });

  test('不同来源连续上传到同一文件，只保留最新状态，旧流和权限清理前不写入', () async {
    final controller = TransferController();
    final engine = _RetrySession();
    addTearDown(controller.onClose);
    addTearDown(engine.dispose);
    final closed = Completer<void>();
    final released = <String>[];
    TransferTask upload(String folder) => controller.startUpload(
      sessionId: 's',
      engineSession: engine,
      localPath: '/$folder/a',
      remotePath: '/target/a',
      releaseSource: () async => released.add(folder),
    );
    final first = upload('first');
    final original = engine.attempts.single;
    original.onCancel = () => closed.future;
    original.add(const SftpTransferProgress(transferred: 20, total: 100));
    await Future<void>.delayed(Duration.zero);
    expect(first.transferred.value, 20);
    final middle = upload('middle');
    final last = upload('last');
    expect(controller.tasks, [last]);
    expect(controller.summaryOf('s').count, 1);
    expect(controller.summaryOf('s').queued, 1);
    expect(first.status.value, TransferStatus.cancelled);
    expect(middle.status.value, TransferStatus.cancelled);
    expect(original.hasListener, isFalse);
    original.add(const SftpTransferProgress(transferred: 99, total: 100));
    await Future<void>.delayed(Duration.zero);
    expect(last.transferred.value, 0);
    expect(engine.attempts, hasLength(1));
    expect(released, isEmpty);
    closed.complete();
    await original.close();
    await Future<void>.delayed(Duration.zero);
    expect(released, ['first', 'middle']);
    expect(engine.targets, [
      ('/first/a', '/target/a'),
      ('/last/a', '/target/a'),
    ]);
    expect(engine.resumes, [false, false]);
    expect(controller.summaryOf('s').running, [last]);
    engine.attempts.last.add(
      const SftpTransferProgress(transferred: 8, total: 8),
    );
    await engine.attempts.last.close();
    expect(last.status.value, TransferStatus.done);
    expect(last.transferred.value, 8);
    expect(released, ['first', 'middle', 'last']);
    final next = upload('new');
    expect(controller.tasks, [next]);
    expect(next.transferred.value, 0);
    expect(next.total.value, 0);
    expect(next.status.value, TransferStatus.running);
    await controller.cancelSession('s');
  });

  test('进度列表刚显示时又提交了相同文件，只打开最新请求', () async {
    final controller = TransferController();
    final engine = _RetrySession();
    addTearDown(controller.onClose);
    addTearDown(engine.dispose);
    TransferTask send(String local) => controller.startUpload(
      sessionId: 's',
      engineSession: engine,
      localPath: local,
      remotePath: '/a',
    );
    final changes = controller.tasks.listen((rows) {
      if (rows.first.localPath == '/old') send('/new');
    });
    addTearDown(changes.cancel);
    final old = send('/old');
    expect(old.status.value, TransferStatus.cancelled);
    expect(controller.tasks.single.localPath, '/new');
    expect(engine.targets, [('/new', '/a')]);
    await controller.cancelSession('s');
  });

  test('跨标签下载到相同本地文件保留最后一次，取消并清空进度也要等待原写入结束', () async {
    final controller = TransferController();
    final engine = _RetrySession();
    addTearDown(controller.onClose);
    addTearDown(engine.dispose);
    final gate = Completer<void>();
    TransferTask download(String session) => controller.startDownload(
      sessionId: session,
      engineSession: engine,
      remotePath: '/$session/image',
      localPath: '/tmp/image',
    );
    final old = download('a');
    engine.attempts.single.onCancel = () => gate.future;
    final middle = download('b');
    expect(old.status.value, TransferStatus.cancelled);
    expect(controller.tasksOf('a'), isEmpty);
    expect(controller.summaryOf('b').queued, 1);
    final cancelled = controller.cancel(middle.id);
    controller.clearFinished();
    expect(controller.tasks, isEmpty);
    final latest = download('c');
    expect(controller.tasks, [latest]);
    expect(latest.status.value, TransferStatus.queued);
    expect(engine.attempts, hasLength(1));
    gate.complete();
    await cancelled;
    await Future<void>.delayed(Duration.zero);
    expect(engine.targets.map((e) => e.$2), ['/a/image', '/c/image']);
    expect(latest.status.value, TransferStatus.running);
    await controller.cancelSession('c');
  });

  test('排队文件被替换后不再启动，区分远端会话、目标目录及传输方向', () async {
    final controller = TransferController(maxConcurrentFiles: 1);
    final engine = _RetrySession();
    addTearDown(controller.onClose);
    addTearDown(engine.dispose);
    TransferTask send(String session, String folder, String source) =>
        controller.startUpload(
          sessionId: session,
          engineSession: engine,
          localPath: '/$source/a',
          remotePath: '/$folder/a',
        );
    final otherFolder = send('s', 'other', 'original');
    final queued = send('s', 'dst', 'old');
    final otherServer = send('t', 'dst', 'other');
    final download = controller.startDownload(
      sessionId: 's',
      engineSession: engine,
      localPath: '/dst/a',
      remotePath: '/dst/a',
    );
    final latest = send('s', 'dst', 'new');
    expect(controller.tasks, [latest, download, otherServer, otherFolder]);
    expect(queued.status.value, TransferStatus.cancelled);
    expect(controller.summaryOf('s').queued, 2);
    expect(controller.summaryOf('t').running, [otherServer]);
    await controller.cancel(otherFolder.id);
    await controller.cancel(download.id);
    expect(latest.status.value, TransferStatus.running);
    expect(engine.targets.last, ('/new/a', '/dst/a'));
    expect(engine.targets.map((e) => e.$1), isNot(contains('/old/a')));
    await controller.cancelSession('s');
    await controller.cancelSession('t');
  });

  for (final (path, alias) in [
    ('/tmp/d/a', '/tmp/d/../d/a'),
    (r'C:\Temp\file.txt', 'c:/temp/FILE.txt'),
    (r'\\Server\Share\file.txt', r'\\Server\Share\FILE.TXT'),
  ]) {
    test('批量重连时等价目标只恢复最新一项 $path', () async {
      final controller = TransferController();
      final old = _RetrySession();
      final next = _RetrySession();
      addTearDown(controller.onClose);
      addTearDown(old.dispose);
      addTearDown(next.dispose);
      TransferTask download(String target) => controller.startDownload(
        sessionId: 's',
        engineSession: old,
        localPath: target,
        remotePath: '/src',
      );
      final first = download(path);
      final independent = download('$path.other');
      final duplicate = download(alias);
      await controller.interruptSession('s');
      controller.bindSession('s', next);
      await Future<void>.delayed(Duration.zero);
      expect(next.targets.map((t) => t.$1), ['$path.other', alias]);
      expect(first.status.value, TransferStatus.cancelled);
      expect(independent.status.value, TransferStatus.running);
      expect(duplicate.status.value, TransferStatus.running);
      expect(duplicate.retrying.value, isFalse);
      expect(controller.tasks, [duplicate, independent]);
      expect(controller.canRetry(first), isFalse);
      await controller.retry(first.id);
      expect(next.targets, hasLength(2));
      await controller.cancelSession('s');
    });
  }

  test('多项重试等待授权时新增写入，恢复前重新检查目标并释放授权', () async {
    final controller = TransferController();
    final session = _RetrySession();
    final gate = Completer<void>();
    var released = 0;
    addTearDown(controller.onClose);
    addTearDown(session.dispose);
    TransferTask upload(String path) => controller.startUpload(
      sessionId: 's',
      engineSession: session,
      localPath: '/local',
      remotePath: path,
      acquireSource: () async {
        await gate.future;
        return () async {
          released++;
        };
      },
    );
    final a = upload('/remote/a');
    final b = upload('/remote/b');
    final c = upload('/remote/c');
    for (final stream in session.attempts) {
      stream.addError(const SshEngineException('failed'));
    }
    await Future<void>.delayed(Duration.zero);
    final retries = Future.wait([
      for (final t in [a, b, c]) controller.retry(t.id),
    ]);
    await Future<void>.delayed(Duration.zero);
    final newTask = upload('/remote/./b');
    gate.complete();
    await retries;
    expect(b.status.value, TransferStatus.cancelled);
    expect(controller.tasks, isNot(contains(b)));
    expect(controller.canRetry(b), isFalse);
    expect(b.retrying.value, isFalse);
    expect(newTask.status.value, TransferStatus.running);
    expect(released, 1);
    expect(session.targets.where((t) => t.$2 == '/remote/b'), hasLength(1));
    await controller.cancelSession('s');
    expect(released, 3);
  });

  test('同一目标仅最新任务可重试，被顶替的失败记录不能复活', () async {
    final controller = TransferController();
    final session = _RetrySession();
    addTearDown(controller.onClose);
    addTearDown(session.dispose);
    TransferTask start() => controller.startUpload(
      sessionId: 's1',
      engineSession: session,
      localPath: '/local/a',
      remotePath: '/remote/a',
    );
    final failed = start();
    session.attempts.first.addError(const SshEngineException('failed'));
    await Future<void>.delayed(Duration.zero);
    final running = start();
    expect(controller.tasks, [running]);
    expect(controller.summaryOf('s1').failed, isEmpty);
    expect(controller.canRetry(failed), isFalse);
    await controller.retry(failed.id);
    expect(session.attempts, hasLength(2));
    session.attempts.last.addError(const SshEngineException('failed again'));
    await Future<void>.delayed(Duration.zero);
    expect(running.error.value, 'failed again');
    await controller.retry(failed.id);
    expect(session.attempts, hasLength(2));
    await controller.retry(running.id);
    expect(session.attempts, hasLength(3));
    session.attempts.last.addError(const SshEngineException('retry failed'));
    await Future<void>.delayed(Duration.zero);
    await controller.retry(running.id);
    expect(session.attempts, hasLength(4));
    expect(running.status.value, TransferStatus.running);
  });

  for (final ending in ['done', 'failed', 'cancel', 'close']) {
    test('上传源权限在 $ending 后释放一次，取消等待引擎清理完成', () async {
      final controller = TransferController();
      final session = _FakeTransferSession();
      final cancelled = Completer<void>();
      final cancelStarted = Completer<void>();
      var releases = 0;
      if (ending == 'cancel' || ending == 'close') {
        session.progress.onCancel = () {
          cancelStarted.complete();
          return cancelled.future;
        };
      }
      final task = controller.startUpload(
        sessionId: 's1',
        engineSession: session,
        localPath: '/local/a',
        remotePath: '/remote/a',
        releaseSource: () async {
          releases++;
        },
      );
      expect(releases, 0);
      if (ending == 'done') {
        await session.progress.close();
      } else if (ending == 'failed') {
        session.progress.addError(const SshEngineException('upload failed'));
        await Future<void>.delayed(Duration.zero);
      } else {
        Future<void>? cancellation;
        if (ending == 'cancel') {
          cancellation = controller.cancel(task.id);
        } else {
          controller.onClose();
        }
        await cancelStarted.future;
        expect(releases, 0);
        cancelled.complete();
        await cancellation;
      }
      await Future<void>.delayed(Duration.zero);
      expect(releases, 1);
      controller.onClose();
      await Future<void>.delayed(Duration.zero);
      expect(releases, 1);
      session.dispose();
    });
  }

  testWidgets('速率平滑短暂上报空档，持续停滞归零，恢复和完成时正确更新', (tester) async {
    final started = tester.binding.clock.now();
    final controller = TransferController(
      elapsed: () => tester.binding.clock.now().difference(started),
    );
    final session = _FakeTransferSession();
    addTearDown(controller.onClose);
    addTearDown(session.dispose);
    final task = controller.startUpload(
      sessionId: 's1',
      engineSession: session,
      localPath: '/local/a',
      remotePath: '/remote/a',
    );
    session.progress.add(
      const SftpTransferProgress(transferred: 512, total: 8192),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    expect(task.bytesPerSecond.value, 1024);
    await tester.pump(const Duration(milliseconds: 500));
    expect(task.bytesPerSecond.value, 512);
    session.progress.add(
      const SftpTransferProgress(transferred: 1280, total: 8192),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    expect(task.bytesPerSecond.value, closeTo(1280 / 1.5, 0.01));
    for (var tick = 0; tick < 6; tick++) {
      await tester.pump(const Duration(milliseconds: 500));
    }
    expect(task.status.value, TransferStatus.running);
    expect(task.bytesPerSecond.value, 0);
    session.progress.add(
      const SftpTransferProgress(transferred: 2048, total: 8192),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    expect(task.bytesPerSecond.value, 256);
    await session.progress.close();
    await tester.pump();
    expect(task.status.value, TransferStatus.done);
    expect(task.bytesPerSecond.value, 0);
    expect(controller.totalBytesPerSecond('s1'), 0);
  });

  testWidgets('下载按秒分块上报时总速率持续显示且使用最近三秒数据', (tester) async {
    final started = tester.binding.clock.now();
    final controller = TransferController(
      elapsed: () => tester.binding.clock.now().difference(started),
    );
    final session = _FakeTransferSession();
    addTearDown(controller.onClose);
    addTearDown(session.dispose);
    final task = controller.startDownload(
      sessionId: 's1',
      engineSession: session,
      localPath: '/local/a',
      remotePath: '/remote/a',
    );
    for (var chunk = 1; chunk <= 6; chunk++) {
      session.progress.add(
        SftpTransferProgress(transferred: chunk * 1024, total: 16384),
      );
      await tester.pump();
      for (var tick = 0; tick < 2; tick++) {
        await tester.pump(const Duration(milliseconds: 500));
        expect(controller.totalBytesPerSecond('s1'), greaterThan(0));
      }
    }
    expect(task.bytesPerSecond.value, 1024);
    await session.progress.close();
    await tester.pump();
    expect(controller.totalBytesPerSecond('s1'), 0);
  });

  test('总速率仅汇总当前会话，取消与失败立即移除速率', () async {
    var elapsed = Duration.zero;
    final controller = TransferController(elapsed: () => elapsed);
    final sessions = List.generate(3, (_) => _FakeTransferSession());
    addTearDown(() {
      controller.onClose();
      for (final session in sessions) {
        session.dispose();
      }
    });
    final tasks = [
      for (var index = 0; index < sessions.length; index++)
        controller.startDownload(
          sessionId: index == 2 ? 's2' : 's1',
          engineSession: sessions[index],
          localPath: '/local/$index',
          remotePath: '/remote/$index',
        ),
    ];
    for (var index = 0; index < sessions.length; index++) {
      sessions[index].progress.add(
        SftpTransferProgress(transferred: 1024 * (1 << index), total: 16384),
      );
    }
    elapsed = const Duration(milliseconds: 500);
    await Future<void>.delayed(const Duration(milliseconds: 550));
    expect(controller.totalBytesPerSecond('s1'), 6144);
    expect(controller.totalBytesPerSecond('s2'), 8192);
    await controller.cancel(tasks[0].id);
    expect(tasks[0].bytesPerSecond.value, 0);
    expect(controller.totalBytesPerSecond('s1'), 4096);
    sessions[1].progress.addError(const SshEngineException('transfer failed'));
    await Future<void>.delayed(Duration.zero);
    expect(tasks[1].bytesPerSecond.value, 0);
    expect(controller.totalBytesPerSecond('s1'), 0);
    expect(controller.totalBytesPerSecond('s2'), 8192);
  });

  group('TransferController', () {
    late TransferController controller;
    late _FakeTransferSession session;

    setUp(() {
      controller = TransferController();
      session = _FakeTransferSession();
    });

    tearDown(() {
      controller.onClose();
      session.dispose();
    });

    Future<void> pump() => Future<void>.delayed(Duration.zero);

    test('下载任务跟踪进度并在流结束后标记完成', () async {
      final task = controller.startDownload(
        sessionId: 's1',
        engineSession: session,
        remotePath: '/var/log/app.log',
        localPath: '/tmp/app.log',
      );

      expect(task.fileName, 'app.log');
      expect(task.status.value, TransferStatus.running);

      session.progress.add(
        const SftpTransferProgress(transferred: 512, total: 1024),
      );
      await pump();
      expect(task.transferred.value, 512);
      expect(task.fraction, 0.5);

      await session.progress.close();
      await pump();
      expect(task.status.value, TransferStatus.done);
    });

    test('高频进度合并写入，结束时落最后进度', () async {
      final task = controller.startDownload(
        sessionId: 's1',
        engineSession: session,
        remotePath: '/big.bin',
        localPath: '/tmp/big.bin',
      );
      final writes = <int>[];
      final sub = task.transferred.listen(writes.add);
      addTearDown(sub.cancel);

      for (var i = 1; i <= 50; i++) {
        session.progress.add(
          SftpTransferProgress(transferred: i * 10, total: 500),
        );
      }
      await pump();
      // 首个事件立即生效，其余合并等待下一个间隔。
      expect(task.transferred.value, 10);

      await Future<void>.delayed(
        TransferController.progressInterval + const Duration(milliseconds: 50),
      );
      expect(task.transferred.value, 500);
      expect(writes, [10, 500]);

      session.progress.add(
        const SftpTransferProgress(transferred: 500, total: 500),
      );
      await session.progress.close();
      await pump();
      expect(task.status.value, TransferStatus.done);
      expect(task.fraction, 1.0);
    });

    test('流结束时立即写入尚未合并的进度', () async {
      final task = controller.startDownload(
        sessionId: 's1',
        engineSession: session,
        remotePath: '/b.bin',
        localPath: '/tmp/b.bin',
      );
      session.progress
        ..add(const SftpTransferProgress(transferred: 1, total: 4))
        ..add(const SftpTransferProgress(transferred: 4, total: 4));
      await session.progress.close();
      await pump();
      expect(task.transferred.value, 4);
      expect(task.status.value, TransferStatus.done);
    });

    test('传输失败记录错误信息', () async {
      final task = controller.startUpload(
        sessionId: 's1',
        engineSession: session,
        localPath: '/tmp/big.bin',
        remotePath: '/data/big.bin',
      );

      session.progress.addError(const SshEngineException('磁盘空间不足'));
      await pump();

      expect(task.status.value, TransferStatus.failed);
      expect(task.error.value, '磁盘空间不足');
    });

    test('取消任务后不再接收事件', () async {
      final task = controller.startDownload(
        sessionId: 's1',
        engineSession: session,
        remotePath: '/a.bin',
        localPath: '/tmp/a.bin',
      );

      await controller.cancel(task.id);
      expect(task.status.value, TransferStatus.cancelled);

      // 取消后引擎流的迟到事件不影响任务状态。
      session.progress.add(
        const SftpTransferProgress(transferred: 999, total: 1000),
      );
      await pump();
      expect(task.transferred.value, 0);
      expect(task.status.value, TransferStatus.cancelled);
    });

    test('批量清理只发布一次完整列表，其他会话的顺序保持不变', () async {
      TransferTask finished(String id, String session) => TransferTask(
        id: id,
        sessionId: session,
        kind: TransferKind.download,
        fileName: id,
        remotePath: '/$id',
        localPath: '/tmp/$id',
      )..status.value = TransferStatus.done;
      controller.tasks.addAll([
        finished('a', 's1'),
        finished('b', 's2'),
        finished('c', 's1'),
        finished('d', 's2'),
      ]);
      final updates = <List<String>>[];
      final sub = controller.tasks.listen((rows) {
        updates.add(rows.map((row) => row.id).toList());
      });
      addTearDown(sub.cancel);
      controller.clearFinished(sessionId: 's1');
      controller.clearFinished(sessionId: 's1');
      await pump();
      expect(updates, [
        ['b', 'd'],
      ]);
    });

    test('clearFinished 保留进行中和可重试的失败任务', () async {
      final running = controller.startDownload(
        sessionId: 's1',
        engineSession: session,
        remotePath: '/a',
        localPath: '/tmp/a',
      );
      final done = controller.startDownload(
        sessionId: 's1',
        engineSession: _FakeTransferSession(),
        remotePath: '/b',
        localPath: '/tmp/b',
      );
      done.status.value = TransferStatus.done;
      final broken = _FakeTransferSession();
      addTearDown(broken.dispose);
      final failed = controller.startDownload(
        sessionId: 's1',
        engineSession: broken,
        remotePath: '/c',
        localPath: '/tmp/c',
      );
      broken.progress.addError(const SshEngineException('传输失败'));
      await pump();
      expect(failed.status.value, TransferStatus.failed);
      expect(controller.canRetry(failed), isTrue);

      controller.clearFinished();

      expect(
        controller.tasks.map((t) => t.id),
        unorderedEquals([running.id, failed.id]),
      );
      expect(controller.canRetry(failed), isTrue);
    });

    test('cancelSession 只取消指定标签，其他标签继续传输', () async {
      final otherSession = _FakeTransferSession();
      final first = controller.startDownload(
        sessionId: 's1',
        engineSession: session,
        remotePath: '/a',
        localPath: '/tmp/a',
      );
      final other = controller.startDownload(
        sessionId: 's2',
        engineSession: otherSession,
        remotePath: '/b',
        localPath: '/tmp/b',
      );
      await controller.cancelSession('s1');
      expect(first.status.value, TransferStatus.cancelled);
      expect(other.status.value, TransferStatus.running);
      await controller.cancelSession('s2');
      otherSession.dispose();
    });

    test('tasksOf 按会话过滤', () async {
      controller.startDownload(
        sessionId: 's1',
        engineSession: session,
        remotePath: '/a',
        localPath: '/tmp/a',
      );
      controller.startDownload(
        sessionId: 's2',
        engineSession: _FakeTransferSession(),
        remotePath: '/b',
        localPath: '/tmp/b',
      );

      expect(controller.tasksOf('s1').length, 1);
      expect(controller.tasksOf('s2').single.fileName, 'b');
    });

    test('高频 transferred 进度按节流窗口更新，已完成任务按上限裁剪', () async {
      final task = controller.startDownload(
        sessionId: 's1',
        engineSession: session,
        remotePath: '/dir/a',
        localPath: '/tmp/a',
      );
      session.progress.add(
        const SftpTransferProgress(
          transferred: 10,
          total: 100,
          currentPath: '/dir/first',
        ),
      );
      await pump();
      expect(task.transferred.value, 10);
      expect(task.currentPath.value, '/dir/first');

      session.progress.add(
        const SftpTransferProgress(
          transferred: 20,
          total: 100,
          currentPath: '/dir/second',
        ),
      );
      await pump();
      // transferred is throttled until the progress interval ticks, while currentPath stays live.
      expect(task.transferred.value, 10);
      expect(task.currentPath.value, '/dir/second');
      session.progress.add(
        const SftpTransferProgress(transferred: 100, total: 100),
      );
      await session.progress.close();
      await pump();
      expect(task.transferred.value, 100);
      expect(task.status.value, TransferStatus.done);

      final extraSessions = <_FakeTransferSession>[];
      for (
        var i = 0;
        i < TransferController.maxRetainedFinishedPerSession + 5;
        i++
      ) {
        final s = _FakeTransferSession();
        extraSessions.add(s);
        controller.startDownload(
          sessionId: 's1',
          engineSession: s,
          remotePath: '/dir/f$i',
          localPath: '/tmp/f$i',
        );
        s.progress.add(const SftpTransferProgress(transferred: 1, total: 1));
        unawaited(s.progress.close());
      }
      await pump();
      expect(
        controller.tasksOf('s1').length,
        TransferController.maxRetainedFinishedPerSession,
      );
    });
  });
}
