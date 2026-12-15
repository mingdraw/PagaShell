import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart' show MethodChannel;
import 'package:flutter_test/flutter_test.dart';
import 'package:pagashell/domain/entities/proxy_config.dart';
import 'package:pagashell/domain/proxy/proxy_tun.dart';
import 'package:pagashell/domain/proxy/system_proxy.dart';
import 'package:pagashell/infrastructure/proxy/desktop_proxy_tun.dart';
import 'package:pagashell/infrastructure/proxy/desktop_system_proxy.dart';
import 'package:pagashell/infrastructure/proxy/desktop_tun_plan.dart';
import 'package:pagashell/presentation/localization/app_translations.dart';

void main() {
  test('macOS 同时启动只提权一次，保留串联上游和独立的停止、恢复重试', () async {
    final launches = <List<String>>[];
    final workerReady = Completer<_Worker>();
    final exit = Completer<int>();
    final tun = _lease((args) async {
      launches.add(args);
      expect(args.first, 'mac-network');
      workerReady.complete(await _Worker.connectNetwork(args));
      return _Bootstrap(exit.future);
    }, shared: true);
    final proxy = DesktopSystemProxy().createLease(
      const ProxyConfig(
        httpPort: 18080,
        httpsPort: 18080,
        socks5Enabled: true,
        socks5Port: 1080,
      ),
    );
    await tun.prepareControlHosts(['192.0.2.21', '127.0.0.1']);
    final enabling = proxy.enableBeforeTun(tun);
    final worker = await workerReady.future;
    addTearDown(worker.disconnect);
    expect(jsonDecode(await worker.next()), {
      'httpPort': 18080,
      'httpsPort': 18080,
      'socksPort': 1080,
      'chainExisting': true,
    });
    worker.reply(
      '{"https":{"host":"127.0.0.1","port":7897,"protocol":"http"}}',
    );
    await enabling;
    expect(proxy.chainedUpstream?.https?.port, 7897);
    final activating = tun.enable(cancelled: Completer<void>().future);
    final adapter = await worker.connectAdapter();
    addTearDown(adapter.disconnect);
    expect(adapter.request['global'], isFalse);
    expect(adapter.request['standaloneRules'], isFalse);
    expect(adapter.request['controlIps'], contains('192.0.2.21'));
    var ready = false;
    final started = activating.then((_) => ready = true);
    adapter.reply('ready');
    expect(await worker.next(), 'apply');
    expect(ready, isFalse);
    worker.reply('applied');
    await started;
    expect(proxy.chainedUpstream?.https?.port, 7897);
    final stopping = tun.restore();
    expect(await adapter.next(), 'stop');
    adapter.reply('stopped');
    await stopping;

    final failure = expectLater(
      proxy.restore(),
      throwsA(isA<SystemProxyException>()),
    );
    expect(await worker.next(), 'restore');
    worker.reply('restore-failed');
    await failure;
    final restoring = proxy.restore();
    expect(await worker.next(), 'restore');
    worker.reply('restored');
    await restoring;
    exit.complete(0);
    expect(launches, hasLength(1));
  }, skip: !Platform.isMacOS);

  test('macOS 网卡就绪后系统代理未生效，联合启动失败且可用原授权回滚', () async {
    final workerReady = Completer<_Worker>();
    final exit = Completer<int>();
    var launches = 0;
    final tun = _lease((args) async {
      launches++;
      workerReady.complete(await _Worker.connectNetwork(args));
      return _Bootstrap(exit.future);
    }, shared: true);
    final proxy = DesktopSystemProxy().createLease(const ProxyConfig());
    final preparing = proxy.enableBeforeTun(tun);
    final worker = await workerReady.future;
    addTearDown(worker.disconnect);
    await worker.next();
    worker.reply('{}');
    await preparing;
    final failed = expectLater(
      tun.enable(cancelled: Completer<void>().future),
      throwsA(
        isA<SystemProxyException>().having(
          (error) => error.message,
          'message',
          contains('系统代理未生效'),
        ),
      ),
    );
    final adapter = await worker.connectAdapter();
    addTearDown(adapter.disconnect);
    adapter.reply('ready');
    expect(await worker.next(), 'apply');
    worker.reply('proxy_inactive');
    await failed;
    final stopping = tun.restore();
    expect(await adapter.next(), 'stop');
    adapter.reply('stopped');
    await stopping;
    final restoring = proxy.restore();
    expect(await worker.next(), 'restore');
    worker.reply('restored');
    await restoring;
    exit.complete(0);
    expect(launches, 1);
  }, skip: !Platform.isMacOS);

  test('macOS 助手意外退出后只读检查系统设置，仍指向本机时保留所有权并允许重试', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    const channel = MethodChannel('pagashell/system_proxy');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    var checks = 0;
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'verifyReleased');
      expect(call.arguments, {
        'httpPort': 0,
        'httpsPort': 18080,
        'socksPort': 0,
        'chainExisting': true,
      });
      return ++checks == 2;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final workerReady = Completer<_Worker>();
    final exit = Completer<int>();
    final tun = _lease((args) async {
      workerReady.complete(await _Worker.connectNetwork(args));
      return _Bootstrap(exit.future);
    }, shared: true);
    final service = DesktopSystemProxy();
    const config = ProxyConfig(httpEnabled: false);
    final proxy = service.createLease(config);
    final enabling = proxy.enableBeforeTun(tun);
    final worker = await workerReady.future;
    expect(jsonDecode(await worker.next()), containsPair('httpPort', 0));
    worker.reply('{}');
    await enabling;
    final activating = tun.enable(cancelled: Completer<void>().future);
    final adapter = await worker.connectAdapter();
    addTearDown(adapter.disconnect);
    adapter.reply('ready');
    expect(await worker.next(), 'apply');
    worker.reply('applied');
    await activating;
    final stopping = tun.restore();
    expect(await adapter.next(), 'stop');
    adapter.reply('stopped');
    await stopping;
    await worker.disconnect();
    exit.complete(1);
    await expectLater(proxy.restore(), throwsA(isA<SystemProxyException>()));
    expect(checks, 1);
    await expectLater(
      service.inspectUpstream(config),
      throwsA(isA<SystemProxyException>()),
    );
    await proxy.restore();
    await proxy.restore();
    expect(checks, 2);
  }, skip: !Platform.isMacOS);

  test('macOS 联合授权被取消后释放所有权，不再单独请求系统代理授权', () async {
    var launches = 0;
    final tun = _lease((args) async {
      launches++;
      expect(args.first, 'mac-network');
      return _Bootstrap(Future.value(1));
    }, shared: true);
    final service = DesktopSystemProxy();
    final proxy = service.createLease(const ProxyConfig());
    await expectLater(
      proxy.enableBeforeTun(tun),
      throwsA(
        isA<SystemProxyException>().having(
          (error) => error.message,
          'message',
          '没有修改系统代理的权限，请授权后重试',
        ),
      ),
    );
    await tun.restore();
    await proxy.restore();
    expect(launches, 1);
  }, skip: !Platform.isMacOS);

  test('助手断开后按原会话恢复，恢复失败可以重试', () async {
    final workers = <_Worker>[];
    final logins = <List<String>>[];
    final lease = _lease((args) async {
      logins.add(args);
      final worker = await _Worker.connect(args);
      workers.add(worker);
      switch (workers.length) {
        case 1:
          worker.reply('ready');
        case 2:
          worker.reply('restore-failed');
        case 3:
          worker.reply('stopped');
      }
      return _Bootstrap();
    });
    addTearDown(() async {
      for (final worker in workers) {
        await worker.disconnect();
      }
    });
    final controls = await lease.prepareControlHosts(['192.0.2.21']);
    expect(controls, {
      '192.0.2.21': ['192.0.2.21'],
    });
    await lease.enable(cancelled: Completer<void>().future);
    final id = workers.single.request['id'];
    expect(id, matches(r'^[a-f0-9]{48}$'));
    expect(workers.single.request['restore'], false);
    expect(workers.single.request['controlIps'], ['192.0.2.21']);
    expect(workers.single.request.containsKey('archive'), isFalse);
    await workers.single.disconnect();
    await lease.done;

    await expectLater(lease.restore(), throwsA(isA<SystemProxyException>()));
    await lease.restore();
    await lease.restore();
    expect(workers, hasLength(3));
    expect(logins.map((args) => args[1]).toSet(), hasLength(3));
    expect(logins.map((args) => args[2]).toSet(), hasLength(3));
    for (final worker in workers.skip(1)) {
      expect(worker.request['id'], id);
      expect(worker.request['restore'], true);
      expect(worker.request['suffix'], ['gateway.test']);
      expect(worker.request.containsKey('archive'), isFalse);
    }
  });

  test('仍连接的助手收到停止指令并可以原地重试', () async {
    late _Worker worker;
    var launches = 0;
    final lease = _lease((args) async {
      launches++;
      worker = await _Worker.connect(args);
      worker.reply('ready');
      return _Bootstrap();
    });
    await lease.enable(cancelled: Completer<void>().future);
    addTearDown(worker.disconnect);

    final firstStop = lease.restore();
    final failed = expectLater(firstStop, throwsA(isA<SystemProxyException>()));
    expect(await worker.next(), 'stop');
    worker.reply('restore-failed');
    await failed;

    final secondStop = lease.restore();
    expect(await worker.next(), 'stop');
    worker.reply('stopped');
    await secondStop;
    expect(launches, 1);
  });

  test('助手未回复重配时可直接停止，迟到的成功应答不覆盖原计划', () async {
    late _Worker worker;
    final lease = _lease((args) async {
      worker = await _Worker.connect(args);
      worker.reply('ready');
      return _Bootstrap();
    });
    await lease.enable(cancelled: Completer<void>().future);
    addTearDown(worker.disconnect);
    final previous = lease.plan;
    final updating = lease.reconfigure(
      const TunRoutingSpec(port: 18080, global: false, gateways: []),
      controlHosts: const ['192.0.2.21'],
    );
    final cancelled = expectLater(
      updating,
      throwsA(isA<SystemProxyException>()),
    );
    expect(await worker.next(), startsWith('reconfigure '));
    final stopping = lease.restore();
    expect(await worker.next().timeout(const Duration(seconds: 1)), 'stop');
    worker.reply('reconfigured');
    worker.reply('stopped');
    await Future.wait([cancelled, stopping]);
    expect(lease.plan, same(previous));
  });

  test('取消启动后，延迟获得授权的助手无法取得配置', () async {
    final launched = Completer<List<String>>();
    final cancelled = Completer<void>();
    final lease = _lease((args) async {
      launched.complete(args);
      return _Bootstrap();
    });
    final enabled = expectLater(
      lease.enable(cancelled: cancelled.future),
      throwsA(isA<SystemProxyException>()),
    );
    final args = await launched.future;
    cancelled.complete();
    await enabled;
    await lease.restore();
    await expectLater(
      Socket.connect(InternetAddress.loopbackIPv4, int.parse(args[0])),
      throwsA(isA<SocketException>()),
    );
  });

  test('系统代理例外发布失败立即报告并可恢复网卡', () async {
    final ready = Completer<_Worker>();
    final lease = _lease((args) async {
      final worker = await _Worker.connect(args);
      ready.complete(worker);
      worker.reply('proxy-bypass');
      return _Bootstrap();
    }, standalone: true);
    final failed = expectLater(
      lease
          .enable(cancelled: Completer<void>().future)
          .timeout(const Duration(seconds: 2)),
      throwsA(
        isA<SystemProxyException>().having(
          (e) => e.message,
          'message',
          contains('系统代理例外'),
        ),
      ),
    );
    final worker = await ready.future;
    addTearDown(worker.disconnect);
    expect(worker.request['standaloneRules'], isTrue);
    await failed;
    final stopping = lease.restore();
    expect(await worker.next(), 'stop');
    worker.reply('stopped');
    await stopping;
  });

  test('运行中热更新通过现有鉴权通道下发 reconfigure，失败保留旧计划，成功同步最新计划', () async {
    final workers = <_Worker>[];
    final lease = _lease((args) async {
      final worker = await _Worker.connect(args);
      workers.add(worker);
      worker.reply(workers.length == 1 ? 'ready' : 'stopped');
      return _Bootstrap();
    });
    addTearDown(() async {
      for (final worker in workers) {
        await worker.disconnect();
      }
    });
    await lease.prepareControlHosts(['192.0.2.21']);
    await lease.enable(cancelled: Completer<void>().future);
    final worker = workers.single;

    // 1. Hot reconfigure succeeds with new gateway domains & control IPs.
    final reconfigured = lease.reconfigure(
      const TunRoutingSpec(
        port: 18080,
        global: false,
        gateways: [
          TunGatewayRules(
            gatewayId: 'gw-a',
            gatewayName: 'A',
            rules: [
              ProxyRule(type: ProxyRuleType.domainSuffix, value: 'alpha.test'),
            ],
          ),
          TunGatewayRules(
            gatewayId: 'gw-b',
            gatewayName: 'B',
            rules: [
              ProxyRule(type: ProxyRuleType.domainSuffix, value: 'beta.test'),
              ProxyRule(type: ProxyRuleType.ip, value: '10.88.0.0/16'),
            ],
          ),
        ],
      ),
      controlHosts: const ['192.0.2.21', '198.51.100.22'],
    );
    final line = await worker.next();
    expect(line, startsWith('reconfigure '));
    final payload = jsonDecode(
      line.substring('reconfigure '.length),
    ) as Map<String, Object?>;
    expect(payload['token'], worker.request['token']);
    expect(payload['id'], worker.request['id']);
    expect(worker.request['standaloneRules'], isFalse);
    expect(payload['standaloneRules'], isTrue);
    expect(payload['suffix'], ['alpha.test', 'beta.test']);
    expect(payload['routes'], ['10.88.0.0/16']);
    expect(payload['controlIps'], containsAll(['192.0.2.21', '198.51.100.22']));
    worker.reply('reconfigured');
    final pinned = await reconfigured;
    expect(pinned.keys, containsAll(['192.0.2.21', '198.51.100.22']));
    expect(lease.plan.suffix, ['alpha.test', 'beta.test']);

    // Publishing rules must not change the addresses already bound by the proxy.
    const publish = TunRoutingSpec(
      port: 18080,
      global: false,
      keepControlAddresses: true,
      gateways: [
        TunGatewayRules(
          gatewayId: 'gw-a',
          gatewayName: 'A',
          rules: [
            ProxyRule(type: ProxyRuleType.domainSuffix, value: 'alpha.test'),
            ProxyRule(type: ProxyRuleType.domainSuffix, value: 'beta.test'),
          ],
        ),
      ],
    );
    await expectLater(
      lease.reconfigure(publish, controlHosts: const ['192.0.2.21']),
      throwsA(isA<SystemProxyException>()),
    );
    final publishing = lease.reconfigure(publish, controlHosts: pinned.keys);
    expect(await worker.next(), startsWith('reconfigure '));
    worker.reply('reconfigured');
    expect(await publishing, same(pinned));

    // 2. Failed reconfigure throws and leaves previous active plan intact.
    final failing = lease.reconfigure(
      const TunRoutingSpec(
        port: 18080,
        global: false,
        gateways: [
          TunGatewayRules(
            gatewayId: 'gw-c',
            gatewayName: 'C',
            rules: [
              ProxyRule(type: ProxyRuleType.domainSuffix, value: 'gamma.test'),
            ],
          ),
        ],
      ),
      controlHosts: const ['192.0.2.21'],
    );
    final failCheck = expectLater(
      failing,
      throwsA(isA<SystemProxyException>()),
    );
    expect(await worker.next(), startsWith('reconfigure '));
    worker.reply('reconfigure-failed:conflict');
    await failCheck;
    expect(lease.plan.suffix, ['alpha.test', 'beta.test']);

    // 3. Recovery after unexpected disconnect uses the latest committed plan.
    await worker.disconnect();
    await lease.done;
    await lease.restore();
    expect(workers, hasLength(2));
    expect(workers.last.request['restore'], true);
    expect(workers.last.request['suffix'], ['alpha.test', 'beta.test']);
  });

  test('安装与卸载失败文案区分管理员授权未完成与助手执行失败', () {
    final enUs = AppTranslations().keys['en_US']!;
    String check(
      String action, {
      required int? exitCode,
      String stderr = '',
      bool isWindows = false,
      bool isMacOS = false,
      bool isLinux = false,
    }) {
      final msg = DesktopProxyTun.installationFailureMessage(
        action,
        exitCode: exitCode,
        stderr: stderr,
        isWindows: isWindows,
        isMacOS: isMacOS,
        isLinux: isLinux,
      );
      expect(enUs.containsKey(msg), isTrue, reason: '缺少英文翻译: $msg');
      return msg;
    }

    // Windows: 1223 (UAC cancelled) and 1224 (Start-Process elevation failed)
    // prompt for administrator authorization; helper exit code 1 reports failure.
    expect(
      check('install', exitCode: 1223, isWindows: true),
      '虚拟网卡安装未完成，请确认管理员授权后重试',
    );
    expect(
      check('uninstall', exitCode: 1224, isWindows: true),
      '虚拟网卡卸载未完成，请确认管理员授权后重试',
    );
    expect(
      check('install', exitCode: 1, isWindows: true),
      '虚拟网卡安装失败，请检查系统权限或安全软件后重试',
    );
    expect(
      check('uninstall', exitCode: 1, isWindows: true),
      '虚拟网卡卸载失败，请检查是否有程序占用后重试',
    );
    expect(
      check('install', exitCode: null, isWindows: true),
      '虚拟网卡安装未完成，请确认管理员授权后重试',
    );

    // macOS: osascript (-128) indicates user canceled authorization.
    expect(
      check(
        'install',
        exitCode: 1,
        stderr: 'execution error: User canceled. (-128)',
        isMacOS: true,
      ),
      '虚拟网卡安装未完成，请确认管理员授权后重试',
    );
    expect(
      check(
        'install',
        exitCode: 1,
        stderr: 'virtual adapter probe failed',
        isMacOS: true,
      ),
      '虚拟网卡安装失败，请检查系统权限或安全软件后重试',
    );

    // Linux: pkexec 126/127 indicates authorization dismissal or failure.
    expect(
      check('install', exitCode: 126, isLinux: true),
      '虚拟网卡安装未完成，请确认管理员授权后重试',
    );
    expect(
      check('uninstall', exitCode: 127, isLinux: true),
      '虚拟网卡卸载未完成，请确认管理员授权后重试',
    );
    expect(
      check('install', exitCode: 1, isLinux: true),
      '虚拟网卡安装失败，请检查系统权限或安全软件后重试',
    );
  });
}

DesktopTunLease _lease(
  Future<Process> Function(List<String>) launch, {
  bool shared = false,
  bool standalone = false,
}) => DesktopTunLease(
  shareMacAuthorization: shared,
  plan: DesktopTunPlan.fromConfig(
    ProxyConfig(
      autoSystemProxy: !standalone,
      tunEnabled: true,
      mode: ProxyMode.rule,
      rules: const [
        ProxyRule(type: ProxyRuleType.domainSuffix, value: 'gateway.test'),
      ],
    ),
    exactDns: false,
  ),
  launch: launch,
);

class _Worker {
  _Worker(this.socket, this.lines, this.request);

  final Socket socket;
  final StreamIterator<String> lines;
  final Map<String, Object?> request;

  Future<_Worker> connectAdapter() async {
    final start = await next();
    expect(start, startsWith('tun '));
    return connect(
      (jsonDecode(start.substring(4)) as List<Object?>).cast<String>(),
    );
  }

  static Future<_Worker> connectNetwork(List<String> args) async {
    // Ownership passes to the worker, which destroys the socket in disconnect.
    // ignore: close_sinks
    final socket = await Socket.connect(
      InternetAddress(args[1], type: InternetAddressType.unix),
      0,
    );
    socket.done.ignore();
    final lines = StreamIterator(
      socket
          .cast<List<int>>()
          .transform(utf8.decoder)
          .transform(const LineSplitter()),
    );
    socket.writeln(args[2]);
    return _Worker(socket, lines, {});
  }

  static Future<_Worker> connect(List<String> args) async {
    // Ownership passes to the worker, which destroys the socket in disconnect.
    // ignore: close_sinks
    final socket = await Socket.connect(
      InternetAddress.loopbackIPv4,
      int.parse(args[0]),
    );
    socket.done.ignore();
    final lines = StreamIterator(
      socket
          .cast<List<int>>()
          .transform(utf8.decoder)
          .transform(const LineSplitter()),
    );
    socket.writeln(args[1]);
    expect(await lines.moveNext(), isTrue);
    final request = jsonDecode(lines.current) as Map<String, Object?>;
    expect(request['token'], args[2]);
    return _Worker(socket, lines, request);
  }

  Future<String> next() async {
    expect(await lines.moveNext(), isTrue);
    return lines.current;
  }

  void reply(String line) => socket.writeln(line);

  Future<void> disconnect() async {
    socket.destroy();
    await lines.cancel();
  }
}

class _Bootstrap implements Process {
  _Bootstrap([this.exit]);
  final Future<int>? exit;

  @override
  Future<int> get exitCode => exit ?? Future.value(0);

  @override
  Stream<Uint8List> get stdout => const Stream.empty();

  @override
  Stream<Uint8List> get stderr => const Stream.empty();

  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) => true;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
