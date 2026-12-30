import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:pagashell/application/transfer/directory_transfer.dart';
import 'package:pagashell/application/transfer/transfer_controller.dart';
import 'package:pagashell/domain/ssh/ssh_engine.dart';

import '../support/fake_remote_copy_session.dart';

Future<void> _until(bool Function() test) async {
  for (var i = 0; i < 80 && !test(); i++) {
    await Future<void>.delayed(Duration.zero);
  }
  expect(test(), isTrue);
}

void main() {
  late TransferController queue;
  late FakeRemoteCopySession right;
  late FakeRemoteCopySession left;

  setUp(() {
    queue = TransferController(maxConcurrentFiles: 1)
      ..registerService('tab', 'right')
      ..registerService('other', 'left');
    right = FakeRemoteCopySession();
    left = FakeRemoteCopySession();
  });
  tearDown(() async {
    await queue.cancelSession('tab');
    await queue.cancelSession('other');
    queue.onClose();
  });

  TransferTask start({
    bool fromPeer = true,
    bool directory = false,
    bool relayOnly = false,
    String peerId = 'left',
    FakeRemoteCopySession? peer,
    FakeRemoteCopySession? destination,
    String? rightId,
    String leftPath = '/home/test/readme.txt',
    String rightPath = '/home/test/logs/readme.txt',
    SftpPasswordGrant? passwordGrant,
    CopyRecovery? recover,
    DirectoryConflictResolver? onConflict,
  }) => queue.startRemoteCopy(
    sessionId: 'tab',
    engineSession: destination ?? right,
    rightService: rightId == null ? null : (id: rightId, name: rightId),
    peerSession: peer ?? left,
    passwordGrant: passwordGrant,
    recover: recover,
    copy: RemoteCopy(
      peerId: peerId,
      peerName: peerId,
      ownerName: rightId ?? 'right',
      peerPath: leftPath,
      fromPeer: fromPeer,
      relayOnly: relayOnly,
    ),
    remotePath: rightPath,
    isDirectory: directory,
    onConflict: onConflict,
  );

  test('服务间排队保留两端，切换服务后同名目标互不覆盖，结束时沿用真实路由', () async {
    final firstStream = StreamController<SftpTransferProgress>();
    right.openCopy = () => firstStream.stream;
    final first = start(fromPeer: false, rightPath: '/home/test/readme.txt');
    final third = FakeRemoteCopySession();
    final second = start(
      fromPeer: false,
      rightPath: '/home/test/readme.txt',
      peerId: 'third',
      peer: third,
    );
    expect(queue.tasks, [second, first]);
    expect(second.status.value, TransferStatus.queued);
    expect(right.copies.single.$1, same(left));
    bool conflicts(String source, String? from, String target, String? to) =>
        queue.transferBusy(
          sourcePath: source,
          sourceScope: from,
          destinationPath: target,
          destinationScope: to,
          isDirectory: false,
          replaceFile: true,
        );
    // 同一源可以并行读取，同一目标可以按原规则替换。不能反向覆盖正在读的源。
    expect(conflicts(first.sourcePath, 'tab', '/local/new', null), isFalse);
    expect(
      conflicts('/local/new', null, first.destinationPath, 'other'),
      isFalse,
    );
    expect(conflicts('/local/new', null, first.sourcePath, 'tab'), isTrue);
    expect(
      conflicts(first.destinationPath, 'other', '/local/new', null),
      isTrue,
    );
    expect(
      queue.pathBusy(
        TransferPath.remote,
        '/home/test/readme.txt',
        sessionId: 'other',
      ),
      isTrue,
    );
    expect(
      queue.pathBusy(
        TransferPath.remote,
        '/home/test',
        sessionId: 'tab',
        isDirectory: true,
      ),
      isTrue,
    );
    expect(
      queue.pathBusy(
        TransferPath.local,
        '/home/test/readme.txt',
        sessionId: 'tab',
      ),
      isFalse,
    );
    expect(
      queue.pathBusy(
        TransferPath.uploadTarget,
        '/home/test/readme.txt',
        sessionId: 'other',
      ),
      isTrue,
    );
    expect(
      queue.pathBusy(
        TransferPath.uploadTarget,
        '/home/test/readme.txt',
        sessionId: 'tab',
      ),
      isFalse,
    );
    right.openCopy = null;
    right.route = SftpCopyRoute.directPull;
    firstStream.add(
      const SftpTransferProgress(
        transferred: 10,
        total: 42,
        route: SftpCopyRoute.directPush,
      ),
    );
    firstStream.add(
      const SftpTransferProgress(
        transferred: 42,
        total: 42,
        route: SftpCopyRoute.relayInterrupted,
      ),
    );
    await firstStream.close();
    await _until(() => second.status.value == TransferStatus.done);
    expect(first.route.value, SftpCopyRoute.relayInterrupted);
    expect(second.route.value, SftpCopyRoute.directPull);
    expect(right.copies.last.$1, same(third));
    expect(right.uploads, isEmpty);
    expect(right.downloads, isEmpty);
  });

  test('左栏连接中断只重试对应服务，未启动的文件不续传', () async {
    final stalled = StreamController<SftpTransferProgress>();
    left.openCopy = () => stalled.stream;
    final grant = SftpPasswordGrant(owner: right, recipient: left);
    final first = start(passwordGrant: grant);
    final second = start(rightPath: '/home/test/retry2', passwordGrant: grant);
    final unaffected = start(
      peer: FakeRemoteCopySession(),
      peerId: 'third',
      rightPath: '/home/test/third',
    );
    await _until(() => left.copies.isNotEmpty);
    await queue.interruptPeer('tab', 'left');
    expect(stalled.hasListener, isFalse);
    expect(first.connectionInterrupted, isTrue);
    expect(second.connectionInterrupted, isTrue);
    await _until(() => unaffected.status.value == TransferStatus.done);
    final replacement = FakeRemoteCopySession();
    expect(left.grants.single, same(grant));
    expect(grant.permits(right, replacement), isFalse);
    queue.bindPeer('tab', 'left', replacement);
    await _until(() => second.status.value == TransferStatus.done);
    expect(first.status.value, TransferStatus.done);
    expect(replacement.grants, [null, null]);
    expect(replacement.copies, [
      (right, '/home/test/readme.txt', '/home/test/logs/readme.txt', true),
      (right, '/home/test/readme.txt', '/home/test/retry2', false),
    ]);
    await stalled.close();
  });

  test('同一标签可切换右栏，原右端断线重试不会改写另一台同路径的目标', () async {
    final stalled = StreamController<SftpTransferProgress>();
    left.openCopy = () => stalled.stream;
    final original = start(rightId: 'right');
    final other = FakeRemoteCopySession();
    final next = start(rightId: 'backup', destination: other);
    expect(queue.tasks, [next, original]);
    expect(original.destinationScope, TransferController.serviceScope('right'));
    expect(next.destinationScope, TransferController.serviceScope('backup'));
    expect(next.status.value, TransferStatus.queued);
    await _until(() => left.copies.isNotEmpty);
    left.openCopy = null;
    await queue.interruptPeer('tab', 'right');
    expect(original.connectionInterrupted, isTrue);
    await _until(() => next.status.value == TransferStatus.done);
    expect(left.copies.last.$1, same(other));
    final replacement = FakeRemoteCopySession();
    queue.bindPeer('tab', 'right', replacement);
    await _until(() => original.status.value == TransferStatus.done);
    expect(left.copies.last, (
      replacement,
      original.sourcePath,
      original.destinationPath,
      true,
    ));
    expect(left.copies.map((copy) => copy.$1), [right, other, replacement]);
    await stalled.close();
  });

  test('切换过左右位置的服务重连，所有关联任务按原方向恢复且等待两端就绪', () async {
    final stalled = StreamController<SftpTransferProgress>();
    left.openCopy = () => stalled.stream;
    final forward = start(rightId: 'right');
    final reverse = start(
      peer: right,
      peerId: 'right',
      destination: left,
      rightId: 'left',
    );
    await _until(() => left.copies.isNotEmpty);
    await queue.interruptPeer('tab', 'right');
    await queue.interruptPeer('tab', 'left');
    final newRight = FakeRemoteCopySession();
    final newLeft = FakeRemoteCopySession();
    queue.bindPeer('tab', 'right', newRight);
    await Future<void>.delayed(Duration.zero);
    expect(newRight.copies, isEmpty);
    expect(left.copies, hasLength(1));
    queue.bindPeer('tab', 'left', newLeft);
    await _until(
      () =>
          forward.status.value == TransferStatus.done &&
          reverse.status.value == TransferStatus.done,
    );
    expect(newLeft.copies.single.$1, same(newRight));
    expect(newRight.copies.single.$1, same(newLeft));
    expect(newLeft.copies.single.$4, isTrue);
    expect(newRight.copies.single.$4, isFalse);
    await stalled.close();
  });

  test('服务间传输失败后立即重试，原账号的密码授权不会沿用', () async {
    final grant = SftpPasswordGrant(owner: left, recipient: right);
    left.openCopy = () => Stream.error(const SshEngineException('传输失败'));
    final task = start(passwordGrant: grant);
    await _until(() => task.status.value == TransferStatus.failed);
    left.openCopy = null;
    await queue.retry(task.id).timeout(const Duration(seconds: 2));
    await _until(() => task.status.value == TransferStatus.done);
    expect(left.grants, [grant, null]);
  });

  void recoveryTest(String name, WidgetTesterCallback callback) {
    testWidgets(name, (tester) async {
      try {
        await callback(tester);
      } finally {
        // 在测试的虚拟时钟内释放传输流和计时器。
        await queue.cancelSession('tab');
        queue.clearFinished();
      }
    });
  }

  recoveryTest('中转两端先后恢复，只在都就绪后续传一次，不重放密码授权', (tester) async {
    final nextLeft = FakeRemoteCopySession();
    final nextRight = FakeRemoteCopySession();
    final ready = Completer<void>();
    final checks =
        <(SftpCopyInterruption, SshEngineSession, SshEngineSession)>[];
    left.openCopy = () async* {
      yield const SftpTransferProgress(
        transferred: 17,
        total: 186,
        route: SftpCopyRoute.relayUnreachable,
      );
      throw const SshEngineException('两端 SSH 连接均已断开，请重试');
    };
    final grant = SftpPasswordGrant(owner: right, recipient: left);
    final task = start(
      passwordGrant: grant,
      recover: (job, cause, peer, owner) async {
        checks.add((cause, peer, owner));
        await Future.wait([
          queue.interruptPeer('tab', 'left'),
          queue.interruptSession('tab'),
        ]);
        queue.bindPeer('tab', 'left', nextLeft);
        await ready.future;
        queue.bindSession('tab', nextRight);
      },
    );
    await tester.pump();
    expect(task.recovery.value?.attempt, 1);
    expect(task.transferred.value, 17);
    expect(task.status.value, TransferStatus.running);
    await tester.pump(const Duration(seconds: 2));
    expect(checks, [(SftpCopyInterruption.both, left, right)]);
    expect(nextLeft.copies, isEmpty);
    expect(task.status.value, TransferStatus.running, reason: task.error.value);
    ready.complete();
    await tester.pump();
    expect(task.recovery.value, isNull);
    expect(task.status.value, TransferStatus.done);
    expect(queue.tasks.single, same(task));
    expect(left.grants, [grant]);
    expect(nextLeft.grants, [null]);
    expect(left.checkpoints.single, isNotNull);
    expect(nextLeft.checkpoints.single, same(left.checkpoints.single));
    expect(nextLeft.copies.single, (
      nextRight,
      task.sourcePath,
      task.destinationPath,
      true,
    ));
  });

  recoveryTest('通道超时后沿用手动中转，连接恢复失败有限退避，仍允许手动重试', (tester) async {
    left.openCopy = () async* {
      throw const SshEngineException('SFTP 中转等待响应超时，请重试');
    };
    var attempts = 0;
    final causes = <SftpCopyInterruption>[];
    final task = start(
      relayOnly: true,
      recover: (_, cause, _, _) async {
        causes.add(cause);
        if (++attempts == 1) throw const SshEngineException('连接超时: SSH');
      },
    );
    await tester.pump();
    for (final delay in [1, 3, 8]) {
      expect(task.recovery.value?.attempt, attempts + 1);
      await tester.pump(Duration(seconds: delay));
    }
    expect(task.status.value, TransferStatus.failed);
    expect(task.recovery.value, isNull);
    expect(task.connectionInterrupted, isTrue);
    expect(attempts, 3);
    expect(causes, everyElement(SftpCopyInterruption.timeout));
    expect(left.relayRequests, [true, true, true]);
    expect(left.copies.map((record) => record.$4), [false, true, true]);
    left.openCopy = null;
    await queue.retry(task.id);
    await tester.pump();
    expect(task.status.value, TransferStatus.done);
    expect(left.checkpoints, everyElement(same(left.checkpoints.first)));
  });

  recoveryTest('弱网右端切到左栏仍需等待，其他服务可直接使用空出的标签名额', (tester) async {
    left.openCopy = () async* {
      throw const SshEngineException('目标端 SSH 连接已断开，请重试');
    };
    final first = start(
      rightId: 'right',
      recover: (_, _, _, _) async => fail('取消后不能再重连'),
    );
    await tester.pump();
    expect(first.recovery.value?.cause, SftpCopyInterruption.destination);
    left.openCopy = null;
    final swapped = start(
      peer: right,
      peerId: 'right',
      destination: left,
      rightId: 'left',
      rightPath: '/home/test/logs/reverse.txt',
    );
    final healthy = start(
      destination: FakeRemoteCopySession(),
      rightId: 'backup',
    );
    await tester.pump();
    expect(swapped.status.value, TransferStatus.queued);
    expect(right.copies, isEmpty);
    expect(healthy.status.value, TransferStatus.done);
    await queue.cancel(first.id);
    await tester.pump();
    expect(swapped.status.value, TransferStatus.done);
    expect(right.copies.single.$4, isFalse);
  });

  test('弱网中转同时断线，等恢复完成后单文件排空本批，下一批恢复并发', () async {
    queue.onClose();
    queue = TransferController()..registerService('tab', 'right');
    final recovering = <Completer<void>>[];
    final ready = Completer<void>();
    final transfers = <Completer<SftpTransferProgress>>[];
    const done = SftpTransferProgress(
      transferred: 1024,
      total: 1024,
      route: SftpCopyRoute.relayManual,
    );
    left.openCopy = () {
      if (left.copies.length <= 3) {
        return Stream.error(const SshEngineException('源端 SSH 连接已断开，请重试'));
      }
      final transfer = Completer<SftpTransferProgress>();
      transfers.add(transfer);
      return Stream.fromFuture(transfer.future);
    };
    final tasks = [
      for (var i = 0; i < 5; i++)
        start(
          relayOnly: true,
          rightPath: '/home/test/logs/$i',
          recover: (_, _, _, _) {
            final gate = Completer<void>();
            recovering.add(gate);
            if (recovering.length == 3) ready.complete();
            return gate.future;
          },
        ),
    ];
    await _until(() => tasks.take(3).every((t) => t.recovery.value != null));
    expect(left.copies, hasLength(3));
    await ready.future.timeout(const Duration(seconds: 5));
    expect(recovering, hasLength(3));
    recovering.first.complete();
    recovering.last.complete();
    await Future<void>.delayed(Duration.zero);
    expect(transfers, isEmpty);
    recovering[1].complete();
    for (var i = 0; i < tasks.length; i++) {
      await _until(() => transfers.length > i);
      expect(transfers, hasLength(i + 1));
      transfers[i].complete(done);
    }
    await _until(
      () => tasks.every((task) => task.status.value == TransferStatus.done),
    );
    expect(left.checkpoints.toSet(), hasLength(5));
    for (var i = 5; i < 8; i++) {
      start(rightPath: '/home/test/logs/$i', relayOnly: true);
    }
    await _until(() => transfers.length == 8);
    expect(transfers, hasLength(8));
    for (final transfer in transfers.skip(5)) {
      transfer.complete(done);
    }
    await _until(
      () =>
          queue.tasks.every((task) => task.status.value == TransferStatus.done),
    );
  });

  recoveryTest('中转恢复等待、登录中取消或关闭标签后不再启动写入', (tester) async {
    for (final when in ['delay', 'dial', 'close']) {
      final wait = Completer<void>();
      var dials = 0;
      left.openCopy = () async* {
        throw const SshEngineException('Channel send error');
      };
      final task = start(
        rightPath: '/home/test/logs/$when',
        recover: (_, _, _, _) async {
          dials++;
          await wait.future;
        },
      );
      await tester.pump();
      if (when != 'delay') await tester.pump(const Duration(seconds: 1));
      if (when == 'close') {
        await queue.cancelSession('tab');
      } else {
        await queue.cancel(task.id);
      }
      wait.complete();
      await tester.pump(const Duration(seconds: 16));
      expect(dials, when == 'delay' ? 0 : 1);
      expect(task.status.value, TransferStatus.cancelled);
      expect(task.recovery.value, isNull);
    }
    expect(left.copies, hasLength(3));
  });

  recoveryTest('同名新任务可以替换恢复中的任务，旧登录完成后不会重复写入', (tester) async {
    final active = Completer<void>();
    left.openCopy = () async* {
      throw const SshEngineException('SFTP 传输通道已中断，请重试');
    };
    final first = start(recover: (_, _, _, _) => active.future);
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(first.recovery.value?.attempt, 1);
    left.openCopy = null;
    final second = start(relayOnly: true);
    await tester.pump();
    expect(first.status.value, TransferStatus.cancelled);
    expect(second.status.value, TransferStatus.done);
    active.complete();
    await tester.pump(const Duration(seconds: 12));
    expect(queue.tasks.single, same(second));
    expect(left.copies.map((c) => c.$4), [false, false]);
    expect(left.checkpoints.last, isNot(same(left.checkpoints.first)));
  });

  test('中转目录中断后只续传已开始的子文件，后续文件从头开始', () async {
    left.fs['/home/test/logs']!.add(
      const SftpDirEntry(name: 'z.txt', isDir: false, size: 42),
    );
    left.openCopy = () async* {
      yield const SftpTransferProgress(
        transferred: 10,
        total: 2048,
        route: SftpCopyRoute.relayManual,
      );
      throw const SshEngineException('SFTP 传输通道已中断，请重试');
    };
    final task = start(
      directory: true,
      relayOnly: true,
      leftPath: '/home/test/logs',
      rightPath: '/home/test/copy',
      recover: (_, _, _, _) async {
        left.openCopy = null;
      },
    );
    await _until(
      () => task.recovery.value != null || !task.status.value.active,
    );
    expect(task.recovery.value?.attempt, 1);
    await task.status.stream
        .firstWhere((status) => !status.active)
        .timeout(const Duration(seconds: 6));
    expect(task.status.value, TransferStatus.done, reason: task.error.value);
    expect(left.copies.map((c) => (c.$2, c.$4)), [
      ('/home/test/logs/app.log', false),
      ('/home/test/logs/app.log', true),
      ('/home/test/logs/z.txt', false),
    ]);
    expect(left.relayRequests, [true, true, true]);
    expect(left.checkpoints[0], isNotNull);
    expect(left.checkpoints[1], same(left.checkpoints[0]));
    expect(left.checkpoints[2], isNot(same(left.checkpoints[0])));
    expect(task.total.value, 2048 + 42);
  });

  recoveryTest('权限、校验、认证和直连失败不会触发中转重试循环', (tester) async {
    var attempts = 0;
    for (final reason in ['目标文件内容不一致', '权限不足', '直连', '认证失败']) {
      left.openCopy = () async* {
        if (reason == '直连') {
          yield const SftpTransferProgress(
            transferred: 1,
            total: 100,
            route: SftpCopyRoute.directPush,
          );
        }
        throw SshEngineException(
          reason == '直连' || reason == '认证失败' ? 'Channel send error' : reason,
        );
      };
      final task = start(
        rightPath: '/home/test/logs/$reason',
        recover: (_, _, _, _) async {
          attempts++;
          throw const SshEngineException('认证失败');
        },
      );
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      expect(task.status.value, TransferStatus.failed);
      expect(task.recovery.value, isNull);
    }
    expect(attempts, 1);
    expect(left.copies, hasLength(4));
  });

  test('通道立即报错时等待清理后才恢复同一任务', () async {
    left.openCopy = () =>
        Stream.error(const SshEngineException('Channel send error'));
    final task = start(
      relayOnly: true,
      recover: (_, _, _, _) async => left.openCopy = null,
    );
    await task.status.stream
        .firstWhere((status) => !status.active)
        .timeout(const Duration(seconds: 5));
    expect(task.status.value, TransferStatus.done);
    expect(left.copies.map((c) => c.$4), [false, true]);
  });

  test('右栏重连仅更换右端，取消任务释放两侧目录占用', () async {
    final original = StreamController<SftpTransferProgress>();
    left.openCopy = () => original.stream;
    final task = start();
    await _until(() => left.copies.isNotEmpty);
    await queue.interruptSession('tab');
    final replacement = FakeRemoteCopySession();
    final resumed = StreamController<SftpTransferProgress>();
    left.openCopy = () => resumed.stream;
    queue.bindSession('tab', replacement);
    await _until(() => left.copies.length == 2);
    expect(left.copies.last, (
      replacement,
      task.sourcePath,
      task.destinationPath,
      true,
    ));
    await queue.cancel(task.id);
    expect(task.status.value, TransferStatus.cancelled);
    expect(resumed.hasListener, isFalse);
    for (final tab in ['tab', 'other']) {
      expect(
        queue.pathBusy(
          TransferPath.remote,
          '/home/test',
          sessionId: tab,
          isDirectory: true,
        ),
        isFalse,
      );
    }
    await original.close();
    await resumed.close();
  });

  test('跨服务目录递归创建空目录，跳过同名文件，传输隐藏文件并汇总进度', () async {
    await left.createDir('/home/test/logs/sub');
    await left.createDir('/home/test/logs/empty');
    left.fs['/home/test/logs/sub']!.add(
      const SftpDirEntry(name: '.hidden', isDir: false, size: 8),
    );
    final conflicts = <String>[];
    final grant = SftpPasswordGrant(owner: left, recipient: right);
    final task = start(
      directory: true,
      passwordGrant: grant,
      leftPath: '/home/test/logs',
      rightPath: '/home/test/logs',
      onConflict: (name) async {
        conflicts.add(name);
        return DirectoryConflictAction.skip;
      },
    );
    await _until(() => !task.status.value.active);
    expect(task.status.value, TransferStatus.done);
    expect(conflicts, ['app.log']);
    expect(left.grants.single, same(grant));
    expect(task.transferred.value, 8);
    expect(task.total.value, 8);
    expect(task.route.value, SftpCopyRoute.directPush);
    expect(right.fs['/home/test/logs/empty'], isEmpty);
    expect(left.copies, [
      (
        right,
        '/home/test/logs/sub/.hidden',
        '/home/test/logs/sub/.hidden',
        false,
      ),
    ]);
  });

  test('手动中转批次的目录子项使用相同路径，不传递单批密码授权', () async {
    await left.createDir('/home/test/logs/nested');
    left.fs['/home/test/logs/nested']!.add(
      const SftpDirEntry(name: 'more.txt', isDir: false, size: 3),
    );
    final task = start(
      directory: true,
      relayOnly: true,
      passwordGrant: SftpPasswordGrant(owner: left, recipient: right),
      leftPath: '/home/test/logs',
      rightPath: '/home/test/copied',
    );
    await _until(() => !task.status.value.active);
    expect(task.status.value, TransferStatus.done);
    expect(left.relayRequests, [true, true]);
    expect(left.grants, [null, null]);
    expect(task.route.value, SftpCopyRoute.relayManual);
  });

  test('跨服务目录拒绝符号链接和异常名称，不写入目标', () async {
    for (final name in ['link', '../file']) {
      left.fs['/home/test/logs']!.add(
        SftpDirEntry(
          name: name,
          isDir: false,
          size: 1,
          isSymlink: name == 'link',
        ),
      );
      final task = start(
        directory: true,
        leftPath: '/home/test/logs',
        rightPath: '/home/test/new',
      );
      await _until(() => !task.status.value.active);
      expect(task.status.value, TransferStatus.failed);
      expect(task.error.value, contains(name == 'link' ? '符号链接' : '路径无效'));
      expect(right.fs.containsKey('/home/test/new'), isFalse);
      left.fs['/home/test/logs']!.removeLast();
    }
  });

  test('远端多级目录并行扫描与创建，且新建目录不再重复 listDir', () async {
    final source = _TrackedRemoteCopySession();
    final destination = _TrackedRemoteCopySession();
    source.fs['/src'] = [
      const SftpDirEntry(name: 'a', isDir: true, size: 0),
      const SftpDirEntry(name: 'b', isDir: true, size: 0),
      const SftpDirEntry(name: 'c', isDir: true, size: 0),
    ];
    source.fs['/src/a'] = [
      const SftpDirEntry(name: 'sub', isDir: true, size: 0),
      const SftpDirEntry(name: 'a.txt', isDir: false, size: 5),
    ];
    source.fs['/src/b'] = [
      const SftpDirEntry(name: 'b.txt', isDir: false, size: 7),
    ];
    source.fs['/src/c'] = [];
    source.fs['/src/a/sub'] = [
      const SftpDirEntry(name: 'leaf.txt', isDir: false, size: 3),
    ];
    destination.fs['/'] = [];
    source.listDirDelay = const Duration(milliseconds: 10);
    destination.createDirDelay = const Duration(milliseconds: 10);

    final task = queue.startRemoteCopy(
      sessionId: 'tab',
      engineSession: destination,
      peerSession: source,
      copy: const RemoteCopy(
        peerId: 'left',
        peerName: 'left',
        ownerName: 'right',
        peerPath: '/src',
        fromPeer: true,
      ),
      remotePath: '/dst',
      isDirectory: true,
    );
    await task.status.stream
        .firstWhere((status) => !status.active)
        .timeout(const Duration(seconds: 5));
    expect(task.status.value, TransferStatus.done, reason: task.error.value);
    expect(task.transferred.value, 15);
    expect(task.total.value, 15);
    expect(source.maxInFlightListDir, greaterThan(1));
    expect(destination.maxInFlightCreateDir, greaterThan(1));
    // Only the pre-existing parent '/' should be listed on the destination;
    // newly created '/dst', '/dst/a', '/dst/b', '/dst/c', '/dst/a/sub' must not be listed.
    expect(destination.listDirCalls, ['/']);
    expect(destination.fs.containsKey('/dst/a/sub'), isTrue);
    expect(destination.fs['/dst/c'], isEmpty);
  });

  test('远端复制到已存在目录仍检查目标条目并触发冲突回调', () async {
    final source = _TrackedRemoteCopySession();
    final destination = _TrackedRemoteCopySession();
    source.fs['/src'] = [
      const SftpDirEntry(name: 'nested', isDir: true, size: 0),
      const SftpDirEntry(name: 'item.txt', isDir: false, size: 9),
    ];
    source.fs['/src/nested'] = [
      const SftpDirEntry(name: 'keep.txt', isDir: false, size: 4),
    ];
    destination.fs['/'] = [
      const SftpDirEntry(name: 'dst', isDir: true, size: 0),
    ];
    destination.fs['/dst'] = [
      const SftpDirEntry(name: 'nested', isDir: true, size: 0),
      const SftpDirEntry(name: 'item.txt', isDir: false, size: 1),
    ];
    destination.fs['/dst/nested'] = [
      const SftpDirEntry(name: 'keep.txt', isDir: false, size: 1),
    ];
    final conflicts = <String>[];
    final task = queue.startRemoteCopy(
      sessionId: 'tab',
      engineSession: destination,
      peerSession: source,
      copy: const RemoteCopy(
        peerId: 'left',
        peerName: 'left',
        ownerName: 'right',
        peerPath: '/src',
        fromPeer: true,
      ),
      remotePath: '/dst',
      isDirectory: true,
      onConflict: (name) async {
        conflicts.add(name);
        return DirectoryConflictAction.skip;
      },
    );
    await task.status.stream
        .firstWhere((status) => !status.active)
        .timeout(const Duration(seconds: 5));
    expect(task.status.value, TransferStatus.done);
    expect(destination.listDirCalls, containsAll(['/', '/dst', '/dst/nested']));
    expect(conflicts, ['item.txt', 'keep.txt']);
    expect(source.copies, isEmpty);
  });

  test('并行 createDir 期间取消会等待所有在途创建完成，且不启动下级目录或文件', () async {
    final source = _TrackedRemoteCopySession();
    final destination = _TrackedRemoteCopySession();
    source.fs['/src'] = [
      const SftpDirEntry(name: 'a', isDir: true, size: 0),
      const SftpDirEntry(name: 'b', isDir: true, size: 0),
      const SftpDirEntry(name: 'file.txt', isDir: false, size: 4),
    ];
    source.fs['/src/a'] = [
      const SftpDirEntry(name: 'deep', isDir: true, size: 0),
    ];
    source.fs['/src/b'] = [];
    source.fs['/src/a/deep'] = [];
    destination.fs['/'] = [
      const SftpDirEntry(name: 'dst', isDir: true, size: 0),
    ];
    destination.fs['/dst'] = [];
    final releaseCreate = Completer<void>();
    destination.onCreateDir = (path) async {
      if (path == '/dst/a' || path == '/dst/b') {
        await releaseCreate.future;
      }
    };
    final task = queue.startRemoteCopy(
      sessionId: 'tab',
      engineSession: destination,
      peerSession: source,
      copy: const RemoteCopy(
        peerId: 'left',
        peerName: 'left',
        ownerName: 'right',
        peerPath: '/src',
        fromPeer: true,
      ),
      remotePath: '/dst',
      isDirectory: true,
    );
    await _until(() => destination.inFlightCreateDir == 2);
    var cancelFinished = false;
    final cancelling = queue.cancel(task.id).then((_) => cancelFinished = true);
    await Future<void>.delayed(Duration.zero);
    expect(task.status.value, TransferStatus.cancelled);
    expect(cancelFinished, isFalse);
    releaseCreate.complete();
    await cancelling.timeout(const Duration(seconds: 2));
    expect(cancelFinished, isTrue);
    expect(destination.fs.containsKey('/dst/a/deep'), isFalse);
    expect(source.copies, isEmpty);
  });
}

class _TrackedRemoteCopySession extends FakeRemoteCopySession {
  final listDirCalls = <String>[];
  int inFlightListDir = 0;
  int maxInFlightListDir = 0;
  int inFlightCreateDir = 0;
  int maxInFlightCreateDir = 0;
  Duration listDirDelay = Duration.zero;
  Duration createDirDelay = Duration.zero;
  Future<void> Function(String path)? onCreateDir;

  @override
  Future<List<SftpDirEntry>> listDir(String path) async {
    listDirCalls.add(path);
    inFlightListDir++;
    if (inFlightListDir > maxInFlightListDir) {
      maxInFlightListDir = inFlightListDir;
    }
    try {
      if (listDirDelay > Duration.zero) {
        await Future<void>.delayed(listDirDelay);
      }
      return List<SftpDirEntry>.of(fs[path] ?? const []);
    } finally {
      inFlightListDir--;
    }
  }

  @override
  Future<void> createDir(String path) async {
    inFlightCreateDir++;
    if (inFlightCreateDir > maxInFlightCreateDir) {
      maxInFlightCreateDir = inFlightCreateDir;
    }
    try {
      if (createDirDelay > Duration.zero) {
        await Future<void>.delayed(createDirDelay);
      }
      await onCreateDir?.call(path);
      await super.createDir(path);
    } finally {
      inFlightCreateDir--;
    }
  }
}
