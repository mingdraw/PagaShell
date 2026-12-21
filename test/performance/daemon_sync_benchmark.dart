// Opt-in real daemon benchmark. See docs/performance.md for the isolated launch.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' show Random;
import 'dart:typed_data' show BytesBuilder;

import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show ExternalLibrary;
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:pagashell/application/daemon/daemon_sync_service.dart';
import 'package:pagashell/application/session/session.dart';
import 'package:pagashell/application/session/session_controller.dart';
import 'package:pagashell/application/settings/settings_controller.dart';
import 'package:pagashell/domain/entities/host.dart';
import 'package:pagashell/domain/repositories/known_host_repository.dart';
import 'package:pagashell/domain/ssh/host_key.dart';
import 'package:pagashell/infrastructure/daemon/rust_daemon_client.dart';
import 'package:pagashell/infrastructure/db/in_memory_host_repository.dart';
import 'package:pagashell/src/rust/frb_generated.dart';

import '../support/in_memory_binding.dart';

class _Hosts extends InMemoryHostRepository {
  _Hosts(List<Host> records) {
    storeAll(records);
  }

  int reads = 0;

  @override
  Future<List<Host>> getAll({String? name, String query = ''}) {
    reads++;
    return super.getAll(name: name, query: query);
  }
}

class _Trusted implements KnownHostRepository {
  _Trusted(this.keys);
  final List<SshHostKey> keys;

  @override
  Future<List<SshHostKey>> listAll() async => keys;

  @override
  Future<SshHostKey?> find(
    String hostname,
    int port, {
    ServerIdentityProtocol protocol = ServerIdentityProtocol.ssh,
  }) async => throw UnsupportedError('read-only fixture');

  @override
  Future<bool> trustIfAbsent(SshHostKey key) async =>
      throw UnsupportedError('read-only fixture');

  @override
  Future<bool> removeIfMatches(SshHostKey key) async =>
      throw UnsupportedError('read-only fixture');
}

class _Client extends RustDaemonClient {
  int snapshots = 0;
  final preferences = <int>[];
  final switches = <int>[];
  final bytes = <String, int>{};
  String? lastLanguage;
  String? lastActive;
  Completer<void>? onLanguage;
  Completer<void>? onFocus;

  @override
  Future<Map<String, dynamic>> request(
    String method, [
    Map<String, dynamic> params = const {},
  ]) async {
    final timer = Stopwatch()..start();
    final result = await super.request(method, params);
    timer.stop();
    if (method.startsWith('sync.')) {
      if (method == 'sync.ui_delta' && result['ok'] != true) {
        throw StateError('unacknowledged UI update');
      }
      if (method == 'sync.snapshot') snapshots++;
      if (params['sessions'] case final List<dynamic> sessions
          when sessions.isEmpty) {
        return result;
      }
      final label = params.containsKey('activeSessionId') ? 'focus' : method;
      bytes.putIfAbsent(label, () => utf8.encode(jsonEncode(params)).length);
      final settings = params['settings'] ?? params['preferences'];
      if (settings is Map<String, dynamic>) {
        final language = settings['languageCode'] as String?;
        if (language != lastLanguage) {
          lastLanguage = language;
          preferences.add(timer.elapsedMicroseconds);
          onLanguage?.complete();
          onLanguage = null;
        }
      }
      final sessions = params['sessions'];
      if (sessions is List || params.containsKey('activeSessionId')) {
        final active = sessions is List
            ? (sessions
                  .whereType<Map<String, dynamic>>()
                  .where((s) => s['active'] == true)
                  .firstOrNull?['id'])
            : params['activeSessionId'];
        if (active != lastActive) {
          lastActive = active as String?;
          switches.add(timer.elapsedMicroseconds);
          onFocus?.complete();
          onFocus = null;
        }
      }
    }
    return result;
  }
}

Future<void> _until(bool Function() ready) async {
  final watch = Stopwatch()..start();
  while (!ready()) {
    if (watch.elapsed > const Duration(seconds: 8)) {
      fail('daemon did not acknowledge change');
    }
    await Future<void>.delayed(const Duration(milliseconds: 2));
  }
}

void _report(String name, List<int> samples) {
  samples.sort();
  // ignore: avoid_print
  print(
    'BENCH $name n=${samples.length} p50_us=${samples[samples.length ~/ 2]} p95_us=${samples[samples.length * 95 ~/ 100]}',
  );
}

// Construct a real client for this one local connection; the widget test
// binding otherwise returns a stub 400 for every HttpClient request.
class _LoopbackHttp extends HttpOverrides {}

// Optional loopback-only test against the process whose PID we just verified.
// No saved MCP settings, credentials or external SSH connections are used.
Future<void> _measureMcp(_Client daemon, int count) async {
  final random = Random.secure();
  final token = base64UrlEncode(List.generate(32, (_) => random.nextInt(256)));
  final server = await daemon.request('mcp.start', {
    'port': 0,
    'token': token,
    'accessMode': 'readOnly',
    'remoteCodeEnabled': false,
  });
  expect(server['running'], isTrue);
  final endpoint = Uri.http('127.0.0.1:${server['port']}', '/mcp');
  final http = _LoopbackHttp().createHttpClient(null)
    ..findProxy = (_) => 'DIRECT';
  String? session;
  var id = 0;
  Future<Map<String, dynamic>> call(
    String method,
    Map<String, dynamic> params, [
    List<int>? times,
  ]) async {
    final raw = utf8.encode(
      jsonEncode({
        'jsonrpc': '2.0',
        'method': method,
        'id': ++id,
        'params': params,
      }),
    );
    final timer = Stopwatch()..start();
    final req = await http.postUrl(endpoint);
    req.headers
      ..set('Content-Type', 'application/json')
      ..set('Authorization', 'Bearer $token');
    if (session != null) req.headers.set('MCP-Session-Id', session!);
    req.contentLength = raw.length;
    req.add(raw);
    final response = await req.close();
    final result = await response.fold<BytesBuilder>(
      BytesBuilder(copy: false),
      (buffer, next) => buffer..add(next),
    );
    timer.stop();
    times?.add(timer.elapsedMicroseconds);
    expect(response.statusCode, HttpStatus.ok);
    session ??= response.headers.value('MCP-Session-Id');
    final packet =
        jsonDecode(utf8.decode(result.takeBytes())) as Map<String, dynamic>;
    expect(packet['id'], id);
    expect(packet['error'], isNull);
    return packet['result'] as Map<String, dynamic>;
  }

  try {
    await call('initialize', {'protocolVersion': '2025-06-18'});
    expect(session, isNotNull);
    for (final tool in [true, false]) {
      final times = <int>[];
      for (var i = 0; i < 23; i++) {
        final result = await call(
          tool ? 'tools/call' : 'resources/read',
          tool
              ? {'name': 'list_hosts', 'arguments': <String, dynamic>{}}
              : {'uri': 'pagashell://hosts'},
          i >= 2 ? times : null,
        );
        final content = result[tool ? 'content' : 'contents'] as List<dynamic>;
        final value =
            (content.single as Map<String, dynamic>)['text'] as String;
        final catalog = jsonDecode(value) as Map<String, dynamic>;
        final hosts = catalog['hosts'] as List<dynamic>;
        expect(hosts, hasLength(count));
        expect(
          hosts.cast<Map<String, dynamic>>().every(
            (h) => h['hostKeyTrusted'] == true && h['host_id'] != null,
          ),
          isTrue,
        );
      }
      _report(tool ? 'http_list_hosts' : 'http_hosts_resource', times);
    }
  } finally {
    http.close(force: true);
    await daemon.request('mcp.stop');
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('independent daemon with synthetic host, trust and session data', () async {
    final env = Platform.environment;
    final dir = Directory(env['PAGASHELL_DAEMON_DIR']!);
    expect(dir.isAbsolute && dir.listSync().isEmpty, isTrue);
    final app = env['PAGASHELL_PERF_APP']!;
    final count = int.parse(env['PAGASHELL_PERF_HOSTS'] ?? '512');
    final sessionCount = int.parse(env['PAGASHELL_PERF_SESSIONS'] ?? '64');
    await RustLib.init(
      externalLibrary: ExternalLibrary.open(
        env['PAGASHELL_TEST_NATIVE_LIBRARY']!,
      ),
    );
    final child = await Process.start(app, ['--pagashell-daemon']);
    unawaited(child.stdout.drain<void>());
    unawaited(child.stderr.drain<void>());
    final client = _Client();
    var connected = false;
    addTearDown(() async {
      if (connected) {
        try {
          await client
              .request('daemon.shutdown')
              .timeout(const Duration(seconds: 2));
        } on Object {
          // The binding may have disposed its client already.
        }
      }
      Get.reset();
      await client.dispose();
      await child.exitCode.timeout(
        const Duration(seconds: 2),
        onTimeout: () {
          child.kill();
          return child.exitCode;
        },
      );
      RustLib.dispose();
    });
    await _until(() => File('${dir.path}/d.sock').existsSync());
    final info = await client.connect();
    expect(info.pid, child.pid);
    connected = true;
    final records = List.generate(
      count,
      (i) => Host(
        id: 'h$i',
        name: 'Service ${i.toString().padLeft(5, '0')}',
        hostname: 'host-${i.toString().padLeft(5, '0')}.example.test',
        username: 'user',
        tags: ['group-${i % 16}'],
        sshAuth: SshServiceAuth.agent,
      ),
    );
    final repo = _Hosts(records);
    InMemoryBinding(
      daemon: client,
      hostRepository: repo,
      knownHosts: _Trusted([
        for (final h in records)
          SshHostKey(
            hostname: h.hostname,
            port: 22,
            keyType: 'ssh-ed25519',
            fingerprint: 'test-${h.id}',
          ),
      ]),
    ).dependencies();
    final sync = Get.find<DaemonSyncService>();
    final settings = Get.find<SettingsController>();
    final sessions = Get.find<SessionController>();
    await sync.markUiReady();
    sessions.sessions.assignAll([
      for (var i = 0; i < sessionCount; i++)
        Session(
          id: 's$i',
          host: records[i % count],
          kind: SessionKind.terminal,
          phase: SessionPhase.ready,
        ),
    ]);
    await sync.syncUiSessionsNow();
    final stat = await client.request('daemon.status');
    expect(stat['hostCount'], count);
    expect(stat['knownHostCount'], count);
    expect(stat['uiSessionCount'], sessionCount);
    await Future<void>.delayed(const Duration(milliseconds: 350));
    final before = client.snapshots;
    final readBefore = repo.reads;
    await Future<void>.delayed(const Duration(seconds: 2));
    // ignore: avoid_print
    print(
      'BENCH idle_2s hosts=$count sessions=$sessionCount snapshots=${client.snapshots - before} reads=${repo.reads - readBefore}',
    );
    final full = <int>[];
    for (var i = 0; i < 7; i++) {
      final watch = Stopwatch()..start();
      await sync.syncSnapshotNow();
      if (i > 1) full.add(watch.elapsedMicroseconds);
    }
    _report('full', full);
    final change = <int>[];
    final switchTime = <int>[];
    final initialReads = repo.reads;
    for (var i = 0; i < 23; i++) {
      final language = i.isEven ? 'zh_TW' : 'en_US';
      final ack = client.onLanguage = Completer<void>();
      final watch = Stopwatch()..start();
      settings.languageCode.value = language;
      await ack.future.timeout(const Duration(seconds: 5));
      if (i > 1) change.add(watch.elapsedMicroseconds);
      expect(client.lastLanguage, language);
      final id = 's${i % sessionCount}';
      final focus = client.onFocus = Completer<void>();
      watch.reset();
      sessions.activeSessionId.value = id;
      await focus.future.timeout(const Duration(seconds: 5));
      if (i > 1) switchTime.add(watch.elapsedMicroseconds);
      expect(client.lastActive, id);
    }
    _report(
      'preference_rpc',
      client.preferences.sublist(client.preferences.length - 21),
    );
    _report('preference_total', change);
    _report('focus_rpc', client.switches.sublist(client.switches.length - 21));
    _report('focus_total', switchTime);
    // ignore: avoid_print
    print(
      'BENCH interact reads=${repo.reads - initialReads} bytes=${client.bytes}',
    );
    if (env['PAGASHELL_PERF_HTTP'] == '1') {
      await _measureMcp(client, count);
    }
    await sync.shutdownDaemonForExit();
    connected = false;
  }, timeout: const Timeout(Duration(minutes: 3)));
}
