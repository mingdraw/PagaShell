import 'dart:async';

import 'package:flutter/services.dart' show MethodChannel;
import 'package:flutter_test/flutter_test.dart';
import 'package:pagashell/domain/entities/host.dart';
import 'package:pagashell/domain/entities/proxy_config.dart';
import 'package:pagashell/domain/rdp/rdp_engine.dart';
import 'package:pagashell/domain/rdp/rdp_preferences.dart';
import 'package:pagashell/domain/ssh/agent_ops.dart';
import 'package:pagashell/domain/ssh/ssh_engine.dart';
import 'package:pagashell/infrastructure/ssh/rust_ssh_engine.dart';
import 'package:pagashell/src/rust/api/agent_ops.dart' as agent_ops;
import 'package:pagashell/src/rust/api/desktop.dart';
import 'package:pagashell/src/rust/api/page.dart';
import 'package:pagashell/src/rust/api/ssh.dart';
import 'package:pagashell/src/rust/api/vnc.dart' show VncInputEvent;
import 'package:pagashell/src/rust/frb_generated.dart';

class _MultiHopRustApi extends RustLibApi {
  int _nextSessionId = 100;
  final events = <String>[];
  final disconnectedSsh = <int>[];
  final disconnectedDesktop = <int>[];
  final disconnectedVnc = <int>[];
  final vncAudio = <bool>[];
  final vncAudioChanges = <(int, bool)>[];
  final stoppedProxies = <int>[];
  final inputs = <(int, bool, int, int, int, int)>[];
  Completer<int>? proxyStart;
  Completer<void>? stallNextViaGateway;
  Stream<agent_ops.SshExecEvent>? nextExecStream;

  @override
  Future<SshHandshake> crateApiSshSshHandshake({
    required String host,
    required int port,
  }) async {
    final id = ++_nextSessionId;
    events.add('ssh:$host:$port->$id');
    return SshHandshake(
      sessionId: id,
      keyType: 'ed25519',
      fingerprint: 'fp-$id',
    );
  }

  @override
  Future<SshHandshake> crateApiSshSshHandshakeViaGateway({
    required String host,
    required int port,
    required int gatewayId,
  }) async {
    final gate = stallNextViaGateway;
    if (gate != null) {
      stallNextViaGateway = null;
      await gate.future;
    }
    final id = ++_nextSessionId;
    events.add('viaSsh($gatewayId):$host:$port->$id');
    return SshHandshake(
      sessionId: id,
      keyType: 'ed25519',
      fingerprint: 'fp-$id',
    );
  }

  @override
  Future<SshHandshake> crateApiSshSshHandshakeViaPage({
    required String host,
    required int port,
    required PageGateway gateway,
  }) async {
    final id = ++_nextSessionId;
    events.add(
      'viaPage(${gateway.serverHost}:${gateway.clientId}):$host:$port->$id',
    );
    return SshHandshake(
      sessionId: id,
      keyType: 'ed25519',
      fingerprint: 'fp-$id',
    );
  }

  @override
  Future<int> crateApiSshSshAuthenticate({
    required int sessionId,
    required String expectedFingerprint,
    required String username,
    required String password,
  }) async {
    events.add('auth($sessionId:$username)');
    return sessionId;
  }

  @override
  Future<int> crateApiSshSshAuthenticateAgent({
    required int sessionId,
    required String expectedFingerprint,
    required String username,
    String? endpoint,
    String? keyFingerprint,
  }) async {
    events.add('agentAuth($sessionId:$username:$endpoint)');
    return sessionId;
  }

  @override
  Stream<agent_ops.SshExecEvent> crateApiAgentOpsSshExecStream({
    required int sessionId,
    required int execId,
    required String command,
    required int timeoutSecs,
  }) {
    events.add('execStream($sessionId:$execId:$command)');
    return nextExecStream ?? const Stream<agent_ops.SshExecEvent>.empty();
  }

  @override
  Future<void> crateApiAgentOpsSshExecCancel({
    required int sessionId,
    required int execId,
  }) async {
    events.add('execCancel($sessionId:$execId)');
  }

  @override
  Future<void> crateApiSshSshDisconnect({required int sessionId}) async {
    disconnectedSsh.add(sessionId);
    events.add('sshDisconnect($sessionId)');
  }

  @override
  Future<int> crateApiProxyProxyStart({
    required String configJson,
    int? sshGatewayId,
    PageGateway? pageGateway,
  }) async {
    events.add('proxyStart(ssh=$sshGatewayId,page=${pageGateway?.clientId})');
    if (proxyStart case final delay?) return delay.future;
    return 700;
  }

  @override
  Future<void> crateApiProxyProxyStop({required int proxyId}) async {
    stoppedProxies.add(proxyId);
    events.add('proxyStop($proxyId)');
  }

  @override
  Future<String?> crateApiProxyProxyWait({required int proxyId}) =>
      Completer<String?>().future;

  @override
  Future<void> crateApiProxyProxyWaitSshGateway({required int sshGatewayId}) =>
      Completer<void>().future;

  @override
  Future<DesktopWorkerStarted> crateApiDesktopDesktopWorkerOpen() async =>
      const DesktopWorkerStarted(sessionId: 800, processId: 1);

  @override
  Future<DesktopHandshake> crateApiDesktopDesktopWorkerHandshake({
    required int sessionId,
    required String host,
    required int port,
  }) async {
    events.add('rdpHandshake(ssh=null):$host:$port');
    return DesktopHandshake(sessionId: sessionId, fingerprint: 'rdp-fp');
  }

  @override
  Future<DesktopHandshake> crateApiDesktopDesktopWorkerHandshakeViaPage({
    required int sessionId,
    required String host,
    required int port,
    required PageGateway gateway,
  }) async {
    events.add('rdpHandshakeViaPage(${gateway.clientId}):$host:$port');
    return DesktopHandshake(sessionId: sessionId, fingerprint: 'rdp-fp');
  }

  @override
  Future<DesktopHandshake> crateApiDesktopDesktopWorkerHandshakeViaSsh({
    required int sessionId,
    required String host,
    required int port,
    required int sshGatewayId,
  }) async {
    events.add('rdpHandshake(ssh=$sshGatewayId):$host:$port');
    return DesktopHandshake(sessionId: sessionId, fingerprint: 'rdp-fp');
  }

  @override
  Future<void> crateApiDesktopDesktopAuthenticate({
    required int sessionId,
    required String expectedFingerprint,
    required String username,
    required String password,
    required String domain,
    int? keyboardLayout,
    required bool performanceMode,
    required bool audioPlayback,
    required bool gpuCompositing,
    required bool h264HardwareDecoding,
    required List<DesktopDriveMapping> rdpDriveMappings,
    DesktopBitmapCache? bitmapCache,
  }) async {
    events.add('rdpAuth($sessionId:$username)');
  }

  @override
  Future<void> crateApiDesktopDesktopDisconnect({
    required int sessionId,
  }) async {
    disconnectedDesktop.add(sessionId);
    events.add('rdpDisconnect($sessionId)');
  }

  @override
  Future<void> crateApiDesktopDesktopInputBatch({
    required int sessionId,
    required List<DesktopInputEvent> events,
  }) async {
    for (final e in events) {
      inputs.add((sessionId, e.pointer, e.code, e.flags, e.x, e.y));
    }
  }

  @override
  Future<void> crateApiVncVncInputBatch({
    required int sessionId,
    required List<VncInputEvent> events,
  }) async {
    for (final e in events) {
      inputs.add((sessionId, e.pointer, e.code, e.flags, e.x, e.y));
    }
  }

  @override
  Future<void> crateApiVncVncSetAudioPlayback({
    required int sessionId,
    required bool enabled,
  }) async {
    vncAudioChanges.add((sessionId, enabled));
  }

  @override
  Future<void> crateApiVncVncDisconnect({required int sessionId}) async {
    disconnectedVnc.add(sessionId);
    events.add('vncDisconnect($sessionId)');
  }

  @override
  Future<DesktopWorkerStarted> crateApiVncVncWorkerOpen() async =>
      const DesktopWorkerStarted(sessionId: 900, processId: 1);

  @override
  Future<void> crateApiVncVncWorkerConnect({
    required int sessionId,
    required String host,
    required int port,
    required String username,
    required String password,
    required bool audioPlayback,
    int? sshGatewayId,
    PageGateway? pageGateway,
  }) async {
    vncAudio.add(audioPlayback);
    events.add(
      'vncConnect(ssh=$sshGatewayId,page=${pageGateway?.clientId}):$host:$port',
    );
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('${invocation.memberName}');
}

const _pageHost = Host(
  id: 'page-1',
  name: 'Page',
  hostname: 'relay.example',
  port: 443,
  gatewayType: GatewayType.page,
  pageClientId: 'site-a',
  pageServerFingerprint:
      'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
);

const _hop1Host = Host(
  id: 'hop-1',
  name: 'Hop 1',
  hostname: 'hop1.internal',
  port: 2201,
  username: 'u1',
);

const _hop2Host = Host(
  id: 'hop-2',
  name: 'Hop 2',
  hostname: 'hop2.internal',
  port: 2202,
  username: 'u2',
  gatewayId: 'hop-1',
);

const _pageSshHopHost = Host(
  id: 'page-ssh',
  name: 'Page SSH Jump',
  hostname: 'jump.lan',
  port: 2222,
  username: 'jump-user',
  gatewayId: 'page-1',
);

const _creds = SshCredentials.password('test-only');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late _MultiHopRustApi api;

  setUp(() {
    api = _MultiHopRustApi();
    RustLib.initMock(api: api);
  });
  tearDown(RustLib.dispose);

  group('RustSshEngine multi-hop', () {
    test('SSH1 -> SSH2 -> Target 按序逐跳建立并校验每一跳主机密钥', () async {
      final verifiedHosts = <String>[];
      final hop1 = const SshGateway(host: _hop1Host, credentials: _creds);
      final hop2 = SshGateway(
        host: _hop2Host,
        credentials: _creds,
        gateway: hop1,
      );
      const target = Host(
        id: 'target',
        name: 'Target',
        hostname: 'app.internal',
        port: 22,
        username: 'app',
        gatewayId: 'hop-2',
      );

      final session = await const RustSshEngine().connect(
        target,
        _creds,
        gateway: hop2,
        verifyHostKey: (key) async {
          verifiedHosts.add('${key.hostname}:${key.port}');
          return true;
        },
      );

      expect(verifiedHosts, [
        'hop1.internal:2201',
        'hop2.internal:2202',
        'app.internal:22',
      ]);
      expect(api.events, [
        'ssh:hop1.internal:2201->101',
        'auth(101:u1)',
        'viaSsh(101):hop2.internal:2202->102',
        'auth(102:u2)',
        'viaSsh(102):app.internal:22->103',
        'auth(103:app)',
      ]);
      await session.close();
      expect(api.disconnectedSsh, [103]);
    });

    test('Page -> SSH Jump -> Target 首跳走 Page，后续走 SSH 隧道', () async {
      final verifiedHosts = <String>[];
      final page = SshGateway.page(host: _pageHost, token: 'tok');
      final jump = SshGateway(
        host: _pageSshHopHost,
        credentials: _creds,
        gateway: page,
      );
      const target = Host(
        id: 'target',
        name: 'Target',
        hostname: 'db.lan',
        port: 22,
        username: 'db',
        gatewayId: 'page-ssh',
      );

      final session = await const RustSshEngine().connect(
        target,
        _creds,
        gateway: jump,
        verifyHostKey: (key) async {
          verifiedHosts.add('${key.hostname}:${key.port}');
          return true;
        },
      );

      expect(verifiedHosts, ['jump.lan:2222', 'db.lan:22']);
      expect(api.events, [
        'viaPage(relay.example:site-a):jump.lan:2222->101',
        'auth(101:jump-user)',
        'viaSsh(101):db.lan:22->102',
        'auth(102:db)',
      ]);
      await session.close();
      expect(api.disconnectedSsh, [102]);
    });

    test('中间跳主机密钥被拒时逆序清理已建立的所有上游跳板', () async {
      final hop1 = const SshGateway(host: _hop1Host, credentials: _creds);
      final hop2 = SshGateway(
        host: _hop2Host,
        credentials: _creds,
        gateway: hop1,
      );
      const target = Host(
        id: 'target',
        name: 'Target',
        hostname: 'app.internal',
        gatewayId: 'hop-2',
      );

      await expectLater(
        const RustSshEngine().connect(
          target,
          _creds,
          gateway: hop2,
          verifyHostKey: (key) async => key.hostname != 'hop2.internal',
        ),
        throwsA(
          isA<SshEngineException>().having(
            (e) => e.message,
            'message',
            '主机密钥未获信任，已取消连接',
          ),
        ),
      );
      expect(api.disconnectedSsh, [102, 101]);
    });

    test('连接中途取消时逆序断开已建立的上游跳板并释放新握手', () async {
      final hop1 = const SshGateway(host: _hop1Host, credentials: _creds);
      final hop2 = SshGateway(
        host: _hop2Host,
        credentials: _creds,
        gateway: hop1,
      );
      const target = Host(
        id: 'target',
        name: 'Target',
        hostname: 'app.internal',
        gatewayId: 'hop-2',
      );
      final cancel = Completer<void>();
      final stall = Completer<void>();
      api.stallNextViaGateway = stall;

      final future = const RustSshEngine().connect(
        target,
        _creds,
        gateway: hop2,
        cancelled: cancel.future,
        verifyHostKey: (_) async => true,
      );
      await Future<void>.delayed(Duration.zero);
      cancel.complete();
      await Future<void>.delayed(Duration.zero);
      stall.complete();

      await expectLater(
        future,
        throwsA(
          isA<SshEngineException>().having(
            (e) => e.message,
            'message',
            '连接已取消',
          ),
        ),
      );
      expect(api.disconnectedSsh, containsAllInOrder([101, 102]));
    });

    test(
      'connectSshGateway 与 startProxy 支持多跳并仅对最外层 SSH 应用 directAddresses',
      () async {
        final hop1 = const SshGateway(host: _hop1Host, credentials: _creds);
        final hop2 = SshGateway(
          host: _hop2Host,
          credentials: _creds,
          gateway: hop1,
        );
        final globalGw = await const RustSshEngine().connectSshGateway(
          hop2,
          directAddresses: const ['203.0.113.10'],
          verifyHostKey: (_) async => true,
        );
        expect(api.events, [
          'ssh:203.0.113.10:2201->101',
          'auth(101:u1)',
          'viaSsh(101):hop2.internal:2202->102',
          'auth(102:u2)',
        ]);
        await globalGw.close();
        expect(api.disconnectedSsh, [102]);

        api.events.clear();
        api.disconnectedSsh.clear();
        final page = SshGateway.page(host: _pageHost, token: 'tok');
        final pageJump = SshGateway(
          host: _pageSshHopHost,
          credentials: _creds,
          gateway: page,
        );
        final proxySession = await const RustSshEngine().startProxy(
          const ProxyConfig(socks5Enabled: true),
          gateway: pageJump,
          verifyHostKey: (_) async => true,
        );
        expect(api.events, [
          'viaPage(relay.example:site-a):jump.lan:2222->103',
          'auth(103:jump-user)',
          'proxyStart(ssh=103,page=null)',
        ]);
        await proxySession.close();
        expect(api.stoppedProxies, [700]);
        expect(api.disconnectedSsh, [103]);

        // startProxy 使用 SSH1 -> SSH2 且传入 tunControlAddresses 时，仅按最外层 SSH1 域名查直连地址。
        api.events.clear();
        api.disconnectedSsh.clear();
        final chainedProxy = await const RustSshEngine().startProxy(
          const ProxyConfig(socks5Enabled: true),
          gateway: hop2,
          tunControlAddresses: const {
            'hop1.internal': ['198.51.100.7'],
            'hop2.internal': ['10.9.9.9'],
          },
          verifyHostKey: (_) async => true,
        );
        expect(api.events, [
          'ssh:198.51.100.7:2201->104',
          'auth(104:u1)',
          'viaSsh(104):hop2.internal:2202->105',
          'auth(105:u2)',
          'proxyStart(ssh=105,page=null)',
        ]);
        await chainedProxy.close();
        expect(api.disconnectedSsh, [105]);
      },
    );

    test('代理启动被取消时先关闭已建隧道，再回收晚到的监听器', () async {
      final cancel = Completer<void>();
      final start = api.proxyStart = Completer<int>();
      final opening = const RustSshEngine().startProxy(
        const ProxyConfig(socks5Enabled: true),
        gateway: const SshGateway(host: _hop1Host, credentials: _creds),
        verifyHostKey: (_) async => true,
        cancelled: cancel.future,
      );
      await Future<void>.delayed(Duration.zero);
      expect(api.events.last, 'proxyStart(ssh=101,page=null)');
      cancel.complete();
      await Future<void>.delayed(Duration.zero);
      expect(api.disconnectedSsh, [101]);
      expect(api.stoppedProxies, isEmpty);
      start.complete(701);
      await expectLater(
        opening,
        throwsA(
          isA<SshEngineException>().having(
            (e) => e.message,
            'message',
            '连接已取消',
          ),
        ),
      );
      expect(api.disconnectedSsh, [101]);
      expect(api.stoppedProxies, [701]);
    });

    test('缺少上级跳板或超过 5 级时在拨号前直接拒绝', () async {
      await expectLater(
        const RustSshEngine().connect(
          const Host(
            id: 'target',
            name: 'Target',
            hostname: 'app.internal',
            gatewayId: 'hop-2',
          ),
          _creds,
          gateway: const SshGateway(host: _hop2Host, credentials: _creds),
          verifyHostKey: (_) async => true,
        ),
        throwsA(
          isA<SshEngineException>().having(
            (e) => e.message,
            'message',
            '网关链路中的上级网关已不存在，请检查网关配置',
          ),
        ),
      );
      var sixHops = const SshGateway(host: _hop1Host, credentials: _creds);
      for (var i = 2; i <= 6; i++) {
        sixHops = SshGateway(
          host: Host(
            id: 'g$i',
            name: 'G$i',
            hostname: 'g$i.internal',
            gatewayId: i == 2 ? 'hop-1' : 'g${i - 1}',
          ),
          credentials: _creds,
          gateway: sixHops,
        );
      }
      await expectLater(
        const RustSshEngine().connectSshGateway(
          sixHops,
          verifyHostKey: (_) async => true,
        ),
        throwsA(
          isA<SshEngineException>().having(
            (e) => e.message,
            'message',
            '跳板网关链路最多支持 5 级',
          ),
        ),
      );
      expect(api.events, isEmpty);
    });
  });

  group('RustRdpEngine 与 RustVncEngine multi-hop', () {
    for (final vnc in [false, true]) {
      test('${vnc ? "VNC" : "RDP"} 批量输入保留协议标志，启动完成后的取消不再关闭会话', () async {
        final RdpEngine engine = vnc
            ? const RustVncEngine()
            : const RustRdpEngine();
        final cancel = Completer<void>();
        final session = await engine.connectDesktop(
          _hop1Host.copyWith(
            serviceType: vnc ? ServiceType.vnc : ServiceType.rdp,
          ),
          _creds,
          verifyHostKey: (_) async => true,
          cancelled: cancel.future,
        );
        cancel.complete();
        await Future<void>.delayed(Duration.zero);
        expect(api.disconnectedVnc, isEmpty);
        expect(api.disconnectedDesktop, isEmpty);
        final id = vnc ? 900 : 800;
        final batch = session as RdpBatchInputSession;
        const events = [
          RdpKeyInput(83, down: true, extended: true),
          RdpPointerInput(30, 20, 0x200, wheel: 84),
          RdpKeyInput(83, down: false, extended: true),
        ];
        await batch.inputBatch(events);
        await session.close();
        await batch.inputBatch(events);
        expect(api.inputs, [
          (id, false, 83, vnc ? 0 : 2, 0, 0),
          (id, true, 84, 0x200, 30, 20),
          (id, false, 83, vnc ? 1 : 3, 0, 0),
        ]);
        expect(vnc ? api.disconnectedVnc : api.disconnectedDesktop, [id]);
      });
    }

    test('纹理挂载在关闭后才完成时立即卸载，重复暂停不会多次卸载', () async {
      const channel = MethodChannel('pagashell/rdpTexture');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final calls = <String>[];
      final attached = Completer<bool>();
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call.method);
        if (call.method == 'detach') return null;
        return calls.length == 1 ? true : await attached.future;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      final session = await const RustRdpEngine().connectDesktop(
        _hop1Host.copyWith(serviceType: ServiceType.rdp),
        _creds,
        verifyHostKey: (_) async => true,
      );
      if (calls.isEmpty) {
        await session.close();
        markTestSkipped('原生纹理已禁用');
        return;
      }
      final presentation = session as RdpPresentationSession;
      await presentation.suspendPresentation();
      await presentation.suspendPresentation();
      final pending = presentation.resumePresentation();
      await Future<void>.delayed(Duration.zero);
      expect(calls, ['attach', 'detach', 'attach']);
      await session.close();
      attached.complete(true);
      await pending;
      await presentation.resumePresentation();
      expect(calls, ['attach', 'detach', 'attach', 'detach']);
    });

    test('RDP 支持 Page -> SSH Jump -> RDP 并随关闭释放隧道', () async {
      final page = SshGateway.page(host: _pageHost, token: 'tok');
      final jump = SshGateway(
        host: _pageSshHopHost,
        credentials: _creds,
        gateway: page,
      );
      const rdpHost = Host(
        id: 'rdp-1',
        name: 'Win',
        hostname: 'win.lan',
        port: 3389,
        username: 'administrator',
        serviceType: ServiceType.rdp,
        gatewayId: 'page-ssh',
      );

      final session = await const RustRdpEngine().connectDesktop(
        rdpHost,
        _creds,
        gateway: jump,
        verifyHostKey: (_) async => true,
      );
      expect(api.events, [
        'viaPage(relay.example:site-a):jump.lan:2222->101',
        'auth(101:jump-user)',
        'rdpHandshake(ssh=101):win.lan:3389',
        'rdpAuth(800:administrator)',
      ]);
      await session.close();
      expect(api.disconnectedDesktop, [800]);
      expect(api.disconnectedSsh, [101]);
    });

    test('VNC 支持 Page -> SSH Jump -> VNC 并随关闭释放隧道', () async {
      final page = SshGateway.page(host: _pageHost, token: 'tok');
      final jump = SshGateway(
        host: _pageSshHopHost,
        credentials: _creds,
        gateway: page,
      );
      const vncHost = Host(
        id: 'vnc-1',
        name: 'Mac',
        hostname: 'mac.lan',
        port: 5900,
        username: 'admin',
        serviceType: ServiceType.vnc,
        gatewayId: 'page-ssh',
      );

      final session =
          await RustVncEngine(
            preferences: () async => const RdpPreferences(audioPlayback: false),
          ).connectDesktop(
            vncHost,
            _creds,
            gateway: jump,
            verifyHostKey: (_) async => true,
          );
      expect(api.vncAudio, [false]);
      final audio = session as RdpAudioSession;
      expect(audio.audioMode, DesktopAudioMode.disabled);
      await audio.setAudioPlayback(true);
      expect(audio.audioMode, DesktopAudioMode.playing);
      await audio.setAudioPlayback(false);
      expect(audio.audioMode, DesktopAudioMode.disabled);
      expect(api.vncAudioChanges, [(900, true), (900, false)]);
      expect(api.events, [
        'viaPage(relay.example:site-a):jump.lan:2222->101',
        'auth(101:jump-user)',
        'vncConnect(ssh=101,page=null):mac.lan:5900',
      ]);
      await session.close();
      expect(api.disconnectedVnc, [900]);
      expect(api.disconnectedSsh, [101]);
    });

    test('RDP 与 VNC 支持 SSH1 -> SSH2 多跳隧道', () async {
      final hop1 = const SshGateway(host: _hop1Host, credentials: _creds);
      final hop2 = SshGateway(
        host: _hop2Host,
        credentials: _creds,
        gateway: hop1,
      );
      const rdpHost = Host(
        id: 'rdp-2',
        name: 'Win 2',
        hostname: 'win2.internal',
        port: 3389,
        username: 'administrator',
        serviceType: ServiceType.rdp,
        gatewayId: 'hop-2',
      );
      final rdp = await const RustRdpEngine().connectDesktop(
        rdpHost,
        _creds,
        gateway: hop2,
        verifyHostKey: (_) async => true,
      );
      expect(api.events, [
        'ssh:hop1.internal:2201->101',
        'auth(101:u1)',
        'viaSsh(101):hop2.internal:2202->102',
        'auth(102:u2)',
        'rdpHandshake(ssh=102):win2.internal:3389',
        'rdpAuth(800:administrator)',
      ]);
      await rdp.close();
      expect(api.disconnectedDesktop, [800]);
      expect(api.disconnectedSsh, [102]);

      api.events.clear();
      api.disconnectedSsh.clear();
      const vncHost = Host(
        id: 'vnc-2',
        name: 'Mac 2',
        hostname: 'mac2.internal',
        port: 5900,
        username: 'admin',
        serviceType: ServiceType.vnc,
        gatewayId: 'hop-2',
      );
      final vnc = await const RustVncEngine().connectDesktop(
        vncHost,
        _creds,
        gateway: hop2,
        verifyHostKey: (_) async => true,
      );
      expect(api.vncAudio, [true]);
      expect(api.events, [
        'ssh:hop1.internal:2201->103',
        'auth(103:u1)',
        'viaSsh(103):hop2.internal:2202->104',
        'auth(104:u2)',
        'vncConnect(ssh=104,page=null):mac2.internal:5900',
      ]);
      await vnc.close();
      expect(api.disconnectedVnc, [900]);
      expect(api.disconnectedSsh, [104]);
    });

    test(
      'RustRdpEngine 与 RustVncEngine 将 readAgentEndpoint 传入多跳 SSH 网关',
      () async {
        const jumpHost = Host(
          id: 'jump-agent',
          name: 'Agent Jump',
          hostname: 'jump.agent.internal',
          port: 2222,
          username: 'jump-user',
        );
        const jump = SshGateway(
          host: jumpHost,
          credentials: SshCredentials.agent(),
        );
        const rdpHost = Host(
          id: 'rdp-agent',
          name: 'Win Agent',
          hostname: 'win.internal',
          port: 3389,
          username: 'administrator',
          serviceType: ServiceType.rdp,
          gatewayId: 'jump-agent',
        );
        const vncHost = Host(
          id: 'vnc-agent',
          name: 'Mac Agent',
          hostname: 'mac.internal',
          port: 5900,
          username: 'admin',
          serviceType: ServiceType.vnc,
          gatewayId: 'jump-agent',
        );

        final rdp =
            await RustRdpEngine(readAgentEndpoint: () async => 'rdp-agent-sock')
                .connectDesktop(
                  rdpHost,
                  _creds,
                  gateway: jump,
                  verifyHostKey: (_) async => true,
                );
        await rdp.close();

        final vnc =
            await RustVncEngine(readAgentEndpoint: () async => 'vnc-agent-sock')
                .connectDesktop(
                  vncHost,
                  _creds,
                  gateway: jump,
                  verifyHostKey: (_) async => true,
                );
        await vnc.close();

        expect(api.events, contains('agentAuth(101:jump-user:rdp-agent-sock)'));
        expect(api.events, contains('agentAuth(102:jump-user:vnc-agent-sock)'));
      },
    );
  });

  group('RustSshEngine startExec', () {
    late StreamController<agent_ops.SshExecEvent> execStream;
    late SshEngineSession session;
    late SshExecHandle handle;

    Future<void> start() async {
      execStream = StreamController<agent_ops.SshExecEvent>();
      api.nextExecStream = execStream.stream;

      const target = Host(
        id: 'exec-host',
        name: 'Exec',
        hostname: 'exec.internal',
        port: 22,
        username: 'ops',
      );
      session = await const RustSshEngine().connect(
        target,
        _creds,
        verifyHostKey: (_) async => true,
      );
      handle = (session as SshExecSource).startExec(
        'sleep 30',
        timeoutSecs: 30,
      );
    }

    const started = agent_ops.SshExecEvent(
      kind: 'started',
      data: '',
      timedOut: false,
      cancelled: false,
      truncated: false,
    );

    tearDown(() async {
      await execStream.close();
      await session.close();
    });

    test('提前取消等待注册，重复启动信号和取消请求只触发一次原生取消', () async {
      await start();
      final cancelled = handle.cancel();
      expect(handle.cancel(), same(cancelled));
      await Future<void>.delayed(Duration.zero);
      expect(api.events.where((e) => e.startsWith('execCancel(')), isEmpty);
      execStream.add(started);
      execStream.add(started);
      await cancelled.timeout(const Duration(milliseconds: 500));
      await handle.events.drain<void>();

      final command = api.events.singleWhere(
        (e) => e.startsWith('execStream('),
      );
      final id = command.split(':')[1];
      expect(api.events.where((e) => e.startsWith('execCancel(')), [
        'execCancel(101:$id)',
      ]);
      expect(execStream.hasListener, isFalse);
    });

    testWidgets('原生启动信号丢失后取消仍会释放订阅', (tester) async {
      await start();
      final cancelled = handle.cancel();
      await tester.pump(const Duration(seconds: 3));
      await cancelled;
      await handle.events.drain<void>();
      expect(
        api.events.where((e) => e.startsWith('execCancel(')),
        hasLength(1),
      );
      expect(execStream.hasListener, isFalse);
    });

    test('未能注册就结束的命令无需发送原生取消', () async {
      await start();
      await execStream.close();
      await handle.events.drain<void>();
      await handle.cancel();
      expect(api.events.where((e) => e.startsWith('execCancel(')), isEmpty);
    });
  });
}
