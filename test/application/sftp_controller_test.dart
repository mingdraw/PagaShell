import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:pagashell/application/sftp/sftp_controller.dart';
import 'package:pagashell/domain/ssh/ssh_engine.dart';

SftpDirEntry _file(String name) =>
    SftpDirEntry(name: name, isDir: false, size: 1);
SftpDirEntry _dir(String name) =>
    SftpDirEntry(name: name, isDir: true, size: 0);

class _Session implements SshEngineSession {
  final requests = <String>[];
  final operations = <String>[];
  final pending = <String, Completer<List<SftpDirEntry>>>{};
  List<SftpDirEntry> result = [];
  Object? error;
  Object? canonicalizeError;
  int probes = 0;
  Completer<String>? probeGate;
  final removeFailures = <String, Object>{};
  Completer<void>? removeGate;
  bool canonicalizeFails = false;

  @override
  Future<String> canonicalize(String path) async {
    probes++;
    if (probeGate case final gate?) return gate.future;
    if (canonicalizeError case final failure?) throw failure;
    if (canonicalizeFails) throw StateError('server-error');
    return '/home/test';
  }

  @override
  Future<List<SftpDirEntry>> listDir(String path) async {
    requests.add(path);
    final failure = error;
    if (failure != null) throw failure;
    return pending[path]?.future ?? result;
  }

  @override
  Future<void> createDir(String path) async => operations.add('create:$path');
  @override
  Future<void> rename(String oldPath, String newPath) async =>
      operations.add('rename:$oldPath:$newPath');
  @override
  Future<void> remove(String path, {required bool isDir}) async {
    operations.add('remove:$path:$isDir');
    await removeGate?.future;
    if (removeFailures[path] case final failure?) throw failure;
    result.removeWhere((entry) => path == '/home/test/${entry.name}');
  }

  @override
  Future<void> close() async => operations.add('close');
  @override
  void write(String data) {}
  @override
  void resizeTerminal(int width, int height) {}
  @override
  Stream<SftpTransferProgress> download(String remotePath, String localPath) =>
      const Stream.empty();
  @override
  Stream<SftpTransferProgress> upload(String localPath, String remotePath) =>
      const Stream.empty();
}

void main() {
  late _Session engine;
  late SftpController controller;

  setUp(() {
    engine = _Session();
    controller = SftpController(engine: engine);
  });
  tearDown(() => controller.onClose());

  test('初始化家目录、响应式排序过滤且不修改引擎原集合', () async {
    engine.result = [_file('z'), _dir('b'), _dir('a'), _dir('.'), _dir('..')];
    await controller.initialize();
    expect(controller.cwd.value, '/home/test');
    expect(controller.entries.map((e) => e.name), ['a', 'b', 'z']);
    final snapshot = controller.browserEntries;
    expect(snapshot.map((e) => e.name), ['z', 'b', 'a']);
    expect(controller.entries, same(controller.entries));
    expect(() => snapshot.clear(), throwsUnsupportedError);
    expect(() => controller.entries.clear(), throwsUnsupportedError);
    expect(engine.result.map((e) => e.name), ['z', 'b', 'a', '.', '..']);
    engine.result.clear();
    expect(snapshot, hasLength(3));
    expect(controller.loading.value, isFalse);
    expect(controller.error.value, isNull);
  });

  test('家目录解析失败回退根目录；上级目录不会越过根', () async {
    engine.canonicalizeFails = true;
    await controller.initialize();
    await controller.up();
    expect(engine.requests, ['/']);
    expect(controller.cwd.value, '/');
  });

  test('较早返回的目录请求不能覆盖较新的结果', () async {
    await controller.initialize();
    engine.pending['/home/test/slow'] = Completer();
    engine.pending['/home/test/fast'] = Completer();
    final slow = controller.navigate('/home/test/slow', recordRecent: true);
    final fast = controller.enter('fast');
    engine.pending['/home/test/fast']!.complete([_file('new')]);
    await fast;
    engine.pending['/home/test/slow']!.complete([_file('old')]);
    await slow;
    expect(controller.cwd.value, '/home/test/fast');
    expect(controller.entries.single.name, 'new');
    expect(controller.recentDirectories, isEmpty);
    expect(controller.loading.value, isFalse);
  });

  test('手动打开成功才记录最近目录，重复项前移且最多保留十项', () async {
    await controller.initialize();
    for (var i = 0; i < 12; i++) {
      await controller.navigate('/dir-$i', recordRecent: true);
    }
    await controller.navigate('/dir-7', recordRecent: true);
    await controller.navigate('/dir-2');
    await controller.refreshDirectory();
    engine.error = const SshEngineException('目录不存在');
    await controller.navigate('/missing', recordRecent: true);
    expect(controller.recentDirectories, [
      '/dir-7',
      '/dir-11',
      '/dir-10',
      '/dir-9',
      '/dir-8',
      '/dir-6',
      '/dir-5',
      '/dir-4',
      '/dir-3',
      '/dir-2',
    ]);
  });

  test('终端目录读取延迟时，手动导航优先且未知目录保留当前路径', () async {
    await controller.initialize();
    final delayed = Completer<String?>();
    final follow = controller.followTerminalDirectory(delayed.future);
    await controller.navigate('/manual');
    delayed.complete('/terminal');
    await follow;
    await controller.followTerminalDirectory(Future.value());
    expect(engine.requests, ['/home/test', '/manual']);
    expect(controller.cwd.value, '/manual');
    expect(controller.loading.value, isFalse);
  });

  test('已断开的文件面板重连后使用等待中的终端目录', () async {
    final replacement = _Session();
    controller.onClose();
    controller = SftpController(
      engine: engine,
      reconnect: () async => replacement,
    );
    await controller.initialize();
    engine.error = const SshEngineException('Channel send error');
    await controller.followTerminalDirectory(Future.value('/terminal'));
    expect(controller.needsReconnect.value, isTrue);
    expect(controller.cwd.value, '/home/test');

    await controller.refreshDirectory();
    expect(replacement.requests, ['/terminal']);
    expect(controller.cwd.value, '/terminal');
  });

  test('目录加载失败保留当前路径和内容，可刷新恢复', () async {
    engine.result = [_file('original')];
    await controller.initialize();
    engine.error = const SshEngineException('没有访问权限');
    await controller.enter('denied');
    expect(controller.cwd.value, '/home/test');
    expect(controller.entries.single.name, 'original');
    expect(controller.error.value, '没有访问权限');
    expect(controller.loading.value, isFalse);
    engine.error = null;
    await controller.refreshDirectory();
    expect(controller.error.value, isNull);
  });

  test('文件操作委派同一会话并刷新；关闭控制器不关闭 SSH', () async {
    await controller.initialize();
    await controller.createDir('deploy');
    await controller.rename('old', 'new');
    await controller.remove(_dir('deploy'));
    controller.onClose();
    expect(engine.operations, [
      'create:/home/test/deploy',
      'rename:/home/test/old:/home/test/new',
      'remove:/home/test/deploy:true',
    ]);
    expect(engine.requests, hasLength(4));
  });

  test('远程批量删除跳过失败项并继续，刷新后显示失败提示', () async {
    engine.result = [_file('a'), _file('b'), _file('c')];
    engine.removeFailures['/home/test/b'] = const SshEngineException('没有权限');
    await controller.initialize();
    final error = await controller.removeMany(List.of(controller.entries));
    expect(engine.operations, [
      'remove:/home/test/a:false',
      'remove:/home/test/b:false',
      'remove:/home/test/c:false',
    ]);
    expect(controller.entries.map((entry) => entry.name), ['b']);
    expect(engine.requests, ['/home/test', '/home/test']);
    expect(error, '部分文件删除失败，请重试');
    expect(controller.error.value, isNull);
  });

  test('远程批量删除遇连接失效立即停止，保留未完成条目并允许重连', () async {
    engine.result = [_file('a'), _file('b'), _file('c')];
    engine.removeFailures['/home/test/b'] = const SshEngineException(
      'Channel send error',
    );
    await controller.initialize();
    await controller.removeMany(List.of(controller.entries));
    expect(engine.operations, [
      'remove:/home/test/a:false',
      'remove:/home/test/b:false',
    ]);
    expect(controller.entries.map((entry) => entry.name), ['b', 'c']);
    expect(controller.needsReconnect.value, isTrue);
    expect(controller.error.value, SshEngineException.connectionClosedMessage);
    expect(engine.requests, ['/home/test']);
  });

  test('远程批量删除时连接被替换，不再删除旧连接的剩余条目', () async {
    engine.result = [_file('a'), _file('b')];
    engine.removeGate = Completer<void>();
    await controller.initialize();
    final deleting = controller.removeMany(List.of(controller.entries));
    expect(engine.operations, ['remove:/home/test/a:false']);
    final replacement = _Session();
    controller.replaceEngine(replacement);
    engine.removeGate!.complete();
    await deleting;
    expect(engine.operations, ['remove:/home/test/a:false']);
    expect(replacement.operations, isEmpty);
  });

  test('面板关闭后忽略在途请求，不再发起浏览或操作', () async {
    await controller.initialize();
    engine.pending['/home/test/later'] = Completer();
    final pending = controller.enter('later');
    controller.onClose();
    engine.pending['/home/test/later']!.complete([_file('late')]);
    await pending;
    await controller.refreshDirectory();
    await controller.createDir('after-close');
    expect(controller.cwd.value, '/home/test');
    expect(controller.entries, isEmpty);
    expect(engine.requests, hasLength(2));
    expect(engine.operations, isEmpty);
  });

  test('未知异常不直接展示服务器或平台错误原文', () async {
    engine.error = StateError('sensitive-server-error');
    await controller.initialize();
    expect(controller.error.value, '无法读取远程目录，请重试');
  });

  test('同一端并发中转失败只探测和重连一次，旧任务不能关闭替换后的连接', () async {
    var logins = 0;
    final next = _Session();
    controller.onClose();
    controller = SftpController(
      engine: engine,
      reconnect: () async {
        logins++;
        return next;
      },
    );
    engine.probeGate = Completer<String>();
    Future<void> recover({bool closed = false}) => controller.recoverTransfer(
      failed: engine,
      closed: closed,
      active: () => true,
    );
    final jobs = [recover(), recover(), recover()];
    expect(engine.probes, 1);
    engine.probeGate!.completeError(
      const SshEngineException('Channel send error'),
    );
    await Future.wait(jobs);
    await recover(closed: true);
    expect(controller.engine, same(next));
    expect(logins, 1);
    expect(next.requests, ['/home/test']);
    expect(controller.needsReconnect.value, isFalse);
  });

  test('轻量探测不会刷新目录，区分目录权限与原生 SFTP 响应超时', () async {
    engine.canonicalizeError = const SshEngineException('解析路径失败');
    await controller.probeTransferConnection();
    expect(controller.needsReconnect.value, isFalse);
    engine.canonicalizeError = const SshEngineException(
      SshEngineException.probeTimeoutMessage,
    );
    await controller.probeTransferConnection();
    expect(controller.needsReconnect.value, isTrue);
    expect(engine.requests, isEmpty);
  });

  testWidgets('VPN 没有返回任何数据时，恢复检查也有时间上限', (tester) async {
    engine.probeGate = Completer<String>();
    final check = controller.probeTransferConnection();
    await tester.pump(const Duration(seconds: 12));
    await check;
    expect(controller.needsReconnect.value, isTrue);
    engine.probeGate!.complete('/home/test');
    await tester.pump();
    expect(controller.needsReconnect.value, isTrue);
  });

  test('超时不能掩盖另一端的认证失败，其他任务也不能再次自动登录', () async {
    var logins = 0;
    final next = _Session();
    controller.onClose();
    controller = SftpController(
      engine: engine,
      reconnect: () async {
        if (++logins == 1) {
          await Future<void>.delayed(Duration.zero);
          throw const SshEngineException('认证失败：用户名或密码错误');
        }
        return next;
      },
    );
    Future<void> recover() => controller.recoverTransfer(
      failed: engine,
      closed: true,
      active: () => true,
    );
    final denied = throwsA(
      isA<SshEngineException>().having(
        (e) => e.message,
        'message',
        contains('认证失败'),
      ),
    );
    await expectLater(
      SftpController.recoverPair(
        Future<void>.error(TimeoutException('timeout')),
        recover(),
      ),
      denied,
    );
    await expectLater(recover(), denied);
    expect(logins, 1);
    await controller.refreshDirectory();
    expect(logins, 2);
    expect(controller.engine, same(next));
  });

  test('取消中的任务不重新登录，旧连接探测结果不会改变新连接状态', () async {
    var logins = 0;
    controller.onClose();
    controller = SftpController(
      engine: engine,
      reconnect: () async {
        logins++;
        return _Session();
      },
    );
    var active = true;
    engine.probeGate = Completer<String>();
    final recovery = controller.recoverTransfer(
      failed: engine,
      closed: false,
      active: () => active,
    );
    active = false;
    controller.replaceEngine(_Session());
    engine.probeGate!.completeError(
      const SshEngineException('Channel send error'),
    );
    await recovery;
    expect(logins, 0);
    expect(controller.needsReconnect.value, isFalse);
  });

  test('连接失效后刷新重建连接并保留当前目录，重复刷新不重复连接', () async {
    final replacement = _Session()..result = [_file('reconnected')];
    final connected = Completer<SshEngineSession>();
    var connections = 0;
    controller.onClose();
    controller = SftpController(
      engine: engine,
      reconnect: () {
        connections++;
        return connected.future;
      },
    );
    await controller.initialize();
    await controller.enter('nested');
    engine.error = const SshEngineException('Channel send error');
    await controller.refreshDirectory(reconnectIfNeeded: false);
    expect(controller.needsReconnect.value, isTrue);
    expect(controller.error.value, SshEngineException.connectionClosedMessage);
    expect(connections, 0);
    final refresh = controller.refreshDirectory();
    await controller.refreshDirectory();
    expect(connections, 1);
    expect(controller.reconnecting.value, isTrue);
    connected.complete(replacement);
    await refresh;
    expect(controller.engine, same(replacement));
    expect(replacement.requests, ['/home/test/nested']);
    expect(controller.cwd.value, '/home/test/nested');
    expect(controller.entries.single.name, 'reconnected');
    expect(controller.needsReconnect.value, isFalse);
    expect(controller.loading.value, isFalse);
  });

  test('普通权限错误刷新不重连；重连失败每次刷新只尝试一次', () async {
    var connections = 0;
    controller.onClose();
    controller = SftpController(
      engine: engine,
      reconnect: () async {
        connections++;
        throw const SshEngineException('网络不可用');
      },
    );
    await controller.initialize();
    engine.error = const SshEngineException('没有访问权限');
    await controller.refreshDirectory();
    expect(connections, 0);
    expect(controller.needsReconnect.value, isFalse);
    engine.error = const SshEngineException('Channel send error');
    await controller.refreshDirectory();
    expect(connections, 1);
    expect(controller.needsReconnect.value, isTrue);
    expect(controller.error.value, '网络不可用');
    expect(controller.loading.value, isFalse);
    await controller.createDir('blocked');
    expect(engine.operations, isEmpty);
    await controller.refreshDirectory();
    expect(connections, 2);
  });

  test('初次打开连接已断开不回退根目录，用户刷新后恢复家目录', () async {
    engine.canonicalizeError = const SshEngineException('Channel send error');
    final replacement = _Session();
    controller.onClose();
    controller = SftpController(
      engine: engine,
      reconnect: () async => replacement,
    );
    await controller.initialize();
    expect(engine.requests, isEmpty);
    expect(controller.needsReconnect.value, isTrue);
    await controller.refreshDirectory();
    expect(controller.cwd.value, '/home/test');
    expect(replacement.requests, ['/home/test']);
  });

  test('替换连接后旧请求的迟到结果不覆盖新连接目录', () async {
    await controller.initialize();
    engine.pending['/home/test/slow'] = Completer();
    final slow = controller.enter('slow');
    final replacement = _Session()..result = [_file('fresh')];
    controller.replaceEngine(replacement);
    await controller.refreshDirectory(reconnectIfNeeded: false);
    engine.pending['/home/test/slow']!.complete([_file('stale')]);
    await slow;
    expect(controller.cwd.value, '/home/test');
    expect(controller.entries.single.name, 'fresh');
  });
}
