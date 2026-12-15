import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:pagashell/app.dart';
import 'package:pagashell/application/folders/folder_controller.dart';
import 'package:pagashell/application/forward/global_port_forward_controller.dart';
import 'package:pagashell/application/gateways/gateway_controller.dart';
import 'package:pagashell/application/hosts/host_controller.dart';
import 'package:pagashell/application/session/session.dart';
import 'package:pagashell/application/session/session_controller.dart';
import 'package:pagashell/domain/entities/forward_port.dart';
import 'package:pagashell/domain/entities/global_port_forward_config.dart';
import 'package:pagashell/domain/entities/host.dart';
import 'package:pagashell/domain/ssh/host_key.dart';
import 'package:pagashell/domain/ssh/ssh_engine.dart';
import 'package:pagashell/infrastructure/vault/in_memory_secret_store.dart';
import 'package:pagashell/presentation/components/app_copy_button.dart';
import 'package:pagashell/presentation/components/app_icon.dart';
import 'package:pagashell/presentation/components/app_text_form_field.dart';
import 'package:pagashell/presentation/forward/port_forward_center_panel.dart';
import 'package:pagashell/presentation/localization/app_translations.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../support/fake_app_window.dart';
import '../support/in_memory_binding.dart';
import '../support/in_memory_settings_repository.dart';

class _DelayedSettings extends InMemorySettingsRepository {
  Completer<void>? pending;
  int writes = 0;

  @override
  Future<void> saveGlobalPortForwardConfig(
    GlobalPortForwardConfig config,
  ) async {
    writes++;
    await pending?.future;
    await super.saveGlobalPortForwardConfig(config);
  }
}

class _CountingSecretStore extends InMemorySecretStore {
  int reads = 0;

  @override
  Future<String?> read(String ref) {
    reads++;
    return super.read(ref);
  }
}

class _WidgetForwardSession implements SshEngineSession, PortForwardSession {
  bool closed = false;
  List<ForwardPort> startedPorts = const [];
  final events = StreamController<PortForwardEvent>();

  @override
  Stream<PortForwardEvent> startPortForwards(List<ForwardPort> ports) async* {
    startedPorts = List.unmodifiable(ports);
    events.add(const PortForwardEvent(kind: 'ready'));
    await for (final event in events.stream) {
      yield event;
    }
  }

  @override
  void write(String data) {}

  @override
  void resizeTerminal(int width, int height) {}

  @override
  Future<List<SftpDirEntry>> listDir(String path) async => const [];

  @override
  Future<String> canonicalize(String path) async => path;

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
    closed = true;
    if (!events.isClosed) unawaited(events.close());
  }
}

class _WidgetForwardEngine implements SshEngine {
  final sessions = <String, _WidgetForwardSession>{};
  final gatewaysUsed = <String, SshGateway?>{};

  @override
  Future<SshEngineSession> connect(
    Host host,
    SshCredentials credentials, {
    HostKeyVerifier? verifyHostKey,
    Future<void>? cancelled,
    SshGateway? gateway,
  }) async {
    gatewaysUsed[host.id] = gateway;
    final session = _WidgetForwardSession();
    sessions[host.id] = session;
    return session;
  }
}

void main() {
  tearDown(Get.reset);

  Finder key(String suffix) => find.byKey(ValueKey('global-forward-$suffix'));
  Finder note(int index) => key('note-a-$index');

  Future<(GlobalPortForwardController, _WidgetForwardEngine)> openMappings(
    WidgetTester tester, {
    InMemorySettingsRepository? settings,
  }) async {
    tester.view.physicalSize = const Size(1440, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final engine = _WidgetForwardEngine();
    await tester.pumpWidget(
      PagaShellApp(
        binding: InMemoryBinding(
          sshEngine: engine,
          settingsRepository: settings,
        ),
      ),
    );
    await tester.pumpAndSettle();
    final hosts = Get.find<HostController>();
    final controller = Get.find<GlobalPortForwardController>();
    await controller.ready;
    await hosts.save(
      const Host(id: 'a', name: 'A', hostname: 'a.example.test'),
    );
    await hosts.savePassword('a', 'fixture');
    await controller.addService('a');
    await controller.updateServicePorts('a', [
      for (var i = 0; i < 128; i++)
        ForwardPort(
          direction: i.isEven
              ? ForwardPortDirection.local
              : ForwardPortDirection.remote,
          listenPort: 10000 + i ~/ 2,
          targetPort: 20000 + i,
          note: 'row-$i-test',
        ),
    ]);
    Get.find<SessionController>().openGlobalPortForward();
    await tester.pumpAndSettle();
    return (controller, engine);
  }

  testWidgets('上一次保存完成不清除后续输入，关闭面板仍提交最新草稿', (tester) async {
    final settings = _DelayedSettings();
    final (controller, _) = await openMappings(tester, settings: settings);
    final pending = settings.pending = Completer<void>();
    final other = tester.widget<AppTextFormField>(note(2));
    await tester.enterText(note(0), 'submitted');
    await tester.pump(const Duration(milliseconds: 450));
    await tester.pump();
    expect(controller.portsOf('a').first.note, 'submitted');
    expect(
      settings.globalPortForwardConfig!.portsFor('a').first.note,
      'row-0-test',
    );
    expect(tester.widget<AppTextFormField>(note(2)), same(other));
    tester.testTextInput.enterText('newer');
    await tester.pump();
    pending.complete();
    await tester.pump();
    await tester.tap(
      find.byKey(
        const ValueKey(
          'session-tab-close-${SessionController.globalPortForwardSessionId}',
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byType(PortForwardCenterPanel), findsNothing);
    expect(settings.globalPortForwardConfig!.portsFor('a').first.note, 'newer');
  });

  for (final autoSave in [false, true]) {
    testWidgets('${autoSave ? '自动保存中' : '编辑后立即'}启动转发，写入失败保留草稿并阻止启动，重试只写一次', (
      tester,
    ) async {
      final settings = _DelayedSettings();
      final (controller, engine) = await openMappings(
        tester,
        settings: settings,
      );
      final original = controller.portsOf('a');
      final writes = settings.writes;
      final pending = settings.pending = Completer<void>();
      await tester.enterText(key('local-a-0'), '33001');
      if (autoSave) {
        await tester.pump(const Duration(milliseconds: 450));
        await tester.pump();
      }
      await tester.tap(key('svc-start-a'));
      await tester.pumpAndSettle();
      expect(settings.writes, writes + 1);
      expect(engine.sessions, isEmpty);
      pending.completeError(StateError('模拟设置写入失败'));
      await tester.pumpAndSettle();
      expect(engine.sessions, isEmpty);
      expect(find.text('模拟设置写入失败'), findsOneWidget);
      expect(controller.portsOf('a'), original);
      expect(settings.globalPortForwardConfig!.portsFor('a'), original);
      expect(
        tester.widget<AppTextFormField>(key('local-a-0')).controller.text,
        '33001',
      );
      final retry = settings.pending = Completer<void>();
      if (autoSave) {
        await tester.enterText(note(0), 'retry');
        await tester.pump(const Duration(milliseconds: 450));
        await tester.pump();
      }
      await tester.tap(key('svc-start-a'));
      await tester.pumpAndSettle();
      expect(settings.writes, writes + 2);
      expect(engine.sessions, isEmpty);
      retry.complete();
      await tester.pumpAndSettle();
      expect(engine.sessions['a']!.startedPorts.first.listenPort, 33001);
      if (autoSave) {
        expect(engine.sessions['a']!.startedPorts.first.note, 'retry');
      }
      expect(
        settings.globalPortForwardConfig!.portsFor('a').first.listenPort,
        33001,
      );
      expect(settings.writes, writes + 2);
      await tester.tap(key('svc-stop-a'));
      await tester.pump(const Duration(seconds: 6));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('绕过面板启动时等待本服务的映射写入，失败不连接，其他服务可正常启动', (tester) async {
    final settings = _DelayedSettings();
    final (controller, engine) = await openMappings(tester, settings: settings);
    final hosts = Get.find<HostController>();
    await hosts.save(
      const Host(id: 'b', name: 'B', hostname: 'b.example.test'),
    );
    await hosts.savePassword('b', 'fixture');
    await controller.addService(
      'b',
      ports: const [ForwardPort.local(localPort: 23001, targetPort: 80)],
    );
    final original = controller.portsOf('a');
    const changes = [ForwardPort.local(localPort: 23002, targetPort: 80)];
    final pending = settings.pending = Completer<void>();
    final saving = controller.updateServicePorts('a', changes);
    await tester.pump();
    expect(controller.portsOf('a'), changes);
    final starting = controller.startService('a');
    final other = controller.startService('b');
    await tester.pumpAndSettle();
    final beforeFailure = engine.sessions.keys.toList();
    final rejected = Future.wait([
      expectLater(saving, throwsStateError),
      expectLater(starting, throwsStateError),
    ]);
    pending.completeError(StateError('模拟设置写入失败'));
    await rejected;
    await other;
    expect(beforeFailure, ['b']);
    expect(controller.portsOf('a'), original);
    expect(engine.sessions.keys, ['b']);

    final retry = settings.pending = Completer<void>();
    final write = controller.updateServicePorts('a', changes);
    final start = controller.startService('a');
    await tester.pumpAndSettle();
    expect(engine.sessions.keys, ['b']);
    retry.complete();
    await Future.wait([write, start]);
    await tester.pumpAndSettle();
    expect(engine.sessions['a']!.startedPorts, changes);
    await controller.stopAll();
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('长列表按需创建映射，编辑、滚动、筛选与重新展开保留对应草稿', (tester) async {
    final (controller, engine) = await openMappings(tester);
    final fields = find.descendant(
      of: find.byType(PortForwardCenterPanel),
      matching: find.byType(AppTextFormField),
    );
    expect(fields.evaluate().length, inInclusiveRange(8, 128));
    expect(note(0).hitTestable(), findsOneWidget);
    expect(note(127), findsNothing);
    final scroll = Scrollable.of(tester.element(note(0))).position;
    final first = tester.widget<AppTextFormField>(note(0)).controller;
    await tester.showKeyboard(note(0));
    await tester.pump();
    final second = tester.widget<AppTextFormField>(note(2));
    tester.testTextInput.enterText('edited-first');
    await tester.pump();
    expect(tester.widget<AppTextFormField>(note(2)), same(second));
    expect(controller.portsOf('a').first.note, 'row-0-test');
    scroll.jumpTo(scroll.maxScrollExtent);
    await tester.pumpAndSettle();
    expect(note(127).hitTestable(), findsOneWidget);
    await tester.enterText(note(127), 'edited-last');
    await tester.pump(const Duration(milliseconds: 450));
    await tester.pumpAndSettle();
    expect(controller.portsOf('a').first.note, 'edited-first');
    expect(controller.portsOf('a').last.note, 'edited-last');
    expect(() => first.addListener(() {}), throwsFlutterError);
    tester.testTextInput.enterText('revised-last');
    await tester.pump(const Duration(milliseconds: 450));
    await tester.pumpAndSettle();
    expect(controller.portsOf('a').last.note, 'revised-last');
    await tester.enterText(key('search'), 'revised-last');
    await tester.pumpAndSettle();
    expect(fields, findsNWidgets(4));
    expect(note(127).hitTestable(), findsOneWidget);
    await tester.enterText(key('search'), '');
    await tester.pumpAndSettle();
    expect(note(0).hitTestable(), findsOneWidget);
    await tester.tap(key('svc-start-a'));
    await tester.pumpAndSettle();
    final session = engine.sessions['a']!;
    expect(session.startedPorts, controller.portsOf('a'));
    expect(controller.runningMappingCount, 128);
    expect(tester.widget<AppTextFormField>(note(0)).enabled, isFalse);
    session.events.add(
      const PortForwardEvent(
        kind: 'connectionError',
        listenPort: 10000,
        message: 'fixture failure',
      ),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('fixture failure'), findsOneWidget);
    expect(tester.widget<AppTextFormField>(note(0)).enabled, isFalse);
    session.events.add(
      const PortForwardEvent(kind: 'connectionRecovered', listenPort: 10000),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('fixture failure'), findsNothing);
    await tester.tap(key('svc-stop-a'));
    await tester.pumpAndSettle();
    await tester.tap(key('filter-local'));
    await tester.pumpAndSettle();
    final before = scroll.maxScrollExtent;
    await tester.tap(key('add-local-a'));
    await tester.pumpAndSettle();
    expect(scroll.maxScrollExtent, greaterThan(before));
    scroll.jumpTo(scroll.maxScrollExtent);
    await tester.pumpAndSettle();
    await tester.enterText(key('local-a-128'), '30555');
    await tester.pump(const Duration(milliseconds: 450));
    expect(controller.portsOf('a'), hasLength(128));
    scroll.jumpTo(0);
    await tester.pumpAndSettle();
    await tester.tap(key('filter-all'));
    await tester.pumpAndSettle();
    await tester.tap(key('svc-expand-a'));
    await tester.pumpAndSettle();
    expect(fields, findsNothing);
    await tester.tap(key('svc-expand-a'));
    await tester.pumpAndSettle();
    await tester.tap(key('filter-local'));
    await tester.pumpAndSettle();
    scroll.jumpTo(scroll.maxScrollExtent);
    await tester.pumpAndSettle();
    expect(find.text('30555').hitTestable(), findsOneWidget);
    await tester.enterText(key('target-a-128'), '1234');
    await tester.pump(const Duration(milliseconds: 450));
    await tester.pumpAndSettle();
    expect(
      controller.portsOf('a').last,
      const ForwardPort.local(localPort: 30555, targetPort: 1234),
    );
    await tester.tap(key('delete-a-126'));
    await tester.pump(const Duration(milliseconds: 450));
    await tester.pumpAndSettle();
    expect(controller.portsOf('a'), hasLength(128));
    expect(
      tester.widget<AppTextFormField>(key('local-a-127')).controller.text,
      '30555',
    );
    expect(controller.portsOf('a')[126].note, 'revised-last');
  });

  testWidgets('屏外无效映射或同方向重复端口阻止保存与启动，修正后同号跨方向可用', (tester) async {
    final (controller, engine) = await openMappings(tester);
    final original = controller.portsOf('a');
    tester.view.physicalSize = const Size(990, 900);
    await tester.pumpAndSettle();
    final scroll = Scrollable.of(tester.element(note(0))).position;
    scroll.jumpTo(scroll.maxScrollExtent);
    await tester.pumpAndSettle();
    expect(note(127).hitTestable(), findsOneWidget);
    final listen = key('local-a-127');
    await tester.enterText(listen, '65536');
    await tester.pump(const Duration(milliseconds: 450));
    await tester.pumpAndSettle();
    expect(controller.portsOf('a'), original);
    await tester.tap(key('filter-local'));
    await tester.pumpAndSettle();
    scroll.jumpTo(0);
    await tester.pumpAndSettle();
    expect(listen, findsNothing);
    await tester.tap(key('svc-start-a'));
    await tester.pumpAndSettle();
    expect(engine.sessions, isEmpty);
    expect(find.text('请填写有效的端口（1-65535）'), findsOneWidget);
    await tester.tap(key('filter-all'));
    await tester.enterText(key('search'), 'row-127-test');
    await tester.pumpAndSettle();
    expect(tester.widget<AppTextFormField>(listen).controller.text, '65536');
    await tester.enterText(listen, '10000');
    await tester.pump(const Duration(milliseconds: 450));
    await tester.pumpAndSettle();
    await tester.tap(key('svc-start-a'));
    await tester.pumpAndSettle();
    expect(find.text('远程监听端口不能重复'), findsWidgets);
    expect(engine.sessions, isEmpty);
    expect(controller.portsOf('a'), original);
    await tester.enterText(listen, '10063');
    await tester.pump(const Duration(milliseconds: 450));
    await tester.pumpAndSettle();
    expect(tester.testTextInput.hasAnyClients, isTrue);
    tester.testTextInput.enterText('10064');
    await tester.pump();
    expect(tester.widget<AppTextFormField>(listen).controller.text, '10064');
    tester.testTextInput.enterText('10063');
    await tester.pumpAndSettle();
    await tester.tap(key('svc-start-a'));
    await tester.pumpAndSettle();
    expect(engine.sessions['a']!.startedPorts, original);
    await tester.tap(key('svc-stop-a'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('行内复制地址、语言、启用状态及外部配置变化会刷新已挂载的行', (tester) async {
    final (controller, _) = await openMappings(tester);
    final original = controller.portsOf('a');
    await tester.enterText(key('local-a-0'), '32101');
    await tester.pump();
    final copy = key('copy-a-32101');
    expect(tester.widget<AppCopyButton>(copy).text, '127.0.0.1:32101');
    expect(controller.portsOf('a'), original);
    await tester.pump(const Duration(milliseconds: 450));
    await tester.pumpAndSettle();
    await tester.tap(key('enable-a-0'));
    await tester.pump(const Duration(milliseconds: 450));
    await tester.pumpAndSettle();
    expect(controller.portsOf('a').first.enabled, isFalse);
    expect(tester.widget<AppCopyButton>(copy).semanticLabel, '复制本地地址');
    unawaited(Get.updateLocale(AppTranslations.englishLocale));
    await tester.pumpAndSettle();
    expect(
      tester.widget<AppCopyButton>(copy).semanticLabel,
      'Copy local address',
    );
    tester.platformDispatcher.textScaleFactorTestValue = 1.4;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    await tester.pumpAndSettle();
    await controller.updateServicePorts('a', original);
    await tester.pumpAndSettle();
    expect(copy, findsNothing);
    expect(key('copy-a-10000').hitTestable(), findsOneWidget);
    expect(
      tester.widget<shadcn.Checkbox>(key('enable-a-0')).state,
      shadcn.CheckboxState.checked,
    );
    expect(tester.takeException(), isNull);
    unawaited(Get.updateLocale(AppTranslations.defaultLocale));
    await tester.pumpAndSettle();
  });

  testWidgets('拖到已滚出标题的转发卡片末行时在其后插入服务', (tester) async {
    final (controller, _) = await openMappings(tester);
    await Get.find<HostController>().save(
      const Host(id: 'next', name: 'Next', hostname: 'next.example.test'),
    );
    await tester.pumpAndSettle();
    final scroll = Scrollable.of(tester.element(note(0))).position;
    scroll.jumpTo(scroll.maxScrollExtent);
    await tester.pumpAndSettle();
    final editor = tester.widget<AppTextFormField>(note(127));
    final drag = await tester.startGesture(
      tester.getCenter(find.byKey(const ValueKey('sidebar-host-row-next'))),
    );
    await tester.pump();
    await drag.moveTo(tester.getCenter(note(127)));
    await tester.pump();
    expect(tester.widget<AppTextFormField>(note(127)), same(editor));
    await drag.up();
    await tester.pumpAndSettle();
    expect(controller.orderedServices.map((host) => host.id), ['a', 'next']);
    expect(key('svc-expand-next').hitTestable(), findsOneWidget);
  });

  testWidgets('在筛选后的服务前拖入新项保留隐藏项顺序和未完成映射', (tester) async {
    tester.view.physicalSize = const Size(1440, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(PagaShellApp(binding: InMemoryBinding()));
    await tester.pumpAndSettle();
    final hosts = Get.find<HostController>();
    final forward = Get.find<GlobalPortForwardController>();
    await forward.ready;
    for (final id in ['first', 'second', 'third']) {
      await hosts.save(Host(id: id, name: id, hostname: '$id.example.test'));
      if (id != 'third') await forward.addService(id);
    }
    Get.find<SessionController>().openGlobalPortForward();
    await tester.pumpAndSettle();
    Finder keyed(String key) => find.byKey(ValueKey(key));
    final search = keyed('global-forward-search');
    await tester.enterText(search, 'unknown');
    await tester.pumpAndSettle();
    expect(find.text('没有匹配的端口转发映射'), findsOneWidget);
    await tester.enterText(search, 'SECOND');
    await tester.pumpAndSettle();
    expect(keyed('global-forward-svc-first'), findsNothing);
    await tester.tap(keyed('global-forward-add-local-second'));
    await tester.pumpAndSettle();
    final listen = keyed('global-forward-local-second-0');
    await tester.enterText(listen, '4321');
    await tester.pump();
    final field = tester.element(listen);
    final target = tester.getRect(keyed('global-forward-svc-second'));
    final drag = await tester.startGesture(
      tester.getCenter(keyed('sidebar-host-row-third')),
    );
    await tester.pump();
    await drag.moveTo(Offset(target.center.dx, target.top + 32));
    await tester.pump();
    expect(tester.element(listen), same(field));
    await drag.up();
    await tester.pumpAndSettle();
    expect(forward.orderedServices.map((h) => h.id), [
      'first',
      'third',
      'second',
    ]);
    expect(tester.element(listen), same(field));
    expect(find.text('4321'), findsOneWidget);
    expect(forward.portsOf('second'), isEmpty);
  });

  testWidgets('顶栏直达端口转发中心默认为空，支持添加 SSH 服务、侧栏跳转、跨服务搜索冲突、运行中禁移出、独立启停与关标签保活', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1440, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final engine = _WidgetForwardEngine();
    final appWindow = FakeAppWindow();
    final secretStore = InMemorySecretStore();

    await tester.pumpWidget(
      PagaShellApp(
        binding: InMemoryBinding(
          sshEngine: engine,
          appWindow: appWindow,
          secretStore: secretStore,
        ),
      ),
    );
    await tester.pumpAndSettle();

    final gateways = Get.find<GatewayController>();
    const jumpGw = Host(
      id: 'gw-jump',
      name: '研发跳板',
      hostname: 'jump.example.test',
      username: 'jump',
    );
    await gateways.save(jumpGw);
    await gateways.savePassword(jumpGw.id, 'gw-secret');

    final hosts = Get.find<HostController>();
    final folder = await Get.find<FolderController>().create(name: '研发服务目录');
    final svcA = Host(
      id: 'svc-a',
      name: '研发数据库机',
      hostname: 'db-dev.example.test',
      username: 'ops',
      gatewayId: 'gw-jump',
      folderId: folder.id,
    );
    const svcB = Host(
      id: 'svc-b',
      name: '测试应用机',
      hostname: 'app-qa.example.test',
      username: 'ops',
    );
    final svcRdp = Host(
      id: 'svc-rdp',
      name: 'Windows 桌面',
      hostname: 'win.example.test',
      port: 3389,
      username: 'admin',
      serviceType: ServiceType.rdp,
      folderId: folder.id,
    );
    await hosts.save(svcA);
    await hosts.savePassword(svcA.id, 'svc-a-secret');
    await hosts.save(svcB);
    await hosts.savePassword(svcB.id, 'svc-b-secret');
    await hosts.save(svcRdp);
    await tester.pumpAndSettle();

    final globalForward = Get.find<GlobalPortForwardController>();
    await globalForward.ready;
    await tester.pumpAndSettle();

    // 侧栏网关悬停不再展示端口转发按钮。
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: Offset.zero);
    addTearDown(mouse.removePointer);
    await mouse.moveTo(
      tester.getCenter(find.byKey(const ValueKey('sidebar-host-row-gw-jump'))),
    );
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('gateway-quick-forward-gw-jump')),
      findsNothing,
    );

    // 顶栏端口转发图标应居中对齐，点击直接打开「端口转发中心」页签。
    final forwardButton = find.byKey(
      const ValueKey('global-forward-header-button'),
    );
    final forwardIcon = find.descendant(
      of: forwardButton,
      matching: find.byType(AppIcon),
    );
    final buttonCenter = tester.getCenter(forwardButton);
    final iconCenter = tester.getCenter(forwardIcon);
    expect((iconCenter.dx - buttonCenter.dx).abs(), lessThan(0.5));
    expect((iconCenter.dy - buttonCenter.dy).abs(), lessThan(0.5));

    await tester.tap(forwardButton);
    await tester.pumpAndSettle();
    expect(find.byType(PortForwardCenterPanel), findsOneWidget);
    expect(find.text('端口转发'), findsNWidgets(2));
    expect(globalForward.orderedServices, isEmpty);
    expect(find.text('从左侧「服务」栏拖拽 SSH 服务到此处'), findsOneWidget);

    // 点击「添加服务」弹层宽度保持紧凑（不撑满整屏），且不包含远程桌面服务。
    final addButton = find.byKey(const ValueKey('global-forward-add-service'));
    await tester.tap(addButton);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    final popover = find.byKey(
      const ValueKey('global-forward-add-service-popover'),
    );
    expect(popover, findsOneWidget);
    expect(tester.getRect(popover).width, inInclusiveRange(200, 280));
    final folderRow = find.byKey(
      ValueKey('global-forward-add-service-folder-${folder.id}'),
    );
    final svcAOption = find.byKey(
      const ValueKey('global-forward-pick-svc-svc-a'),
    );
    expect(svcAOption, findsNothing);
    await tester.tap(folderRow);
    await tester.pump();
    expect(
      find.byKey(const ValueKey('global-forward-pick-svc-svc-rdp')),
      findsNothing,
    );
    await tester.tap(svcAOption);
    await tester.pumpAndSettle();
    expect(globalForward.orderedServices.map((h) => h.id), ['svc-a']);
    expect(find.text('经 研发跳板'), findsOneWidget);
    await tester.tap(addButton);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(folderRow, findsNothing);
    await tester.tap(addButton);
    await tester.pumpAndSettle();

    // 从侧栏悬停点击 svc-b 的快捷端口转发按钮，自动加入并定位展开 svc-b。
    await mouse.moveTo(
      tester.getCenter(find.byKey(const ValueKey('sidebar-host-row-svc-b'))),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('host-quick-forward-svc-b')));
    await tester.pumpAndSettle();
    expect(globalForward.orderedServices.map((h) => h.id), ['svc-a', 'svc-b']);

    // 独立配置两服务的映射，检测到 13306 跨服务冲突。
    await globalForward.updateServicePorts('svc-a', const [
      ForwardPort.local(localPort: 13306, targetPort: 3306, note: '研发 MySQL'),
    ]);
    await globalForward.updateServicePorts('svc-b', const [
      ForwardPort.local(localPort: 13306, targetPort: 3306, note: '测试 MySQL'),
      ForwardPort.local(localPort: 16379, targetPort: 6379, note: '测试 Redis'),
    ]);
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('global-forward-conflict-summary')),
      findsOneWidget,
    );
    expect(find.text('1 处跨服务端口冲突'), findsOneWidget);

    // 全局搜索按端口/备注跨服务过滤（只保留匹配的测试应用机）。
    await tester.enterText(
      find.byKey(const ValueKey('global-forward-search')),
      '16379',
    );
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('global-forward-svc-svc-b')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('global-forward-svc-svc-a')),
      findsNothing,
    );
    await tester.enterText(
      find.byKey(const ValueKey('global-forward-search')),
      '',
    );
    await tester.pumpAndSettle();

    // 独立启动 svc-a 端口转发（经跳板网关 gw-jump 连接）。
    await tester.tap(
      find.byKey(const ValueKey('global-forward-svc-start-svc-a')),
    );
    await tester.pumpAndSettle();
    expect(globalForward.runningServiceCount, 1);
    expect(globalForward.runningMappingCount, 1);
    expect(engine.gatewaysUsed['svc-a']?.host.id, 'gw-jump');

    // 启用中的服务隐藏移出按钮。
    expect(
      find.byKey(const ValueKey('global-forward-svc-remove-svc-a')),
      findsNothing,
    );
    await tester.pumpAndSettle();
    expect(globalForward.orderedServices.map((h) => h.id), ['svc-a', 'svc-b']);
    expect(globalForward.runningServiceCount, 1);

    // 关闭「端口转发中心」页签保持后台运行，不弹关闭确认。
    await tester.tap(
      find.byKey(
        const ValueKey(
          'session-tab-close-${SessionController.globalPortForwardSessionId}',
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(Get.find<SessionController>().sessions, isEmpty);
    expect(globalForward.runningServiceCount, 1);
    expect(engine.sessions['svc-a']!.closed, isFalse);

    // 重新点击顶栏图标回到中心并点击「全部停止」。
    await tester.tap(forwardButton);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('global-forward-stop-all')));
    await tester.pumpAndSettle();
    expect(globalForward.runningServiceCount, 0);
    expect(engine.sessions['svc-a']!.closed, isTrue);

    // 移出 svc-b，侧栏服务保留。
    final remove = find.byKey(
      const ValueKey('global-forward-svc-remove-svc-b'),
    );
    await tester.tap(remove);
    await tester.pumpAndSettle();
    expect(find.text('将移除此服务的端口映射，侧栏中的服务会保留。'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('host-card-remove-cancel')));
    await tester.pumpAndSettle();
    expect(globalForward.orderedServices.map((h) => h.id), ['svc-a', 'svc-b']);
    await tester.tap(remove);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('host-card-remove-confirm')));
    await tester.pumpAndSettle();
    expect(globalForward.orderedServices.map((h) => h.id), ['svc-a']);
    expect(hosts.hosts.map((h) => h.id), ['svc-a', 'svc-b', 'svc-rdp']);
  });

  testWidgets('网关右键无端口转发菜单，SSH 服务右键打开端口转发中心且不读取密文', (tester) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final engine = _WidgetForwardEngine();
    final secrets = _CountingSecretStore();
    await tester.pumpWidget(
      PagaShellApp(
        binding: InMemoryBinding(sshEngine: engine, secretStore: secrets),
        platform: TargetPlatform.macOS,
      ),
    );
    await tester.pumpAndSettle();

    const gateway = Host(
      id: 'gw-1',
      name: 'Operations gateway',
      hostname: 'jump.example.test',
    );
    const service = Host(
      id: 'svc-1',
      name: 'Database server',
      hostname: 'db.example.test',
      gatewayId: 'gw-1',
    );
    await Get.find<GatewayController>().save(gateway);
    await Get.find<HostController>().save(service);
    await tester.pumpAndSettle();
    secrets.reads = 0;

    // 网关右键无「端口转发」菜单。
    await tester.tap(find.text(gateway.name), buttons: kSecondaryButton);
    await tester.pumpAndSettle();
    expect(find.widgetWithText(shadcn.MenuButton, '端口转发'), findsNothing);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();

    // SSH 服务右键点击「端口转发」打开单例中心页签、加入该服务且不读密文。
    await tester.tap(find.text(service.name), buttons: kSecondaryButton);
    await tester.pumpAndSettle();
    expect(find.widgetWithText(shadcn.MenuButton, '端口转发'), findsOneWidget);
    await tester.tap(find.text('端口转发'));
    await tester.pumpAndSettle();

    final sessions = Get.find<SessionController>();
    expect(
      sessions.sessions.single.id,
      SessionController.globalPortForwardSessionId,
    );
    expect(sessions.sessions.single.phase, SessionPhase.closed);
    expect(secrets.reads, 0);
    expect(engine.sessions, isEmpty);
    expect(find.byType(PortForwardCenterPanel), findsOneWidget);
    expect(
      find.byKey(ValueKey('global-forward-svc-${service.id}')),
      findsOneWidget,
    );
  });

  testWidgets(
    '端口转发中心清晰区分本地转发 (-L) 与远程转发 (-R)、支持同号独立配置、方向筛选、GatewayPorts 提示及复制地址',
    (tester) async {
      tester.view.physicalSize = const Size(1440, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      String? copiedText;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, (call) async {
            if (call.method == 'Clipboard.setData') {
              final args = call.arguments as Map<Object?, Object?>;
              copiedText = args['text'] as String?;
            }
            return null;
          });
      addTearDown(
        () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(SystemChannels.platform, null),
      );

      final engine = _WidgetForwardEngine();
      await tester.pumpWidget(
        PagaShellApp(
          binding: InMemoryBinding(
            sshEngine: engine,
            secretStore: InMemorySecretStore(),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final hosts = Get.find<HostController>();
      const svcA = Host(
        id: 'svc-a',
        name: '研发应用机',
        hostname: '2001:db8::1',
        username: 'ops',
      );
      const svcB = Host(
        id: 'svc-b',
        name: '纯本地库',
        hostname: 'db-only.example.test',
        username: 'ops',
      );
      const svcC = Host(id: 'svc-c', name: '新服务', hostname: 'new.example.test');
      await hosts.save(svcA);
      await hosts.savePassword(svcA.id, 'secret-a');
      await hosts.save(svcB);
      await hosts.savePassword(svcB.id, 'secret-b');
      await hosts.save(svcC);

      final globalForward = Get.find<GlobalPortForwardController>();
      await globalForward.ready;
      await globalForward.addService(svcA.id);
      await globalForward.addService(svcB.id);
      // svcA 同时配置相同端口 8080 的本地转发与远程转发，且远程转发监听 0.0.0.0；
      // svcB 仅配置本地转发 5432。
      await globalForward.updateServicePorts(svcA.id, const [
        ForwardPort.local(localPort: 8080, targetPort: 80, note: '本地看远端'),
        ForwardPort.remote(
          remotePort: 8080,
          bindHost: ForwardPort.anyBindHost,
          targetPort: 3000,
          note: '远端连本机',
        ),
      ]);
      await globalForward.updateServicePorts(svcB.id, const [
        ForwardPort.local(localPort: 5432, targetPort: 5432),
      ]);

      final sessions = Get.find<SessionController>();
      sessions.openGlobalPortForward();
      await tester.pumpAndSettle();

      // 默认展开单一或全部检查：先展开 svcA。
      await tester.tap(
        find.byKey(const ValueKey('global-forward-svc-expand-svc-a')),
      );
      await tester.pumpAndSettle();

      // 卡片头区分显示「本地 1」「远程 1」徽章，无跨服务冲突。
      expect(find.text('本地 1'), findsWidgets);
      expect(find.text('远程 1'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('global-forward-conflict-summary')),
        findsNothing,
      );

      // 两个独立分区均可见，含各自的流量方向说明、GatewayPorts 提示与添加按钮。
      expect(
        find.byKey(const ValueKey('global-forward-section-local-svc-a')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('global-forward-section-remote-svc-a')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('global-forward-add-local-svc-a')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('global-forward-add-remote-svc-a')),
        findsOneWidget,
      );
      expect(
        find.textContaining('GatewayPorts yes/clientspecified'),
        findsOneWidget,
      );
      expect(find.textContaining('远端监听地址是请求值'), findsOneWidget);

      // 本地地址仍为回环地址，远端 IPv6 地址带方括号。
      await tester.tap(
        find.byKey(const ValueKey('global-forward-copy-svc-a-8080')),
      );
      await tester.pump();
      expect(copiedText, '127.0.0.1:8080');
      await tester.pump(const Duration(seconds: 2));

      await tester.tap(
        find.byKey(const ValueKey('global-forward-copy-remote-svc-a-8080')),
      );
      await tester.pump();
      expect(copiedText, '[2001:db8::1]:8080');
      await tester.pump(const Duration(seconds: 2));

      // 通过界面按钮在 svcA 再新增一条远程转发（19000 -> 9000），验证持久化且不与本地冲突。
      await tester.tap(
        find.byKey(const ValueKey('global-forward-add-remote-svc-a')),
      );
      await tester.pumpAndSettle();
      // 新增的远程行位于 _rows index 2。
      await tester.enterText(
        find.byKey(const ValueKey('global-forward-local-svc-a-2')),
        '19000',
      );
      await tester.enterText(
        find.byKey(const ValueKey('global-forward-target-svc-a-2')),
        '9000',
      );
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pumpAndSettle();
      expect(globalForward.portsOf('svc-a').where((p) => p.isRemote).length, 2);

      // 切换顶部「远程 -R」筛选：仅保留含远程转发的 svcA，隐藏只有本地转发的 svcB 与本地分区。
      await tester.tap(
        find.byKey(const ValueKey('global-forward-filter-remote')),
      );
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('global-forward-svc-svc-a')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('global-forward-svc-svc-b')),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey('global-forward-section-local-svc-a')),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey('global-forward-section-remote-svc-a')),
        findsOneWidget,
      );

      // 添加服务时保留远程筛选和搜索，仍能在新卡片中创建第一条远程规则。
      final search = find.byKey(const ValueKey('global-forward-search'));
      await tester.enterText(search, '19000');
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const ValueKey('global-forward-add-service')),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(
        find.byKey(const ValueKey('global-forward-pick-svc-svc-c')),
      );
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('global-forward-section-local-svc-c')),
        findsNothing,
      );
      final addRemote = find.byKey(
        const ValueKey('global-forward-add-remote-svc-c'),
      );
      expect(addRemote, findsOneWidget);
      await tester.ensureVisible(addRemote);
      await tester.tap(addRemote);
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const ValueKey('global-forward-local-svc-c-0')),
        '19001',
      );
      await tester.enterText(
        find.byKey(const ValueKey('global-forward-target-svc-c-0')),
        '9001',
      );
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pumpAndSettle();
      expect(globalForward.portsOf(svcC.id), const [
        ForwardPort.remote(remotePort: 19001, targetPort: 9001),
      ]);
      await tester.enterText(search, '');
      await tester.pumpAndSettle();

      // 切换为「本地 -L」筛选：svcA 与 svcB 均出现，仅显示本地分区。
      await tester.tap(
        find.byKey(const ValueKey('global-forward-filter-local')),
      );
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('global-forward-svc-svc-a')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('global-forward-svc-svc-b')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('global-forward-section-remote-svc-a')),
        findsNothing,
      );

      // 切换回「全部」并确认界面不显示 -L / -R，再切英文语言验证核心本地化文案。
      await tester.tap(find.byKey(const ValueKey('global-forward-filter-all')));
      await tester.pumpAndSettle();
      expect(find.textContaining('-L'), findsNothing);
      expect(find.textContaining('-R'), findsNothing);
      unawaited(Get.updateLocale(AppTranslations.englishLocale));
      await tester.pumpAndSettle();
      expect(find.text('Local Forward'), findsWidgets);
      expect(find.text('Remote Forward'), findsWidgets);
      expect(find.textContaining('-L'), findsNothing);
      expect(find.textContaining('-R'), findsNothing);
      expect(find.text('Add Local Forward'), findsWidgets);
      expect(find.text('Add Remote Forward'), findsWidgets);
      unawaited(Get.updateLocale(AppTranslations.defaultLocale));
      await tester.pumpAndSettle();
    },
  );

  testWidgets('端口转发中心卡片展示多级跳板完整链路标签并通过嵌套网关建立转发', (tester) async {
    tester.view.physicalSize = const Size(1440, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final engine = _WidgetForwardEngine();
    await tester.pumpWidget(
      PagaShellApp(
        binding: InMemoryBinding(
          sshEngine: engine,
          secretStore: InMemorySecretStore(),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final gateways = Get.find<GatewayController>();
    const outerGw = Host(
      id: 'gw-page',
      name: 'Page 入口',
      hostname: 'relay.example.test',
      port: 7443,
      gatewayType: GatewayType.page,
      pageClientId: 'office',
    );
    const innerGw = Host(
      id: 'gw-inner',
      name: '研发跳板',
      hostname: '10.0.0.2',
      username: 'jump',
      gatewayId: 'gw-page',
    );
    await gateways.save(outerGw);
    await gateways.savePassword(outerGw.id, 'page-token');
    await gateways.save(innerGw);
    await gateways.savePassword(innerGw.id, 'inner-secret');

    final hosts = Get.find<HostController>();
    const svc = Host(
      id: 'svc-chained',
      name: '内网数据库',
      hostname: '10.0.0.10',
      username: 'ops',
      gatewayId: 'gw-inner',
    );
    await hosts.save(svc);
    await hosts.savePassword(svc.id, 'svc-secret');

    final globalForward = Get.find<GlobalPortForwardController>();
    await globalForward.ready;
    await globalForward.addService(svc.id);
    await globalForward.updateServicePorts(svc.id, const [
      ForwardPort.local(localPort: 15432, targetPort: 5432),
    ]);
    Get.find<SessionController>().openGlobalPortForward();
    await tester.pumpAndSettle();

    expect(find.text('经 Page 入口 → 研发跳板'), findsOneWidget);

    await tester.tap(
      find.byKey(const ValueKey('global-forward-svc-start-svc-chained')),
    );
    await tester.pumpAndSettle();

    expect(globalForward.runningServiceCount, 1);
    final usedGateway = engine.gatewaysUsed[svc.id];
    expect(usedGateway, isNotNull);
    expect(usedGateway!.chain.map((g) => g.host.id).toList(), [
      'gw-page',
      'gw-inner',
    ]);
    expect(usedGateway.chain.first.host.gatewayType, GatewayType.page);
    expect(usedGateway.chain.first.credentials.password, 'page-token');
    expect(usedGateway.chain.last.credentials.password, 'inner-secret');
  });
}
