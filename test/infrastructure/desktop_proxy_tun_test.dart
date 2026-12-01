import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:pagashell/domain/entities/proxy_config.dart';
import 'package:pagashell/domain/proxy/system_proxy.dart';
import 'package:pagashell/infrastructure/proxy/desktop_proxy_tun.dart';
import 'package:pagashell/infrastructure/proxy/desktop_tun_plan.dart';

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
