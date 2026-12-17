import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show AnyhowException;
import 'package:flutter_test/flutter_test.dart';
import 'package:pagashell/domain/entities/host.dart';
import 'package:pagashell/domain/ssh/docker_manager.dart';
import 'package:pagashell/domain/ssh/ssh_engine.dart';
import 'package:pagashell/domain/ssh/x11_forwarding.dart';
import 'package:pagashell/domain/terminal/local_terminal.dart';
import 'package:pagashell/domain/terminal/terminal_frame.dart';
import 'package:pagashell/domain/terminal/terminal_history.dart';
import 'package:pagashell/infrastructure/ssh/rust_ssh_engine.dart';
import 'package:pagashell/src/rust/api/ssh.dart';
import 'package:pagashell/src/rust/api/terminal.dart' as native;
import 'package:pagashell/src/rust/frb_generated.dart';

class _SshApi extends RustLibApi {
  final writes = <String>[];
  final gates = <Completer<void>>[];
  final dockerFrames = StreamController<native.TerminalFrame>();
  final dockerStarts = <(int, String, int, int)>[];
  final x11Events = StreamController<SshX11Event>();
  final x11Stops = <int>[];
  final connectionEvents = <String>[];

  void dispose() {
    unawaited(dockerFrames.close());
    unawaited(x11Events.close());
  }

  @override
  Future<SshX11Status> crateApiSshSshProbeX11() async =>
      SshX11Status.noAuthority;

  @override
  Stream<SshX11Event> crateApiSshSshStartX11Terminal({
    required int sessionId,
    required int cols,
    required int rows,
    required int scrollback,
  }) {
    expect((sessionId, cols, rows, scrollback), (1, 80, 24, 10000));
    return x11Events.stream;
  }

  @override
  Future<void> crateApiSshSshStopX11({required int sessionId}) async =>
      x11Stops.add(sessionId);

  @override
  Stream<native.TerminalFrame> crateApiSshSshStartDockerTerminal({
    required int sessionId,
    required String containerId,
    required int cols,
    required int rows,
    required int scrollback,
  }) {
    dockerStarts.add((sessionId, containerId, cols, rows));
    return dockerFrames.stream;
  }

  @override
  Future<SshHandshake> crateApiSshSshHandshake({
    required String host,
    required int port,
  }) async =>
      const SshHandshake(sessionId: 1, keyType: 'ed25519', fingerprint: 'fp');

  @override
  Future<SshHandshake> crateApiSshMoshHandshake({
    required String host,
    required int port,
  }) async {
    connectionEvents.add('mosh $host:$port');
    return const SshHandshake(
      sessionId: 2,
      keyType: 'ed25519',
      fingerprint: 'fp',
    );
  }

  @override
  Future<int> crateApiSshMoshOpen({
    required int sessionId,
    String? udpPorts,
    required int cols,
    required int rows,
  }) async {
    connectionEvents.add('udp $sessionId $udpPorts ${cols}x$rows');
    return 3;
  }

  @override
  Future<void> crateApiLocalTerminalLocalTerminalClose({
    required int terminalId,
  }) async => connectionEvents.add('close $terminalId');

  @override
  Future<int> crateApiSshSshAuthenticate({
    required int sessionId,
    required String expectedFingerprint,
    required String username,
    required String password,
  }) async {
    connectionEvents.add('auth $sessionId $username $expectedFingerprint');
    return sessionId;
  }

  @override
  Future<void> crateApiSshSshWrite({
    required int sessionId,
    required List<int> data,
  }) {
    writes.add(utf8.decode(data));
    final gate = Completer<void>();
    gates.add(gate);
    return gate.future;
  }

  @override
  Future<void> crateApiSshSshDisconnect({required int sessionId}) async =>
      connectionEvents.add('disconnect $sessionId');

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('${invocation.memberName}');
}

void main() {
  late _SshApi api;
  setUp(() {
    api = _SshApi();
    RustLib.initMock(api: api);
  });
  tearDown(() {
    api.dispose();
    RustLib.dispose();
  });

  Future<LocalTerminalProcess> connectMosh({required bool trusted}) =>
      const RustSshEngine().connectMosh(
        const Host(
          id: 'mobile',
          name: 'Mosh',
          hostname: 'm.test',
          port: 2222,
          moshEnabled: true,
          moshUdpPorts: '60001:60005',
        ),
        const SshCredentials.password('test-only', username: 'dev'),
        verifyHostKey: (key) async {
          api.connectionEvents.add('verify ${key.hostname}:${key.port}');
          return trusted;
        },
        cancelled: Completer<void>().future,
        cols: 90,
        rows: 30,
      );

  test('已启用 Mosh 的服务不能通过普通 SSH 引擎启动通道', () async {
    await expectLater(
      const RustSshEngine().connect(
        const Host(id: 'm', name: 'm', hostname: 'm.test', moshEnabled: true),
        const SshCredentials.agent(username: 'dev'),
        verifyHostKey: (_) async => true,
      ),
      throwsA(
        isA<SshEngineException>().having(
          (error) => error.message,
          'message',
          SshEngineException.moshChannelsMessage,
        ),
      ),
    );
    expect(api.connectionEvents, isEmpty);
  });

  test('Mosh 先验证 SSH 指纹再认证，UDP 建立后释放 SSH，关闭只释放独立终端', () async {
    final terminal = await connectMosh(trusted: true);
    expect(api.connectionEvents, [
      'mosh m.test:2222',
      'verify m.test:2222',
      'auth 2 dev fp',
      'udp 2 60001:60005 90x30',
      'disconnect 2',
    ]);
    expect(terminal, isA<MoshReachability>());
    expect(terminal, isNot(isA<TerminalHistorySource>()));
    await terminal.close();
    await terminal.close();
    expect(api.connectionEvents.skip(5), ['close 3']);
  });

  test('拒绝 Mosh 主机指纹时立即释放握手，不发送凭据或启动 UDP', () async {
    await expectLater(
      connectMosh(trusted: false),
      throwsA(isA<SshEngineException>()),
    );
    expect(api.connectionEvents, [
      'mosh m.test:2222',
      'verify m.test:2222',
      'disconnect 2',
    ]);
  });

  test('终端输入同时只有一次写入在途，期间输入按序合并', () async {
    final session = await const RustSshEngine().connect(
      const Host(id: 'h', name: 'h', hostname: 'h.test', username: 'root'),
      const SshCredentials.password('test-only'),
      verifyHostKey: (_) async => true,
    );

    session.write('l');
    session.write('s');
    session.write(' -la');
    session.write('\r');
    await Future<void>.delayed(Duration.zero);
    expect(api.writes, ['l']);

    api.gates.single.complete();
    await Future<void>.delayed(Duration.zero);
    expect(api.writes, ['l', 's -la\r']);

    // 写入失败不影响后续输入。
    api.gates.last.completeError(StateError('busy'));
    session.write('x');
    await Future<void>.delayed(Duration.zero);
    expect(api.writes, ['l', 's -la\r', 'x']);
    api.gates.last.complete();
    await session.close();
  });

  test('X11 状态和终端帧分别分发，首帧前缓冲输入，停止转发后保留终端输入', () async {
    const engine = RustSshEngine();
    expect(await engine.probeX11(), X11Status.noAuthority);
    final session = await engine.connect(
      const Host(id: 'h', name: 'h', hostname: 'h.test'),
      const SshCredentials.password('test-only'),
      verifyHostKey: (_) async => true,
    );
    final statuses = <X11Status>[];
    final frames = <TerminalFrame>[];
    final x11 = session as X11TerminalSource;
    final subscription = x11
        .startX11Terminal(cols: 80, rows: 24, onStatus: statuses.add)
        .listen(frames.add);
    session.write('xc');
    api.x11Events.add(const SshX11Event(status: SshX11Status.ready));
    await Future<void>.delayed(Duration.zero);
    expect(statuses, [X11Status.ready]);
    expect(frames, isEmpty);
    expect(api.writes, isEmpty);
    session.write('lock\r');
    api.x11Events.add(
      SshX11Event(
        frame: native.TerminalFrame(
          frameId: 17,
          columns: 80,
          rows: 24,
          alternate: false,
          cursorX: 0,
          cursorY: 0,
          modes: 0,
          cursorBlink: false,
          trimFront: 0,
          keepRows: 0,
          appendRows: Uint32List(0),
          lines: const [],
          bell: false,
        ),
      ),
    );
    await Future<void>.delayed(Duration.zero);
    expect(frames.single.frameId, 17);
    expect(api.writes, ['xclock\r']);
    api.gates.single.complete();
    await x11.stopX11();
    expect(api.x11Stops, [1]);
    session.write('pwd\r');
    await Future<void>.delayed(Duration.zero);
    expect(api.writes, ['xclock\r', 'pwd\r']);
    api.gates.last.complete();
    await subscription.cancel();
    await session.close();
  });

  test('容器预检期间保留输入，收到首帧后按序合并发送', () async {
    final session = await const RustSshEngine().connect(
      const Host(id: 'h', name: 'h', hostname: 'h.test'),
      const SshCredentials.password('test-only'),
      verifyHostKey: (_) async => true,
    );
    final frames = <TerminalFrame>[];
    final subscription = (session as DockerTerminalSource)
        .startDockerTerminalShell(
          target: const DockerTerminalTarget(
            id: 'aabbccddeeff',
            name: 'web-api',
          ),
          cols: 100,
          rows: 30,
        )
        .listen(frames.add);
    session.write('echo ');
    session.write('中文\r\x03');
    await Future<void>.delayed(Duration.zero);
    expect(api.dockerStarts, [(1, 'aabbccddeeff', 100, 30)]);
    expect(api.writes, isEmpty);
    api.dockerFrames.add(
      native.TerminalFrame(
        frameId: 1,
        columns: 100,
        rows: 30,
        alternate: false,
        cursorX: 0,
        cursorY: 0,
        modes: 0,
        cursorBlink: false,
        trimFront: 0,
        keepRows: 0,
        appendRows: Uint32List(0),
        lines: const [],
        bell: false,
      ),
    );
    await Future<void>.delayed(Duration.zero);
    expect(frames.single.frameId, 1);
    expect(api.writes, ['echo 中文\r\x03']);
    session.write('ls\r');
    expect(api.writes, hasLength(1));
    api.gates.first.complete();
    await Future<void>.delayed(Duration.zero);
    expect(api.writes, ['echo 中文\r\x03', 'ls\r']);
    api.gates.last.complete();
    await subscription.cancel();
    await api.dockerFrames.close();
    await session.close();
  });

  test('容器预检失败不发送等待中的输入', () async {
    final session = await const RustSshEngine().connect(
      const Host(id: 'h', name: 'h', hostname: 'h.test'),
      const SshCredentials.password('test-only'),
      verifyHostKey: (_) async => true,
    );
    final errors = <Object>[];
    final subscription = (session as DockerTerminalSource)
        .startDockerTerminalShell(
          target: const DockerTerminalTarget(
            id: 'aabbccddeeff',
            name: 'web-api',
          ),
          cols: 80,
          rows: 24,
        )
        .listen(
          (_) => fail('preflight must not emit a frame'),
          onError: errors.add,
        );
    session.write('pending command\r');
    api.dockerFrames.addError(
      AnyhowException('容器中未找到可用的 bash 或 sh\n/private/native/diagnostic'),
    );
    await Future<void>.delayed(Duration.zero);
    expect(errors, hasLength(1));
    expect(
      errors.single,
      isA<SshEngineException>().having(
        (error) => error.message,
        'message',
        '容器中未找到可用的 bash 或 sh',
      ),
    );
    expect(api.writes, isEmpty);
    await subscription.cancel();
    await api.dockerFrames.close();
    await session.close();
  });
}
