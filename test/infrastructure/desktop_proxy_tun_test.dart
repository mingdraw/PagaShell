import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:pagashell/domain/entities/proxy_config.dart';
import 'package:pagashell/domain/proxy/proxy_tun.dart';
import 'package:pagashell/domain/proxy/system_proxy.dart';
import 'package:pagashell/infrastructure/proxy/desktop_proxy_tun.dart';
import 'package:pagashell/infrastructure/proxy/desktop_tun_plan.dart';
import 'package:pagashell/presentation/localization/app_translations.dart';

void main() {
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
    expect(payload['suffix'], ['alpha.test', 'beta.test']);
    expect(payload['routes'], ['10.88.0.0/16']);
    expect(payload['controlIps'], containsAll(['192.0.2.21', '198.51.100.22']));
    worker.reply('reconfigured');
    final pinned = await reconfigured;
    expect(pinned.keys, containsAll(['192.0.2.21', '198.51.100.22']));
    expect(lease.plan.suffix, ['alpha.test', 'beta.test']);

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

    // Windows elevation script preserves distinct UAC cancel/launch exit codes.
    expect(
      DesktopProxyTun.windowsElevateScript,
      contains('NativeErrorCode -eq 1223'),
    );
    expect(DesktopProxyTun.windowsElevateScript, contains('exit 1223'));
    expect(DesktopProxyTun.windowsElevateScript, contains('exit 1224'));
    expect(
      DesktopProxyTun.windowsElevateScript,
      contains(r'exit $child.ExitCode'),
    );
  });
}

DesktopTunLease _lease(Future<Process> Function(List<String>) launch) =>
    DesktopTunLease(
      plan: DesktopTunPlan.fromConfig(
        const ProxyConfig(
          autoSystemProxy: true,
          tunEnabled: true,
          mode: ProxyMode.rule,
          rules: [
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
  @override
  Future<int> get exitCode async => 0;

  @override
  Stream<Uint8List> get stdout => const Stream.empty();

  @override
  Stream<Uint8List> get stderr => const Stream.empty();

  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) => true;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
