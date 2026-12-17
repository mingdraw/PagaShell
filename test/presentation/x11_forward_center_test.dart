import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:pagashell/app.dart';
import 'package:pagashell/application/forward/x11_forwarding_controller.dart';
import 'package:pagashell/application/gateways/gateway_controller.dart';
import 'package:pagashell/application/hosts/host_controller.dart';
import 'package:pagashell/application/session/session.dart';
import 'package:pagashell/application/session/session_controller.dart';
import 'package:pagashell/application/session/session_layout.dart';
import 'package:pagashell/application/settings/settings_controller.dart';
import 'package:pagashell/application/tray/system_tray_controller.dart';
import 'package:pagashell/domain/entities/host.dart';
import 'package:pagashell/domain/ssh/host_key.dart';
import 'package:pagashell/domain/ssh/ssh_engine.dart';
import 'package:pagashell/domain/ssh/x11_forwarding.dart';
import 'package:pagashell/domain/tray/system_tray.dart';
import 'package:pagashell/presentation/forward/x11_forward_center_panel.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../support/fake_app_window.dart';
import '../support/fake_sftp_session.dart';
import '../support/fake_system_tray.dart';
import '../support/fixture_terminal.dart';
import '../support/in_memory_binding.dart';
import '../support/in_memory_settings_repository.dart';

class _XSession extends FakeSftpSession implements X11TerminalSource {
  _XSession(this.firstStatus);
  final X11Status firstStatus;
  void Function(X11Status)? notify;
  Completer<void>? stopGate;
  int stops = 0;

  @override
  Stream<TerminalFrame> startX11Terminal({
    required int cols,
    required int rows,
    required void Function(X11Status status) onStatus,
    int scrollback = 10000,
  }) {
    notify = onStatus;
    onStatus(firstStatus);
    return startTerminalShell(cols: cols, rows: rows, scrollback: scrollback);
  }

  @override
  Future<void> stopX11() async {
    stops++;
    await stopGate?.future;
  }
}

class _Engine implements SshEngine, X11DisplayProbe {
  var local = X11Status.ready;
  var initial = X11Status.ready;
  int probes = 0;
  Completer<void>? probeGate;
  final connected = <_XSession>[];
  final gateways = <String?>[];
  Completer<void>? gate;

  @override
  Future<X11Status> probeX11() async {
    probes++;
    await probeGate?.future;
    return local;
  }

  @override
  Future<SshEngineSession> connect(
    Host host,
    SshCredentials credentials, {
    HostKeyVerifier? verifyHostKey,
    Future<void>? cancelled,
    SshGateway? gateway,
  }) async {
    if (verifyHostKey == null) throw StateError('missing host key verifier');
    gateways.add(gateway?.host.id);
    if (gate case final pending?) await pending.future;
    final session = _XSession(initial);
    connected.add(session);
    return session;
  }
}

class _Settings extends InMemorySettingsRepository {
  bool fail = false;
  @override
  Future<void> saveX11ServiceIds(List<String> ids) async {
    if (fail) throw Exception('write failed');
    await super.saveX11ServiceIds(ids);
  }
}

const _a = Host(
  id: 'a',
  name: 'Linux GUI',
  hostname: 'gui.example.test',
  username: 'ops',
);
const _b = Host(
  id: 'b',
  name: '研发主机',
  hostname: 'dev.example.test',
  username: 'dev',
  gatewayId: 'jump',
);
const _jump = Host(
  id: 'jump',
  name: '研发跳板',
  hostname: 'jump.example.test',
  username: 'ops',
);
const _rdp = Host(
  id: 'rdp',
  name: 'Windows',
  hostname: 'win.example.test',
  port: 3389,
  serviceType: ServiceType.rdp,
);
const _credentials = SshCredentials.password('fixture');
const _captureDir = String.fromEnvironment('PAGASHELL_CAPTURE_DIR');

Future<void> _capture(WidgetTester tester, GlobalKey key, String name) async {
  if (_captureDir.isEmpty) return;
  final boundary =
      key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
  await tester.runAsync(() async {
    final image = await boundary.toImage();
    try {
      final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
      await Directory(_captureDir).create(recursive: true);
      await File('$_captureDir/$name.png')
          .writeAsBytes(bytes!.buffer.asUint8List());
    } finally {
      image.dispose();
    }
  });
}

void main() {
  setUpAll(() async {
    if (_captureDir.isEmpty) return;
    await (FontLoader('packages/shadcn_flutter/GeistSans')..addFont(
          rootBundle.load(
            'packages/shadcn_flutter/lib/fonts/Geist-Regular.otf',
          ),
        ))
        .load();
    final cjk = File('/System/Library/Fonts/STHeiti Light.ttc');
    if (cjk.existsSync()) {
      await (FontLoader(
        'PingFang SC',
      )..addFont(cjk.readAsBytes().then(ByteData.sublistView))).load();
    }
  });
  tearDown(() {
    Get.reset();
    Get.locale = null;
    Get.fallbackLocale = null;
    Get.clearTranslations();
  });

  Finder key(String name) => find.byKey(ValueKey(name));
  Finder x(String name) => key('global-x11-$name');
  late _Engine engine;
  late _Settings settings;
  late X11ForwardingController center;
  late SessionController sessions;
  late HostController hosts;
  late FakeAppWindow window;
  late FakeSystemTray tray;
  late GlobalKey capture;

  Future<void> mount(
    WidgetTester tester, {
    List<String> saved = const [],
    String? language,
  }) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    engine = _Engine();
    window = FakeAppWindow();
    tray = FakeSystemTray();
    settings = _Settings()
      ..x11ServiceIds = saved
      ..languageCode = language;
    capture = GlobalKey();
    await tester.pumpWidget(
      RepaintBoundary(
        key: capture,
        child: PagaShellApp(
          binding: InMemoryBinding(
            sshEngine: engine,
            settingsRepository: settings,
            appWindow: window,
            systemTray: tray,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    sessions = Get.find<SessionController>();
    center = Get.find<X11ForwardingController>();
    hosts = Get.find<HostController>();
    final gateways = Get.find<GatewayController>();
    await gateways.save(_jump);
    await gateways.savePassword(_jump.id, 'fixture');
    for (final host in [_a, _b, _rdp]) {
      await hosts.save(host);
      if (host.isSsh) await hosts.savePassword(host.id, 'fixture');
    }
    await center.ready;
    await tester.pumpAndSettle();
  }

  testWidgets('仪表盘、顶栏和 SSH 右键共用唯一中心，按需检测本机，只保存有序的服务 ID', (tester) async {
    await mount(tester);
    expect(engine.probes, 0);
    await tester.ensureVisible(key('dashboard-x11'));
    await tester.tap(key('dashboard-x11'));
    await tester.pumpAndSettle();
    expect(find.byType(X11ForwardCenterPanel), findsOneWidget);
    expect(engine.probes, 1);
    await tester.tap(x('add-service'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(x('pick-svc-rdp'), findsNothing);
    await tester.tap(x('pick-svc-a'));
    await tester.pumpAndSettle();
    expect(settings.x11ServiceIds, ['a']);
    await tester.tap(key('sidebar-host-row-b'), buttons: kSecondaryMouseButton);
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(shadcn.MenuButton, 'X11 转发'));
    await tester.pumpAndSettle();
    expect(find.text('经 研发跳板'), findsOneWidget);
    expect(settings.x11ServiceIds, ['a', 'b']);
    expect(engine.connected, isEmpty);
    expect(sessions.sessions, hasLength(1));
    await tester.enterText(x('search'), 'dev.example');
    await tester.pump(const Duration(milliseconds: 300));
    expect(x('svc-a'), findsNothing);
    expect(x('svc-b'), findsOneWidget);
    await tester.enterText(x('search'), '');
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(x('start-b'));
    await tester.pumpAndSettle();
    expect(engine.gateways, ['jump']);
    final terminal = sessions.activeSession!;
    expect(terminal.x11Status, X11Status.ready);
    expect(find.text('X11 · 研发主机'), findsOneWidget);
    expect(key('terminal-x11-${terminal.id}'), findsOneWidget);
    await tester.tap(key('terminal-x11-${terminal.id}'));
    await tester.pumpAndSettle();
    expect(x('remove-b'), findsNothing);
    expect(x('header-dot'), findsOneWidget);
    await _capture(tester, capture, 'x11-center');
    await tester.tap(x('locate-b'));
    await tester.pumpAndSettle();
    expect(sessions.activeSessionId.value, terminal.id);
    await sessions.close(SessionController.globalX11SessionId);
    await tester.pumpAndSettle();
    expect(engine.connected.single.stops, 0);
    await tester.tap(x('header-button'));
    await tester.pumpAndSettle();
    await tester.tap(x('stop-b'));
    await tester.pumpAndSettle();
    expect(engine.connected.single.stops, 1);
    expect(engine.connected.single.closes, 0);
    expect(sessions.sessionById(terminal.id)?.phase, SessionPhase.ready);
    expect(sessions.sessionById(terminal.id)?.x11Status, isNull);
    expect(find.text('X11 · 研发主机'), findsNothing);
    expect(x('header-dot'), findsNothing);
    await tester.tap(x('remove-b'));
    await tester.pumpAndSettle();
    await tester.tap(key('host-card-remove-confirm'));
    await tester.pumpAndSettle();
    expect(settings.x11ServiceIds, ['a']);
    expect(hosts.byId('b'), isNotNull);
    await tester.runAsync(sessions.closeAll);
    await tester.pumpAndSettle();
  });

  testWidgets('从侧栏拖入 SSH 服务、插入和排序只保存列表，不能触发转发', (tester) async {
    await mount(tester);
    await tester.tap(x('header-button'));
    await tester.pumpAndSettle();

    Future<void> drag(Finder from, Offset to) async {
      final gesture = await tester.startGesture(tester.getCenter(from));
      await tester.pump();
      await gesture.moveTo(to);
      await tester.pump();
      await gesture.up();
      await tester.pumpAndSettle();
    }

    final empty = tester.getCenter(x('sidebar-drop-zone'));
    await drag(key('sidebar-host-row-rdp'), empty);
    expect(settings.x11ServiceIds, isEmpty);
    await drag(key('sidebar-host-row-a'), empty);
    expect(settings.x11ServiceIds, ['a']);
    final first = tester.getRect(x('svc-a'));
    await drag(key('sidebar-host-row-b'), first.topCenter + const Offset(0, 6));
    expect(settings.x11ServiceIds, ['b', 'a']);
    final last = tester.getRect(x('svc-a'));
    await drag(x('svc-drag-b'), last.bottomCenter - const Offset(0, 6));
    expect(settings.x11ServiceIds, ['a', 'b']);
    expect(engine.connected, isEmpty);
    expect(sessions.sessions, hasLength(1));
  });

  testWidgets('同一服务的普通、分屏和复制终端不继承授权，停止后迟到的回调不能恢复授权', (tester) async {
    await mount(tester, saved: ['a']);
    expect(center.orderedServices.map((h) => h.id), ['a']);
    expect(engine.connected, isEmpty);
    final normal = await sessions.open(_a, _credentials);
    final id = await sessions.openX11Terminal(_a, _credentials);
    expect(await sessions.openX11Terminal(_a, _credentials), id);
    expect(engine.connected, hasLength(2));
    expect(sessions.sessionById(normal)?.x11Status, isNull);
    final source = engine.connected.last;
    final split = await sessions.splitTerminal(id, SessionSplitAxis.horizontal);
    expect(split, isNotNull);
    final copy = await sessions.duplicateSession(id);
    expect(copy, isNotNull);
    expect(engine.connected.where((e) => e.notify != null), [source]);
    center.locate('a');
    expect(sessions.activeSessionId.value, id);
    await expectLater(hosts.remove('a'), throwsStateError);
    await expectLater(center.removeService('a'), throwsStateError);
    source.notify!(X11Status.interrupted);
    expect(center.terminals['a']?.x11Active, isTrue);
    await center.stopAll();
    source.notify!(X11Status.ready);
    expect(center.terminals, isEmpty);
    expect(sessions.sessionById(id)?.terminal, isNotNull);
    await tester.runAsync(() => sessions.reconnect(id));
    expect(engine.connected.last.notify, isNull);
    await hosts.remove('a');
    expect(settings.x11ServiceIds, isEmpty);
    await tester.runAsync(sessions.closeAll);
    await tester.pumpAndSettle();
  });

  testWidgets('Mosh 与 X11 和 SFTP 互斥，切回 SSH 后恢复已有的 X11 服务', (tester) async {
    await mount(tester, saved: ['a']);
    await Get.find<SettingsController>().setExperimentalMosh(true);
    final mobile = _a.copyWith(moshEnabled: true);
    final sshId = await sessions.open(_a, _credentials);
    final x11Id = await sessions.openX11Terminal(_a, _credentials);
    await expectLater(hosts.save(mobile), throwsStateError);
    expect(sessions.sessionById(x11Id)!.x11Active, isTrue);
    await center.stop(_a.id);
    final transfer = await sessions.open(
      _a,
      _credentials,
      kind: SessionKind.fileTransfer,
    );
    await expectLater(hosts.save(mobile), throwsStateError);
    expect(sessions.sessionById(transfer)!.phase, SessionPhase.ready);
    await tester.runAsync(() => sessions.close(transfer));
    await hosts.save(mobile);
    await tester.pumpAndSettle();
    expect(center.orderedServices, isEmpty);
    expect(center.canAddService(_a.id), isFalse);
    expect(settings.x11ServiceIds, [_a.id]);
    expect(sessions.canOpenFileTransfer(sshId), isFalse);
    expect(await sessions.openFileTransfer(sshId), isNull);
    expect(
      () => sessions.openX11Terminal(_a, _credentials),
      throwsArgumentError,
    );
    await expectLater(
      sessions.open(_a, _credentials, kind: SessionKind.fileTransfer),
      throwsA(isA<SshEngineException>()),
    );
    await center.start(
      _a.id,
      (_) async => fail('Mosh 不应准备 X11 凭据'),
      checkDisplayFirst: true,
    );
    expect(engine.probes, 0);
    expect(engine.connected, hasLength(3));

    await hosts.save(_a);
    await tester.pumpAndSettle();
    expect(center.orderedServices.single.id, _a.id);
    expect(sessions.canOpenFileTransfer(sshId), isTrue);
    expect(await hosts.passwordOf(_a.id), 'fixture');
    await tester.runAsync(sessions.closeAll);
    await tester.pumpAndSettle();
  });

  testWidgets('停止和重连同时发生时，新终端不会重新申请 X11', (tester) async {
    await mount(tester, saved: ['a']);
    final id = await sessions.openX11Terminal(_a, _credentials);
    final source = engine.connected.single;
    source.stopGate = Completer<void>();
    final stopping = center.stop('a');
    final again = center.stopAll();
    await tester.runAsync(() => sessions.reconnect(id));
    expect(engine.connected, hasLength(2));
    expect(engine.connected.last.notify, isNull);
    source.stopGate!.complete();
    await Future.wait([stopping, again]);
    expect(source.stops, 1);
    expect(center.terminals, isEmpty);
    expect(sessions.sessionById(id)?.phase, SessionPhase.ready);
    await tester.runAsync(sessions.closeAll);
    await tester.pumpAndSettle();
  });

  testWidgets('在凭据和 SSH 连接阶段停止，不允许迟到的连接申请 X11', (tester) async {
    await mount(tester, saved: ['a']);
    final pending = Completer<void>();
    final prompted = Completer<void>();
    final start = center.start('a', (host) async {
      prompted.complete();
      await pending.future;
      return (host: host, credentials: _credentials, gateway: null);
    });
    await prompted.future;
    await center.stopAll();
    pending.complete();
    await start;
    expect(engine.connected, isEmpty);
    engine.gate = Completer<void>();
    final connecting = sessions.openX11Terminal(_a, _credentials);
    expect(center.terminals['a']?.x11Status, X11Status.requesting);
    await center.stop('a');
    engine.gate!.complete();
    await connecting;
    expect(engine.connected.single.notify, isNull);
    expect(sessions.activeSession?.phase, SessionPhase.ready);
    await tester.runAsync(sessions.closeAll);
    await tester.pumpAndSettle();
  });

  testWidgets('本地授权检测、SSH 拒绝、重试和终端退出，窄窗口可以操作', (tester) async {
    await mount(tester, saved: ['a', 'b'], language: 'en');
    tester.view.physicalSize = const Size(780, 560);
    engine.local = X11Status.noAuthority;
    await tester.tap(x('header-button'));
    await tester.pumpAndSettle();
    expect(find.textContaining('XAUTHORITY'), findsOneWidget);
    expect(tester.widget<shadcn.PrimaryButton>(x('start-a')).onPressed, isNull);
    engine.local = X11Status.ready;
    engine.initial = X11Status.serverRejected;
    await tester.tap(x('probe'));
    await tester.pumpAndSettle();
    await tester.tap(x('start-a'));
    await tester.pumpAndSettle();
    final first = sessions.activeSession!;
    expect(first.phase, SessionPhase.ready);
    expect(first.x11Status, X11Status.serverRejected);
    await tester.tap(x('header-button'));
    await tester.pumpAndSettle();
    expect(find.textContaining('X11Forwarding'), findsOneWidget);
    await _capture(tester, capture, 'x11-narrow');
    engine.initial = X11Status.ready;
    await tester.tap(x('start-a'));
    await tester.pumpAndSettle();
    expect(engine.connected, hasLength(2));
    expect(sessions.sessionById(first.id)?.x11Status, isNull);
    expect(engine.connected.first.closes, 0);
    final second = sessions.activeSession!;
    expect(second.x11Status, X11Status.ready);
    await tester.runAsync(engine.connected.last.endShell);
    await tester.pumpAndSettle();
    expect(sessions.sessionById(second.id)?.phase, SessionPhase.closed);
    expect(center.terminals, isEmpty);
    expect(settings.x11ServiceIds, ['a', 'b']);
    await tester.runAsync(sessions.closeAll);
    await tester.pumpAndSettle();
  });

  SystemTrayMenuItem trayMenu() => tray.latestState!.items.singleWhere(
    (item) => item.label.startsWith('X11'),
  );

  Future<void> select(WidgetTester tester, String id) async {
    tray.emitMenuItemSelected(id);
    await tester.pumpAndSettle();
  }

  testWidgets('托盘同步 X11 服务顺序、启停和角标，旧菜单停止项不会重新授权', (tester) async {
    await mount(tester);
    expect(trayMenu().label, 'X11 转发（未运行）');
    expect(
      trayMenu().children.single.id,
      SystemTrayController.actionOpenX11Center,
    );
    await center.addService('a');
    await center.addService('b');
    await center.reorderServices(['b', 'a']);
    await tester.pumpAndSettle();
    expect(trayMenu().children.take(2).map((c) => c.label), [
      '研发主机',
      'Linux GUI',
    ]);
    expect(engine.probes, 0);
    expect(tray.latestState!.hasActiveServices, isFalse);
    final startB = trayMenu().children.first.id!;
    await select(tester, SystemTrayController.actionHideWindow);
    await select(tester, startB);
    expect(window.visible, isTrue);
    expect(engine.probes, 1);
    expect(engine.gateways, ['jump']);
    expect(trayMenu().label, 'X11 转发（运行中 · 1 服务）');
    expect(trayMenu().children.first.checked, isTrue);
    expect(tray.latestState!.hasActiveServices, isTrue);
    expect(tray.latestState!.tooltip, contains('X11 转发 · 1 服务'));
    final terminal = sessions.activeSession!;
    expect(terminal.isX11Forwarding, isTrue);
    final stopB = trayMenu().children.first.id!;
    final startA = trayMenu().children[1].id!;
    await select(tester, startA);
    expect(trayMenu().label, 'X11 转发（运行中 · 2 服务）');
    await select(tester, SystemTrayController.actionHideWindow);
    await select(tester, SystemTrayController.actionOpenX11Center);
    expect(window.visible, isTrue);
    expect(find.byType(X11ForwardCenterPanel), findsOneWidget);
    final activeSessions = tray.latestState!.items.singleWhere(
      (item) => item.label == '活动会话（2）',
    );
    final locate = activeSessions.children.singleWhere(
      (item) => item.label == '研发主机 (X11)',
    );
    await select(tester, locate.id!);
    expect(sessions.activeSessionId.value, terminal.id);
    await select(tester, SystemTrayController.actionHideWindow);
    await select(tester, stopB);
    await select(tester, stopB);
    expect(window.visible, isFalse);
    expect(engine.connected, hasLength(2));
    expect(engine.connected.first.stops, 1);
    expect(sessions.sessionById(terminal.id)?.x11Status, isNull);
    expect(tray.latestState!.hasActiveServices, isTrue);
    await select(tester, SystemTrayController.actionStopAllX11);
    expect(tray.latestState!.hasActiveServices, isFalse);
    expect(tray.latestState!.tooltip, isNot(contains('X11')));
    expect(engine.connected.last.stops, 1);
    expect(engine.connected.map((s) => s.closes), [0, 0]);
    expect(sessions.sessionById(terminal.id)?.phase, SessionPhase.ready);
    await center.removeService('b');
    await tester.pumpAndSettle();
    expect(trayMenu().children.first.label, 'Linux GUI');
    await select(tester, startB);
    expect(window.visible, isFalse);
    expect(engine.connected, hasLength(2));
    await tester.runAsync(sessions.closeAll);
    await tester.pumpAndSettle();
  });

  testWidgets('从托盘启动先检查本机，取消检测、检查失败或被服务器拒绝均不保活', (tester) async {
    await mount(tester, saved: ['a'], language: 'en');
    final start = trayMenu().children.first.id!;
    engine.probeGate = Completer<void>();
    await select(tester, start);
    expect(trayMenu().label, 'X11 Forwarding (Connecting)');
    expect(tray.latestState!.hasActiveServices, isFalse);
    await select(tester, SystemTrayController.actionStopAllX11);
    engine.probeGate!.complete();
    await tester.pumpAndSettle();
    expect(engine.connected, isEmpty);
    expect(trayMenu().label, 'X11 Forwarding (Stopped)');
    engine.local = X11Status.noAuthority;
    await select(tester, start);
    expect(find.textContaining('XAUTHORITY'), findsOneWidget);
    expect(engine.connected, isEmpty);
    expect(tray.latestState!.hasActiveServices, isFalse);
    engine.local = X11Status.ready;
    engine.initial = X11Status.serverRejected;
    await select(tester, start);
    expect(engine.connected, hasLength(1));
    expect(trayMenu().label, 'X11 Forwarding (Connection issue)');
    expect(trayMenu().children.first.checked, isFalse);
    expect(tray.latestState!.hasActiveServices, isFalse);
    expect(Get.find<SystemTrayController>().runningServices, isEmpty);
    await tester.runAsync(sessions.closeAll);
    await tester.pumpAndSettle();
  });

  testWidgets('仅有 X11 转发时关闭窗口可取消或保存托盘设置，隐藏后仍能停止转发', (tester) async {
    await mount(tester, saved: ['a']);
    await select(tester, SystemTrayController.actionOpenX11Center);
    await select(tester, trayMenu().children.first.id!);
    await sessions.close(SessionController.globalX11SessionId);
    await tester.pumpAndSettle();
    expect(window.requestClose(), isFalse);
    await tester.pumpAndSettle();
    expect(find.text('直接退出会停止正在运行的X11 转发。'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(settings.minimizeToTrayOnClose, isFalse);
    expect(window.visible, isTrue);
    expect(sessions.activeSession!.isX11Forwarding, isTrue);
    window.requestClose();
    await tester.pumpAndSettle();
    await tester.tap(key('window-close-enable-tray'));
    await tester.pumpAndSettle();
    expect(settings.minimizeToTrayOnClose, isTrue);
    expect(window.visible, isFalse);
    expect(tray.backgroundModes.last, isTrue);
    expect(engine.connected.single.closes, 0);
    expect(engine.connected.single.stops, 0);
    await select(tester, SystemTrayController.actionShowWindow);
    window.requestClose();
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('window-close-confirmation')),
      findsNothing,
    );
    expect(window.visible, isFalse);
    await select(tester, SystemTrayController.actionStopAllX11);
    expect(tray.latestState!.hasActiveServices, isFalse);
    expect(window.visible, isFalse);
    expect(engine.connected.single.stops, 1);
    await tester.runAsync(sessions.closeAll);
    await tester.pumpAndSettle();
  });

  testWidgets('串行写入保留排序，失败可重试，排除非 SSH 服务', (tester) async {
    await mount(tester);
    await expectLater(center.addService('rdp'), throwsStateError);
    await Future.wait([
      center.addService('a'),
      center.addService('b'),
      center.addService('a'),
    ]);
    expect(settings.x11ServiceIds, ['a', 'b']);
    settings.fail = true;
    await expectLater(center.removeService('b'), throwsException);
    expect(center.orderedServices.map((h) => h.id), ['a', 'b']);
    settings.fail = false;
    await center.reorderServices(['b', 'a']);
    expect(settings.x11ServiceIds, ['b', 'a']);
    await center.addService('a', insertAt: 0);
    expect(settings.x11ServiceIds, ['a', 'b']);
    await center.removeService('b');
    expect(settings.x11ServiceIds, ['a']);
    expect(center.availableServicesToAdd.map((h) => h.id), ['b']);
    await tester.pumpAndSettle();
  });
}
