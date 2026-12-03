import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pagashell/domain/entities/host.dart';
import 'package:pagashell/domain/entities/rdp_drive_mapping.dart';
import 'package:pagashell/domain/rdp/rdp_preferences.dart';
import 'package:pagashell/domain/ssh/ssh_engine.dart';
import 'package:pagashell/infrastructure/ssh/rust_ssh_engine.dart';
import 'package:pagashell/src/rust/api/desktop.dart';
import 'package:pagashell/src/rust/frb_generated.dart';

class _RdpApi extends RustLibApi {
  String? username;
  String? domain;
  bool? performanceMode;
  bool? h264HardwareDecoding;
  List<DesktopDriveMapping> rdpDriveMappings = const [];
  int authentications = 0;
  int disconnects = 0;

  @override
  Future<DesktopHandshake> crateApiDesktopDesktopHandshake({
    required String host,
    required int port,
    int? sshGatewayId,
  }) async => const DesktopHandshake(sessionId: 1, fingerprint: 'test-cert');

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
    required bool h264HardwareDecoding,
    required List<DesktopDriveMapping> rdpDriveMappings,
  }) async {
    authentications++;
    this.username = username;
    this.domain = domain;
    this.performanceMode = performanceMode;
    this.h264HardwareDecoding = h264HardwareDecoding;
    this.rdpDriveMappings = rdpDriveMappings;
  }

  @override
  Future<Stream<DesktopFrame?>> crateApiDesktopDesktopFrame({
    required int sessionId,
    required int afterSequence,
  }) async => Stream.value(
    DesktopFrame(
      sequence: afterSequence + 1,
      width: 1,
      height: 1,
      bitmapWidth: 1,
      bitmapHeight: 1,
      rgba: Uint8List.fromList([0, 0, 0, 255]),
      tiles: const [],
    ),
  );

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

  test('GPU 与硬解独立，取帧沿用证书确认后读取的连接设置', () async {
    const textureChannel = MethodChannel('pagashell/rdpTexture');
    final messenger = binding.defaultBinaryMessenger;
    final textureAttaches = <int>[];
    messenger.setMockMethodCallHandler(textureChannel, (call) async {
      if (call.method != 'attach') return null;
      textureAttaches.add(api.authentications);
      // Force a retry in the frame stream after the initial attach fails.
      return textureAttaches.length > 1;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(textureChannel, null));
    const credentials = SshCredentials.password('test-password');
    var options = const RdpPreferences(
      performanceMode: true,
      h264HardwareDecoding: true,
    );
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
    expect(api.h264HardwareDecoding, isTrue);
    options = const RdpPreferences(gpuAcceleration: true);
    expect((await session.frames.first).rgba, [0, 0, 0, 255]);
    expect(textureAttaches, isEmpty);
    await session.close();

    final next = await engine.connectDesktop(
      host,
      credentials,
      verifyHostKey: (_) async => true,
    );
    expect(api.performanceMode, isFalse);
    expect(api.h264HardwareDecoding, isFalse);
    expect(textureAttaches, [1]);
    options = const RdpPreferences();
    await next.frames.first;
    expect(textureAttaches, [1, 2]);
    expect(reads, 2);
    await next.close();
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
