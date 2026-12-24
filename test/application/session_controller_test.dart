import 'dart:async';

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:pagashell/app.dart';
import 'package:pagashell/application/session/session.dart';
import 'package:pagashell/application/session/session_controller.dart';
import 'package:pagashell/application/session/session_layout.dart';
import 'package:pagashell/application/transfer/transfer_controller.dart';
import 'package:pagashell/domain/entities/host.dart';
import 'package:pagashell/domain/entities/settings_tab.dart';
import 'package:pagashell/domain/repositories/known_host_repository.dart';
import 'package:pagashell/domain/ssh/docker_manager.dart';
import 'package:pagashell/domain/ssh/host_key.dart';
import 'package:pagashell/domain/ssh/ssh_engine.dart';

import '../support/docker_fixture.dart';
import '../support/fixture_terminal.dart';
import '../support/in_memory_binding.dart';
import '../support/native_terminal_frames.dart';

class _FakeEngineSession
    implements SshEngineSession, TerminalScreenSource, DockerTerminalSource {
  _FakeEngineSession({this.throwOnClose = false});

  final bool throwOnClose;
  bool closed = false;
  int closes = 0;
  int shellStarts = 0;
  final dockerShellStarts = <DockerTerminalTarget>[];
  Object? dockerShellFailure;
  bool throwOnDockerStart = false;

  @override
  Stream<TerminalFrame> startDockerTerminalShell({
    required DockerTerminalTarget target,
    required int cols,
    required int rows,
    int scrollback = 10000,
  }) {
    dockerShellStarts.add(target);
    if (dockerShellFailure case final failure?) {
      if (throwOnDockerStart) throw failure;
      return Stream<TerminalFrame>.error(failure);
    }
    return startTerminalShell(cols: cols, rows: rows, scrollback: scrollback);
  }

  final StreamController<String> _output = StreamController<String>();
  final List<String> written = [];
  bool failWrites = false;
  Completer<void>? closeGate;
  Completer<void>? outputCancelGate;
  (int, int)? initialSize;
  final List<(int, int)> resized = [];
  TerminalFrameFixture? _terminalFixture;

  @override
  Future<void> acknowledgeTerminalFrame(int frameId) async {}

  @override
  Stream<TerminalFrame> startTerminalShell({
    required int cols,
    required int rows,
    int scrollback = 10000,
  }) {
    final fixture = _terminalFixture = TerminalFrameFixture(
      columns: cols,
      rows: rows,
      scrollback: scrollback,
    );
    shellStarts++;
    initialSize = (cols, rows);
    return fixture.decode(_output.stream);
  }

  @override
  void write(String data) {
    if (failWrites) throw StateError('write failed');
    written.add(data);
  }

  @override
  void resizeTerminal(int width, int height) {
    resized.add((width, height));
    final fixture = _terminalFixture;
    if (fixture != null && !_output.isClosed) {
      fixture.resize(width, height);
      _output.add('');
    }
  }

  @override
  Future<List<SftpDirEntry>> listDir(String path) async => const [];

  @override
  Future<String> canonicalize(String path) async => '/home/test';

  @override
  Stream<SftpTransferProgress> download(String remotePath, String localPath) =>
      const Stream.empty();

  @override
  Stream<SftpTransferProgress> upload(String localPath, String remotePath) =>
      const Stream.empty();

  @override
  Future<void> createDir(String path) async {}

  @override
  Future<void> rename(String oldPath, String newPath) async {}

  @override
  Future<void> remove(String path, {required bool isDir}) async {}

  @override
  Future<void> close() async {
    closes++;
    final cancellation = outputCancelGate;
    if (cancellation != null && !cancellation.isCompleted) {
      cancellation.complete();
    }
    await closeGate?.future;
    closed = true;
    unawaited(_output.close());
    if (throwOnClose) throw const SshEngineException('连接已断开');
  }
}

/// 前 [failuresBeforeSuccess] 次 connect 抛错，此后成功。
class _FakeEngine implements SshEngine {
  _FakeEngine({
    this.failuresBeforeSuccess = 0,
    this.throwOnSessionClose = false,
    this.hostKey,
    this.waitForCancellation = false,
    this.nativeTerminal = false,
    this.connectionFailure,
  });

  final int failuresBeforeSuccess;
  final bool throwOnSessionClose;
  final SshHostKey? hostKey;
  final bool waitForCancellation;
  final bool nativeTerminal;
  final Object? connectionFailure;
  int calls = 0;
  int authentications = 0;
  final List<_FakeEngineSession> created = [];
  final List<SshGateway?> gateways = [];
  final List<SshCredentials> logins = [];
  Completer<void>? connectGate;
  Object? nextConnectionFailure;
  Object? nextDockerShellFailure;
  bool nextDockerShellThrows = false;
  Completer<void>? nextCloseGate;

  @override
  Future<SshEngineSession> connect(
    Host host,
    SshCredentials credentials, {
    HostKeyVerifier? verifyHostKey,
    Future<void>? cancelled,
    SshGateway? gateway,
  }) async {
    gateways.add(gateway);
    logins.add(credentials);
    final gate = connectGate;
    connectGate = null;
    if (gate != null) await gate.future;
    final failure = nextConnectionFailure;
    nextConnectionFailure = null;
    if (failure != null) throw failure;
    if (connectionFailure != null) throw connectionFailure!;
    if (calls++ < failuresBeforeSuccess) {
      throw const SshEngineException('认证失败');
    }
    if (hostKey != null && !(await verifyHostKey!(hostKey!))) {
      throw const SshEngineException('主机密钥未获信任');
    }
    if (waitForCancellation) {
      await cancelled;
      throw const SshEngineException('连接已取消');
    }
    authentications++;
    final session = nativeTerminal
        ? _NativeEngineSession()
        : _FakeEngineSession(throwOnClose: throwOnSessionClose);
    session
      ..dockerShellFailure = nextDockerShellFailure
      ..throwOnDockerStart = nextDockerShellThrows
      ..closeGate = nextCloseGate;
    nextDockerShellFailure = null;
    nextDockerShellThrows = false;
    nextCloseGate = null;
    created.add(session);
    return session;
  }
}

class _NativeEngineSession extends _FakeEngineSession
    implements TerminalScreenSource {
  int frameStarts = 0;
  final frames = StreamController<TerminalFrame>();
  final acknowledged = <int>[];
  Future<void> Function(int)? onAcknowledge;

  @override
  Future<void> acknowledgeTerminalFrame(int frameId) async {
    acknowledged.add(frameId);
    await onAcknowledge?.call(frameId);
  }

  @override
  Stream<TerminalFrame> startTerminalShell({
    required int cols,
    required int rows,
    int scrollback = 10000,
  }) {
    frameStarts++;
    initialSize = (cols, rows);
    return frames.stream;
  }

  @override
  Future<void> close() async {
    await super.close();
    unawaited(frames.close());
  }
}

const _host = Host(id: 'h1', name: 'web-01', hostname: '10.0.0.5');
const _credentials = SshCredentials.password('secret');

const _key = SshHostKey(
  hostname: '10.0.0.5',
  port: 22,
  keyType: 'ssh-ed25519',
  fingerprint: 'SHA256:original',
);

const _changedKey = SshHostKey(
  hostname: '10.0.0.5',
  port: 22,
  keyType: 'ssh-ed25519',
  fingerprint: 'SHA256:changed',
);

class _KnownHosts implements KnownHostRepository {
  SshHostKey? stored;
  bool failToSave = false;
  bool failToRemove = false;
  SshHostKey? trustConflict;
  Completer<void>? removeGate;
  final removed = <SshHostKey>[];

  @override
  Future<List<SshHostKey>> listAll() async => [?stored];

  @override
  Future<SshHostKey?> find(
    String hostname,
    int port, {
    ServerIdentityProtocol protocol = ServerIdentityProtocol.ssh,
  }) async =>
      stored?.protocol == protocol &&
          stored?.hostname.trim().toLowerCase() ==
              hostname.trim().toLowerCase() &&
          stored?.port == port
      ? stored
      : null;

  @override
  Future<bool> trustIfAbsent(SshHostKey key) async {
    if (failToSave) throw StateError('存储不可用');
    if (trustConflict != null) {
      stored = trustConflict;
      return false;
    }
    stored ??= key;
    return stored!.matches(key);
  }

  @override
  Future<bool> removeIfMatches(SshHostKey key) async {
    removed.add(key);
    await removeGate?.future;
    if (failToRemove) throw StateError('存储不可用');
    final current = await find(key.hostname, key.port, protocol: key.protocol);
    if (current == null || !current.matches(key)) return false;
    stored = null;
    return true;
  }
}

Future<void> _flush() => Future<void>.delayed(Duration.zero);

TerminalFrame _withFrameId(TerminalFrame frame, int frameId) => TerminalFrame(
  frameId: frameId,
  columns: frame.columns,
  rows: frame.rows,
  alternate: frame.alternate,
  cursorX: frame.cursorX,
  cursorY: frame.cursorY,
  modes: frame.modes,
  cursorBlink: frame.cursorBlink,
  trimFront: frame.trimFront,
  keepRows: frame.keepRows,
  appendRows: frame.appendRows,
  lines: frame.lines,
  title: frame.title,
  bell: frame.bell,
);

Future<String> _rejectChangedKey(
  SessionController controller, {
  Host host = _host,
  SshCredentials credentials = _credentials,
  SessionKind kind = SessionKind.terminal,
  SshGateway? gateway,
}) async {
  final opening = controller.open(
    host,
    credentials,
    kind: kind,
    gateway: gateway,
  );
  await _flush();
  final session = controller.sessions.single;
  expect(session.hostKeyReview!.hasChanged, isTrue);
  controller.confirmHostKey(session.id, trust: false);
  return opening;
}

void main() {
  group('SessionController', () {
    test('同一主机保留其他已连接和连接中的会话，状态合计不变时不通知', () {
      final controller = SessionController(engine: _FakeEngine());
      addTearDown(controller.onClose);
      controller.sessions.addAll(const [
        Session(id: 'a', host: _host, phase: SessionPhase.ready),
        Session(id: 'b', host: _host, phase: SessionPhase.ready),
        Session(id: 'c', host: _host, phase: SessionPhase.connecting),
        Session(id: 'd', host: _host, phase: SessionPhase.authenticating),
      ]);
      var notifications = 0;
      controller.addListenerId(
        SessionController.hostActivityUpdateId(_host.id, gateway: false),
        () => notifications++,
      );
      HostSessionActivity read() =>
          controller.hostActivity(_host.id, gateway: false);
      void fail(int index) => controller.sessions[index] = controller
          .sessions[index]
          .copyWith(phase: SessionPhase.failed);
      fail(0);
      fail(2);
      expect(notifications, 0);
      expect(read(), (active: false, count: 4, ready: true, connecting: true));
      fail(1);
      expect(read().ready, isFalse);
      expect(notifications, 1);
      controller.sessions.removeAt(1);
      expect(read(), (active: false, count: 3, ready: false, connecting: true));
      controller.sessions.removeLast();
      expect(read(), (
        active: false,
        count: 2,
        ready: false,
        connecting: false,
      ));
      controller.sessions.clear();
      expect(read().count, 0);
    });

    test('销毁后仍可依次清理多个标签，关闭后不保留旧下标', () async {
      final controller = SessionController(engine: _FakeEngine());
      controller.sessions.addAll(const [
        Session(id: 'first', host: _host, phase: SessionPhase.closed),
        Session(id: 'second', host: _host, phase: SessionPhase.closed),
        Session(id: 'third', host: _host, phase: SessionPhase.closed),
      ]);
      controller.activate('second');
      controller.onClose();
      await controller.close('first');
      expect(controller.activeSession?.id, 'second');
      expect(controller.tabForSession('first'), isNull);
      await controller.closeAll();
      expect(controller.sessions, isEmpty);
      expect(controller.tabs, isEmpty);
      expect(controller.activeSession, isNull);
    });

    test('标签切换仅通知高亮变化，容器和已关闭会话不增加连接数，重排后按新索引读取', () {
      final controller = SessionController(engine: _FakeEngine());
      addTearDown(controller.onClose);
      const other = Host(id: 'other', name: 'other', hostname: 'other.invalid');
      controller.sessions.addAll(const [
        Session(id: 'a', host: _host, phase: SessionPhase.ready),
        Session(id: 'b', host: _host, kind: SessionKind.fileTransfer),
        Session(
          id: 'container',
          host: _host,
          kind: SessionKind.containerTerminal,
        ),
        Session(id: 'closed', host: other, phase: SessionPhase.closed),
        Session(id: 'proxy', host: _host, kind: SessionKind.dynamicProxy),
        Session(id: 'settings', host: _host, kind: SessionKind.settings),
      ]);
      HostSessionActivity activity(Host host, {bool gateway = false}) =>
          controller.hostActivity(host.id, gateway: gateway);
      final changed = <String>[];
      for (final (host, gateway) in [
        (_host, false),
        (other, false),
        (_host, true),
      ]) {
        controller.addListenerId(
          SessionController.hostActivityUpdateId(host.id, gateway: gateway),
          () => changed.add(gateway ? 'proxy' : host.id),
        );
      }
      controller.activateTab('a');
      controller.activate('b');
      controller.activate('container');
      expect(changed, [_host.id]);
      expect(activity(_host), (
        active: true,
        count: 2,
        ready: true,
        connecting: true,
      ));
      changed.clear();
      controller.activate('closed');
      expect(changed, unorderedEquals([_host.id, other.id]));
      expect(activity(other), (
        active: true,
        count: 0,
        ready: false,
        connecting: false,
      ));
      controller.activate('proxy');
      expect(activity(_host, gateway: true).active, isTrue);
      expect(activity(_host).active, isFalse);
      controller.activate('settings');
      expect(activity(_host, gateway: true).active, isFalse);
      expect(activity(_host).active, isFalse);
      controller.reorder(['settings', 'b', 'closed', 'a']);
      controller.activateTab('b');
      expect(controller.activeSession?.kind, SessionKind.fileTransfer);
      controller.sessions[1] = const Session(
        id: 'b',
        host: other,
        phase: SessionPhase.ready,
      );
      expect(controller.activeSession?.host.id, other.id);
      expect(activity(_host), (
        active: false,
        count: 1,
        ready: true,
        connecting: false,
      ));
      expect(activity(other), (
        active: true,
        count: 1,
        ready: true,
        connecting: false,
      ));
      controller.sessions.removeAt(1);
      expect(controller.activeSession, isNull);
      expect(activity(other).active, isFalse);
    });

    test('会话状态只通知对应服务，等数量替换仍更新标签索引', () {
      final controller = SessionController(engine: _FakeEngine());
      addTearDown(controller.onClose);
      controller.sessions.addAll([
        const Session(id: 'terminal', host: _host, phase: SessionPhase.ready),
        const Session(
          id: 'proxy',
          host: _host,
          kind: SessionKind.dynamicProxy,
          phase: SessionPhase.ready,
        ),
      ]);
      controller.activeSessionId.value = 'terminal';
      final initial = controller.tabs;
      final changed = <String>[];
      controller.addListenerId(
        SessionController.hostActivityUpdateId(_host.id, gateway: false),
        () => changed.add('host'),
      );
      controller.addListenerId(
        SessionController.hostActivityUpdateId(_host.id, gateway: true),
        () => changed.add('gateway'),
      );
      controller.sessions[0] = controller.sessions[0].copyWith(
        phase: SessionPhase.failed,
      );
      expect(controller.tabs, same(initial));
      expect(changed, ['host']);
      expect(controller.hostActivity(_host.id, gateway: false).ready, isFalse);
      expect(controller.hostActivity(_host.id, gateway: true).ready, isTrue);

      controller.sessions[0] = const Session(
        id: 'replacement',
        host: _host,
        phase: SessionPhase.ready,
      );
      expect(controller.tabById('terminal'), isNull);
      expect(controller.tabForSession('replacement')?.id, 'replacement');
      expect(controller.tabs.map((tab) => tab.id), ['replacement', 'proxy']);
    });

    test('会话地址使用实际登录用户名，失败重试保留用户名和原服务配置', () async {
      final host = _host.copyWith(username: 'configured', port: 2222);
      for (final kind in [SessionKind.terminal, SessionKind.fileTransfer]) {
        for (final credentials in const [
          SshCredentials.password('password-only', username: 'rocky'),
          SshCredentials.privateKey('test-key-only', username: 'rocky'),
          SshCredentials.password('password-only'),
        ]) {
          final engine = _FakeEngine(failuresBeforeSuccess: 1);
          final controller = SessionController(engine: engine);
          final username = credentials.username ?? host.username;
          final opening = controller.open(host, credentials, kind: kind);
          expect(controller.sessions.single.address, '$username@10.0.0.5:2222');
          final id = await opening;
          expect(controller.sessions.single.phase, SessionPhase.failed);
          expect(controller.sessions.single.address, '$username@10.0.0.5:2222');
          final retrying = controller.retry(id);
          expect(controller.sessions.single.loginUsername, username);
          await retrying;
          expect(controller.sessions.single.phase, SessionPhase.ready);
          expect(controller.sessions.single.address, '$username@10.0.0.5:2222');
          expect(controller.sessions.single.host, same(host));
          expect(host.username, 'configured');
          expect(engine.logins, everyElement(same(credentials)));
          await controller.close(id);
        }
      }
    });

    test('所选网关缺失或不匹配时首次连接和重试均不直连', () async {
      final engine = _FakeEngine();
      final controller = SessionController(engine: engine);
      final host = _host.copyWith(gatewayId: 'gateway');
      final id = await controller.open(host, _credentials);
      expect(controller.sessions.single.phase, SessionPhase.failed);
      await controller.retry(id);
      expect(engine.calls, 0);
      await controller.close(id);
      await controller.open(
        host,
        _credentials,
        gateway: const SshGateway(host: _host, credentials: _credentials),
      );
      expect(engine.calls, 0);
      await controller.closeActive();
    });

    test('网关传递给终端和文件传输，重试保留网关', () async {
      for (final kind in [SessionKind.terminal, SessionKind.fileTransfer]) {
        final engine = _FakeEngine(failuresBeforeSuccess: 1);
        final controller = SessionController(engine: engine);
        const gateway = SshGateway(
          host: Host(id: 'gateway', name: 'Jump', hostname: 'jump.test'),
          credentials: SshCredentials.password('gateway-only'),
        );
        final id = await controller.open(
          _host.copyWith(gatewayId: 'gateway'),
          _credentials,
          kind: kind,
          gateway: gateway,
        );
        expect(controller.sessions.single.phase, SessionPhase.failed);
        await controller.retry(id);
        expect(engine.gateways, [same(gateway), same(gateway)]);
        expect(controller.sessions.single.phase, SessionPhase.ready);
        expect(
          engine.created.single.shellStarts,
          kind == SessionKind.terminal ? 1 : 0,
        );
        await controller.close(id);
        expect(engine.created.single.closed, isTrue);
      }
    });

    testWidgets('首次确认超时不保存指纹或发送密码', (tester) async {
      final engine = _FakeEngine(hostKey: _key);
      final known = _KnownHosts();
      final controller = SessionController(engine: engine, knownHosts: known);
      final opening = controller.open(_host, _credentials);
      await tester.pump();
      expect(controller.sessions.single.phase, SessionPhase.hostKeyPending);
      await tester.pump(const Duration(minutes: 2));
      await opening;
      expect(engine.authentications, 0);
      expect(known.stored, isNull);
      expect(controller.sessions.single.phase, SessionPhase.failed);
    });

    test('首次连接确认前不认证，接受后保存指纹并认证', () async {
      final engine = _FakeEngine(hostKey: _key);
      final known = _KnownHosts();
      final controller = SessionController(engine: engine, knownHosts: known);
      final opening = controller.open(_host, _credentials);
      await _flush();

      final session = controller.sessions.single;
      expect(session.phase, SessionPhase.hostKeyPending);
      expect(session.hostKeyReview?.presented.fingerprint, _key.fingerprint);
      expect(engine.authentications, 0);
      controller.confirmHostKey(session.id, trust: true);
      await opening;

      expect(known.stored?.matches(_key), isTrue);
      expect(engine.authentications, 1);
      expect(controller.sessions.single.phase, SessionPhase.ready);
      await controller.closeActive();
    });

    test('可信指纹一致时直接认证，无需重复确认', () async {
      final engine = _FakeEngine(hostKey: _key);
      final known = _KnownHosts()..stored = _key;
      final controller = SessionController(engine: engine, knownHosts: known);
      await controller.open(_host, _credentials);

      expect(engine.authentications, 1);
      expect(controller.sessions.single.phase, SessionPhase.ready);
      await controller.closeActive();
    });

    test('指纹变更时即使调用确认也拒绝认证且保留原记录', () async {
      const changed = SshHostKey(
        hostname: '10.0.0.5',
        port: 22,
        keyType: 'ssh-ed25519',
        fingerprint: 'SHA256:changed',
      );
      final engine = _FakeEngine(hostKey: changed);
      final known = _KnownHosts()..stored = _key;
      final controller = SessionController(engine: engine, knownHosts: known);
      final opening = controller.open(_host, _credentials);
      await _flush();

      final session = controller.sessions.single;
      expect(session.hostKeyReview!.hasChanged, isTrue);
      controller.confirmHostKey(session.id, trust: true);
      await opening;

      expect(engine.authentications, 0);
      expect(known.stored?.fingerprint, _key.fingerprint);
      expect(controller.sessions.single.phase, SessionPhase.failed);
      expect(controller.sessions.single.error, contains('指纹已变更'));
      expect(controller.sessions.single.hostKeyFailure!.trusted, same(_key));
    });

    test('清除旧指纹后终端和 SFTP 均重新确认，保留类型、凭据及网关', () async {
      const login = SshCredentials.password('target-only', username: 'rocky');
      for (final kind in [SessionKind.terminal, SessionKind.fileTransfer]) {
        final engine = _FakeEngine(hostKey: _changedKey);
        final known = _KnownHosts()..stored = _key;
        final controller = SessionController(engine: engine, knownHosts: known);
        const gateway = SshGateway(
          host: Host(id: 'gateway', name: 'Jump', hostname: 'jump.test'),
          credentials: SshCredentials.password('gateway-only'),
        );
        final id = await _rejectChangedKey(
          controller,
          host: _host.copyWith(gatewayId: 'gateway'),
          credentials: login,
          kind: kind,
          gateway: gateway,
        );
        // 普通重试不删除记录，依旧拒绝变更的指纹。
        final ordinary = controller.retry(id);
        await _flush();
        controller.confirmHostKey(id, trust: false);
        await ordinary;
        expect(known.removed, isEmpty);
        final retrying = controller.clearHostKeyAndRetry(id);
        expect(controller.sessions.single.address, 'rocky@10.0.0.5');
        await _flush();
        expect(known.removed.single, same(_key));
        expect(known.stored, isNull);
        expect(engine.authentications, 0);
        expect(controller.sessions.single.phase, SessionPhase.hostKeyPending);
        expect(controller.sessions.single.hostKeyReview!.hasChanged, isFalse);
        controller.confirmHostKey(id, trust: true);
        await retrying;
        expect(engine.authentications, 1);
        expect(engine.gateways, everyElement(same(gateway)));
        expect(engine.logins, everyElement(same(login)));
        expect(controller.sessions.single.address, 'rocky@10.0.0.5');
        expect(known.stored!.matches(_changedKey), isTrue);
        expect(controller.sessions.single.kind, kind);
        expect(controller.sessions.single.hostKeyFailure, isNull);
        expect(
          engine.created.single.shellStarts,
          kind == SessionKind.terminal ? 1 : 0,
        );
        await controller.close(id);
      }
    });

    test('网关指纹变更清除实际网关端点，重试继续使用网关', () async {
      const gatewayKey = SshHostKey(
        hostname: 'jump.test',
        port: 2222,
        keyType: 'ssh-ed25519',
        fingerprint: 'SHA256:gateway-old',
      );
      const changedGatewayKey = SshHostKey(
        hostname: 'jump.test',
        port: 2222,
        keyType: 'ssh-ed25519',
        fingerprint: 'SHA256:gateway-new',
      );
      const gateway = SshGateway(
        host: Host(
          id: 'gateway',
          name: 'Jump',
          hostname: 'jump.test',
          port: 2222,
        ),
        credentials: SshCredentials.password('gateway-only'),
      );
      final engine = _FakeEngine(hostKey: changedGatewayKey);
      final known = _KnownHosts()..stored = gatewayKey;
      final controller = SessionController(engine: engine, knownHosts: known);
      final id = await _rejectChangedKey(
        controller,
        host: _host.copyWith(gatewayId: 'gateway'),
        gateway: gateway,
      );
      final retrying = controller.clearHostKeyAndRetry(id);
      await _flush();
      expect(known.removed.single, same(gatewayKey));
      expect(known.stored, isNull);
      expect(engine.gateways, [same(gateway), same(gateway)]);
      expect(engine.authentications, 0);
      controller.confirmHostKey(id, trust: true);
      await retrying;
      expect(known.stored, same(changedGatewayKey));
      await controller.close(id);
    });

    test('清除失败保留旧记录并显示错误，不开始新连接', () async {
      final engine = _FakeEngine(hostKey: _changedKey);
      final known = _KnownHosts()
        ..stored = _key
        ..failToRemove = true;
      final controller = SessionController(engine: engine, knownHosts: known);
      final id = await _rejectChangedKey(controller);
      await controller.clearHostKeyAndRetry(id);
      expect(known.stored, same(_key));
      expect(engine.calls, 1);
      expect(engine.authentications, 0);
      expect(controller.sessions.single.phase, SessionPhase.failed);
      expect(controller.sessions.single.error, '无法清除主机指纹，请重试');
      expect(controller.sessions.single.hostKeyFailure, isNotNull);
      await controller.close(id);
    });

    test('旧记录已被另一操作更新时不误删，不自动重连', () async {
      final engine = _FakeEngine(hostKey: _changedKey);
      final known = _KnownHosts()..stored = _key;
      final controller = SessionController(engine: engine, knownHosts: known);
      final id = await _rejectChangedKey(controller);
      known.stored = _changedKey;
      await controller.clearHostKeyAndRetry(id);
      expect(known.stored, same(_changedKey));
      expect(engine.calls, 1);
      expect(controller.sessions.single.error, '指纹记录已更新，请重试连接');
      await controller.retry(id);
      expect(engine.authentications, 1);
      await controller.close(id);
    });

    test('旧记录已被清除仍重新核验，拒绝新指纹不保存也不认证', () async {
      final engine = _FakeEngine(hostKey: _changedKey);
      final known = _KnownHosts()..stored = _key;
      final controller = SessionController(engine: engine, knownHosts: known);
      final id = await _rejectChangedKey(controller);
      known.stored = null;
      final retrying = controller.clearHostKeyAndRetry(id);
      await _flush();
      expect(controller.sessions.single.phase, SessionPhase.hostKeyPending);
      controller.confirmHostKey(id, trust: false);
      await retrying;
      expect(known.stored, isNull);
      expect(engine.authentications, 0);
      expect(controller.sessions.single.hostKeyFailure, isNull);
      await controller.close(id);
    });

    test('清除期间重复点击不并发，关闭标签后不会重新连接', () async {
      final engine = _FakeEngine(hostKey: _changedKey);
      final known = _KnownHosts()
        ..stored = _key
        ..removeGate = Completer<void>();
      final controller = SessionController(engine: engine, knownHosts: known);
      final id = await _rejectChangedKey(controller);
      final clearing = controller.clearHostKeyAndRetry(id);
      expect(controller.sessions.single.phase, SessionPhase.reconnecting);
      await controller.clearHostKeyAndRetry(id);
      await controller.retry(id);
      expect(known.removed, hasLength(1));
      await controller.close(id);
      known.removeGate!.complete();
      await clearing;
      expect(controller.sessions, isEmpty);
      expect(engine.calls, 1);
      expect(engine.authentications, 0);
    });

    test('首次信任发生并发冲突时保留冲突记录，提供定向清除信息', () async {
      final engine = _FakeEngine(hostKey: _key);
      final known = _KnownHosts()..trustConflict = _changedKey;
      final controller = SessionController(engine: engine, knownHosts: known);
      final opening = controller.open(_host, _credentials);
      await _flush();
      controller.confirmHostKey(controller.sessions.single.id, trust: true);
      final id = await opening;
      expect(engine.authentications, 0);
      expect(controller.sessions.single.error, '可信主机指纹已发生变化，已拒绝连接');
      expect(
        controller.sessions.single.hostKeyFailure!.trusted,
        same(_changedKey),
      );
      expect(known.stored, same(_changedKey));
      await controller.close(id);
    });

    test('取消首次确认不保存指纹也不认证', () async {
      final engine = _FakeEngine(hostKey: _key);
      final known = _KnownHosts();
      final controller = SessionController(engine: engine, knownHosts: known);
      final opening = controller.open(_host, _credentials);
      await _flush();
      controller.confirmHostKey(controller.sessions.single.id, trust: false);
      await opening;

      expect(engine.authentications, 0);
      expect(known.stored, isNull);
      expect(controller.sessions.single.phase, SessionPhase.failed);
    });

    test('待确认时关闭标签会结束等待且不认证', () async {
      final engine = _FakeEngine(hostKey: _key);
      final known = _KnownHosts();
      final controller = SessionController(engine: engine, knownHosts: known);
      final opening = controller.open(_host, _credentials);
      await _flush();
      await controller.closeActive();
      await opening;

      expect(engine.authentications, 0);
      expect(known.stored, isNull);
      expect(controller.sessions, isEmpty);
    });

    test('可信记录写入失败时不认证', () async {
      final engine = _FakeEngine(hostKey: _key);
      final known = _KnownHosts()..failToSave = true;
      final controller = SessionController(engine: engine, knownHosts: known);
      final opening = controller.open(_host, _credentials);
      await _flush();
      controller.confirmHostKey(controller.sessions.single.id, trust: true);
      await opening;

      expect(engine.authentications, 0);
      expect(controller.sessions.single.phase, SessionPhase.failed);
    });

    test('指纹放行后关闭标签仍会取消进行中的连接', () async {
      final engine = _FakeEngine(hostKey: _key, waitForCancellation: true);
      final known = _KnownHosts()..stored = _key;
      final controller = SessionController(engine: engine, knownHosts: known);
      final opening = controller.open(_host, _credentials);
      await _flush();
      expect(controller.sessions.single.phase, SessionPhase.authenticating);
      await controller.closeActive();
      await opening;
      expect(controller.sessions, isEmpty);
      expect(engine.authentications, 0);
    });

    test('并发首次确认不能覆盖另一个连接保存的密钥', () async {
      final engine = _FakeEngine(hostKey: _key);
      final known = _KnownHosts();
      final controller = SessionController(engine: engine, knownHosts: known);
      final opening = controller.open(_host, _credentials);
      await _flush();
      known.stored = const SshHostKey(
        hostname: '10.0.0.5',
        port: 22,
        keyType: 'ssh-ed25519',
        fingerprint: 'SHA256:other',
      );
      controller.confirmHostKey(controller.sessions.single.id, trust: true);
      await opening;

      expect(engine.authentications, 0);
      expect(known.stored?.fingerprint, 'SHA256:other');
      expect(controller.sessions.single.phase, SessionPhase.failed);
    });

    test('未配置可信记录仓库时拒绝真实校验流程', () async {
      final engine = _FakeEngine(hostKey: _key);
      final controller = SessionController(engine: engine);
      await controller.open(_host, _credentials);
      expect(engine.authentications, 0);
      expect(controller.sessions.single.phase, SessionPhase.failed);
    });

    test('连接成功后会话进入 ready、绑定终端并被激活', () async {
      final engine = _FakeEngine();
      final controller = SessionController(engine: engine);

      final id = await controller.open(_host, _credentials);

      final session = controller.sessions.single;
      expect(session.phase, SessionPhase.ready);
      expect(session.terminal, isNotNull);
      expect(controller.activeSessionId.value, id);
      expect(controller.activeSession?.host, _host);
    });

    test('终端输入被转发到引擎会话', () async {
      final engine = _FakeEngine();
      final controller = SessionController(engine: engine);
      await controller.open(_host, _credentials);

      controller.sessions.single.terminal!.onOutput!('ls\n');

      expect(engine.created.single.written, ['ls\n']);
    });

    test('原生会话使用 Rust 帧流、同步输入模式并在关闭时释放显示状态', () async {
      final engine = _FakeEngine(nativeTerminal: true);
      final controller = SessionController(engine: engine);
      addTearDown(controller.onClose);
      final id = await controller.open(_host, _credentials);
      final remote = engine.created.single as _NativeEngineSession;
      final terminal = controller.sessions.single.terminal!;
      expect(terminal, isA<Terminal>());
      expect(remote.shellStarts, 0);
      expect(remote.frameStarts, 1);
      expect(remote.initialSize, (80, 24));
      for (final frame in nativeTerminalFrames().take(3)) {
        remote.frames.add(frame);
      }
      await Future<void>.delayed(Duration.zero);
      expect(terminal.isUsingAltBuffer, isTrue);
      terminal.textInput('echo 中文\r');
      expect(controller.sendCommandToSession(id, 'pwd'), isTrue);
      expect(remote.written, ['echo 中文\r', '\x1b[200~pwd\x1b[201~\r']);
      terminal.resize(100, 30);
      expect(remote.resized.last, (100, 30));
      await controller.close(id);
      expect(remote.frames.hasListener, isFalse);
      expect(remote.closed, isTrue);
      expect(terminal.onOutput, isNull);
      expect(terminal.lines.length, 0);
    });

    test('原生帧流结束时保留已断开终端页签', () async {
      final engine = _FakeEngine(nativeTerminal: true);
      final controller = SessionController(engine: engine);
      addTearDown(controller.onClose);
      await controller.open(_host, _credentials);
      final remote = engine.created.single as _NativeEngineSession;
      await remote.frames.close();
      await Future<void>.delayed(Duration.zero);
      expect(controller.sessions.single.phase, SessionPhase.closed);
      expect(controller.sessions.single.engineSession, isNull);
      expect(remote.closed, isTrue);
    });

    test('整帧及同步监听器应用完成才 ack，确认完成前串行消费后续帧', () async {
      final engine = _FakeEngine(nativeTerminal: true);
      final controller = SessionController(engine: engine);
      addTearDown(controller.onClose);
      await controller.open(_host, _credentials);
      final remote = engine.created.single as _NativeEngineSession;
      final terminal = controller.sessions.single.terminal!;
      final fixture = TerminalFrameFixture();
      final first = _withFrameId(fixture.writeText('first'), 11);
      fixture.writeText(' second');
      final second = _withFrameId(fixture.setBracketedPaste(true), 12);
      final ack = Completer<void>();
      var applied = 0;
      terminal.addListener(() => applied++);
      remote.onAcknowledge = (frameId) async {
        expect(applied, frameId == 11 ? 1 : 2);
        expect(terminal.bracketedPasteMode, frameId == 12);
        expect(
          terminal.lines[0].getText(),
          frameId == 11 ? 'first' : 'first second',
        );
        if (frameId == 11) await ack.future;
      };

      // 没有挂载视图也应确认，后台页签不能依赖绘制回调。
      remote.frames
        ..add(first)
        ..add(second);
      await _flush();
      expect(remote.acknowledged, [11]);
      expect(applied, 1);
      expect(terminal.lines[0].getText(), 'first');

      ack.complete();
      await _flush();
      expect(remote.acknowledged, [11, 12]);
      expect(applied, 2);
      await controller.close(controller.sessions.single.id);
    });

    test('帧应用失败不 ack，并关闭对应原生会话', () async {
      final engine = _FakeEngine(nativeTerminal: true);
      final controller = SessionController(engine: engine);
      addTearDown(controller.onClose);
      await controller.open(_host, _credentials);
      final remote = engine.created.single as _NativeEngineSession;
      controller.sessions.single.terminal!.addListener(
        () => throw StateError('frame application failed'),
      );

      remote.frames.add(
        _withFrameId(TerminalFrameFixture().writeText('output'), 21),
      );
      await _flush();
      expect(remote.acknowledged, isEmpty);
      expect(controller.sessions.single.phase, SessionPhase.closed);
      expect(remote.closed, isTrue);
    });

    test('ack 失败关闭对应原生会话并接住异步错误', () async {
      final engine = _FakeEngine(nativeTerminal: true);
      final controller = SessionController(engine: engine);
      addTearDown(controller.onClose);
      await controller.open(_host, _credentials);
      final remote = engine.created.single as _NativeEngineSession;
      remote.onAcknowledge = (_) async => throw StateError('ack failed');
      remote.frames.add(
        _withFrameId(TerminalFrameFixture().writeText('output'), 31),
      );
      await _flush();
      expect(remote.acknowledged, [31]);
      expect(controller.sessions.single.phase, SessionPhase.closed);
      expect(remote.closed, isTrue);
    });

    test('同步监听器关闭终端后不再 ack', () async {
      final engine = _FakeEngine(nativeTerminal: true);
      final controller = SessionController(engine: engine);
      addTearDown(controller.onClose);
      final id = await controller.open(_host, _credentials);
      final remote = engine.created.single as _NativeEngineSession;
      controller.sessions.single.terminal!.addListener(
        () => unawaited(controller.close(id)),
      );
      remote.frames.add(
        _withFrameId(TerminalFrameFixture().writeText('exit'), 41),
      );
      await _flush();
      expect(remote.acknowledged, isEmpty);
      expect(controller.sessions, isEmpty);
      expect(remote.closed, isTrue);
    });

    test('末帧应用和确认完成后才处理流结束', () async {
      final engine = _FakeEngine(nativeTerminal: true);
      final controller = SessionController(engine: engine);
      addTearDown(controller.onClose);
      await controller.open(_host, _credentials);
      final remote = engine.created.single as _NativeEngineSession;
      final ack = Completer<void>();
      remote.onAcknowledge = (_) => ack.future;
      remote.frames.add(
        _withFrameId(TerminalFrameFixture().writeText('last output'), 51),
      );
      final ended = remote.frames.close();
      await _flush();
      expect(remote.acknowledged, [51]);
      expect(
        controller.sessions.single.terminal!.lines[0].getText(),
        'last output',
      );
      expect(remote.closed, isFalse);

      ack.complete();
      await ended;
      await _flush();
      expect(controller.sessions.single.phase, SessionPhase.closed);
      expect(
        controller.sessions.single.terminal!.lines[0].getText(),
        'last output',
      );
      expect(remote.closed, isTrue);
    });

    test('ack 未返回也能关闭，排队帧及迟到 ack 错误不影响新终端', () async {
      final engine = _FakeEngine(nativeTerminal: true);
      final controller = SessionController(engine: engine);
      addTearDown(controller.onClose);
      final id = await controller.open(_host, _credentials);
      final remote = engine.created.single as _NativeEngineSession;
      final terminal = controller.sessions.single.terminal!;
      final ack = Completer<void>();
      remote.onAcknowledge = (_) => ack.future;
      final fixture = TerminalFrameFixture();
      remote.frames
        ..add(_withFrameId(fixture.writeText('first'), 61))
        ..add(_withFrameId(fixture.writeText(' queued'), 62));
      await _flush();
      expect(remote.acknowledged, [61]);

      await controller.close(id).timeout(const Duration(seconds: 1));
      expect(remote.closed, isTrue);
      expect(remote.frames.hasListener, isFalse);
      expect(terminal.isDisposed, isTrue);
      final replacement = await controller.open(_host, _credentials);
      ack.completeError(StateError('late ack failure'));
      await _flush();
      expect(remote.acknowledged, [61]);
      expect(terminal.lines.length, 0);
      expect(controller.sessions.single.id, replacement);
      expect(controller.sessions.single.phase, SessionPhase.ready);
    });

    test('命令只发送到指定 SSH 终端，传输和转发不能接收命令', () async {
      final engine = _FakeEngine();
      final controller = SessionController(engine: engine);
      addTearDown(controller.onClose);
      final first = await controller.open(_host, _credentials);
      await controller.open(_host, _credentials);
      final transfer = await controller.open(
        _host,
        _credentials,
        kind: SessionKind.fileTransfer,
      );
      final forward = controller.openGlobalPortForward();
      expect(controller.canSendCommandToSession(first), isTrue);
      expect(controller.sendCommandToSession(first, 'pwd'), isTrue);
      for (final id in [transfer, forward]) {
        expect(controller.canSendCommandToSession(id), isFalse);
        expect(controller.sendCommandToSession(id, 'pwd'), isFalse);
      }
      expect(engine.created[0].written, ['pwd\r']);
      expect(engine.created[1].written, isEmpty);
      expect(engine.created[2].written, isEmpty);
      expect(controller.activeSessionId.value, forward);
    });

    test('多行命令保留缩进和 heredoc，并适配目标终端的粘贴模式', () async {
      final engine = _FakeEngine();
      final controller = SessionController(engine: engine);
      addTearDown(controller.onClose);
      final first = await controller.open(_host, _credentials);
      final second = await controller.open(_host, _credentials);
      controller.sessions[1].terminal!.setBracketedPaste(true);
      const command = "cat <<'EOF'\r\n  hello\rworld\r\nEOF";
      expect(controller.sendCommandToSession(first, command), isTrue);
      expect(controller.sendCommandToSession(second, command), isTrue);
      expect(engine.created[0].written, ["cat <<'EOF'\r  hello\rworld\rEOF\r"]);
      expect(engine.created[1].written, [
        "\x1b[200~cat <<'EOF'\n  hello\nworld\nEOF\x1b[201~\r",
      ]);
      expect(controller.sendCommandToSession(first, 'pwd\n'), isTrue);
      expect(engine.created[0].written.last, 'pwd\r');
    });

    test('发送命令时拒绝过渡、关闭或写入失败的会话', () async {
      final engine = _FakeEngine();
      final controller = SessionController(engine: engine);
      addTearDown(controller.onClose);
      final closed = await controller.open(_host, _credentials);
      final unavailable = await controller.open(_host, _credentials);
      final broken = await controller.open(_host, _credentials);
      await controller.close(closed);
      engine.created[2].failWrites = true;
      expect(controller.sendCommandToSession(closed, 'whoami'), isFalse);
      expect(controller.sendCommandToSession(broken, 'whoami'), isFalse);
      for (final phase in SessionPhase.values.where(
        (phase) => phase != SessionPhase.ready,
      )) {
        controller.sessions[0] = controller.sessions[0].copyWith(phase: phase);
        expect(controller.sendCommandToSession(unavailable, 'whoami'), isFalse);
      }
      expect(engine.created.expand((session) => session.written), isEmpty);
    });

    test('空白命令、无目标以及已销毁控制器不写入终端', () async {
      final engine = _FakeEngine();
      final controller = SessionController(engine: engine);
      final id = await controller.open(_host, _credentials);
      expect(controller.sendCommandToSession(id, ' \r\n '), isFalse);
      expect(controller.sendCommandToSession('missing', 'pwd'), isFalse);
      controller.onClose();
      expect(controller.sendCommandToSession(id, 'pwd'), isFalse);
      expect(engine.created.single.written, isEmpty);
    });

    testWidgets('终端首次布局及窗口缩放同步完整视口的行列数', (tester) async {
      tester.view.physicalSize = const Size(800, 600);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(() {
        Get.reset();
        Get.locale = null;
        Get.fallbackLocale = null;
        Get.clearTranslations();
      });
      final engine = _FakeEngine();
      await tester.pumpWidget(
        PagaShellApp(
          binding: InMemoryBinding(sshEngine: engine),
          platform: TargetPlatform.macOS,
        ),
      );
      await tester.pumpAndSettle();
      final controller = Get.find<SessionController>();
      await controller.open(_host, _credentials);
      final terminal = controller.sessions.single.terminal!;
      final remote = engine.created.single;
      expect(remote.initialSize, (80, 24));

      final dimensions = <(int, int)>[];
      for (final size in [
        const Size(800, 600),
        const Size(1600, 1000),
        const Size(800, 600),
      ]) {
        tester.view.physicalSize = size;
        await tester.pumpAndSettle();
        final view = find.byType(TerminalView);
        final render = tester.state<TerminalViewState>(view).renderTerminal;
        // TerminalView 的外层 padding 已从 render.size 中扣除；渲染器
        // 只再扣除 MediaQuery 的安全区域，避免重复减去内边距。
        final safePadding = MediaQuery.paddingOf(tester.element(view));
        final expected = (
          render.size.width ~/ render.cellSize.width,
          (render.size.height - safePadding.vertical) ~/ render.cellSize.height,
        );
        expect((terminal.viewWidth, terminal.viewHeight), expected);
        expect(remote.resized.last, expected);
        dimensions.add(expected);
      }
      expect(dimensions[1].$1, greaterThan(dimensions[0].$1));
      expect(dimensions[1].$2, greaterThan(dimensions[0].$2));
      expect(dimensions[2], dimensions[0]);
      expect(tester.takeException(), isNull);
      await tester.runAsync(controller.closeActive);
    });

    test('文件传输会话独立连接且不启动 shell，不影响默认终端聚焦策略', () async {
      final engine = _FakeEngine();
      final controller = SessionController(engine: engine);
      await controller.open(
        _host,
        _credentials,
        kind: SessionKind.fileTransfer,
      );
      final session = controller.sessions.single;
      expect(session.kind, SessionKind.fileTransfer);
      expect(session.phase, SessionPhase.ready);
      expect(session.terminal, isNull);
      expect(session.engineSession, isNotNull);
      expect(engine.created.single.shellStarts, 0);
      expect(controller.focusExisting(_host.id), isFalse);
      await controller.closeActive();
      expect(engine.created.single.closed, isTrue);
    });

    test('从分屏终端打开文件传输复用实际登录凭据和网关，不启动 shell', () async {
      final engine = _FakeEngine();
      final controller = SessionController(engine: engine);
      const credentials = SshCredentials.password(
        'session-only',
        username: 'rocky',
      );
      const gateway = SshGateway(
        host: Host(id: 'gateway', name: 'Jump', hostname: 'jump.test'),
        credentials: SshCredentials.password('gateway-only'),
      );
      final host = _host.copyWith(username: 'configured', gatewayId: 'gateway');
      final terminal = await controller.open(
        host,
        credentials,
        gateway: gateway,
      );
      final split = (await controller.splitTerminal(
        terminal,
        SessionSplitAxis.vertical,
      ))!;
      expect(controller.canOpenFileTransfer(split), isTrue);
      final transfer = (await controller.openFileTransfer(split))!;
      final session = controller.activeSession!;
      expect(session.id, transfer);
      expect(session.kind, SessionKind.fileTransfer);
      expect(session.host, same(host));
      expect(session.loginUsername, 'rocky');
      expect(session.phase, SessionPhase.ready);
      expect(session.terminal, isNull);
      expect(engine.logins, everyElement(same(credentials)));
      expect(engine.gateways, everyElement(same(gateway)));
      expect(engine.created.map((session) => session.shellStarts), [1, 1, 0]);
      expect(controller.tabs, hasLength(2));
      expect(controller.tabs.first.sessionIds, [terminal, split]);
      await controller.closeAll();
    });

    test('左栏复用已登录服务的凭据和网关，连接生命周期跟随文件标签', () async {
      final engine = _FakeEngine();
      final controller = SessionController(engine: engine);
      addTearDown(controller.onClose);
      const login = SshCredentials.password('session-only', username: 'alice');
      const gateway = SshGateway(
        host: Host(id: 'gw', name: 'Jump', hostname: 'jump.test'),
        credentials: SshCredentials.password('gateway-only'),
      );
      const db = Host(
        id: 'db',
        name: 'DB',
        hostname: 'db.test',
        gatewayId: 'gw',
      );
      final terminal = await controller.open(db, login, gateway: gateway);
      final owner = await controller.open(
        _host,
        _credentials,
        kind: SessionKind.fileTransfer,
      );
      Future<FileTransferPeer?> select(Host host) =>
          controller.openFileTransferPeer(
            owner,
            host,
            prepare: () => fail('不应重新要求凭据'),
            review: (_) async => false,
          );
      expect(await select(_host), isNull);
      expect(await select(db.copyWith(serviceType: ServiceType.rdp)), isNull);
      expect(await select(db.copyWith(moshEnabled: true)), isNull);
      final peer = (await select(db))!;
      final initial = engine.created.last;
      expect(peer.session, same(initial));
      expect(await select(db), same(peer));
      expect(engine.logins.last, same(login));
      expect(engine.gateways.last, same(gateway));
      expect(engine.created, hasLength(3));
      expect(initial.shellStarts, 0);
      expect(controller.activeSessionId.value, owner);
      await controller.close(terminal);
      expect(initial.closed, isFalse);
      expect(controller.sessions, hasLength(1));
      await expectLater(
        select(db.copyWith(hostname: 'other.test')),
        throwsA(isA<SshEngineException>()),
      );
      await peer.connect((_) async => false, reconnect: true);
      expect(initial.closed, isTrue);
      expect(engine.created.last.closed, isFalse);
      expect(engine.logins.last, same(login));
      expect(engine.gateways.last, same(gateway));
      await controller.close(owner);
      expect(engine.created.every((entry) => entry.closed), isTrue);
    });

    test('左栏独立核验首次指纹，拒绝变更指纹，右栏仍保持就绪', () async {
      final engine = _FakeEngine(hostKey: _key);
      final known = _KnownHosts()..stored = _key;
      final controller = SessionController(engine: engine, knownHosts: known);
      addTearDown(controller.onClose);
      final owner = await controller.open(
        _host,
        _credentials,
        kind: SessionKind.fileTransfer,
      );
      const host = Host(id: 'db', name: 'db', hostname: 'db.test');
      final reviews = <HostKeyReview>[];
      Future<bool> review(HostKeyReview value) async {
        reviews.add(value);
        return true;
      }

      Future<FileTransferPeer?> select() => controller.openFileTransferPeer(
        owner,
        host,
        prepare: () async =>
            (host: host, credentials: _credentials, gateway: null),
        review: review,
      );
      known.stored = _changedKey;
      await expectLater(select(), throwsA(isA<SshEngineException>()));
      expect(reviews.single.hasChanged, isTrue);
      expect(engine.authentications, 1);
      expect(known.stored, same(_changedKey));
      expect(controller.activeSession!.phase, SessionPhase.ready);
      known.stored = null;
      expect(await select(), isNotNull);
      expect(reviews.last.hasChanged, isFalse);
      expect(known.stored, same(_key));
      expect(engine.authentications, 2);
      await controller.closeAll();
    });

    test('左栏登录未结束关闭标签，不留下迟到的 SSH 连接', () async {
      final engine = _FakeEngine();
      final controller = SessionController(engine: engine);
      addTearDown(controller.onClose);
      final owner = await controller.open(
        _host,
        _credentials,
        kind: SessionKind.fileTransfer,
      );
      const host = Host(id: 'db', name: 'db', hostname: 'db.test');
      final gate = engine.connectGate = Completer<void>();
      final opening = controller.openFileTransferPeer(
        owner,
        host,
        prepare: () async =>
            (host: host, credentials: _credentials, gateway: null),
        review: (_) async => true,
      );
      final rejected = expectLater(opening, throwsA(isA<SshEngineException>()));
      await _flush();
      final closing = controller.close(owner);
      await _flush();
      gate.complete();
      await rejected;
      await closing;
      expect(controller.sessions, isEmpty);
      expect(engine.created, hasLength(2));
      expect(engine.created.every((entry) => entry.closed), isTrue);
    });

    test('终端重复打开文件传输聚焦连接中的原标签', () async {
      final engine = _FakeEngine();
      final controller = SessionController(engine: engine);
      final terminal = await controller.open(_host, _credentials);
      final gate = engine.connectGate = Completer<void>();
      final opening = controller.openFileTransfer(terminal);
      final transfer = controller.activeSessionId.value!;
      expect(controller.activeSession!.phase, SessionPhase.connecting);
      controller.activate(terminal);
      expect(await controller.openFileTransfer(terminal), transfer);
      expect(controller.activeSessionId.value, transfer);
      expect(controller.sessions, hasLength(2));
      expect(engine.logins, hasLength(2));
      gate.complete();
      expect(await opening, transfer);
      expect(engine.created, hasLength(2));
      await controller.closeAll();
    });

    test('未就绪终端不能新建文件传输，已有传输标签仍可聚焦', () async {
      final engine = _FakeEngine(failuresBeforeSuccess: 1);
      final controller = SessionController(engine: engine);
      final terminal = await controller.open(_host, _credentials);
      expect(controller.canOpenFileTransfer(terminal), isFalse);
      expect(await controller.openFileTransfer(terminal), isNull);
      expect(await controller.openFileTransfer('missing'), isNull);
      final transfer = await controller.open(
        _host,
        _credentials,
        kind: SessionKind.fileTransfer,
      );
      expect(controller.canOpenFileTransfer(transfer), isFalse);
      expect(await controller.openFileTransfer(transfer), isNull);
      controller.activate(terminal);
      expect(controller.canOpenFileTransfer(terminal), isTrue);
      expect(await controller.openFileTransfer(terminal), transfer);
      expect(engine.calls, 2);
      await controller.closeAll();
    });

    test('文件传输连接重试保留标签类型', () async {
      final engine = _FakeEngine(failuresBeforeSuccess: 1);
      final controller = SessionController(engine: engine);
      final id = await controller.open(
        _host,
        _credentials,
        kind: SessionKind.fileTransfer,
      );
      await controller.retry(id);
      expect(controller.sessions.single.kind, SessionKind.fileTransfer);
      expect(controller.sessions.single.phase, SessionPhase.ready);
      expect(engine.created.single.shellStarts, 0);
      await controller.closeActive();
    });

    test('文件传输刷新重连等待旧连接关闭、保留凭据网关且重复调用去重', () async {
      final known = _KnownHosts()..stored = _key;
      final engine = _FakeEngine(hostKey: _key);
      final controller = SessionController(engine: engine, knownHosts: known);
      await controller.open(_host, _credentials);
      final terminal = engine.created.single;
      final closed = Completer<void>();
      engine.nextCloseGate = closed;
      const login = SshCredentials.password('secret', username: 'deploy');
      const gateway = SshGateway(
        host: Host(id: 'gw', name: 'gateway', hostname: 'gateway.test'),
        credentials: _credentials,
      );
      final id = await controller.open(
        _host.copyWith(gatewayId: 'gw'),
        login,
        gateway: gateway,
        kind: SessionKind.fileTransfer,
      );
      final previous = engine.created.last;
      final reconnect = controller.reconnectFileTransfer(id);
      expect(controller.reconnectFileTransfer(id), same(reconnect));
      await _flush();
      expect(previous.closes, 1);
      expect(engine.created, hasLength(2));
      expect(controller.activeSession!.phase, SessionPhase.reconnecting);
      closed.complete();
      final replacement = await reconnect;
      expect(engine.created, hasLength(3));
      expect(replacement, same(engine.created.last));
      expect(controller.activeSession!.id, id);
      expect(controller.activeSession!.phase, SessionPhase.ready);
      expect(controller.activeSession!.loginUsername, 'deploy');
      expect(engine.logins.last, same(login));
      expect(engine.gateways.last, same(gateway));
      expect(engine.authentications, 3);
      expect(engine.created.last.shellStarts, 0);
      expect(terminal.closed, isFalse);
      await controller.closeAll();
    });

    test('文件传输重连失败停止尝试，可再次手动重连；关闭标签释放迟到连接', () async {
      final engine = _FakeEngine();
      final controller = SessionController(engine: engine);
      final id = await controller.open(
        _host,
        _credentials,
        kind: SessionKind.fileTransfer,
      );
      engine.nextConnectionFailure = const SshEngineException('网络不可用');
      await expectLater(
        controller.reconnectFileTransfer(id),
        throwsA(isA<SshEngineException>()),
      );
      expect(controller.activeSession!.phase, SessionPhase.failed);
      expect(controller.activeSession!.error, '网络不可用');
      expect(engine.logins, hasLength(2));
      await controller.reconnectFileTransfer(id);
      expect(controller.activeSession!.phase, SessionPhase.ready);
      final gate = engine.connectGate = Completer<void>();
      final reconnect = controller.reconnectFileTransfer(id);
      await _flush();
      await controller.close(id);
      gate.complete();
      await expectLater(reconnect, throwsA(isA<SshEngineException>()));
      expect(controller.sessions, isEmpty);
      expect(engine.created.last.closed, isTrue);
    });

    test('同主机终端退出保留文件传输标签与连接', () async {
      final engine = _FakeEngine();
      final controller = SessionController(engine: engine);
      final terminalId = await controller.open(_host, _credentials);
      final transferId = await controller.open(
        _host,
        _credentials,
        kind: SessionKind.fileTransfer,
      );
      expect(engine.created, hasLength(2));
      await engine.created.first._output.close();
      await _flush();
      expect(controller.sessions.first.phase, SessionPhase.closed);
      expect(controller.activeSessionId.value, transferId);
      expect(engine.created.last.closed, isFalse);
      await controller.closeActive();
      await controller.close(terminalId);
    });

    test('关闭文件传输标签取消该连接的在途任务', () async {
      final engine = _FakeEngine();
      final transfers = TransferController();
      final controller = SessionController(
        engine: engine,
        transfers: transfers,
      );
      final otherId = await controller.open(
        _host,
        _credentials,
        kind: SessionKind.fileTransfer,
      );
      final id = await controller.open(
        _host,
        _credentials,
        kind: SessionKind.fileTransfer,
      );
      final other = transfers.startDownload(
        sessionId: otherId,
        engineSession: engine.created.first,
        remotePath: '/b.txt',
        localPath: '/tmp/b.txt',
      );
      final task = transfers.startDownload(
        sessionId: id,
        engineSession: engine.created.last,
        remotePath: '/a.txt',
        localPath: '/tmp/a.txt',
      );
      await controller.close(id);
      expect(task.status.value, TransferStatus.cancelled);
      expect(engine.created.last.closed, isTrue);
      // 标签关闭后其传输记录一并移除，其他标签的任务不受影响。
      expect(transfers.tasks, [other]);
      await controller.close(otherId);
      transfers.onClose();
    });

    test('引擎抛错时会话进入 failed 并携带原因', () async {
      final controller = SessionController(
        engine: _FakeEngine(failuresBeforeSuccess: 99),
      );

      await controller.open(_host, _credentials);

      final session = controller.sessions.single;
      expect(session.phase, SessionPhase.failed);
      expect(session.error, '认证失败');
    });

    test('未知连接异常显示通用提示，不回显本地路径和平台原文', () async {
      final controller = SessionController(
        engine: _FakeEngine(
          connectionFailure: StateError(
            '/Users/test/private/session.sock: platform failure',
          ),
        ),
      );
      final id = await controller.open(_host, _credentials);
      expect(controller.sessions.single.phase, SessionPhase.failed);
      expect(controller.sessions.single.error, '连接失败，请检查连接配置和网络后重试');
      await controller.close(id);
    });

    test('启用断开自动关闭时，初次认证失败仍可用原凭据重试', () async {
      final controller = SessionController(
        engine: _FakeEngine(failuresBeforeSuccess: 1),
        shouldCloseTerminalOnDisconnect: () => true,
      );
      final id = await controller.open(_host, _credentials);
      expect(controller.sessions.single.phase, SessionPhase.failed);

      await controller.retry(id);

      expect(controller.sessions.single.phase, SessionPhase.ready);
      await controller.close(id);
    });

    test('ready 会话只响应显式重连，保留同一个标签', () async {
      final engine = _FakeEngine();
      final controller = SessionController(engine: engine);
      final id = await controller.open(_host, _credentials);

      await controller.retry(id);

      expect(engine.calls, 1);
      final first = engine.created.single;
      await controller.reconnect(id);
      expect(engine.calls, 2);
      expect(first.closed, isTrue);
      expect(controller.sessions.single.id, id);
      expect(controller.sessions.single.phase, SessionPhase.ready);
      await controller.close(id);
    });

    test('SSH shell 结束后释放连接并保留只读终端', () async {
      final engine = _FakeEngine();
      final controller = SessionController(engine: engine);
      final id = await controller.open(_host, _credentials);
      final terminal = controller.sessions.single.terminal!;

      await engine.created.single._output.close();
      await Future<void>.delayed(Duration.zero);

      final closed = controller.sessions.single;
      expect(closed.phase, SessionPhase.closed);
      expect(closed.terminal, same(terminal));
      expect(terminal.isDisposed, isFalse);
      expect(terminal.onOutput, isNull);
      expect(closed.engineSession, isNull);
      expect(engine.created.single.closed, isTrue);
      expect(controller.activeSessionId.value, id);
      await controller.close(id);
      expect(terminal.isDisposed, isTrue);
    });

    test('断开后保留激活标签，手动关闭才激活邻位', () async {
      final engine = _FakeEngine();
      final controller = SessionController(engine: engine);
      const other = Host(id: 'h2', name: 'db-01', hostname: '10.0.0.6');

      final first = await controller.open(_host, _credentials);
      final second = await controller.open(other, _credentials);

      // 断开第二个（当前激活）标签的 shell。
      await engine.created[1]._output.close();
      await Future<void>.delayed(Duration.zero);

      expect(controller.activeSessionId.value, second);
      expect(controller.sessions.last.phase, SessionPhase.closed);

      await controller.close(second);
      expect(controller.sessions.single.id, first);
      expect(controller.activeSessionId.value, first);
    });

    test('自动关闭处理 SSH 流错误和正常退出，最后一个窗格断开后才关闭标签', () async {
      final engine = _FakeEngine();
      final controller = SessionController(
        engine: engine,
        shouldCloseTerminalOnDisconnect: () => true,
      );
      addTearDown(controller.closeAll);
      final neighbor = await controller.open(_host, _credentials);
      final first = await controller.open(_host, _credentials);
      final split = (await controller.splitTerminal(
        first,
        SessionSplitAxis.horizontal,
      ))!;
      final splitTerminal = controller.activeSession!.terminal!;
      final splitConnection = engine.created[2];
      expect(controller.activeSessionId.value, split);
      controller.toggleInputSync(first);
      expect(controller.isInputSyncEnabled(first), isTrue);

      splitConnection._output.addError(const SshEngineException('连接已断开'));
      await Future<void>.delayed(Duration.zero);
      expect(controller.tabById(first)!.sessionIds, [first]);
      expect(controller.activeSessionId.value, first);
      expect(controller.isInputSyncEnabled(first), isFalse);
      expect(splitTerminal.isDisposed, isTrue);
      expect(splitConnection.closes, 1);

      final lastConnection = engine.created[1];
      await lastConnection._output.close();
      await Future<void>.delayed(Duration.zero);
      expect(controller.tabById(first), isNull);
      expect(controller.sessions.single.id, neighbor);
      expect(controller.activeSessionId.value, neighbor);
      expect(lastConnection.closes, 1);
      expect(engine.created.first.closes, 0);
    });

    test('同步填入按各窗格粘贴模式编码，多行指令先检查所有目标', () async {
      final engine = _FakeEngine();
      final controller = SessionController(engine: engine);
      addTearDown(controller.closeAll);
      await controller.open(_host, _credentials);
      final first = await controller.open(_host, _credentials);
      final focused = (await controller.splitTerminal(
        first,
        SessionSplitAxis.horizontal,
      ))!;
      final [background, sibling, source] = engine.created;
      final sourceTerminal = controller.activeSession!.terminal!;
      sourceTerminal.applyFrame(
        source._terminalFixture!.setBracketedPaste(true),
      );
      controller.toggleInputSync(controller.activeTabId!);
      final siblingTerminal = controller.sessions
          .firstWhere((session) => session.id == first)
          .terminal!;

      const multiline = 'echo one\necho two';
      expect(
        controller.insertTextToSession(focused, multiline, syncInput: true),
        TerminalInsertResult.requiresBracketedPaste,
      );
      expect(source.written, isEmpty);
      expect(sibling.written, isEmpty);

      expect(
        controller.insertTextToSession(focused, 'pwd\n', syncInput: true),
        TerminalInsertResult.inserted,
      );
      expect(source.written, ['\x1b[200~pwd\x1b[201~']);
      expect(sibling.written, ['pwd']);

      siblingTerminal.applyFrame(
        sibling._terminalFixture!.setBracketedPaste(true),
      );
      expect(
        controller.insertTextToSession(focused, multiline, syncInput: true),
        TerminalInsertResult.inserted,
      );
      const wrapped = '\x1b[200~$multiline\x1b[201~';
      expect(source.written.last, wrapped);
      expect(sibling.written.last, wrapped);
      expect(background.written, isEmpty);
    });

    test('insertTextToSession 支持直接执行并按括号粘贴模式原子发送回车', () async {
      final engine = _FakeEngine();
      final controller = SessionController(engine: engine);
      addTearDown(controller.closeAll);
      final id = await controller.open(_host, _credentials);
      final session = engine.created.single;
      final terminal = controller.activeSession!.terminal!;

      expect(
        controller.insertTextToSession(id, 'ls -la\n', execute: true),
        TerminalInsertResult.inserted,
      );
      expect(session.written, ['ls -la\r']);

      terminal.applyFrame(session._terminalFixture!.setBracketedPaste(true));
      expect(
        controller.insertTextToSession(id, 'echo 1\necho 2', execute: true),
        TerminalInsertResult.inserted,
      );
      expect(session.written.last, '\x1b[200~echo 1\necho 2\x1b[201~\r');

      expect(
        controller.insertTextToSession(id, 'bad\x1b[201~', execute: true),
        TerminalInsertResult.invalidText,
      );
      expect(session.written.length, 2);
    });

    test('关闭当前激活标签时激活邻位标签，并释放引擎会话', () async {
      final engine = _FakeEngine();
      final controller = SessionController(engine: engine);

      final first = await controller.open(_host, _credentials);
      final second = await controller.open(
        _host.copyWith(name: 'web-02'),
        _credentials,
      );
      expect(controller.activeSessionId.value, second);

      await controller.close(second);

      expect(controller.sessions.single.id, first);
      expect(controller.activeSessionId.value, first);
      expect(engine.created[1].closed, isTrue);
    });

    test('排序保留当前会话、终端和连接，关闭时按新顺序激活邻项', () async {
      final engine = _FakeEngine();
      final controller = SessionController(engine: engine);
      final first = await controller.open(_host, _credentials);
      final second = await controller.open(_host, _credentials);
      final third = await controller.open(_host, _credentials);
      final before = controller.sessions.toList();
      controller.activate(first);

      controller.reorder([third, first, second]);

      expect(controller.sessions, [
        same(before[2]),
        same(before[0]),
        same(before[1]),
      ]);
      expect(controller.activeSessionId.value, first);
      expect(controller.activeSession!.terminal, same(before[0].terminal));
      expect(engine.calls, 3);
      expect(engine.created.every((session) => !session.closed), isTrue);
      await controller.close(first);
      expect(controller.activeSessionId.value, second);
      expect(controller.sessions.map((session) => session.id), [third, second]);
      await controller.closeAll();
    });

    test('旧排序快照忽略已关闭和重复的标签，保留最新会话及新增标签', () async {
      final engine = _FakeEngine();
      final controller = SessionController(engine: engine);
      final first = await controller.open(_host, _credentials);
      final second = await controller.open(_host, _credentials);
      final third = await controller.open(_host, _credentials);
      final updated = controller.sessions.last.copyWith(
        host: _host.copyWith(name: 'updated'),
      );
      controller.sessions[2] = updated;
      await controller.close(first);
      final added = await controller.open(_host, _credentials);

      controller.reorder([third, third, first, 'missing', second]);

      expect(controller.sessions.map((session) => session.id), [
        third,
        second,
        added,
      ]);
      expect(controller.sessions.first, same(updated));
      expect(controller.activeSessionId.value, added);
      expect(engine.calls, 4);
      expect(
        engine.created.skip(1).every((session) => !session.closed),
        isTrue,
      );
      await controller.closeAll();
    });

    group('容器终端', () {
      test('新标签复用实际登录和网关，输入、尺寸与关闭相互独立', () async {
        final engine = _FakeEngine();
        final controller = SessionController(engine: engine);
        const credentials = SshCredentials.password(
          'temporary',
          username: 'rocky',
        );
        const gateway = SshGateway(
          host: Host(id: 'jump', name: 'jump', hostname: 'jump.test'),
          credentials: SshCredentials.password('jump-only'),
        );
        final host = _host.copyWith(gatewayId: gateway.host.id);
        final hostId = await controller.open(
          host,
          credentials,
          gateway: gateway,
        );
        final resource = dockerResource();
        final id = (await controller.openDockerTerminal(hostId, resource))!;
        final container = controller.activeSession!;
        expect(container.kind, SessionKind.containerTerminal);
        expect(controller.tabs.map((tab) => tab.sessionIds), [
          [hostId],
          [id],
        ]);
        expect(container.title, '${resource.name} · ${host.name}');
        expect(
          container.dockerTarget,
          DockerTerminalTarget(id: resource.id, name: resource.name),
        );
        expect(container.address, 'rocky@10.0.0.5');
        expect(engine.logins, [same(credentials), same(credentials)]);
        expect(engine.gateways, [same(gateway), same(gateway)]);
        expect(engine.created.first.dockerShellStarts, isEmpty);
        expect(engine.created.last.dockerShellStarts, [container.dockerTarget]);
        container.terminal!.textInput('echo 中文\r\x03');
        container.terminal!.resize(100, 30);
        expect(engine.created.first.written, isEmpty);
        expect(engine.created.last.written, ['echo 中文\r\x03']);
        expect(engine.created.last.resized.last, (100, 30));
        await engine.created.last._output.close();
        await _flush();
        expect(controller.sessions.single.id, hostId);
        expect(controller.sessions.single.phase, SessionPhase.ready);
        expect(engine.created.last.closes, 1);
        expect(engine.created.first.closed, isFalse);
        await controller.closeAll();
      });

      test('容器分屏保留目标，禁止宿主 SFTP，主机查找排除容器标签', () async {
        final engine = _FakeEngine();
        final controller = SessionController(engine: engine);
        final hostId = await controller.open(_host, _credentials);
        final id = (await controller.openDockerTerminal(
          hostId,
          dockerResource(),
        ))!;
        final pane = (await controller.splitTerminal(
          id,
          SessionSplitAxis.vertical,
        ))!;
        final target = controller.activeSession!.dockerTarget;
        expect(controller.tabs, hasLength(2));
        expect(controller.tabForSession(id)!.sessionIds, [id, pane]);
        expect(engine.created.last.dockerShellStarts, [target]);
        expect(controller.canOpenFileTransfer(id), isFalse);
        expect(await controller.openFileTransfer(pane), isNull);
        expect(controller.findByHost(_host.id)!.id, hostId);
        await controller.close(hostId);
        expect(controller.findByHost(_host.id), isNull);
        expect(controller.focusExisting(_host.id), isFalse);
        await controller.close(id);
        expect(engine.created.last.closed, isFalse);
        await controller.closeAll();
      });

      test('停止容器、无效 ID 和其他资源不会建立连接', () async {
        final engine = _FakeEngine();
        final controller = SessionController(engine: engine);
        final id = await controller.open(_host, _credentials);
        for (final resource in [
          dockerResource(fields: {DockerField.state: 'exited'}),
          dockerResource(id: r'$(id)'),
          dockerResource(kind: DockerResourceKind.image),
        ]) {
          expect(await controller.openDockerTerminal(id, resource), isNull);
        }
        expect(engine.created, hasLength(1));
        await controller.closeAll();
      });

      for (final synchronous in [false, true]) {
        test('启动失败保留可重试标签，等待旧连接清理（同步=$synchronous）', () async {
          final engine = _FakeEngine();
          final controller = SessionController(engine: engine);
          final hostId = await controller.open(_host, _credentials);
          final cleanup = Completer<void>();
          engine
            ..nextDockerShellFailure = const SshEngineException(
              '容器中未找到可用的 bash 或 sh',
            )
            ..nextDockerShellThrows = synchronous
            ..nextCloseGate = cleanup;
          final opening = controller.openDockerTerminal(
            hostId,
            dockerResource(),
          );
          await _flush();
          final failed = controller.sessions.last;
          expect(failed.phase, SessionPhase.failed);
          expect(failed.error, '容器中未找到可用的 bash 或 sh');
          expect(failed.terminal!.isDisposed, isTrue);
          expect(controller.sessions.first.phase, SessionPhase.ready);
          final retry = controller.retry(failed.id);
          await _flush();
          expect(engine.created, hasLength(2));
          cleanup.complete();
          expect(await opening, failed.id);
          await retry;
          expect(engine.created, hasLength(3));
          expect(engine.created[1].closes, 1);
          expect(controller.activeSession!.phase, SessionPhase.ready);
          expect(controller.activeSession!.dockerTarget, failed.dockerTarget);
          expect(engine.created.last.dockerShellStarts, [failed.dockerTarget]);
          await controller.closeAll();
          expect(engine.created[1].closes, 1);
        });
      }

      test('连续启动失败后可再次重试成功，每次释放旧连接', () async {
        final engine = _FakeEngine();
        final controller = SessionController(engine: engine);
        final hostId = await controller.open(_host, _credentials);
        engine.nextDockerShellFailure = const SshEngineException(
          '容器中未找到可用的 bash 或 sh',
        );
        final id = (await controller.openDockerTerminal(
          hostId,
          dockerResource(),
        ))!;
        await _flush();
        for (var attempt = 0; attempt < 2; attempt++) {
          expect(controller.activeSession!.phase, SessionPhase.failed);
          expect(engine.created.last.closes, 1);
          if (attempt == 0) {
            engine.nextDockerShellFailure = const SshEngineException(
              '容器中未找到可用的 bash 或 sh',
            );
          }
          await controller.retry(id).timeout(const Duration(seconds: 1));
          await _flush();
        }
        expect(controller.activeSession!.phase, SessionPhase.ready);
        expect(engine.created.skip(1).map((session) => session.closes), [
          1,
          1,
          0,
        ]);
        await controller.closeAll();
      });

      test('连接期间关闭容器标签，迟到的连接被回收且不启动 shell', () async {
        final engine = _FakeEngine();
        final controller = SessionController(engine: engine);
        final hostId = await controller.open(_host, _credentials);
        final gate = engine.connectGate = Completer<void>();
        final opening = controller.openDockerTerminal(hostId, dockerResource());
        await _flush();
        final id = controller.sessions.last.id;
        await controller.close(id);
        gate.complete();
        await opening;
        expect(engine.created.last.closed, isTrue);
        expect(engine.created.last.dockerShellStarts, isEmpty);
        expect(controller.sessions.single.id, hostId);
        await controller.closeAll();
      });

      test('容器屏幕应用完成后才 ACK，关闭不会放行排队帧', () async {
        final engine = _FakeEngine(nativeTerminal: true);
        final controller = SessionController(engine: engine);
        final hostId = await controller.open(_host, _credentials);
        final id = (await controller.openDockerTerminal(
          hostId,
          dockerResource(),
        ))!;
        final remote = engine.created.last as _NativeEngineSession;
        final terminal = controller.activeSession!.terminal!;
        final ack = Completer<void>();
        remote.onAcknowledge = (_) {
          expect(terminal.lines[0].getText(), 'container');
          return ack.future;
        };
        final fixture = TerminalFrameFixture();
        remote.frames
          ..add(_withFrameId(fixture.writeText('container'), 71))
          ..add(_withFrameId(fixture.writeText(' queued'), 72));
        await _flush();
        expect(remote.acknowledged, [71]);
        await controller.close(id);
        ack.complete();
        await _flush();
        expect(remote.acknowledged, [71]);
        expect(controller.sessions.single.id, hostId);
        await controller.closeAll();
      });
    });

    group('终端分屏', () {
      test('同一标签建立独立连接并复用实际用户名、临时凭据和网关', () async {
        final engine = _FakeEngine();
        final controller = SessionController(engine: engine);
        const credentials = SshCredentials.password(
          'temporary',
          username: 'rocky',
        );
        const gateway = SshGateway(
          host: Host(id: 'jump', name: 'jump', hostname: 'jump.test'),
          credentials: SshCredentials.password('jump-only'),
        );
        final host = _host.copyWith(gatewayId: gateway.host.id);
        final first = await controller.open(
          host,
          credentials,
          gateway: gateway,
        );
        final original = controller.activeSession!;
        final second = (await controller.splitTerminal(
          first,
          SessionSplitAxis.horizontal,
        ))!;

        expect(controller.tabs, hasLength(1));
        expect(controller.tabs.single.id, first);
        expect(controller.tabs.single.sessionIds, [first, second]);
        expect(controller.activeTabId, first);
        expect(controller.activeSessionId.value, second);
        expect(controller.activeSession!.address, 'rocky@10.0.0.5');
        expect(
          controller.activeSession!.terminal,
          isNot(same(original.terminal)),
        );
        expect(
          controller.activeSession!.engineSession,
          isNot(same(original.engineSession)),
        );
        expect(engine.logins, [same(credentials), same(credentials)]);
        expect(engine.gateways, [same(gateway), same(gateway)]);
        expect(engine.created.map((session) => session.shellStarts), [1, 1]);
        controller.activeSession!.terminal!.textInput('pwd\r');
        expect(engine.created.first.written, isEmpty);
        expect(engine.created.last.written, ['pwd\r']);
        await controller.closeAll();
      });

      test('左右和上下可嵌套，激活窗格保留标签身份与布局', () async {
        final controller = SessionController(engine: _FakeEngine());
        final first = await controller.open(_host, _credentials);
        final second = (await controller.splitTerminal(
          first,
          SessionSplitAxis.horizontal,
        ))!;
        final third = (await controller.splitTerminal(
          first,
          SessionSplitAxis.vertical,
        ))!;
        final layout = controller.tabs.single.layout as SessionSplit;
        expect(layout.axis, SessionSplitAxis.horizontal);
        expect(layout.second, SessionPane(second));
        final nested = layout.first as SessionSplit;
        expect(nested.axis, SessionSplitAxis.vertical);
        expect(nested.sessionIds, [first, third]);
        expect(controller.tabs.single.sessionIds, [first, third, second]);
        expect(controller.sessions.map((session) => session.id), [
          first,
          third,
          second,
        ]);

        controller.activate(second);
        expect(controller.activeTabId, first);
        expect(controller.tabs.single.selectedSessionId, second);
        expect(controller.tabs.single.layout, same(layout));
        await controller.open(_host, _credentials);
        controller.activateTab(first);
        expect(controller.activeSessionId.value, second);
        final other = await controller.open(
          const Host(id: 'other', name: 'other', hostname: 'other.test'),
          _credentials,
        );
        expect(controller.activeSessionId.value, other);
        expect(controller.focusExisting(_host.id), isTrue);
        expect(controller.activeSessionId.value, second);
        await controller.closeAll();
      });

      test('关闭首个窗格只释放该连接，保留标签 ID 后仍能关闭整个标签', () async {
        final engine = _FakeEngine();
        final controller = SessionController(engine: engine);
        final first = await controller.open(_host, _credentials);
        final second = (await controller.splitTerminal(
          first,
          SessionSplitAxis.horizontal,
        ))!;
        final third = (await controller.splitTerminal(
          second,
          SessionSplitAxis.vertical,
        ))!;
        controller.activate(first);

        await controller.close(first);
        expect(controller.tabs.single.id, first);
        expect(controller.tabs.single.sessionIds, [second, third]);
        expect(controller.activeTabId, first);
        expect(controller.activeSessionId.value, second);
        expect(engine.created.map((session) => session.closed), [
          true,
          false,
          false,
        ]);
        await controller.requestTabClose([
          first,
        ], confirm: (_) async => fail('SSH 标签不需要关闭确认'));
        expect(controller.tabs, isEmpty);
        expect(controller.sessions, isEmpty);
        expect(engine.created.every((session) => session.closed), isTrue);
      });

      test('标签排序移动完整分屏组，关闭其他标签保留完整组', () async {
        final engine = _FakeEngine();
        final controller = SessionController(engine: engine);
        final first = await controller.open(_host, _credentials);
        final firstPane = (await controller.splitTerminal(
          first,
          SessionSplitAxis.horizontal,
        ))!;
        final second = await controller.open(_host, _credentials);
        final secondPane = (await controller.splitTerminal(
          second,
          SessionSplitAxis.vertical,
        ))!;
        final third = await controller.open(_host, _credentials);
        controller.reorder([third, second, first]);
        expect(controller.tabs.map((tab) => tab.id), [third, second, first]);
        expect(controller.sessions.map((session) => session.id), [
          third,
          second,
          secondPane,
          first,
          firstPane,
        ]);
        expect(controller.activeSessionId.value, third);
        await controller.requestTabClose(
          [firstPane, secondPane, third],
          keepSessionId: second,
          confirm: (_) async => fail('SSH 标签不需要关闭确认'),
        );
        expect(controller.tabs.single.id, second);
        expect(controller.tabs.single.sessionIds, [second, secondPane]);
        expect(controller.activeSessionId.value, secondPane);
        final other = await controller.open(_host, _credentials);
        await controller.closeOthers(secondPane);
        expect(controller.tabs.single.sessionIds, [second, secondPane]);
        expect(
          controller.sessions.any((session) => session.id == other),
          isFalse,
        );
        await controller.closeActive();
        expect(controller.tabs, isEmpty);
        expect(engine.created.every((session) => session.closed), isTrue);
      });

      test('SFTP、已关闭和失败的会话不能分屏', () async {
        final engine = _FakeEngine();
        final controller = SessionController(engine: engine);
        final files = await controller.open(
          _host,
          _credentials,
          kind: SessionKind.fileTransfer,
        );
        expect(
          await controller.splitTerminal(files, SessionSplitAxis.horizontal),
          isNull,
        );
        final terminal = await controller.open(_host, _credentials);
        controller.sessions[1] = controller.sessions[1].copyWith(
          phase: SessionPhase.failed,
        );
        expect(
          await controller.splitTerminal(terminal, SessionSplitAxis.vertical),
          isNull,
        );
        await controller.close(terminal);
        expect(
          await controller.splitTerminal(terminal, SessionSplitAxis.horizontal),
          isNull,
        );
        expect(engine.created, hasLength(2));
        await controller.closeAll();
      });

      test('新窗格连接失败不影响原终端，关闭失败窗格合并布局', () async {
        final engine = _FakeEngine();
        final controller = SessionController(engine: engine);
        final first = await controller.open(_host, _credentials);
        final terminal = controller.activeSession!.terminal;
        engine.nextConnectionFailure = const SshEngineException('认证失败');
        final failed = (await controller.splitTerminal(
          first,
          SessionSplitAxis.horizontal,
        ))!;
        expect(controller.activeSession!.phase, SessionPhase.failed);
        expect(controller.tabs.single.sessionIds, [first, failed]);
        expect(engine.created.single.closed, isFalse);
        await controller.close(failed);
        expect(controller.tabs.single.layout, SessionPane(first));
        expect(controller.activeSession!.terminal, same(terminal));
        expect(controller.activeSession!.phase, SessionPhase.ready);
        await controller.closeAll();
      });

      test('连接中关闭新窗格后，迟到连接会释放且不重新插入布局', () async {
        final engine = _FakeEngine();
        final controller = SessionController(engine: engine);
        final first = await controller.open(_host, _credentials);
        final gate = Completer<void>();
        engine.connectGate = gate;
        final opening = controller.splitTerminal(
          first,
          SessionSplitAxis.horizontal,
        );
        final pending = controller.tabs.single.selectedSessionId;
        expect(controller.canSplitTerminal(pending), isFalse);
        await controller.close(pending);
        expect(controller.tabs.single.layout, SessionPane(first));
        gate.complete();
        expect(await opening, pending);
        expect(controller.sessions.single.id, first);
        expect(engine.created.map((session) => session.closed), [false, true]);
        expect(engine.created.last.shellStarts, 0);
        await controller.closeAll();
      });
    });

    test('focusExisting：已有标签则聚焦并返回 true，无则返回 false', () async {
      final controller = SessionController(engine: _FakeEngine());
      const other = Host(id: 'h2', name: 'db-01', hostname: '10.0.0.6');

      final first = await controller.open(_host, _credentials);
      await controller.open(other, _credentials);
      expect(controller.activeSessionId.value, isNot(first));

      expect(controller.focusExisting(_host.id), isTrue);
      expect(controller.activeSessionId.value, first);
      expect(controller.focusExisting('h-missing'), isFalse);
    });

    test('同一主机可通过 open 多开会话，findByHost 返回首个', () async {
      final controller = SessionController(engine: _FakeEngine());

      final first = await controller.open(_host, _credentials);
      final second = await controller.open(_host, _credentials);

      expect(controller.sessions.length, 2);
      expect(second, isNot(first));
      expect(controller.findByHost(_host.id)?.id, first);
    });

    test('批量关闭仅确认运行中的动态代理（端口转发中心不阻断关页签），取消保留全部标签，确认只关闭请求快照', () async {
      final controller = SessionController(engine: _FakeEngine());
      final initial = [
        const Session(id: 'terminal', host: _host, phase: SessionPhase.ready),
        const Session(
          id: 'ready-proxy',
          host: _host,
          kind: SessionKind.dynamicProxy,
          phase: SessionPhase.ready,
        ),
        const Session(
          id: 'starting-proxy',
          host: _host,
          kind: SessionKind.dynamicProxy,
        ),
        const Session(
          id: 'forward-center',
          host: _host,
          kind: SessionKind.portForward,
          phase: SessionPhase.closed,
        ),
        const Session(
          id: 'failed-proxy',
          host: _host,
          kind: SessionKind.dynamicProxy,
          phase: SessionPhase.failed,
        ),
      ];
      controller.sessions.addAll(initial);
      controller.activate('terminal');
      var confirmations = 0;
      await controller.requestTabClose(
        [...initial.map((s) => s.id), 'ready-proxy', 'missing'],
        confirm: (running) async {
          confirmations++;
          expect(running.map((s) => s.id), ['ready-proxy', 'starting-proxy']);
          return false;
        },
      );
      expect(controller.sessions, initial);
      expect(controller.activeSessionId.value, 'terminal');
      final decision = Completer<bool>();
      final closing = controller.requestTabClose(
        controller.sessions.map((s) => s.id),
        confirm: (_) {
          confirmations++;
          return decision.future;
        },
      );
      controller.sessions.add(
        const Session(id: 'added', host: _host, phase: SessionPhase.failed),
      );
      decision.complete(true);
      await closing;
      expect(confirmations, 2);
      expect(controller.sessions.single.id, 'added');
      var prompted = false;
      await controller.requestTabClose(
        ['added'],
        confirm: (_) async {
          prompted = true;
          return false;
        },
      );
      expect(prompted, isFalse);
      expect(controller.sessions, isEmpty);
      controller.onClose();
    });

    test('设置是单例本地标签，允许深链、关闭和重开，不发起连接', () async {
      final controller = SessionController(engine: _FakeEngine());
      addTearDown(controller.onClose);
      final forwardId = controller.openGlobalPortForward();
      final proxyId = controller.openGlobalDynamicProxy();
      final id = controller.openSettings(tab: SettingsTab.ai);
      expect(id, SessionController.settingsSessionId);
      final snapshot = controller.activeSession!;
      expect(snapshot.kind, SessionKind.settings);
      expect(controller.settingsTab.value, SettingsTab.ai);
      expect(controller.canRetry(id), isFalse);
      expect(controller.canReconnect(id), isFalse);
      expect(controller.canSplitTerminal(id), isFalse);
      expect(controller.recentHostIds, isEmpty);

      controller.activate(forwardId);
      expect(controller.openSettings(), id);
      expect(controller.activeSession, same(snapshot));
      expect(controller.settingsTab.value, SettingsTab.ai);
      expect(controller.openSettings(tab: SettingsTab.proxy), id);
      expect(controller.settingsTab.value, SettingsTab.proxy);
      expect(controller.sessions.where((s) => s.kind == SessionKind.settings), [
        snapshot,
      ]);
      await expectLater(
        controller.open(
          _host,
          const SshCredentials.password('fixture'),
          kind: SessionKind.settings,
        ),
        throwsArgumentError,
      );

      await controller.requestTabClose([
        id,
      ], confirm: (_) async => fail('设置标签无需关闭确认'));
      expect(controller.sessions.map((s) => s.id), [forwardId, proxyId]);
      expect(controller.openSettings(), id);
      expect(controller.settingsTab.value, SettingsTab.general);
    });

    test('关闭其他标签确认后激活保留项，保留项消失则不继续关闭', () async {
      final controller = SessionController(engine: _FakeEngine());
      const keep = Session(id: 'keep', host: _host, phase: SessionPhase.closed);
      const runningProxy = Session(
        id: 'running-proxy',
        host: _host,
        kind: SessionKind.dynamicProxy,
        phase: SessionPhase.ready,
      );
      controller.sessions.addAll([keep, runningProxy]);
      controller.activate(runningProxy.id);
      await controller.requestTabClose(
        [runningProxy.id],
        keepSessionId: 'missing',
        confirm: (_) async => fail('保留项不存在时不应确认'),
      );
      expect(controller.sessions, [keep, runningProxy]);
      await controller.requestTabClose(
        [runningProxy.id],
        keepSessionId: keep.id,
        confirm: (_) async {
          await controller.close(keep.id);
          return true;
        },
      );
      expect(controller.sessions, [runningProxy]);
      controller.sessions.add(keep);
      await controller.requestTabClose(
        [runningProxy.id],
        keepSessionId: keep.id,
        confirm: (_) async => false,
      );
      expect(controller.activeSessionId.value, runningProxy.id);
      await controller.requestTabClose(
        [keep.id, runningProxy.id],
        keepSessionId: keep.id,
        confirm: (_) async => true,
      );
      expect(controller.sessions, [keep]);
      expect(controller.activeSessionId.value, keep.id);
      await controller.closeAll();
      controller.onClose();
    });

    test('一个终端清理未完成时，其他终端和文件传输标签仍能关闭', () async {
      final engine = _FakeEngine();
      final controller = SessionController(engine: engine);
      final first = await controller.open(_host, _credentials);
      final second = await controller.open(_host, _credentials);
      final files = await controller.open(
        _host,
        _credentials,
        kind: SessionKind.fileTransfer,
      );
      final gate = Completer<void>();
      engine.created.first.closeGate = gate;
      Future<bool> confirm(List<Session> _) async => fail('普通页签不应弹出确认');
      final firstClose = controller.requestTabClose([first], confirm: confirm);
      await _flush();
      final secondClose = controller.requestTabClose([
        second,
      ], confirm: confirm);
      final filesClose = controller.requestTabClose([files], confirm: confirm);
      try {
        await _flush();
        expect(controller.sessions, isEmpty);
        expect(engine.created.first.closed, isFalse);
        expect(engine.created.skip(1).every((s) => s.closed), isTrue);
      } finally {
        gate.complete();
        await Future.wait([firstClose, secondClose, filesClose]);
        await controller.closeAll();
        controller.onClose();
      }
    });

    test('终端输出取消需要断开时，先发出断开再等待取消完成', () async {
      final engine = _FakeEngine();
      final controller = SessionController(engine: engine);
      final id = await controller.open(_host, _credentials);
      final session = engine.created.single;
      final cancellation = Completer<void>();
      session.outputCancelGate = cancellation;
      session._output.onCancel = () => cancellation.future;
      final closing = controller.close(id);
      try {
        await _flush();
        expect(session.closed, isTrue);
        expect(cancellation.isCompleted, isTrue);
      } finally {
        if (!cancellation.isCompleted) cancellation.complete();
        await closing;
        controller.onClose();
      }
    });

    test('不同运行页签的关闭分别确认，取消一个不影响另一个', () async {
      final controller = SessionController(engine: _FakeEngine());
      controller.sessions.addAll([
        const Session(
          id: 'first',
          host: _host,
          kind: SessionKind.dynamicProxy,
          phase: SessionPhase.ready,
        ),
        const Session(
          id: 'second',
          host: _host,
          kind: SessionKind.dynamicProxy,
          phase: SessionPhase.ready,
        ),
      ]);
      final firstDecision = Completer<bool>();
      final secondDecision = Completer<bool>();
      final confirmations = <String>[];
      final firstClose = controller.requestTabClose(
        ['first'],
        confirm: (running) {
          confirmations.add(running.single.id);
          return firstDecision.future;
        },
      );
      final secondClose = controller.requestTabClose(
        ['second'],
        confirm: (running) {
          confirmations.add(running.single.id);
          return secondDecision.future;
        },
      );
      try {
        await _flush();
        expect(confirmations, ['first']);
        firstDecision.complete(true);
        await _flush();
        expect(confirmations, ['first', 'second']);
        secondDecision.complete(false);
        await Future.wait([firstClose, secondClose]);
        expect(controller.sessions.single.id, 'second');
        await controller.requestTabClose([
          'second',
        ], confirm: (_) async => true);
        expect(controller.sessions, isEmpty);
      } finally {
        if (!firstDecision.isCompleted) firstDecision.complete(false);
        if (!secondDecision.isCompleted) secondDecision.complete(false);
        await Future.wait([firstClose, secondClose]);
        await controller.closeAll();
        controller.onClose();
      }
    });

    test('并发 close 同一会话不抛错且标签立即消失', () async {
      final engine = _FakeEngine();
      final controller = SessionController(engine: engine);
      final id = await controller.open(_host, _credentials);

      // 点击 ✕ 与断线自动关闭可能同时触发。
      final both = Future.wait([controller.close(id), controller.close(id)]);
      // 列表同步移除，无需等待底层清理完成。
      expect(controller.sessions, isEmpty);
      await both;

      expect(engine.created.single.closed, isTrue);
      expect(controller.activeSessionId.value, isNull);
    });

    test('插入分屏、重排和批量移除仅发布完整的会话顺序', () async {
      final engine = _FakeEngine();
      final controller = SessionController(engine: engine);
      addTearDown(controller.onClose);
      final a = await controller.open(_host, _credentials);
      final b = await controller.open(_host, _credentials);
      final c = await controller.open(_host, _credentials);
      final d = await controller.open(_host, _credentials);
      final snapshots = <List<String>>[];
      final changes = controller.sessions.listen((sessions) {
        final ids = sessions.map((s) => s.id).toList();
        if (snapshots.isEmpty || !listEquals(snapshots.last, ids)) {
          snapshots.add(ids);
        }
      });
      addTearDown(changes.cancel);
      final split = (await controller.splitTerminal(
        b,
        SessionSplitAxis.horizontal,
      ))!;
      controller.reorder([a, b, d, c]);
      controller.activate(split);
      await controller.requestTabClose([
        d,
        b,
        split,
        d,
        'missing',
      ], confirm: (_) async => fail('普通终端无需确认'));
      expect(snapshots, [
        [a, b, split, c, d],
        [a, b, split, d, c],
        [a, c],
      ]);
      expect(controller.activeSessionId.value, c);
      expect(controller.tabs.map((t) => t.id), [a, c]);
      expect(controller.hostActivity(_host.id, gateway: false).count, 2);
      expect(engine.created.map((s) => s.closes), [0, 1, 0, 1, 1]);
      await controller.closeAll();
    });

    test('批量关闭只通知一次，退出仍等待每个被移除的连接', () async {
      final engine = _FakeEngine();
      final controller = SessionController(engine: engine);
      addTearDown(controller.onClose);
      for (var i = 0; i < 5; i++) {
        await controller.open(_host, _credentials);
      }
      final gate = Completer<void>();
      engine.created[2].closeGate = gate;
      final notifications = <int>[];
      final changes = controller.sessions.listen(
        (list) => notifications.add(list.length),
      );
      addTearDown(changes.cancel);
      final closing = controller.closeAll();
      var exited = false;
      final exit = controller.closeForExit().then((_) => exited = true);
      try {
        expect(notifications, [0]);
        expect(controller.activeSessionId.value, isNull);
        await _flush();
        expect(exited, isFalse);
        expect(controller.pendingCloseSteps, {SessionCloseStep.connection});
        expect(engine.created.map((s) => s.closes), everyElement(1));
        expect(engine.created.last.closed, isTrue);
      } finally {
        gate.complete();
        await closing;
        await exit;
      }
      expect(exited, isTrue);
      expect(controller.pendingCloseSteps, isEmpty);
    });

    test('并发关闭多个标签不因索引过期而崩溃', () async {
      final engine = _FakeEngine();
      final controller = SessionController(engine: engine);
      const db = Host(id: 'h2', name: 'db-01', hostname: '10.0.0.6');
      const cache = Host(id: 'h3', name: 'redis-01', hostname: '10.0.0.7');

      final a = await controller.open(_host, _credentials);
      final b = await controller.open(db, _credentials);
      final c = await controller.open(cache, _credentials);

      await Future.wait([
        controller.close(a),
        controller.close(b),
        controller.close(c),
      ]);

      expect(controller.sessions, isEmpty);
      expect(controller.activeSessionId.value, isNull);
      expect(engine.created.every((s) => s.closed), isTrue);
    });

    test('引擎侧已断开导致 close 抛错时，标签仍被移除且不上抛', () async {
      final engine = _FakeEngine(throwOnSessionClose: true);
      final controller = SessionController(engine: engine);
      final id = await controller.open(_host, _credentials);

      await controller.close(id); // 不应向调用方抛错。

      expect(controller.sessions, isEmpty);
    });

    test('关闭其他标签保留并激活指定标签，释放其他终端和传输连接', () async {
      final engine = _FakeEngine();
      final controller = SessionController(engine: engine);
      await controller.open(_host, _credentials);
      final keep = await controller.open(
        _host,
        _credentials,
        kind: SessionKind.fileTransfer,
      );
      await controller.open(
        _host,
        _credentials,
        kind: SessionKind.fileTransfer,
      );
      expect(controller.activeSessionId.value, isNot(keep));

      final closing = controller.closeOthers(keep);
      expect(controller.sessions.single.id, keep);
      expect(controller.activeSessionId.value, keep);
      await closing;

      expect(engine.created[0].closed, isTrue);
      expect(engine.created[1].closed, isFalse);
      expect(engine.created[2].closed, isTrue);
      await controller.closeAll();
    });

    test('关闭其他标签时保留项已消失则不关闭任何标签', () async {
      final engine = _FakeEngine();
      final controller = SessionController(engine: engine);
      final first = await controller.open(_host, _credentials);
      final second = await controller.open(_host, _credentials);

      await controller.closeOthers('missing');

      expect(controller.sessions.map((s) => s.id), [first, second]);
      expect(controller.activeSessionId.value, second);
      expect(engine.created.every((s) => !s.closed), isTrue);
      await controller.closeAll();
    });

    test('关闭全部标签取消传输、释放所有连接并清空激活会话，可重复调用', () async {
      final engine = _FakeEngine(throwOnSessionClose: true);
      final transfers = TransferController();
      final controller = SessionController(
        engine: engine,
        transfers: transfers,
      );
      await controller.open(_host, _credentials);
      final transfer = await controller.open(
        _host,
        _credentials,
        kind: SessionKind.fileTransfer,
      );
      await controller.open(_host, _credentials);
      final task = transfers.startDownload(
        sessionId: transfer,
        engineSession: engine.created[1],
        remotePath: '/a.txt',
        localPath: '/tmp/a.txt',
      );

      final closing = controller.closeAll();
      expect(controller.sessions, isEmpty);
      expect(controller.activeSessionId.value, isNull);
      await closing;

      expect(controller.sessions, isEmpty);
      expect(controller.activeSessionId.value, isNull);
      expect(controller.activeSession, isNull);
      expect(task.status.value, TransferStatus.cancelled);
      expect(engine.created.every((s) => s.closed), isTrue);
      await controller.closeAll();
      transfers.onClose();
    });
  });
}
