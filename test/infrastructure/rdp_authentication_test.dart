import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pagashell/domain/entities/host.dart';
import 'package:pagashell/domain/entities/rdp_drive_mapping.dart';
import 'package:pagashell/domain/rdp/rdp_engine.dart';
import 'package:pagashell/domain/rdp/rdp_preferences.dart';
import 'package:pagashell/domain/ssh/ssh_engine.dart';
import 'package:pagashell/infrastructure/ssh/rust_ssh_engine.dart';
import 'package:pagashell/src/rust/api/desktop.dart';
import 'package:pagashell/src/rust/frb_generated.dart';

class _RdpApi extends RustLibApi {
  String? username;
  String? domain;
  bool? performanceMode;
  bool? audioPlayback;
  final audioChanges = <(int, bool)>[];
  bool? gpuCompositing;
  bool? h264HardwareDecoding;
  List<DesktopDriveMapping> rdpDriveMappings = const [];
  int authentications = 0;
  int disconnects = 0;
  int streams = 0;
  final consumed = <int>[];
  int stopped = 0;
  final visibility = <bool>[];
  final firstCredit = Completer<void>();

  @override
  Future<DesktopWorkerStarted> crateApiDesktopDesktopWorkerOpen() async =>
      const DesktopWorkerStarted(sessionId: 1, processId: 1);

  @override
  Future<DesktopHandshake> crateApiDesktopDesktopWorkerHandshake({
    required int sessionId,
    required String host,
    required int port,
  }) async => DesktopHandshake(sessionId: sessionId, fingerprint: 'test-cert');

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
    authentications++;
    this.username = username;
    this.domain = domain;
    this.performanceMode = performanceMode;
    this.audioPlayback = audioPlayback;
    this.gpuCompositing = gpuCompositing;
    this.h264HardwareDecoding = h264HardwareDecoding;
    this.rdpDriveMappings = rdpDriveMappings;
  }

  @override
  Future<void> crateApiDesktopDesktopSetAudioPlayback({
    required int sessionId,
    required bool enabled,
  }) async {
    audioChanges.add((sessionId, enabled));
  }

  @override
  int crateApiDesktopDesktopFrameStreamOpen({required int sessionId}) =>
      ++streams;

  @override
  Stream<DesktopFrame> crateApiDesktopDesktopFrameStream({
    required int sessionId,
    required int token,
  }) {
    final stream = StreamController<DesktopFrame>();
    stream.add(
      DesktopFrame(
        sequence: 1,
        width: 1,
        height: 1,
        bitmapWidth: 1,
        bitmapHeight: 1,
        rgba: Uint8List.fromList([0, 0, 0, 255]),
        tiles: const [],
      ),
    );
    stream.onCancel = () {
      unawaited(stream.close());
    };
    return stream.stream;
  }

  @override
  void crateApiDesktopDesktopFrameConsume({
    required int sessionId,
    required int token,
    required int sequence,
  }) {
    if (sequence == 0) return;
    consumed.add(sequence);
    if (!firstCredit.isCompleted) firstCredit.complete();
  }

  @override
  void crateApiDesktopDesktopFrameStreamStop({
    required int sessionId,
    required int token,
  }) => stopped++;

  @override
  void crateApiDesktopDesktopFrameStreamSetVisible({
    required int sessionId,
    required int token,
    required bool visible,
  }) => visibility.add(visible);

  @override
  Future<void> crateApiDesktopDesktopDisconnect({
    required int sessionId,
  }) async {
    disconnects++;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('${invocation.memberName}');
}

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  late _RdpApi api;
  setUp(() {
    api = _RdpApi();
    RustLib.initMock(api: api);
  });
  tearDown(RustLib.dispose);

  const host = Host(
    id: 'rdp',
    name: 'Windows',
    hostname: 'windows.test',
    port: 3389,
    username: 'host-user',
    serviceType: ServiceType.rdp,
    rdpDomain: 'HOST-CORP',
  );

  test('RDP 原生认证采用凭证的用户名和域及服务设置的映射目录', () async {
    const first = RdpDriveMapping(name: '交换文件', localPath: '/one/交换文件');
    const second = RdpDriveMapping(name: '交换文件(2)', localPath: '/two/交换文件');
    final session = await const RustRdpEngine().connectDesktop(
      host.copyWith(rdpDriveMappings: [first, second]),
      const SshCredentials.password(
        'test-password',
        username: 'administrator',
        rdpDomain: 'CREDENTIAL-CORP',
      ),
      verifyHostKey: (_) async => true,
    );
    expect(api.username, 'administrator');
    expect(api.domain, 'CREDENTIAL-CORP');
    expect(api.rdpDriveMappings.map((item) => (item.name, item.localPath)), [
      (first.name, first.localPath),
      (second.name, second.localPath),
    ]);
    await session.close();
    expect(api.disconnects, 1);
  });

  test('旧凭证未设置域时沿用服务域，直接账号密码保持原配置', () async {
    for (final credentials in const [
      SshCredentials.password('test-password', username: 'legacy-user'),
      SshCredentials.password('test-password'),
    ]) {
      final session = await const RustRdpEngine().connectDesktop(
        host,
        credentials,
        verifyHostKey: (_) async => true,
      );
      expect(api.domain, 'HOST-CORP');
      expect(api.username, credentials.username ?? 'host-user');
      expect(api.rdpDriveMappings, isEmpty);
      await session.close();
    }
  });

  test('RDP 临时重连覆盖和本地静音互相独立，关闭的通道只能通过重连开启', () async {
    final engine = RustRdpEngine(
      preferences: () async => const RdpPreferences(audioPlayback: false),
    );
    const credentials = SshCredentials.password('test-password');
    final session = await engine.connectDesktop(
      host,
      credentials,
      verifyHostKey: (_) async => true,
      audioPlaybackOverride: true,
    ) as RdpAudioSession;
    expect(api.audioPlayback, isTrue);
    expect(session.audioMode, DesktopAudioMode.playing);
    await session.setAudioPlayback(false);
    await session.setAudioPlayback(false);
    expect(session.audioMode, DesktopAudioMode.muted);
    await session.setAudioPlayback(true);
    await session.close();
    await session.setAudioPlayback(false);
    final next = await engine.connectDesktop(
      host,
      credentials,
      verifyHostKey: (_) async => true,
    ) as RdpAudioSession;
    expect(api.audioPlayback, isFalse);
    expect(next.audioMode, DesktopAudioMode.disabled);
    await expectLater(
      next.setAudioPlayback(true),
      throwsA(isA<SshEngineException>()),
    );
    expect(api.audioChanges, [(1, false), (1, true)]);
    await next.close();
  });

  test('默认请求外部纹理，硬件开关独立控制 GPU 合成和 H.264 硬解', () async {
    const textureChannel = MethodChannel('pagashell/rdpTexture');
    final messenger = binding.defaultBinaryMessenger;
    final textureAttaches = <int>[];
    messenger.setMockMethodCallHandler(textureChannel, (call) async {
      if (call.method != 'attach') return null;
      textureAttaches.add(api.authentications);
      // The first session exercises Dart fallback; the second has a presenter.
      return textureAttaches.length > 1;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(textureChannel, null));
    const credentials = SshCredentials.password('test-password');
    var options = const RdpPreferences(performanceMode: true);
    var reads = 0;
    final engine = RustRdpEngine(
      preferences: () async {
        reads++;
        return options;
      },
    );
    final session = await engine.connectDesktop(
      host,
      credentials,
      verifyHostKey: (_) async {
        expect(reads, 0);
        expect(api.authentications, 0);
        return true;
      },
    );
    expect(api.performanceMode, isTrue);
    expect(api.audioPlayback, isTrue);
    expect(api.gpuCompositing, isFalse);
    expect(api.h264HardwareDecoding, isFalse);
    options = const RdpPreferences(
      hardwareAcceleration: true,
      audioPlayback: false,
    );
    expect((await session.frames.first).rgba, [0, 0, 0, 255]);
    expect(textureAttaches, [0]);
    await session.close();

    final next = await engine.connectDesktop(
      host,
      credentials,
      verifyHostKey: (_) async => true,
    );
    expect(api.performanceMode, isFalse);
    expect(api.audioPlayback, isFalse);
    expect(api.gpuCompositing, isTrue);
    expect(api.h264HardwareDecoding, isTrue);
    expect(textureAttaches, [0, 1]);
    options = const RdpPreferences();
    await next.frames.first;
    expect(textureAttaches, [0, 1]);
    expect(reads, 2);
    await next.close();
  });

  test('解码期间和标签隐藏时不发下一帧许可，恢复后继续同一条流', () async {
    final session = await const RustRdpEngine().connectDesktop(
      host,
      const SshCredentials.password('test-password'),
      verifyHostKey: (_) async => true,
    );
    addTearDown(session.close);
    final enteredDecode = Completer<void>();
    final finishDecode = Completer<void>();
    final sub = session.frames
        .asyncMap((frame) async {
          enteredDecode.complete();
          await finishDecode.future;
        })
        .listen((_) {});
    await enteredDecode.future;
    expect(api.streams, 1);
    expect(api.consumed, isEmpty);
    final viewer = session as RdpFrameVisibilitySession;
    viewer.setFramesVisible(false);
    sub.pause();
    finishDecode.complete();
    await Future<void>.delayed(Duration.zero);
    expect(api.consumed, isEmpty);
    viewer.setFramesVisible(true);
    sub.resume();
    await api.firstCredit.future;
    expect(api.consumed, [1]);
    expect(api.streams, 1);
    expect(api.visibility, [false, true]);
    await sub.cancel();
    expect(api.stopped, 1);
  });

  test('拒绝证书时不提交 RDP 登录和磁盘映射设置', () async {
    await expectLater(
      const RustRdpEngine().connectDesktop(
        host.copyWith(
          rdpDriveMappings: const [
            RdpDriveMapping(name: 'Exchange', localPath: '/local/Exchange'),
          ],
        ),
        const SshCredentials.password('test-password', rdpDomain: 'CORP'),
        verifyHostKey: (_) async => false,
      ),
      throwsA(isA<SshEngineException>()),
    );
    expect(api.authentications, 0);
    expect(api.disconnects, 1);
  });
}
