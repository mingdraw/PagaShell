import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:pagashell/app.dart';
import 'package:pagashell/application/session/session.dart';
import 'package:pagashell/application/session/session_controller.dart';
import 'package:pagashell/application/tray/system_tray_controller.dart';
import 'package:pagashell/domain/daemon/daemon_client.dart';
import 'package:pagashell/domain/entities/host.dart';

import '../../support/fake_app_window.dart';
import '../../support/in_memory_binding.dart';
import '../../support/in_memory_daemon_client.dart';
import '../../support/in_memory_settings_repository.dart';

class _ResilientDetachDaemonClient extends InMemoryDaemonClient {
  _ResilientDetachDaemonClient({super.onRequest});

  @override
  Future<void> disconnect() async {
    connected = false;
    throw StateError('disconnect failed');
  }
}

void main() {
  tearDown(() {
    Get.reset();
    Get.locale = null;
    Get.fallbackLocale = null;
    Get.clearTranslations();
  });

  Future<void> settleAsync(WidgetTester tester) async {
    await tester.pumpAndSettle();
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pumpAndSettle();
  }

  Future<
    ({
      InMemoryDaemonClient daemon,
      FakeAppWindow window,
      SessionController sessions,
    })
  >
  mountApp(
    WidgetTester tester, {
    bool minimizeToTrayOnClose = true,
    int trayIdleExitMinutes = 5,
    InMemoryDaemonClient Function(InMemoryRequestHandler baseHandler)?
    createDaemon,
    InMemoryRequestHandler? onRequest,
  }) async {
    tester.view.physicalSize = const Size(1440, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final settingsRepo = InMemorySettingsRepository(
      minimizeToTrayOnClose: minimizeToTrayOnClose,
      trayIdleExitMinutes: trayIdleExitMinutes,
    );
    final window = FakeAppWindow();
    Future<Map<String, dynamic>> defaultHandler(
      String method,
      Map<String, dynamic> params,
    ) async {
      switch (method) {
        case 'proxy.status':
        case 'proxy.sync_config':
        case 'proxy.tun_inspect':
          return const {
            'phase': 'stopped',
            'systemProxyPhase': 'off',
            'tunPhase': 'off',
            'tunInstallation': 'installed',
          };
        case 'forward.sync_config':
          return const {'runtimes': <String, Object?>{}};
        case 'x11.sync_config':
          return const {
            'serviceIds': <String>[],
            'tunnels': <String, Object?>{},
          };
        case 'mcp.status':
          return const {
            'running': false,
            'port': 47321,
            'activeClients': 0,
            'accessMode': 'fullAccess',
            'auditLogs': <Object>[],
          };
        case 'projects.sync':
          return const {
            'enabled': true,
            'serving': <String>[],
            'runtimes': <String, Object?>{},
          };
      }
      return const {'ok': true};
    }

    Future<Map<String, dynamic>> handler(
      String method,
      Map<String, dynamic> params,
    ) async {
      if (onRequest != null) {
        return onRequest(method, params);
      }
      return defaultHandler(method, params);
    }

    final daemon = createDaemon != null
        ? createDaemon(defaultHandler)
        : InMemoryDaemonClient(onRequest: handler);
    await daemon.ensureStarted();
    await daemon.connect();

    await tester.pumpWidget(
      PagaShellApp(
        binding: InMemoryBinding(
          settingsRepository: settingsRepo,
          appWindow: window,
          daemon: daemon,
        ),
        platform: TargetPlatform.macOS,
      ),
    );
    await settleAsync(tester);
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    });

    return (
      daemon: daemon,
      window: window,
      sessions: Get.find<SessionController>(),
    );
  }

  testWidgets(
    'zero or stateless tool tabs detach Flutter UI immediately when delay is 0',
    (tester) async {
      final env = await mountApp(tester, trayIdleExitMinutes: 0);
      expect(env.daemon.requests.any((r) => r.method == 'ui.attach'), isTrue);

      // Open stateless tool / center tabs only.
      env.sessions.openGlobalDynamicProxy();
      env.sessions.openSettings();
      await tester.pumpAndSettle();

      expect(env.window.requestClose(), isFalse);
      await settleAsync(tester);

      expect(
        env.daemon.requests.any((r) => r.method == 'ui.detach_to_tray'),
        isTrue,
      );
      expect(env.window.exitedToTray, isTrue);
      expect(env.window.calls, contains('exitToTray'));
      expect(env.window.calls, isNot(contains('hide')));

      await env.daemon.dispose();
    },
  );

  testWidgets(
    'default 5-minute tray idle delay hides immediately then detaches after 5 minutes',
    (tester) async {
      final env = await mountApp(tester);

      expect(env.window.requestClose(), isFalse);
      await settleAsync(tester);

      expect(env.window.calls, contains('hide'));
      expect(env.window.exitedToTray, isFalse);
      expect(
        env.daemon.requests.any((r) => r.method == 'ui.detach_to_tray'),
        isFalse,
      );

      await tester.pump(const Duration(minutes: 4));
      await settleAsync(tester);
      expect(env.window.exitedToTray, isFalse);
      expect(
        env.daemon.requests.any((r) => r.method == 'ui.detach_to_tray'),
        isFalse,
      );

      await tester.pump(const Duration(minutes: 1));
      await settleAsync(tester);
      expect(
        env.daemon.requests.any((r) => r.method == 'ui.detach_to_tray'),
        isTrue,
      );
      expect(env.window.exitedToTray, isTrue);
      expect(env.window.calls, contains('exitToTray'));

      await env.daemon.dispose();
    },
  );

  testWidgets(
    'reopening window from tray before 5-minute timer cancels delayed UI exit',
    (tester) async {
      final env = await mountApp(tester);

      expect(env.window.requestClose(), isFalse);
      await settleAsync(tester);
      expect(env.window.calls, contains('hide'));

      await tester.pump(const Duration(minutes: 3));
      env.daemon.emitEvent('ui.command', {
        'action': SystemTrayController.actionShowWindow,
      });
      await settleAsync(tester);
      expect(env.window.calls, contains('show'));

      await tester.pump(const Duration(minutes: 10));
      await settleAsync(tester);
      expect(env.window.exitedToTray, isFalse);
      expect(
        env.daemon.requests.any((r) => r.method == 'ui.detach_to_tray'),
        isFalse,
      );

      await env.daemon.dispose();
    },
  );

  testWidgets(
    'trayIdleExitMinutes=-1 never detaches Flutter UI while hidden in tray',
    (tester) async {
      final env = await mountApp(tester, trayIdleExitMinutes: -1);

      expect(env.window.requestClose(), isFalse);
      await settleAsync(tester);
      expect(env.window.calls, contains('hide'));

      await tester.pump(const Duration(minutes: 30));
      await settleAsync(tester);
      expect(env.window.exitedToTray, isFalse);
      expect(
        env.daemon.requests.any((r) => r.method == 'ui.detach_to_tray'),
        isFalse,
      );

      await env.daemon.dispose();
    },
  );

  testWidgets(
    'busy interactive session retries idle detach 1 minute after session closes while hidden',
    (tester) async {
      final env = await mountApp(tester);

      env.sessions.sessions.add(
        const Session(
          id: 'live-ssh-busy',
          host: Host(
            id: 'h1',
            name: 'Prod Box',
            hostname: 'prod.example.com',
            username: 'root',
          ),
          kind: SessionKind.terminal,
          phase: SessionPhase.ready,
        ),
      );
      await tester.pumpAndSettle();

      expect(env.window.requestClose(), isFalse);
      await settleAsync(tester);
      expect(env.window.calls, contains('hide'));
      expect(env.window.exitedToTray, isFalse);

      // 5 minutes elapse while SSH session is still active -> stay alive, retry in 1 minute.
      await tester.pump(const Duration(minutes: 5));
      await settleAsync(tester);
      expect(env.window.exitedToTray, isFalse);
      expect(
        env.daemon.requests.any((r) => r.method == 'ui.detach_to_tray'),
        isFalse,
      );

      // Session finishes while still hidden in tray; 1-minute retry detaches cleanly.
      env.sessions.sessions.clear();
      await tester.pumpAndSettle();
      await tester.pump(const Duration(minutes: 1));
      await settleAsync(tester);

      expect(
        env.daemon.requests.any((r) => r.method == 'ui.detach_to_tray'),
        isTrue,
      );
      expect(env.window.exitedToTray, isTrue);

      await env.daemon.dispose();
    },
  );

  testWidgets(
    'active interactive session keeps Flutter alive with hide() instead of detaching',
    (tester) async {
      final env = await mountApp(tester);

      env.sessions.sessions.add(
        const Session(
          id: 'live-ssh-1',
          host: Host(
            id: 'h1',
            name: 'Prod Box',
            hostname: 'prod.example.com',
            username: 'root',
          ),
          kind: SessionKind.terminal,
          phase: SessionPhase.ready,
        ),
      );
      await tester.pumpAndSettle();

      expect(env.window.requestClose(), isFalse);
      await settleAsync(tester);

      expect(env.window.exitedToTray, isFalse);
      expect(env.window.calls, contains('hide'));
      expect(env.window.calls, isNot(contains('exitToTray')));
      expect(
        env.daemon.requests.any((r) => r.method == 'ui.detach_to_tray'),
        isFalse,
      );
      expect(
        env.daemon.requests.any(
          (r) => r.method == 'ui.set_visible' && r.params['visible'] == false,
        ),
        isTrue,
      );

      // App quit via tray shuts down the daemon and destroys the window.
      env.daemon.emitEvent('ui.command', {
        'action': SystemTrayController.actionQuit,
      });
      await settleAsync(tester);

      expect(
        env.daemon.requests.any((r) => r.method == 'daemon.shutdown'),
        isTrue,
      );
      expect(env.window.calls, contains('destroy'));

      await env.daemon.dispose();
    },
  );

  testWidgets(
    'closing with minimizeToTrayOnClose=false destroys window cleanly even if mcp.stop hits daemon_disconnected',
    (tester) async {
      late InMemoryRequestHandler base;
      final env = await mountApp(
        tester,
        minimizeToTrayOnClose: false,
        createDaemon: (defaultHandler) {
          base = defaultHandler;
          return InMemoryDaemonClient(
            onRequest: (method, params) async {
              if (method == 'mcp.stop') {
                throw const DaemonException(
                  'daemon_disconnected',
                  '尚未连接后台守护进程',
                );
              }
              return base(method, params);
            },
          );
        },
      );

      expect(env.window.requestClose(), isFalse);
      await settleAsync(tester);

      expect(env.window.calls, contains('destroy'));
      expect(
        find.byKey(const ValueKey('window-close-confirmation')),
        findsNothing,
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'closing with minimizeToTrayOnClose=true and delay=0 detaches cleanly via exitToTray even if disconnect throws',
    (tester) async {
      final env = await mountApp(
        tester,
        minimizeToTrayOnClose: true,
        trayIdleExitMinutes: 0,
        createDaemon: (defaultHandler) =>
            _ResilientDetachDaemonClient(onRequest: defaultHandler),
      );

      expect(env.window.requestClose(), isFalse);
      await settleAsync(tester);

      expect(
        env.daemon.requests.any((r) => r.method == 'ui.detach_to_tray'),
        isTrue,
      );
      expect(env.window.exitedToTray, isTrue);
      expect(env.window.calls, contains('exitToTray'));
      expect(tester.takeException(), isNull);
    },
  );
}
