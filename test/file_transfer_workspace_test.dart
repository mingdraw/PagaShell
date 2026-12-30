import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:pagashell/app.dart';
import 'package:pagashell/application/hosts/host_controller.dart';
import 'package:pagashell/application/identities/identity_controller.dart';
import 'package:pagashell/application/session/recording_library.dart';
import 'package:pagashell/application/session/session.dart';
import 'package:pagashell/application/session/session_controller.dart';
import 'package:pagashell/application/settings/settings_controller.dart';
import 'package:pagashell/application/transfer/transfer_controller.dart';
import 'package:pagashell/domain/entities/app_theme_mode.dart';
import 'package:pagashell/domain/entities/host.dart';
import 'package:pagashell/domain/ssh/docker_manager.dart';
import 'package:pagashell/domain/ssh/host_key.dart';
import 'package:pagashell/domain/ssh/pagalink.dart';
import 'package:pagashell/domain/ssh/ssh_engine.dart';
import 'package:pagashell/presentation/sftp/file_browser_pane.dart';
import 'package:pagashell/presentation/sftp/sftp_panel.dart';
import 'package:pagashell/presentation/shell/connect_flow.dart';
import 'package:pagashell/presentation/shell/widgets/window_controls.dart';
import 'package:pagashell/presentation/shell/widgets/workspace.dart';
import 'package:pagashell/presentation/theme/app_theme.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import 'support/fake_remote_copy_session.dart';
import 'support/fake_terminal_tools.dart';
import 'support/fixture_terminal.dart';
import 'support/in_memory_binding.dart';
import 'support/in_memory_local_file_repository.dart';
import 'support/shadcn_test_app.dart';
import 'support/widget_capture.dart';

class _Engine implements SshEngine, FileSshEngine {
  _Engine(this.localFiles);

  final InMemoryLocalFileRepository localFiles;
  final sessions = <_TransferSession>[];
  final logins = <String>[];
  Future<void> Function(Host)? beforeConnect;
  Stream<SftpCopyRoute> Function()? prepare;
  final routes = <String, String>{};
  final discoveries = <(String, String?)>[];
  bool ambiguous = false;
  bool presentKey = false;

  @override
  Future<SshEngineSession> connectFile(
    Host host,
    SshCredentials credentials, {
    required HostKeyVerifier verifyHostKey,
    required Future<void> cancelled,
    String? requiredProfile,
  }) async {
    discoveries.add((host.hostname, requiredProfile));
    if (ambiguous && requiredProfile == null) {
      throw const SshEngineException('多个 VPN 同时匹配此服务，PagaLink 无法确定唯一链路');
    }
    final profile = routes[host.id];
    if (requiredProfile != null && requiredProfile != profile) {
      throw const SshEngineException('PagaLink 路由已变化，请恢复原 VPN 后重试');
    }
    if (presentKey &&
        !await verifyHostKey(
          SshHostKey(
            hostname: fileTrustHostname(host.hostname, profile),
            port: host.port,
            keyType: 'ssh-ed25519',
            fingerprint: 'test-$profile',
          ),
        )) {
      throw const SshEngineException('主机密钥未获信任，已取消连接');
    }
    final session = await connect(
      host,
      credentials,
      verifyHostKey: verifyHostKey,
      cancelled: cancelled,
    );
    (session as _TransferSession).pagaLinkProfile = profile;
    return session;
  }

  @override
  Future<SshEngineSession> connect(
    Host host,
    SshCredentials credentials, {
    HostKeyVerifier? verifyHostKey,
    Future<void>? cancelled,
    SshGateway? gateway,
  }) async {
    logins.add(host.id);
    await beforeConnect?.call(host);
    final session = _TransferSession(localFiles: localFiles)
      ..prepare = prepare
      ..passwordUsername = credentials.password == null
          ? null
          : credentials.username ?? host.username;
    sessions.add(session);
    return session;
  }
}

class _TransferSession extends FakeRemoteCopySession
    implements PagaLinkSession {
  _TransferSession({required super.localFiles});
  @override
  String? pagaLinkProfile;

  StreamController<SftpTransferProgress>? pendingDownload;
  final resumedDownloads = <(String, String)>[];
  int listings = 0;
  int probes = 0;
  Object? probeError;

  @override
  Future<String> canonicalize(String path) {
    probes++;
    if (probeError case final error?) return Future.error(error);
    return super.canonicalize(path);
  }

  @override
  Future<List<SftpDirEntry>> listDir(String path) {
    listings++;
    return super.listDir(path);
  }

  @override
  Stream<SftpTransferProgress> download(String remotePath, String localPath) =>
      pendingDownload?.stream ?? super.download(remotePath, localPath);

  @override
  Stream<SftpTransferProgress> downloadResuming(
    String remotePath,
    String localPath,
  ) {
    resumedDownloads.add((remotePath, localPath));
    return super.download(remotePath, localPath);
  }
}

void main() {
  setUpAll(loadCaptureFonts);
  tearDown(Get.reset);

  Future<(_Engine, GlobalKey)> pumpApp(
    WidgetTester tester, {
    FakeTerminalTools? tools,
    TargetPlatform platform = TargetPlatform.macOS,
  }) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final localFiles = InMemoryLocalFileRepository();
    final engine = _Engine(localFiles);
    final key = GlobalKey();
    await tester.pumpWidget(
      RepaintBoundary(
        key: key,
        child: PagaShellApp(
          binding: InMemoryBinding(
            sshEngine: engine,
            localFiles: localFiles,
            localTerminalEngine: tools,
            recordingsLibrary: tools == null
                ? null
                : RecordingLibrary(tools, tools, () async => '/recordings'),
          ),
          platform: platform,
        ),
      ),
    );
    final identity = await Get.find<IdentityController>().saveWithPassword(
      name: 'test',
      username: 'test',
      password: 'secret',
    );
    await Get.find<HostController>().save(
      Host(
        id: 'h1',
        name: 'web-01',
        hostname: 'example.test',
        identityId: identity.id,
      ),
    );
    await tester.pumpAndSettle();
    return (engine, key);
  }

  Future<void> menuAction(
    WidgetTester tester,
    String action, {
    String hostName = 'web-01',
  }) async {
    await tester.tap(find.text(hostName).first, buttons: kSecondaryMouseButton);
    await tester.pumpAndSettle();
    await tester.tap(find.text(action));
    await tester.pumpAndSettle();
  }

  Future<void> tabMenuAction(
    WidgetTester tester,
    String id,
    String action,
  ) async {
    final controller = Get.find<SessionController>();
    final activeBefore = controller.activeSessionId.value;
    final tab = find.byWidgetPredicate(
      (widget) => widget is shadcn.KeyedTabItem<String> && widget.tabKey == id,
    );
    // 标签内侧留白同样支持右键。
    await tester.tapAt(
      tester.getTopLeft(tab) + Offset(4, tester.getSize(tab).height / 2),
      buttons: kSecondaryMouseButton,
    );
    await tester.pumpAndSettle();
    expect(controller.activeSessionId.value, activeBefore);
    expect(find.text('关闭当前标签'), findsOneWidget);
    expect(find.text('关闭其他标签'), findsOneWidget);
    expect(find.text('关闭全部标签'), findsOneWidget);
    await tester.tap(find.text(action));
    await tester.pumpAndSettle();
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pumpAndSettle();
  }

  Finder sessionTab(String id) => find.descendant(
    of: find.descendant(
      of: find.byType(shadcn.TabPane<String>),
      matching: find.byWidgetPredicate(
        (widget) =>
            widget is ListView && widget.scrollDirection == Axis.horizontal,
      ),
    ),
    matching: find.byWidgetPredicate(
      (widget) => widget is shadcn.KeyedTabItem<String> && widget.tabKey == id,
    ),
  );

  Future<void> dragTab(
    WidgetTester tester,
    String id,
    String targetId, {
    required bool after,
  }) async {
    final source = tester.getRect(sessionTab(id));
    final target = tester.getRect(sessionTab(targetId));
    final start = source.centerLeft + const Offset(32, 0);
    final end = Offset(
      target.left + target.width * (after ? 0.75 : 0.25),
      target.center.dy,
    );
    final gesture = await tester.startGesture(
      start,
      kind: PointerDeviceKind.mouse,
    );
    await gesture.moveBy(Offset(end.dx > start.dx ? 24 : -24, 0));
    await tester.pump();
    // 拖动副本和原标签同时挂载时也不能重复使用 GlobalKey。
    expect(tester.takeException(), isNull);
    await gesture.moveTo(end);
    await tester.pump(const Duration(milliseconds: 100));
    await gesture.up();
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  }

  Finder control(String id) => find.byKey(ValueKey(id));

  Future<void> tapControl(WidgetTester tester, String id) async {
    await tester.tap(control(id));
    await tester.pump();
    if (id.endsWith('-selector')) {
      await tester.pump(const Duration(milliseconds: 350));
    } else {
      await tester.pumpAndSettle();
    }
  }

  Future<void> addTransferHosts(WidgetTester tester) async {
    final hosts = Get.find<HostController>();
    final identity = hosts.sorted.single.identityId;
    for (final (id, name) in [('h2', 'db-02'), ('h3', 'backup-03')]) {
      await hosts.save(
        Host(id: id, name: name, hostname: '$name.test', identityId: identity),
      );
    }
    await tester.pumpAndSettle();
  }

  Future<void> dragService(
    WidgetTester tester,
    String id, {
    bool right = false,
  }) async {
    final start = tester.getCenter(control('sidebar-host-row-$id'));
    final gesture = await tester.startGesture(
      start,
      kind: PointerDeviceKind.mouse,
    );
    await gesture.moveBy(const Offset(18, 0));
    await tester.pump();
    final target = right ? 'sftp-right-service-drop' : 'sftp-service-drop';
    await gesture.moveTo(tester.getCenter(control(target)));
    await tester.pump();
    await gesture.up();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
  }

  Future<void> addOverlappingService(WidgetTester tester) async {
    final hosts = Get.find<HostController>();
    await hosts.save(
      Host(
        id: 'h2',
        name: 'db-02',
        hostname: 'example.test',
        identityId: hosts.sorted.single.identityId,
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('PagaLink 同址复用各自已验证的服务归属，无需手动选择', (tester) async {
    final (engine, _) = await pumpApp(tester);
    await addOverlappingService(tester);
    engine.routes.addAll({'h1': 'vpn-a', 'h2': 'vpn-b'});
    // Earlier logins resolved unambiguously before both networks overlapped.
    await menuAction(tester, '文件传输');
    await dragService(tester, 'h2');
    expect(engine.logins, ['h1', 'h2']);
    engine.ambiguous = true;
    await tapControl(tester, 'open-file-transfer');
    await dragService(tester, 'h2', right: true);
    await dragService(tester, 'h1');
    expect(engine.logins, ['h1', 'h2', 'h2', 'h1']);
    expect(engine.discoveries, [
      ('example.test', null),
      ('example.test', null),
      ('example.test', 'vpn-b'),
      ('example.test', 'vpn-a'),
    ]);
    expect(find.text('PagaLink 快速'), findsOneWidget);
    expect(engine.sessions.expand((s) => s.preparations), isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets('PagaLink 同址但服务不同，不能套用另一端的 VPN 或弹窗询问', (tester) async {
    final (engine, _) = await pumpApp(tester);
    await addOverlappingService(tester);
    engine.routes['h1'] = 'vpn-a';
    await tapControl(tester, 'open-file-transfer');
    await dragService(tester, 'h1', right: true);
    engine.ambiguous = true;
    await dragService(tester, 'h2');
    expect(engine.discoveries, [
      ('example.test', null),
      ('example.test', null),
    ]);
    expect(find.text('多个 VPN 同时匹配此服务，PagaLink 无法确定唯一链路'), findsOneWidget);
    expect(Get.isDialogOpen, isNot(true));
    expect(engine.logins, ['h1']);
    expect(find.text('PagaLink 快速'), findsNothing);
    expect(Get.find<TransferController>().tasks, isEmpty);
    await tester.pump(const Duration(seconds: 6));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('PagaLink 关闭原标签后不再复用旧归属', (tester) async {
    final (engine, _) = await pumpApp(tester);
    engine.routes['h1'] = 'vpn-a';
    await tapControl(tester, 'open-file-transfer');
    await dragService(tester, 'h1', right: true);
    final controller = Get.find<SessionController>();
    await controller.close(controller.sessions.single.id);
    await tester.pumpAndSettle();
    engine.ambiguous = true;
    await tapControl(tester, 'open-file-transfer');
    await dragService(tester, 'h1', right: true);
    expect(engine.discoveries.last, ('example.test', null));
    expect(Get.isDialogOpen, isNot(true));
    expect(engine.logins, ['h1']);
    await tester.pump(const Duration(seconds: 6));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  test('PagaLink 分别校验同址不同 VPN 的指纹，失效或变更时停止登录', () async {
    final engine = _Engine(InMemoryLocalFileRepository())..presentKey = true;
    final trusted = <String, String>{};
    Future<void> dial(FileSshRoute route, String id) async {
      engine.routes['h'] = id;
      final session = await route.connect(
        engine,
        const Host(id: 'h', name: 'ssh', hostname: 'example.test'),
        const SshCredentials.agent(),
        cancelled: Completer<void>().future,
        verifyHostKey: (key) async =>
            trusted.putIfAbsent(key.hostname, () => key.fingerprint) ==
            key.fingerprint,
      );
      await session.close();
    }

    final first = FileSshRoute();
    await dial(first, 'vpn-a');
    await dial(FileSshRoute(), 'vpn-b');
    await dial(first, 'vpn-a');
    expect(trusted.length, 2);
    expect(fileTrustHostname('example.test', null), 'example.test');
    expect(trusted.containsKey('example.test'), isFalse);
    trusted[fileTrustHostname('example.test', 'vpn-b')] = 'changed';
    await expectLater(
      dial(FileSshRoute(), 'vpn-b'),
      throwsA(isA<SshEngineException>()),
    );
    await expectLater(dial(first, 'vpn-b'), throwsA(isA<SshEngineException>()));
    expect(engine.logins.length, 3);
  });

  testWidgets('PagaLink 自动识别双端，不读剪贴板，不探测直连，进度保留入队时链路', (tester) async {
    final (engine, key) = await pumpApp(tester);
    await addTransferHosts(tester);
    engine.routes.addAll({'h1': 'vpn-a', 'h2': 'vpn-b'});
    var reads = 0;
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.getData') reads++;
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );
    await tapControl(tester, 'open-file-transfer');
    expect(find.textContaining('PagaLink'), findsNothing);
    expect(control('sftp-pagalink'), findsNothing);
    expect(engine.discoveries, isEmpty);
    await captureWidget(tester, key, 'pagalink-auto-empty');
    await dragService(tester, 'h1', right: true);
    expect(find.text('PagaLink 快速'), findsNothing);
    await dragService(tester, 'h2');
    expect(engine.discoveries, [('example.test', null), ('db-02.test', null)]);
    expect(reads, 0);
    expect(find.text('PagaLink 快速'), findsOneWidget);
    expect(engine.sessions.expand((s) => s.preparations), isEmpty);
    final file = control('sftp-local-/home/test/readme.txt');
    final folder = control('sftp-remote-/home/test/logs');
    final source = engine.sessions.last;
    await tester.drag(file, tester.getCenter(folder) - tester.getCenter(file));
    await tester.pumpAndSettle();
    expect(source.grants, [null]);
    expect(source.relayRequests, [true]);
    expect(source.checkpoints.single!.publishReplace, isFalse);
    final task = Get.find<TransferController>().tasks.single;
    expect(task.status.value, TransferStatus.done);
    expect(task.copy!.pagaLink, PagaLinkPath.fast);
    await tapControl(tester, 'sftp-transfer-header-toggle');
    expect(find.text('PagaLink 快速'), findsNWidgets(2));
    expect(find.text('PagaShell 中转'), findsNothing);
    await captureWidget(tester, key, 'pagalink-auto-fast');
    await dragService(tester, 'h3');
    expect(find.text('中转'), findsOneWidget);
    expect(find.text('PagaLink 快速'), findsOneWidget);
    expect(engine.sessions.expand((s) => s.preparations), isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets('PagaLink 从服务菜单打开也能识别，原 VPN 失效时拒绝其他归属', (tester) async {
    final (engine, _) = await pumpApp(tester);
    await addTransferHosts(tester);
    engine.routes.addAll({'h1': 'vpn-a', 'h2': 'vpn-b'});
    await menuAction(tester, '文件传输');
    await dragService(tester, 'h2');
    expect(find.text('PagaLink 快速'), findsOneWidget);
    final controller = Get.find<SessionController>();
    final owner = controller.sessions
        .firstWhere((s) => s.kind == SessionKind.fileTransfer)
        .id;
    engine.routes['h1'] = 'vpn-b';
    await expectLater(
      controller.reconnectFileTransfer(owner),
      throwsA(isA<SshEngineException>()),
    );
    await tester.pumpAndSettle();
    expect(engine.discoveries.last, ('example.test', 'vpn-a'));
    expect(engine.logins, ['h1', 'h2']);
    expect(engine.sessions.last.closes, 0);
    expect(find.text('PagaLink 快速'), findsNothing);
  });

  testWidgets('PagaLink 单端命中仅中转，普通双端仍可直连', (tester) async {
    final (engine, _) = await pumpApp(tester);
    await addTransferHosts(tester);
    engine.routes['h2'] = 'vpn-b';
    await tapControl(tester, 'open-file-transfer');
    await dragService(tester, 'h1', right: true);
    await dragService(tester, 'h2');
    expect(find.text('PagaLink 快速'), findsNothing);
    expect(find.text('中转'), findsOneWidget);
    expect(engine.sessions.expand((s) => s.preparations), isEmpty);
    await dragService(tester, 'h3');
    expect(find.text('直连'), findsOneWidget);
    expect(engine.sessions.last.preparations, hasLength(1));
  });

  Future<_Engine> openLink(WidgetTester tester) async {
    final (engine, _) = await pumpApp(tester);
    await addTransferHosts(tester);
    engine.routes.addAll({'h1': 'vpn-a', 'h2': 'vpn-b'});
    await tapControl(tester, 'open-file-transfer');
    await dragService(tester, 'h1');
    await dragService(tester, 'h2', right: true);
    expect(engine.logins, ['h1', 'h2']);
    expect(engine.sessions.expand((s) => s.preparations), isEmpty);
    expect(find.text('PagaLink 快速'), findsOneWidget);
    return engine;
  }

  testWidgets('PagaLink 快速链路无探测、凭据转交和自动重放，手工重试保留断点', (tester) async {
    final engine = await openLink(tester);
    final file = control('sftp-local-/home/test/readme.txt');
    final folder = control('sftp-remote-/home/test/logs');
    final source = engine.sessions.first;
    source.openCopy = () async* {
      yield const SftpTransferProgress(
        transferred: 12,
        total: 42,
        route: SftpCopyRoute.relayManual,
      );
      throw SshEngineException(SftpCopyInterruption.source.message);
    };
    await tester.drag(file, tester.getCenter(folder) - tester.getCenter(file));
    await tester.pump();
    await tester.pump(const Duration(seconds: 5));
    final task = Get.find<TransferController>().tasks.single;
    expect(task.status.value, TransferStatus.failed);
    expect(task.recovery.value, isNull);
    expect(source.relayRequests, [true]);
    expect(source.checkpoints.single!.publishReplace, isFalse);
    expect(source.grants, [null]);
    expect(engine.logins, ['h1', 'h2']);

    // Manual retry reopens only the failed leg and keeps its file checkpoint.
    final target = engine.sessions.last;
    source.probeError = const SshEngineException(
      SshEngineException.connectionClosedMessage,
    );
    await tapControl(tester, 'sftp-transfer-header-toggle');
    await tester.tap(findAppIconButton('重试传输'));
    await tester.pumpAndSettle();
    expect(task.status.value, TransferStatus.done, reason: task.error.value);
    expect(engine.logins, ['h1', 'h2', 'h1']);
    final resumed = engine.sessions.last;
    expect(resumed.checkpoints.single, same(source.checkpoints.single));
    expect(resumed.copies.single.$4, isTrue);
    expect(resumed.copies.single.$1, same(target));
    expect(resumed.relayRequests, [true]);
    expect(resumed.grants, [null]);
    expect(target.closes, 0);
    expect(engine.sessions.expand((s) => s.preparations), isEmpty);
  });

  testWidgets('PagaLink 右栏传到左栏也自动识别，使用独立的文件断点', (tester) async {
    final engine = await openLink(tester);
    final file = control('sftp-remote-/home/test/readme.txt');
    final folder = control('sftp-local-/home/test/logs');
    await tester.drag(file, tester.getCenter(folder) - tester.getCenter(file));
    await tester.pumpAndSettle();
    final source = engine.sessions.last;
    expect(source.relayRequests, [true]);
    expect(source.checkpoints.single!.publishReplace, isFalse);
    expect(source.grants, [null]);
    expect(source.copies.single, (
      engine.sessions.first,
      '/home/test/readme.txt',
      '/home/test/logs/readme.txt',
      false,
    ));
    expect(
      Get.find<TransferController>().tasks.single.status.value,
      TransferStatus.done,
    );
    expect(engine.sessions.expand((s) => s.preparations), isEmpty);
  });

  testWidgets('PagaLink 登录失败不尝试另一台服务或直连', (tester) async {
    final (engine, _) = await pumpApp(tester);
    await addTransferHosts(tester);
    engine.routes.addAll({'h1': 'vpn-a', 'h2': 'vpn-b'});
    engine.beforeConnect = (_) async =>
        throw const SshEngineException('连接超时: SSH');
    await tapControl(tester, 'open-file-transfer');
    await dragService(tester, 'h1');
    expect(engine.logins, ['h1']);
    expect(engine.discoveries, [('example.test', null)]);
    expect(engine.sessions, isEmpty);
    expect(Get.find<TransferController>().tasks, isEmpty);
    await tester.pump(const Duration(seconds: 6));
    await tester.pumpAndSettle();
  });

  for (final (scenario, failure, label) in [
    ('双端错峰恢复', SftpCopyInterruption.both, '两端连接断开'),
    ('仅文件通道中断', SftpCopyInterruption.channel, '文件通道中断'),
    ('通道超时', SftpCopyInterruption.timeout, '等待响应超时'),
    ('源端掉线', SftpCopyInterruption.source, '源端连接断开'),
    ('反向传输目标掉线', SftpCopyInterruption.destination, '目标端连接断开'),
    ('目标写入未确认', SftpCopyInterruption.targetUnconfirmed, '目标端写入待确认'),
    ('双端探测失败', SftpCopyInterruption.unknown, null),
  ]) {
    testWidgets('手动中转$scenario，自动恢复原任务并保留方向', (tester) async {
      final (engine, _) = await pumpApp(tester);
      await addTransferHosts(tester);
      final workspace = failure == SftpCopyInterruption.unknown;
      if (workspace) {
        await tapControl(tester, 'open-file-transfer');
        await dragService(tester, 'h1', right: true);
      } else {
        await menuAction(tester, '文件传输');
      }
      await dragService(tester, 'h2');
      await tapControl(tester, 'sftp-route-selector');
      await tester.tap(find.text('仅通过 PagaShell 中转'));
      await tester.pumpAndSettle();
      final right = engine.sessions.first;
      final left = engine.sessions.last;
      final reverse = failure == SftpCopyInterruption.destination;
      final source = reverse ? right : left;
      final from = reverse ? 'remote' : 'local';
      final to = reverse ? 'local' : 'remote';
      final file = control('sftp-$from-/home/test/readme.txt');
      final folder = control('sftp-$to-/home/test/logs');
      final probes = (left.probes, right.probes);
      if (workspace) {
        right.probeError = left.probeError = const SshEngineException(
          'Channel send error',
        );
      }
      var holdRight = failure == SftpCopyInterruption.both;
      engine.beforeConnect = (host) async {
        if (host.id == 'h1' && holdRight) {
          holdRight = false;
          throw const SshEngineException('连接超时: SSH');
        }
      };
      source.openCopy = () async* {
        yield const SftpTransferProgress(
          transferred: 12,
          total: 42,
          route: SftpCopyRoute.relayManual,
        );
        throw SshEngineException(failure.message);
      };
      await tester.drag(
        file,
        tester.getCenter(folder) - tester.getCenter(file),
      );
      await tester.pump();
      final task = Get.find<TransferController>().tasks.single;
      expect(task.recovery.value?.cause, failure);
      final listings = (left.listings, right.listings);
      source.openCopy = null;
      await tester.tap(control('sftp-transfer-header-toggle'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      expect(find.textContaining('正在恢复中转'), findsOneWidget);
      if (label != null) {
        expect(find.textContaining(label), findsOneWidget);
      } else {
        expect(find.textContaining('两端连接断开'), findsNothing);
      }
      await tester.pump(const Duration(seconds: 1));
      await tester.pump();
      if (failure == SftpCopyInterruption.both) {
        expect(task.recovery.value?.attempt, 2, reason: task.error.value);
        expect(engine.sessions.last.copies, isEmpty);
        expect(engine.logins.where((id) => id == 'h2'), hasLength(2));
        await tester.pump(const Duration(seconds: 3));
      }
      await tester.pumpAndSettle();
      expect(task.status.value, TransferStatus.done, reason: task.error.value);
      expect(task.route.value, SftpCopyRoute.relayManual);
      final attempts = engine.sessions.expand((s) => s.copies).toList();
      expect(attempts.map((c) => c.$4), [false, true]);
      expect(attempts.last.$2, task.sourcePath);
      expect(attempts.last.$3, task.destinationPath);
      expect(engine.sessions.expand((s) => s.relayRequests), [true, true]);
      if (failure == SftpCopyInterruption.channel ||
          failure == SftpCopyInterruption.timeout) {
        expect(engine.logins, ['h1', 'h2']);
        expect((left.probes, right.probes), (probes.$1 + 1, probes.$2 + 1));
        expect((left.listings, right.listings), (listings.$1, listings.$2 + 1));
      } else if (reverse || failure == SftpCopyInterruption.source) {
        expect(engine.logins, ['h1', 'h2', 'h2']);
        if (reverse) {
          expect(right.copies.last.$1, same(engine.sessions.last));
        } else {
          expect(engine.sessions.last.copies.single.$1, same(right));
        }
        expect(right.closes, 0);
        expect(left.closes, 1);
      } else if (failure == SftpCopyInterruption.targetUnconfirmed) {
        expect(engine.logins, ['h1', 'h2', 'h1']);
        expect(left.copies.last.$1, same(engine.sessions.last));
        expect(left.closes, 0);
        expect(right.closes, greaterThanOrEqualTo(1));
      } else {
        expect(right.closes, greaterThanOrEqualTo(1));
        expect(left.closes, 1);
        expect(
          engine.logins.where((id) => id == 'h1'),
          hasLength(workspace ? 2 : 3),
        );
        expect(engine.logins.where((id) => id == 'h2'), hasLength(2));
        expect(attempts.last.$1, isNot(same(right)));
      }
      await Get.find<SessionController>().closeAll();
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('顶栏新建文件传输，先选左侧后选右侧，切换服务和标签保留各自任务', (tester) async {
    final (engine, key) = await pumpApp(tester, tools: FakeTerminalTools());
    await addTransferHosts(tester);
    await Get.find<SettingsController>().setThemeMode(AppThemeMode.dark);
    await tester.pumpAndSettle();
    final sessions = Get.find<SessionController>();
    final queue = Get.find<TransferController>();
    Future<void> tap(String id) => tapControl(tester, id);
    await tap('open-file-transfer');
    final tab = sessions.activeSession!;
    expect(tab.isFileWorkspace, isTrue);
    expect(tab.address, isEmpty);
    expect(sessions.recentHostIds, isEmpty);
    expect(engine.sessions, isEmpty);
    expect(find.byType(FileBrowserPane), findsNothing);
    expect(control('sftp-service-selector'), findsOneWidget);
    expect(control('sftp-right-service-selector'), findsOneWidget);
    await captureWidget(tester, key, 'sftp-transfer-new');
    await tap('sftp-service-selector');
    await tap('sftp-service-option-h2');
    final left = engine.sessions.single;
    expect(left.preparations, isEmpty);
    expect(control('sftp-local-/home/test/readme.txt'), findsOneWidget);
    expect(control('sftp-local-transfer-selected'), findsNothing);
    await tap('sftp-right-service-selector');
    expect(control('sftp-right-service-quick-local'), findsNothing);
    expect(control('sftp-right-service-option-h2'), findsNothing);
    await tap('sftp-right-service-option-h1');
    final right = engine.sessions.last;
    expect(left.preparations, [(right, false)]);
    expect(find.text('db-02 ↔ web-01'), findsOneWidget);
    expect(find.text('直连'), findsOneWidget);
    expect(find.text('SFTP'), findsNothing);
    expect(sessions.findByHost('h1', kind: SessionKind.fileTransfer), isNull);
    for (final id in ['h1', 'h2']) {
      final activity = sessions.hostActivity(id, gateway: false);
      expect(activity.active, isTrue);
      expect(activity.ready, isTrue);
      expect(activity.count, 1);
      expect(sessions.hasFileTransferFor(id), isTrue);
    }
    expect(sessions.hostActivity(tab.host.id, gateway: false).count, 0);
    await captureWidget(tester, key, 'sftp-transfer-services');
    await tap('sftp-route-selector');
    await tester.tap(find.text('仅通过 PagaShell 中转'));
    await tester.pumpAndSettle();
    final source = control('sftp-local-/home/test/readme.txt');
    final target = control('sftp-remote-/home/test/logs');
    await tester.tap(control('sftp-remote-/home/test/readme.txt'));
    await tester.pumpAndSettle();
    final oldDrag = tester.widget<Draggable<FileTransferDrag>>(source).data!;
    final active = StreamController<SftpTransferProgress>();
    left.openCopy = () => active.stream;
    await tester.drag(
      source,
      tester.getCenter(target) - tester.getCenter(source),
    );
    await tester.pump();
    final first = queue.tasksOf(tab.id).single;
    expect(first.rightService?.id, 'h1');
    expect(first.remoteScope, TransferController.serviceScope('h1'));
    expect(left.relayRequests, [true]);
    expect(left.copies.single.$1, same(right));
    await dragService(tester, 'h3', right: true);
    expect(first.status.value, TransferStatus.running);
    expect(engine.sessions, hasLength(3));
    final backup = engine.sessions.last;
    expect(left.preparations.last, (backup, false));
    expect(find.text('db-02 ↔ backup-03'), findsOneWidget);
    expect(sessions.hostActivity('h1', gateway: false).active, isFalse);
    expect(sessions.hostActivity('h1', gateway: false).ready, isTrue);
    expect(sessions.hostActivity('h3', gateway: false).active, isTrue);
    expect(sessions.hasFileTransferFor('h1'), isTrue);
    expect(find.text('直连'), findsOneWidget);
    expect(control('sftp-remote-selection-clear'), findsNothing);
    tester
        .widget<FileBrowserPane>(find.byType(FileBrowserPane).last)
        .onDrop(oldDrag, '/home/test/logs');
    await tester.pump();
    expect(left.copies, hasLength(1));
    left.openCopy = null;
    await tester.drag(
      source,
      tester.getCenter(target) - tester.getCenter(source),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 150));
    expect(queue.tasksOf(tab.id), hasLength(2));
    expect(left.relayRequests, [true, false]);
    expect(left.copies.last.$1, same(backup));
    expect(first.status.value, TransferStatus.running);
    active.add(const SftpTransferProgress(transferred: 12, total: 42));
    await tester.tap(control('sftp-transfer-header-toggle'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    await captureWidget(tester, key, 'sftp-file-transfer');
    active.add(const SftpTransferProgress(transferred: 42, total: 42));
    unawaited(active.close());
    await tester.pumpAndSettle();
    expect(first.status.value, TransferStatus.done);
    await tap('sftp-right-service-selector');
    await tap('sftp-right-service-quick-h1');
    expect(find.text('中转'), findsOneWidget);
    expect(engine.sessions, hasLength(3));
    await tap('open-file-transfer');
    final second = sessions.activeSessionId.value!;
    expect(second, isNot(tab.id));
    expect(sessions.tabs, hasLength(2));
    expect(queue.tasksOf(second), isEmpty);
    expect(find.byType(FileBrowserPane), findsNothing);
    await sessions.close(second);
    await tester.pumpAndSettle();
    expect(sessions.activeSessionId.value, tab.id);
    expect(find.text('中转'), findsOneWidget);
    expect(engine.sessions.every((end) => end.closes == 0), isTrue);
    await sessions.closeAll();
    await tester.pumpAndSettle();
    expect(engine.sessions.every((end) => end.closes == 1), isTrue);
    for (final id in ['h1', 'h2', 'h3']) {
      expect(sessions.hostActivity(id, gateway: false).count, 0);
      expect(sessions.hasFileTransferFor(id), isFalse);
    }
    expect(queue.tasks, isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets('顶栏文件传输支持先拖入右侧，左侧可选本机或服务，右侧重连后反向传输', (tester) async {
    final (engine, key) = await pumpApp(tester);
    await addTransferHosts(tester);
    final sessions = Get.find<SessionController>();
    Future<void> tap(String id) => tapControl(tester, id);
    await tap('open-file-transfer');
    await dragService(tester, 'h1', right: true);
    await tester.pumpAndSettle();
    final right = engine.sessions.single;
    expect(control('sftp-remote-transfer-selected'), findsNothing);
    expect(control('sftp-route-selector'), findsNothing);
    await tap('sftp-service-selector');
    expect(control('sftp-service-option-h1'), findsNothing);
    await tap('sftp-service-quick-local');
    expect(find.text('本机 ↔ web-01'), findsOneWidget);
    await tap('sftp-local-/local/upload.txt');
    await tap('sftp-local-transfer-selected');
    expect(right.uploads, [('/local/upload.txt', '/home/test/upload.txt')]);
    await dragService(tester, 'h2');
    await tester.pumpAndSettle();
    final left = engine.sessions.last;
    expect(left.preparations, [(right, false)]);
    right.listFailure = const SshEngineException('Channel send error');
    await tap('sftp-remote-refresh');
    final reconnected = engine.sessions.last;
    expect(engine.sessions, hasLength(3));
    expect(right.closes, 1);
    expect(sessions.hostActivity('h1', gateway: false).ready, isTrue);
    expect(left.preparations, [(right, false), (reconnected, false)]);
    final item = control('sftp-remote-/home/test/readme.txt');
    final folder = control('sftp-local-/home/test/logs');
    await tester.drag(item, tester.getCenter(folder) - tester.getCenter(item));
    await tester.pumpAndSettle();
    expect(reconnected.copies.single.$1, same(left));
    await tap('sftp-transfer-header-toggle');
    expect(find.textContaining('本机 → web-01'), findsOneWidget);
    expect(find.textContaining('web-01 → db-02'), findsOneWidget);
    tester.view.physicalSize = const Size(800, 600);
    await tester.pumpAndSettle();
    await captureWidget(tester, key, 'sftp-transfer-services-narrow');
    expect(tester.takeException(), isNull);
    await sessions.closeAll();
    await tester.pumpAndSettle();
  });

  testWidgets('右侧下载断线不影响其他服务，切回后仅在原服务续传', (tester) async {
    final (engine, _) = await pumpApp(tester);
    await addTransferHosts(tester);
    final sessions = Get.find<SessionController>();
    final queue = Get.find<TransferController>();
    Future<void> tap(String id) => tapControl(tester, id);
    await tap('open-file-transfer');
    await dragService(tester, 'h1', right: true);
    await tester.pumpAndSettle();
    await tap('sftp-service-selector');
    await tap('sftp-service-quick-local');
    final first = engine.sessions.single;
    final progress = StreamController<SftpTransferProgress>(
      onCancel: () async {},
    );
    first.pendingDownload = progress;
    await tap('sftp-remote-/home/test/readme.txt');
    await tap('sftp-remote-transfer-selected');
    final task = queue.tasks.single;
    progress.add(const SftpTransferProgress(transferred: 12, total: 42));
    progress.addError(const SshEngineException('Channel send error'));
    await tester.pumpAndSettle();
    unawaited(progress.close());
    expect(task.connectionInterrupted, isTrue);
    expect(sessions.hostActivity('h1', gateway: false).ready, isFalse);

    await dragService(tester, 'h2', right: true);
    await tester.pumpAndSettle();
    final other = engine.sessions.last;
    await tap('sftp-local-/local/upload.txt');
    await tap('sftp-local-transfer-selected');
    expect(other.uploads, [('/local/upload.txt', '/home/test/upload.txt')]);
    expect(task.status.value, TransferStatus.failed);
    expect(other.resumedDownloads, isEmpty);

    await dragService(tester, 'h1', right: true);
    expect(sessions.activeSession?.fileEndpoints?.right?.id, 'h1');
    await tester.pumpAndSettle();
    expect(first.closes, 1);
    expect(engine.sessions, hasLength(3));
    expect(engine.sessions.last.resumedDownloads, [
      (task.remotePath, task.localPath),
    ]);
    expect(task.status.value, TransferStatus.done);
    expect(sessions.hostActivity('h1', gateway: false).ready, isTrue);
    await sessions.closeAll();
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('服务右键文件传输菜单创建双栏标签，重复操作聚焦原标签', (tester) async {
    final (engine, key) = await pumpApp(tester);
    await menuAction(tester, '文件传输');
    final controller = Get.find<SessionController>();
    final transfer = controller.activeSessionId.value;
    expect(controller.sessions.single.kind, SessionKind.fileTransfer);
    expect(engine.sessions.single.shellStarts, 0);
    expect(
      find.descendant(
        of: find.byType(shadcn.KeyedTabItem<String>),
        matching: find.text('web-01'),
      ),
      findsOneWidget,
    );
    expect(find.byType(TerminalView), findsNothing);
    expect(find.text('本机'), findsOneWidget);
    expect(find.byKey(const ValueKey('sftp-service-selector')), findsOneWidget);
    expect(find.text('远程文件'), findsOneWidget);
    expect(find.text('SFTP'), findsNothing);
    await captureWidget(tester, key, 'sftp-workspace');
    final transferState = tester.state(find.byType(SftpPanel));
    tester.view.physicalSize = const Size(800, 600);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('agent-toggle')));
    await tester.pumpAndSettle();
    expect(tester.state(find.byType(SftpPanel)), same(transferState));
    expect(
      tester.getSize(find.byType(SftpPanel)).width,
      greaterThanOrEqualTo(AppTheme.agentMinWorkspaceWidth - 2),
    );
    expect(
      tester.getRect(find.byType(SftpPanel)).right,
      lessThan(tester.getRect(find.byKey(const ValueKey('agent-panel'))).left),
    );
    expect(tester.takeException(), isNull);
    await captureWidget(tester, key, 'sftp-independent-agent-small');
    await tester.tap(findAppIconButton('收起 Agent'));
    await tester.pumpAndSettle();
    tester.view.physicalSize = const Size(1280, 800);
    await tester.pumpAndSettle();
    await menuAction(tester, '文件传输');
    expect(controller.sessions, hasLength(1));
    expect(controller.activeSessionId.value, transfer);
    expect(engine.sessions, hasLength(1));
    expect(engine.sessions.single.shellStarts, 0);
    expect(tester.takeException(), isNull);
    await controller.closeAll();
    await tester.pumpAndSettle();
  });

  testWidgets('左栏下拉搜索服务，双向传输并保留本机和远程目录', (tester) async {
    final (engine, key) = await pumpApp(tester);
    final hosts = Get.find<HostController>();
    final base = hosts.sorted.single;
    await hosts.save(
      Host(
        id: 'h2',
        name: 'db-02',
        hostname: 'db.test',
        identityId: base.identityId,
      ),
    );
    await hosts.save(
      const Host(
        id: 'h3',
        name: 'desktop',
        hostname: 'desktop.test',
        serviceType: ServiceType.rdp,
      ),
    );
    await tester.pumpAndSettle();
    await menuAction(tester, '文件传输');
    final sessions = Get.find<SessionController>();
    final owner = sessions.activeSessionId.value!;
    final right = engine.sessions.single;
    final transfers = Get.find<TransferController>();
    Finder byKey(String value) => find.byKey(ValueKey(value));
    Future<void> tap(String value) async {
      await tester.tap(byKey(value));
      await tester.pump();
      if (value == 'sftp-service-selector') {
        await tester.pump(const Duration(milliseconds: 350));
      } else {
        await tester.pumpAndSettle();
      }
    }

    await tap('sftp-service-selector');
    expect(byKey('sftp-service-option-h1'), findsNothing);
    expect(byKey('sftp-service-option-h3'), findsNothing);
    await captureWidget(tester, key, 'sftp-peer-selector');
    await tester.enterText(
      find.descendant(
        of: byKey('sftp-service-search'),
        matching: find.byType(EditableText),
      ),
      'db.test',
    );
    await tester.pump(const Duration(milliseconds: 100));
    await tap('sftp-service-option-h2');
    expect(sessions.activeSessionId.value, owner);
    expect(sessions.sessions, hasLength(1));
    expect(engine.sessions, hasLength(2));
    final left = engine.sessions.last;
    expect(left.shellStarts, 0);
    expect(left.preparations, [(right, false)]);
    expect(left.copies, isEmpty);
    expect(find.text('直连'), findsOneWidget);
    final logs = byKey('sftp-local-/home/test/logs');
    await tester.tap(logs);
    await tester.pump(const Duration(milliseconds: 70));
    await tester.tap(logs);
    await tester.pumpAndSettle();
    expect(byKey('sftp-local-/home/test/logs/app.log'), findsOneWidget);
    right.route = SftpCopyRoute.relayUnreachable;
    await tap('sftp-remote-/home/test/readme.txt');
    await tap('sftp-remote-transfer-selected');
    expect(right.copies, [
      (left, '/home/test/readme.txt', '/home/test/logs/readme.txt', false),
    ]);
    expect(right.grants.single, isNull);
    expect(byKey('sftp-local-/home/test/logs/readme.txt'), findsOneWidget);
    final log = byKey('sftp-local-/home/test/logs/app.log');
    final goal =
        tester.getRect(byKey('sftp-remote-file-list')).bottomCenter -
        const Offset(0, 20);
    await tester.drag(log, goal - tester.getCenter(log));
    await tester.pumpAndSettle();
    expect(left.copies, [
      (right, '/home/test/logs/app.log', '/home/test/app.log', false),
    ]);
    expect(left.grants.single, isNull);
    expect(byKey('sftp-remote-/home/test/app.log'), findsOneWidget);
    expect(right.uploads, isEmpty);
    expect(left.downloads, isEmpty);
    expect(transfers.tasksOf(owner), hasLength(2));
    await tap('sftp-transfer-header-toggle');
    expect(find.text('直连'), findsNWidgets(2));
    expect(find.text('PagaShell 中转'), findsOneWidget);
    expect(find.textContaining('db-02 → web-01'), findsOneWidget);
    expect(find.textContaining('web-01 → db-02'), findsOneWidget);
    await captureWidget(tester, key, 'sftp-peer-transfer');
    tester.view.physicalSize = const Size(800, 600);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    await tap('sftp-service-selector');
    await tap('sftp-service-quick-local');
    expect(find.text('downloads'), findsOneWidget);
    await tap('sftp-service-selector');
    await tap('sftp-service-quick-h2');
    expect(engine.sessions, hasLength(2));
    expect(left.preparations, [(right, false), (right, false)]);
    expect(byKey('sftp-local-/home/test/logs/app.log'), findsOneWidget);
    await sessions.closeAll();
    await tester.pumpAndSettle();
    expect(left.closes, 1);
    expect(right.closes, 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets('选择服务立即连接，悬浮包含服务图标，手动中转不使用密码且可切回直连', (tester) async {
    final (engine, key) = await pumpApp(tester);
    final hosts = Get.find<HostController>();
    await hosts.save(
      Host(
        id: 'h2',
        name: 'Oracle',
        hostname: 'db.test',
        identityId: hosts.sorted.single.identityId,
      ),
    );
    await Get.find<SettingsController>().setThemeMode(AppThemeMode.dark);
    await tester.pumpAndSettle();
    await menuAction(tester, '文件传输');
    final routes = StreamController<SftpCopyRoute>();
    engine.prepare = () => routes.stream;
    Finder byKey(String id) => find.byKey(ValueKey(id));
    final selector = byKey('sftp-service-selector');
    final mode = byKey('sftp-route-selector');
    Future<void> tap(Finder finder) async {
      await tester.tap(finder);
      if (finder == mode) {
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        return;
      }
      await tester.pumpAndSettle();
    }

    expect(mode, findsNothing);
    await tester.tap(selector);
    await tester.pump(const Duration(milliseconds: 350));
    await tap(byKey('sftp-service-option-h2'));
    final left = engine.sessions.last;
    final right = engine.sessions.first;
    expect(left.preparations, [(right, false)]);
    expect(find.text('检测中…'), findsOneWidget);
    expect(Get.find<TransferController>().tasks, isEmpty);
    routes.add(SftpCopyRoute.directPull);
    await tester.pumpAndSettle();
    expect(find.text('直连'), findsOneWidget);
    expect(find.text('SFTP'), findsNothing);
    final icon = find.descendant(
      of: selector,
      matching: find.byWidgetPredicate(
        (widget) => widget is AppIcon && widget.icon == AppIcons.server,
      ),
    );
    expect(icon, findsOneWidget);
    final before = tester.getRect(selector);
    final previous = FocusManager.instance.highlightStrategy;
    FocusManager.instance.highlightStrategy =
        FocusHighlightStrategy.alwaysTraditional;
    addTearDown(() => FocusManager.instance.highlightStrategy = previous);
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer();
    addTearDown(mouse.removePointer);
    await mouse.moveTo(tester.getCenter(icon));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 40));
    await tester.pump(const Duration(milliseconds: 220));
    expect(tester.getRect(selector), before);
    expect(before.right, lessThan(tester.getRect(mode).left));
    await captureWidget(tester, key, 'sftp-peer-hover');
    await mouse.moveTo(Offset.zero);
    await tester.pumpAndSettle();
    await tap(mode);
    await captureWidget(tester, key, 'sftp-peer-mode');
    await tap(find.text('自动（优先直连）'));
    await tap(byKey('sftp-local-password-grant'));
    await tap(byKey('sftp-confirm-password-grant'));
    await tap(mode);
    await tap(find.text('仅通过 PagaShell 中转'));
    expect(find.text('中转'), findsOneWidget);
    expect(routes.hasListener, isFalse);
    unawaited(routes.close());
    expect(byKey('sftp-local-password-grant'), findsNothing);
    expect(byKey('sftp-remote-password-grant'), findsNothing);
    final source = byKey('sftp-remote-/home/test/readme.txt');
    final folder = byKey('sftp-local-/home/test/logs');
    await tester.drag(
      source,
      tester.getCenter(folder) - tester.getCenter(source),
    );
    await tester.pumpAndSettle();
    expect(right.relayRequests, [true]);
    expect(right.grants, [null]);
    expect(
      Get.find<TransferController>().tasks.single.route.value,
      SftpCopyRoute.relayManual,
    );
    final observed = StreamController<SftpCopyRoute>();
    left.prepare = () => observed.stream;
    await tap(mode);
    await tap(find.text('自动（优先直连）'));
    observed.add(SftpCopyRoute.directPull);
    await tester.pumpAndSettle();
    expect(find.text('直连'), findsOneWidget);
    expect(left.preparations, [(right, false), (right, true)]);
    expect(
      tester
          .widget<FileBrowserPane>(find.byType(FileBrowserPane).first)
          .passwordGranted,
      isFalse,
    );
    observed.add(SftpCopyRoute.relayInterrupted);
    await tester.pumpAndSettle();
    expect(find.text('中转'), findsOneWidget);
    await observed.close();
    left.prepare = () => Stream.value(SftpCopyRoute.directPush);
    await tap(mode);
    await tap(find.text('重新检测直连'));
    expect(left.preparations, [(right, false), (right, true), (right, true)]);
    expect(find.text('直连'), findsOneWidget);
    tester.view.physicalSize = const Size(800, 600);
    await tester.pumpAndSettle();
    await captureWidget(tester, key, 'sftp-peer-narrow');
    expect(find.text('直连'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await Get.find<SessionController>().closeAll();
    await tester.pumpAndSettle();
  });

  testWidgets('服务间预连接随两端的实际会话更新，普通刷新不重复连接', (tester) async {
    final (engine, _) = await pumpApp(tester);
    final hosts = Get.find<HostController>();
    await hosts.save(
      Host(
        id: 'h2',
        name: 'db',
        hostname: 'db.test',
        identityId: hosts.sorted.single.identityId,
      ),
    );
    await tester.pumpAndSettle();
    await menuAction(tester, '文件传输');
    Finder byKey(String id) => find.byKey(ValueKey(id));
    await tester.tap(byKey('sftp-service-selector'));
    await tester.pump(const Duration(milliseconds: 350));
    await tester.tap(byKey('sftp-service-option-h2'));
    await tester.pumpAndSettle();
    final left = engine.sessions.last;
    final right = engine.sessions.first;
    await tester.tap(byKey('sftp-local-refresh'));
    await tester.pumpAndSettle();
    expect(left.preparations, [(right, false)]);
    left.listFailure = const SshEngineException('Channel send error');
    await tester.tap(byKey('sftp-local-refresh'));
    await tester.pumpAndSettle();
    final replacement = engine.sessions.last;
    expect(replacement, isNot(same(left)));
    expect(replacement.preparations, [(right, false)]);
    right.listFailure = const SshEngineException('Channel send error');
    await tester.tap(byKey('sftp-remote-refresh'));
    await tester.pumpAndSettle();
    expect(engine.sessions, hasLength(4));
    expect(replacement.preparations, [
      (right, false),
      (engine.sessions.last, false),
    ]);
    expect(find.text('直连'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await Get.find<SessionController>().closeAll();
    await tester.pumpAndSettle();
  });

  testWidgets('密码传递须确认接收方，仅授权一批，切换会话或撤销后不保留', (tester) async {
    final (engine, key) = await pumpApp(tester);
    final hosts = Get.find<HostController>();
    await hosts.save(
      Host(
        id: 'h2',
        name: 'db-02',
        hostname: 'db.test',
        port: 2222,
        identityId: hosts.sorted.single.identityId,
      ),
    );
    await tester.pumpAndSettle();
    await menuAction(tester, '文件传输');
    Finder byKey(String id) => find.byKey(ValueKey(id));
    Future<void> tap(String id) async {
      await tester.tap(byKey(id));
      await tester.pump();
      if (id == 'sftp-service-selector') {
        await tester.pump(const Duration(milliseconds: 350));
      } else {
        await tester.pumpAndSettle();
      }
    }

    const grant = 'sftp-local-password-grant';
    const confirm = 'sftp-confirm-password-grant';
    expect(byKey(grant), findsNothing);
    await tap('sftp-service-selector');
    await tap('sftp-service-option-h2');
    final left = engine.sessions.last;
    final right = engine.sessions.first;
    bool active() => tester
        .widget<FileBrowserPane>(find.byType(FileBrowserPane).first)
        .passwordGranted;
    expect(active(), isFalse);
    await tap(grant);
    expect(find.text('db-02 · test@db.test:2222'), findsOneWidget);
    expect(find.text('web-01 · example.test:22'), findsOneWidget);
    expect(find.textContaining('secret'), findsNothing);
    await captureWidget(tester, key, 'sftp-peer-password');
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(active(), isFalse);
    await tap(grant);
    await tap(confirm);
    expect(active(), isTrue);
    await tap(grant);
    expect(active(), isFalse);
    await tap(grant);
    await tap(confirm);
    await tap('sftp-service-selector');
    await tap('sftp-service-quick-local');
    await tap('sftp-service-selector');
    await tap('sftp-service-quick-h2');
    expect(active(), isFalse);
    await tap(grant);
    await tap(confirm);
    final stopped = Completer<void>();
    final failing = StreamController<SftpTransferProgress>(
      onCancel: () => stopped.future,
    );
    right.openCopy = () => failing.stream;
    final item = byKey('sftp-remote-/home/test/readme.txt');
    final folder = byKey('sftp-local-/home/test/logs');
    await tester.drag(item, tester.getCenter(folder) - tester.getCenter(item));
    await tester.pump();
    failing.addError(const SshEngineException('传输失败'));
    await tester.pumpAndSettle();
    unawaited(failing.close());
    expect(active(), isFalse);
    expect(right.grants.single!.permits(left, right), isTrue);
    expect(right.grants.single!.permits(right, left), isFalse);
    right.openCopy = null;
    await tap(grant);
    await tap(confirm);
    expect(active(), isTrue);
    await tap('sftp-transfer-header-toggle');
    await tester.tap(findAppIconButton('重试传输'));
    await tester.pump();
    expect(active(), isFalse);
    expect(right.grants, hasLength(1));
    stopped.complete();
    await tester.pumpAndSettle();
    expect(right.grants, hasLength(2));
    expect(right.grants.last, isNull);
    expect(Get.find<TransferController>().tasks.single.retrying.value, isFalse);
    expect(
      Get.find<TransferController>().tasks.single.status.value,
      TransferStatus.done,
    );
    await Get.find<SessionController>().closeAll();
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('从侧栏拖入服务，传输中切换第三台服务不改变目标或中止任务', (tester) async {
    final (engine, _) = await pumpApp(tester);
    final hosts = Get.find<HostController>();
    final identity = hosts.sorted.single.identityId;
    for (final id in ['second', 'third']) {
      await hosts.save(
        Host(id: id, name: id, hostname: '$id.test', identityId: identity),
      );
    }
    await tester.pumpAndSettle();
    await menuAction(tester, '文件传输');
    final controller = Get.find<SessionController>();
    final right = engine.sessions.single;
    Finder key(String value) => find.byKey(ValueKey(value));
    await dragService(tester, 'second');
    await tester.pumpAndSettle();
    expect(engine.sessions, hasLength(2));
    final left = engine.sessions.last;
    final active = StreamController<SftpTransferProgress>();
    right.openCopy = () => active.stream;
    final item = key('sftp-remote-/home/test/readme.txt');
    final directory = key('sftp-local-/home/test/logs');
    await tester.drag(
      item,
      tester.getCenter(directory) - tester.getCenter(item),
    );
    await tester.pump();
    expect(right.copies, [
      (left, '/home/test/readme.txt', '/home/test/logs/readme.txt', false),
    ]);
    final task = Get.find<TransferController>().tasks.single;
    active.add(
      const SftpTransferProgress(
        transferred: 12,
        total: 42,
        route: SftpCopyRoute.directPush,
      ),
    );
    await tester.pump(const Duration(milliseconds: 200));
    await dragService(tester, 'third');
    expect(engine.sessions, hasLength(3));
    expect(left.closes, 0);
    expect(task.status.value, TransferStatus.running);
    expect(task.copy?.peerId, 'second');
    expect(task.destinationPath, '/home/test/logs/readme.txt');
    expect(controller.sessions, hasLength(1));
    expect(
      tester.widget<FileBrowserPane>(find.byType(FileBrowserPane).first).peerId,
      'third',
    );
    active.add(
      const SftpTransferProgress(
        transferred: 42,
        total: 42,
        route: SftpCopyRoute.relayInterrupted,
      ),
    );
    unawaited(active.close());
    await tester.pumpAndSettle();
    expect(task.route.value, SftpCopyRoute.relayInterrupted);
    expect(task.status.value, TransferStatus.done);
    await controller.closeAll();
    await tester.pumpAndSettle();
    expect(engine.sessions.every((session) => session.closes == 1), isTrue);
    expect(tester.takeException(), isNull);
  });

  testWidgets('从终端右键打开已有传输标签保留目录，关闭终端不影响文件传输', (tester) async {
    final (engine, key) = await pumpApp(tester);
    await menuAction(tester, '文件传输');
    await tester.tap(find.text('downloads'));
    await tester.pump(const Duration(milliseconds: 80));
    await tester.tap(find.text('downloads'));
    await tester.pumpAndSettle();
    await menuAction(tester, '新建会话');
    expect(
      tester
          .widget<shadcn.TabPane<String>>(find.byType(shadcn.TabPane<String>))
          .focused,
      1,
    );
    await captureWidget(tester, key, 'ssh-sftp-tab-pane');
    expect(find.byType(TerminalView), findsOneWidget);
    expect(find.byType(SftpPanel), findsNothing);
    expect(find.byType(SftpPanel, skipOffstage: false), findsOneWidget);
    expect(engine.sessions.last.shellStarts, 1);
    final controller = Get.find<SessionController>();
    await menuAction(tester, '文件传输');
    expect(controller.sessions, hasLength(2));
    expect(engine.sessions, hasLength(2));
    expect(controller.activeSession!.kind, SessionKind.fileTransfer);
    expect(
      find.byKey(const ValueKey('sftp-path-/local/downloads')),
      findsOneWidget,
    );
    await tester.tap(findAppIconButton('关闭标签').last);
    await tester.pumpAndSettle();
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    expect(controller.sessions.single.kind, SessionKind.fileTransfer);
    expect(engine.sessions.first.closes, 0);
    expect(engine.sessions.last.closes, 1);
    expect(find.byType(SftpPanel), findsOneWidget);
    await controller.closeActive();
    await tester.pumpAndSettle();
    expect(engine.sessions.first.closes, 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets('连接通道关闭后刷新重连，保留标签、两侧目录和其他终端连接', (tester) async {
    final (engine, _) = await pumpApp(tester);
    await menuAction(tester, '新建会话');
    final terminal = engine.sessions.single;
    await menuAction(tester, '文件传输');
    final controller = Get.find<SessionController>();
    final id = controller.activeSessionId.value;
    final panelState = tester.state(find.byType(SftpPanel));
    Finder pane(FileBrowserSide side) => find.byWidgetPredicate(
      (widget) => widget is FileBrowserPane && widget.side == side,
    );
    tester
        .widget<FileBrowserPane>(pane(FileBrowserSide.local))
        .onNavigate('/local/downloads');
    tester
        .widget<FileBrowserPane>(pane(FileBrowserSide.remote))
        .onNavigate('/home/test/logs');
    await tester.pumpAndSettle();
    final stale = engine.sessions.last;
    stale.listFailure = const SshEngineException('Channel send error');
    tester
        .widget<FileBrowserPane>(pane(FileBrowserSide.remote))
        .onNavigate('/home/test/logs');
    await tester.pumpAndSettle();
    expect(
      find.text(SshEngineException.connectionClosedMessage),
      findsOneWidget,
    );
    await tester.tap(
      find.descendant(
        of: pane(FileBrowserSide.remote),
        matching: findAppIconButton('刷新'),
      ),
    );
    await tester.pumpAndSettle();
    expect(engine.sessions, hasLength(3));
    expect(stale.closes, 1);
    expect(terminal.closes, 0);
    expect(controller.activeSessionId.value, id);
    expect(tester.state(find.byType(SftpPanel)), same(panelState));
    expect(
      tester.widget<FileBrowserPane>(pane(FileBrowserSide.remote)).cwd,
      '/home/test/logs',
    );
    expect(
      tester.widget<FileBrowserPane>(pane(FileBrowserSide.local)).cwd,
      '/local/downloads',
    );
    expect(find.text('app.log'), findsOneWidget);
    expect(find.text(SshEngineException.connectionClosedMessage), findsNothing);
    expect(tester.takeException(), isNull);
    await tester.runAsync(controller.closeAll);
    await tester.pumpAndSettle();
  });

  for (final refresh in [false, true]) {
    testWidgets('SFTP 下载中断后${refresh ? '刷新远程目录' : '重试该任务'}即可恢复原任务', (
      tester,
    ) async {
      final (engine, _) = await pumpApp(tester);
      await menuAction(tester, '文件传输');
      final sessions = Get.find<SessionController>();
      final transfers = Get.find<TransferController>();
      final first = engine.sessions.single;
      final progress = StreamController<SftpTransferProgress>(
        onCancel: () async {},
      );
      first.pendingDownload = progress;
      await tester.tap(find.text('readme.txt'));
      await tester.pumpAndSettle();
      await tester.tap(findAppIconButton('下载所选文件'));
      await tester.pumpAndSettle();
      final task = transfers.tasks.single;
      progress.add(const SftpTransferProgress(transferred: 12, total: 42));
      progress.addError(const SshEngineException('Channel send error'));
      await tester.pumpAndSettle();
      unawaited(progress.close());
      expect(task.status.value, TransferStatus.failed);
      expect(task.transferred.value, 12);
      expect(
        find.text(SshEngineException.connectionClosedMessage),
        findsOneWidget,
      );
      if (refresh) {
        await tester.tap(
          find.descendant(
            of: find.byWidgetPredicate(
              (widget) =>
                  widget is FileBrowserPane &&
                  widget.side == FileBrowserSide.remote,
            ),
            matching: findAppIconButton('刷新'),
          ),
        );
      } else {
        await tester.tap(
          find.byKey(const ValueKey('sftp-transfer-header-toggle')),
        );
        await tester.pumpAndSettle();
        await tester.tap(findAppIconButton('重试传输'));
      }
      await tester.pumpAndSettle();
      expect(engine.sessions, hasLength(2));
      expect(engine.sessions.last.resumedDownloads, [
        (task.remotePath, task.localPath),
      ]);
      expect(first.closes, 1);
      expect(transfers.tasks, [task]);
      expect(task.status.value, TransferStatus.done);
      expect(task.transferred.value, 42);
      expect(
        find.text(SshEngineException.connectionClosedMessage),
        findsNothing,
      );
      await tester.runAsync(sessions.closeAll);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('标签支持向左右拖到邻项前后，保持选中项及终端和传输页面状态', (tester) async {
    final (engine, key) = await pumpApp(tester);
    final controller = Get.find<SessionController>();
    await menuAction(tester, '文件传输');
    final transfer = controller.activeSessionId.value!;
    await tester.tap(find.text('downloads'));
    await tester.pump(const Duration(milliseconds: 80));
    await tester.tap(find.text('downloads'));
    await tester.pumpAndSettle();
    final transferState = tester.state(find.byType(SftpPanel));
    await menuAction(tester, '新建会话');
    final first = controller.activeSessionId.value!;
    final terminal = controller.activeSession!.terminal!;
    final terminalView = find.byWidgetPredicate(
      (widget) =>
          widget is TerminalView && identical(widget.terminal, terminal),
      skipOffstage: false,
    );
    final terminalState = tester.state(terminalView);
    await menuAction(tester, '新建会话');
    final second = controller.activeSessionId.value!;

    void expectOrder(List<String> ids, String activeId) {
      expect(controller.sessions.map((session) => session.id), ids);
      expect(controller.activeSessionId.value, activeId);
      expect(
        tester
            .widget<shadcn.TabPane<String>>(find.byType(shadcn.TabPane<String>))
            .focused,
        ids.indexOf(activeId),
      );
    }

    // 向右放在目标前方，官方回调中的旧索引不能激活相邻标签。
    await dragTab(tester, transfer, second, after: false);
    expectOrder([first, transfer, second], transfer);
    await dragTab(tester, transfer, second, after: true);
    expectOrder([first, second, transfer], transfer);
    // 向左放在目标后方时同样按会话 ID 保留选中项。
    await dragTab(tester, transfer, first, after: true);
    expectOrder([first, transfer, second], transfer);
    expect(tester.state(find.byType(SftpPanel)), same(transferState));
    expect(
      find.byKey(const ValueKey('sftp-path-/local/downloads')),
      findsOneWidget,
    );
    await captureWidget(tester, key, 'reordered-session-tabs');
    await dragTab(tester, second, first, after: false);
    expectOrder([second, first, transfer], second);

    expect(tester.state(terminalView), same(terminalState));
    expect(controller.sessions[1].terminal, same(terminal));
    expect(engine.sessions, hasLength(3));
    expect(engine.sessions.map((session) => session.shellStarts), [0, 1, 1]);
    expect(engine.sessions.every((session) => session.closes == 0), isTrue);
    await tester.runAsync(controller.closeAll);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('各类标签拖动中刷新仍能排序，后续可选中和右键关闭', (tester) async {
    await pumpApp(tester, tools: FakeTerminalTools());
    tester.view.physicalSize = Size(SessionKind.values.length * 320.0, 800);
    final controller = Get.find<SessionController>();
    final ids = [for (final kind in SessionKind.values) kind.name];
    controller.sessions.addAll([
      for (final kind in SessionKind.values)
        Session(
          id: kind.name,
          host: Host(id: kind.name, name: kind.name, hostname: 'test'),
          kind: kind,
          phase: SessionPhase.failed,
          error: 'fixture',
          dockerTarget:
              kind == SessionKind.containerLogs ||
                  kind == SessionKind.containerTerminal
              ? const DockerTerminalTarget(
                  id: '0123456789ab',
                  name: 'fixture-container',
                )
              : null,
        ),
    ]);
    controller.activate(ids.last);
    await tester.pumpAndSettle();
    final source = tester.getRect(sessionTab(ids.first));
    final target = tester.getRect(sessionTab(ids.last));
    expect(sessionTab(ids.first).hitTestable(), findsOneWidget);
    expect(sessionTab(ids.last).hitTestable(), findsOneWidget);
    final gesture = await tester.startGesture(
      source.centerLeft + const Offset(32, 0),
      kind: PointerDeviceKind.mouse,
    );
    await gesture.moveBy(const Offset(24, 0));
    await tester.pump();
    expect(controller.activeSessionId.value, ids.first);
    final updated = controller.sessions.first.copyWith(
      host: controller.sessions.first.host.copyWith(name: 'updated'),
    );
    controller.sessions[0] = updated;
    await tester.pump();
    expect(tester.takeException(), isNull);
    await gesture.moveTo(
      Offset(target.left + target.width * 0.75, target.center.dy),
    );
    await tester.pump(const Duration(milliseconds: 100));
    await gesture.up();
    await tester.pumpAndSettle();

    expect(controller.sessions.map((session) => session.id), [
      ...ids.skip(1),
      ids.first,
    ]);
    expect(controller.sessions.last, same(updated));
    expect(controller.activeSessionId.value, ids.first);
    await tester.tap(sessionTab(ids.last));
    await tester.pumpAndSettle();
    expect(controller.activeSessionId.value, ids.last);
    await tabMenuAction(tester, ids.first, '关闭当前标签');
    expect(controller.sessions.map((session) => session.id), ids.skip(1));
    expect(controller.activeSessionId.value, ids.last);
    expect(tester.takeException(), isNull);
    await controller.closeAll();
    await tester.pumpAndSettle();
  });

  testWidgets('按服务区分传输标签，关闭后再打开才创建新标签', (tester) async {
    final (engine, _) = await pumpApp(tester);
    final hosts = Get.find<HostController>();
    final firstHost = hosts.hosts.single;
    await hosts.save(
      Host(
        id: 'h2',
        name: 'web-02',
        hostname: firstHost.hostname,
        identityId: firstHost.identityId,
      ),
    );
    await tester.pumpAndSettle();
    final controller = Get.find<SessionController>();
    await menuAction(tester, '文件传输');
    final first = controller.activeSessionId.value!;
    await menuAction(tester, '文件传输', hostName: 'web-02');
    final second = controller.activeSessionId.value!;
    expect(second, isNot(first));
    expect(controller.activeSession!.host.id, 'h2');
    await menuAction(tester, '文件传输');
    expect(controller.activeSessionId.value, first);
    expect(controller.sessions, hasLength(2));
    expect(engine.sessions, hasLength(2));
    await controller.close(first);
    await tester.pumpAndSettle();
    await menuAction(tester, '文件传输');
    expect(controller.activeSessionId.value, isNot(first));
    expect(controller.activeSession!.host.id, 'h1');
    expect(controller.sessions, hasLength(2));
    expect(engine.sessions, hasLength(3));
    expect(engine.sessions.first.closes, 1);
    expect(engine.sessions[1].closes, 0);
    await controller.closeAll();
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('同时准备文件传输连接只创建一个标签和连接', (tester) async {
    final (engine, _) = await pumpApp(tester);
    final host = Get.find<HostController>().hosts.single;
    final context = tester.element(find.text('web-01'));
    await Future.wait([
      connectToHost(context, host, kind: SessionKind.fileTransfer),
      connectToHost(context, host, kind: SessionKind.fileTransfer),
    ]);
    await tester.pumpAndSettle();
    final controller = Get.find<SessionController>();
    expect(controller.sessions, hasLength(1));
    expect(engine.sessions, hasLength(1));
    await controller.closeAll();
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('标签右键关闭当前仅关闭右键目标，保留当前激活会话', (tester) async {
    final (engine, _) = await pumpApp(tester);
    final controller = Get.find<SessionController>();
    await menuAction(tester, '文件传输');
    final transfer = controller.activeSessionId.value!;
    await menuAction(tester, '新建会话');
    final terminal = controller.activeSessionId.value;

    await tabMenuAction(tester, transfer, '关闭当前标签');

    expect(controller.sessions.single.id, terminal);
    expect(controller.activeSessionId.value, terminal);
    expect(engine.sessions.first.closes, 1);
    expect(engine.sessions.last.closes, 0);
    expect(find.byType(TerminalView), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.runAsync(controller.closeAll);
    await tester.pumpAndSettle();
  });

  testWidgets('标签右键关闭其他保留目标传输标签及其目录状态', (tester) async {
    final (engine, _) = await pumpApp(tester);
    final controller = Get.find<SessionController>();
    await menuAction(tester, '文件传输');
    final transfer = controller.activeSessionId.value!;
    await tester.tap(find.text('downloads'));
    await tester.pump(const Duration(milliseconds: 80));
    await tester.tap(find.text('downloads'));
    await tester.pumpAndSettle();
    await menuAction(tester, '新建会话');
    await menuAction(tester, '新建会话');
    expect(controller.activeSessionId.value, isNot(transfer));

    await tabMenuAction(tester, transfer, '关闭其他标签');

    expect(controller.sessions.single.id, transfer);
    expect(controller.activeSessionId.value, transfer);
    expect(engine.sessions.map((session) => session.closes), [0, 1, 1]);
    expect(find.byType(SftpPanel), findsOneWidget);
    expect(
      find.byKey(const ValueKey('sftp-path-/local/downloads')),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
    await tester.runAsync(controller.closeAll);
    await tester.pumpAndSettle();
  });

  testWidgets('标签右键关闭全部释放连接并回到空工作区，保留标签栏', (tester) async {
    final (engine, _) = await pumpApp(tester);
    final controller = Get.find<SessionController>();
    await menuAction(tester, '文件传输');
    await menuAction(tester, '新建会话');

    await tabMenuAction(tester, controller.activeSessionId.value!, '关闭全部标签');

    expect(controller.sessions, isEmpty);
    expect(controller.activeSessionId.value, isNull);
    expect(engine.sessions.every((session) => session.closes == 1), isTrue);
    expect(find.byType(shadcn.KeyedTabItem<String>), findsNothing);
    expect(find.byType(shadcn.TabPane<String>), findsOneWidget);
    expect(
      find.byKey(const ValueKey('open-workbench')).hitTestable(),
      findsOneWidget,
    );
    expect(find.byKey(const ValueKey('welcome-command-bar')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('窄窗口从列表切换标签会自动完整展示，关闭标签保留其他会话', (tester) async {
    final (_, key) = await pumpApp(tester);
    tester.view.physicalSize = const Size(800, 600);
    await menuAction(tester, '文件传输');
    final controller = Get.find<SessionController>();
    final transferId = controller.activeSessionId.value;
    for (var index = 0; index < 8; index++) {
      controller.sessions.add(
        Session(
          id: 'overflow-$index',
          host: Host(
            id: 'host-$index',
            name: 'production-server-with-long-name-$index',
            hostname: 'example.test',
          ),
          phase: SessionPhase.failed,
          error: '连接失败',
        ),
      );
    }
    await tester.pumpAndSettle();
    await captureWidget(tester, key, 'narrow-tab-pane');
    expect(tester.takeException(), isNull);
    final workbench = find.byKey(const ValueKey('open-workbench'));
    final pinned = tester.getRect(workbench);
    final originalTabs = controller.tabs.map((tab) => tab.id).toList();
    await tester.tap(findAppIconButton('会话列表'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('工作区'), findsNothing);
    await tester.tap(find.text('production-server-with-long-name-7 · 终端'));
    await tester.pumpAndSettle();
    expect(controller.activeSessionId.value, 'overflow-7');

    final tabList = find.descendant(
      of: find.byType(shadcn.TabPane<String>),
      matching: find.byWidgetPredicate(
        (widget) =>
            widget is ListView && widget.scrollDirection == Axis.horizontal,
      ),
    );
    void expectTabVisible(String title) {
      final tab = find.widgetWithText(shadcn.KeyedTabItem<String>, title);
      expect(tab, findsOneWidget);
      final viewport = tester.getRect(tabList);
      final bounds = tester.getRect(tab);
      expect(bounds.left, greaterThanOrEqualTo(viewport.left));
      expect(bounds.right, lessThanOrEqualTo(viewport.right));
    }

    expectTabVisible('production-server-with-long-name-7');
    expect(tester.getRect(workbench), pinned);
    await tester.tap(workbench);
    await tester.pumpAndSettle();
    expect(controller.activeSessionId.value, isNull);
    expect(controller.tabs.map((tab) => tab.id), orderedEquals(originalTabs));
    expect(find.byKey(const ValueKey('welcome-command-bar')), findsOneWidget);
    expect(tester.getRect(workbench), pinned);

    // 从右端再切回左侧不可见项，确认两个方向都能自动定位。
    await tester.tap(findAppIconButton('会话列表'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.text('production-server-with-long-name-1 · 终端'));
    await tester.pumpAndSettle();
    expect(controller.activeSessionId.value, 'overflow-1');
    expectTabVisible('production-server-with-long-name-1');

    // 快捷键等通过控制器切换标签时，也需要展示当前标签。
    controller.activate('overflow-7');
    await tester.pumpAndSettle();
    expectTabVisible('production-server-with-long-name-7');
    final lastTab = find.widgetWithText(
      shadcn.KeyedTabItem<String>,
      'production-server-with-long-name-7',
    );
    expect(lastTab, findsOneWidget);
    await tester.tap(
      find.descendant(of: lastTab, matching: findAppIconButton('关闭标签')),
    );
    await tester.pumpAndSettle();
    expect(controller.activeSessionId.value, 'overflow-6');
    expectTabVisible('production-server-with-long-name-6');

    tester.view.physicalSize = const Size(720, 600);
    await tester.pumpAndSettle();
    expectTabVisible('production-server-with-long-name-6');

    // 手动浏览其他标签后，连接状态等刷新不应把滚动位置拉回选中项。
    final tabScroll = tester.state<ScrollableState>(
      find.descendant(of: tabList, matching: find.byType(Scrollable)),
    );
    tabScroll.position.jumpTo(0);
    await tester.pumpAndSettle();
    controller.sessions.refresh();
    await tester.pumpAndSettle();
    expect(tabScroll.position.pixels, 0);

    // 再次从菜单选择当前会话，也要能找回手动滚出视口的当前标签。
    await tester.tap(findAppIconButton('会话列表'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.text('production-server-with-long-name-6 · 终端'));
    await tester.pumpAndSettle();
    expectTabVisible('production-server-with-long-name-6');
    expect(
      controller.sessions.any((session) => session.id == transferId),
      isTrue,
    );
    expect(find.byType(SftpPanel, skipOffstage: false), findsOneWidget);
    expect(tester.takeException(), isNull);
    for (final session in controller.sessions.toList()) {
      await controller.close(session.id);
    }
    await tester.pumpAndSettle();
  });

  testWidgets('大量长短标签混排时切换到远处标签仍完整可见', (tester) async {
    await pumpApp(tester);
    tester.view.physicalSize = const Size(800, 600);
    final controller = Get.find<SessionController>();
    controller.sessions.addAll([
      for (var index = 0; index < 60; index++)
        Session(
          id: 'mixed-$index',
          host: Host(
            id: 'mixed-host-$index',
            name: index % 3 == 0 ? 'production-server-$index' : 's$index',
            hostname: 'example.test',
          ),
          phase: SessionPhase.failed,
          error: '连接失败',
        ),
    ]);
    controller.activate('mixed-0');
    await tester.pumpAndSettle();

    final tabList = find.descendant(
      of: find.byType(shadcn.TabPane<String>),
      matching: find.byWidgetPredicate(
        (widget) =>
            widget is ListView && widget.scrollDirection == Axis.horizontal,
      ),
    );
    for (final index in [45, 12, 59, 0, 31]) {
      controller.activate('mixed-$index');
      await tester.pumpAndSettle();
      final tab = find.descendant(
        of: tabList,
        matching: find.byKey(ValueKey('mixed-$index')),
      );
      expect(tab, findsOneWidget);
      final viewport = tester.getRect(tabList);
      final bounds = tester.getRect(tab);
      expect(bounds.left, greaterThanOrEqualTo(viewport.left));
      expect(bounds.right, lessThanOrEqualTo(viewport.right));
    }

    // 前一次定位尚在动画中时切换，最终仍展示最新选中的标签。
    controller.activate('mixed-32');
    await tester.pump();
    controller.activate('mixed-2');
    await tester.pumpAndSettle();
    final viewport = tester.getRect(tabList);
    final bounds = tester.getRect(
      find.descendant(
        of: tabList,
        matching: find.byKey(const ValueKey('mixed-2')),
      ),
    );
    expect(bounds.left, greaterThanOrEqualTo(viewport.left));
    expect(bounds.right, lessThanOrEqualTo(viewport.right));
    expect(tester.takeException(), isNull);
  });

  testWidgets('三栏同时展开且打开 3 个标签时自适应收窄，末标签与关闭按钮完整可见不滚动', (tester) async {
    await pumpApp(tester);
    tester.view.physicalSize = const Size(1200, 800);
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey('agent-toggle')));
    await tester.pumpAndSettle();

    final controller = Get.find<SessionController>();
    controller.sessions.addAll([
      for (var i = 0; i < 3; i++)
        Session(
          id: 'narrow3-$i',
          host: Host(id: 'h-n-$i', name: '本地终端-$i', hostname: 'local.test'),
          phase: SessionPhase.failed,
          error: '连接失败',
        ),
    ]);
    controller.activate('narrow3-2');
    await tester.pumpAndSettle();

    final tabList = find.descendant(
      of: find.byType(shadcn.TabPane<String>),
      matching: find.byWidgetPredicate(
        (widget) =>
            widget is ListView && widget.scrollDirection == Axis.horizontal,
      ),
    );
    final tabScroll = tester.state<ScrollableState>(
      find.descendant(of: tabList, matching: find.byType(Scrollable)),
    );
    expect(tabScroll.position.maxScrollExtent, 0);
    expect(find.byKey(const ValueKey('session-tab-scroll-left')), findsNothing);
    expect(
      find.byKey(const ValueKey('session-tab-scroll-right')),
      findsNothing,
    );

    final viewport = tester.getRect(tabList);
    for (var i = 0; i < 3; i++) {
      final bounds = tester.getRect(sessionTab('narrow3-$i'));
      expect(bounds.left, greaterThanOrEqualTo(viewport.left));
      expect(bounds.right, lessThanOrEqualTo(viewport.right));
    }
    final closeLast = find.byKey(const ValueKey('session-tab-close-narrow3-2'));
    expect(closeLast.hitTestable(), findsOneWidget);
    expect(tester.getRect(closeLast).right, lessThanOrEqualTo(viewport.right));
    expect(tester.takeException(), isNull);
  });

  testWidgets('大量标签溢出时展示左右滚动按钮，末标签完整露出来到末尾并支持关闭回落隐藏', (tester) async {
    await pumpApp(tester);
    tester.view.physicalSize = const Size(1000, 700);
    final controller = Get.find<SessionController>();
    controller.sessions.addAll([
      for (var i = 0; i < 12; i++)
        Session(
          id: 'many-$i',
          host: Host(id: 'h-m-$i', name: 'server-$i', hostname: 'example.test'),
          phase: SessionPhase.failed,
          error: '连接失败',
        ),
    ]);
    controller.activate('many-11');
    await tester.pumpAndSettle();

    final scrollLeft = find.byKey(const ValueKey('session-tab-scroll-left'));
    final scrollRight = find.byKey(const ValueKey('session-tab-scroll-right'));
    expect(scrollLeft, findsOneWidget);
    expect(scrollRight, findsOneWidget);

    final tabList = find.descendant(
      of: find.byType(shadcn.TabPane<String>),
      matching: find.byWidgetPredicate(
        (widget) =>
            widget is ListView && widget.scrollDirection == Axis.horizontal,
      ),
    );
    final tabScroll = tester.state<ScrollableState>(
      find.descendant(of: tabList, matching: find.byType(Scrollable)),
    );
    final maxExtent = tabScroll.position.maxScrollExtent;
    expect(maxExtent, greaterThan(0));
    expect(tabScroll.position.pixels, closeTo(maxExtent, 0.5));

    final viewport = tester.getRect(tabList);
    final agentToggle = find.byKey(const ValueKey('agent-toggle'));
    expect(
      tester.getRect(agentToggle).left - tester.getRect(scrollRight).right,
      closeTo(6, 0.5),
    );
    expect(
      viewport.right,
      lessThanOrEqualTo(tester.getRect(scrollLeft).left + 0.5),
    );
    final lastTabBounds = tester.getRect(sessionTab('many-11'));
    expect(lastTabBounds.left, greaterThanOrEqualTo(viewport.left));
    expect(lastTabBounds.right, lessThanOrEqualTo(viewport.right));
    final closeLast = find.byKey(const ValueKey('session-tab-close-many-11'));
    expect(closeLast.hitTestable(), findsOneWidget);
    expect(tester.getRect(closeLast).right, lessThanOrEqualTo(viewport.right));

    await tester.tap(scrollLeft);
    await tester.pumpAndSettle();
    final afterLeft = tabScroll.position.pixels;
    expect(afterLeft, lessThan(maxExtent));

    await tester.tap(scrollRight);
    await tester.pumpAndSettle();
    expect(tabScroll.position.pixels, closeTo(maxExtent, 0.5));

    // 展开右侧 Agent 栏时，滚动按钮紧贴工作区右边缘，且仍可滚动与点击。
    tester.view.physicalSize = const Size(1280, 800);
    await tester.tap(agentToggle);
    await tester.pumpAndSettle();
    expect(scrollLeft.hitTestable(), findsOneWidget);
    expect(scrollRight.hitTestable(), findsOneWidget);
    expect(
      tester.getRect(find.byType(Workspace)).right -
          tester.getRect(scrollRight).right,
      closeTo(4, 0.5),
    );
    expect(
      tester.getRect(tabList).right,
      lessThanOrEqualTo(tester.getRect(scrollLeft).left + 0.5),
    );
    final expandedMax = tabScroll.position.maxScrollExtent;
    await tester.tap(scrollLeft);
    await tester.pumpAndSettle();
    expect(tabScroll.position.pixels, lessThan(expandedMax));
    await tester.tap(scrollRight);
    await tester.pumpAndSettle();
    expect(tabScroll.position.pixels, closeTo(expandedMax, 0.5));

    await tester.tap(agentToggle);
    await tester.pumpAndSettle();
    for (var i = 11; i >= 3; i--) {
      await controller.close('many-$i');
    }
    await tester.pumpAndSettle();
    expect(scrollLeft, findsNothing);
    expect(scrollRight, findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Windows 下溢出滚动按钮在 Agent 折叠和展开态均贴紧边界并避让窗口按钮', (tester) async {
    await pumpApp(
      tester,
      tools: FakeTerminalTools(),
      platform: TargetPlatform.windows,
    );
    final controller = Get.find<SessionController>();
    controller.sessions.addAll([
      for (var i = 0; i < 12; i++)
        Session(
          id: 'win-$i',
          host: Host(id: 'h-w-$i', name: 'win-node-$i', hostname: 'win.test'),
          phase: SessionPhase.failed,
          error: '连接失败',
        ),
    ]);
    controller.activate('win-11');
    await tester.pumpAndSettle();

    final scrollLeft = find.byKey(const ValueKey('session-tab-scroll-left'));
    final scrollRight = find.byKey(const ValueKey('session-tab-scroll-right'));
    final agentToggle = find.byKey(const ValueKey('agent-toggle'));
    final windowButtons = find.byType(WindowButtons);
    final tabList = find.descendant(
      of: find.byType(shadcn.TabPane<String>),
      matching: find.byWidgetPredicate(
        (widget) =>
            widget is ListView && widget.scrollDirection == Axis.horizontal,
      ),
    );

    // 折叠态：紧靠 [AI, 本地终端, 会话回放, 设置] 左侧，且远离右侧窗口按钮。
    expect(scrollLeft.hitTestable(), findsOneWidget);
    expect(scrollRight.hitTestable(), findsOneWidget);
    expect(
      tester.getRect(agentToggle).left - tester.getRect(scrollRight).right,
      closeTo(6, 0.5),
    );
    expect(
      tester.getRect(agentToggle).right,
      lessThan(tester.getRect(windowButtons).left),
    );
    expect(
      tester.getRect(tabList).right,
      lessThanOrEqualTo(tester.getRect(scrollLeft).left + 0.5),
    );

    // 展开态：紧贴主工作区右边缘，不与标签列表重叠。
    await tester.tap(agentToggle);
    await tester.pumpAndSettle();
    expect(scrollLeft.hitTestable(), findsOneWidget);
    expect(scrollRight.hitTestable(), findsOneWidget);
    expect(
      tester.getRect(find.byType(Workspace)).right -
          tester.getRect(scrollRight).right,
      closeTo(4, 0.5),
    );
    expect(
      tester.getRect(tabList).right,
      lessThanOrEqualTo(tester.getRect(scrollLeft).left + 0.5),
    );
    expect(tester.takeException(), isNull);
  });
}
