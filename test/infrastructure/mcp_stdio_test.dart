// Opt-in test of the packaged MCP entry, in-process services and disposable SSH server.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:drift/native.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show ExternalLibrary;
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:pagashell/application/ai/ai_settings_controller.dart';
import 'package:pagashell/application/call_statistics.dart';
import 'package:pagashell/application/daemon/daemon_sync_service.dart';
import 'package:pagashell/application/hosts/host_controller.dart';
import 'package:pagashell/application/mcp/mcp_server_controller.dart';
import 'package:pagashell/application/projects/code_projects_controller.dart';
import 'package:pagashell/application/projects/project_client.dart';
import 'package:pagashell/application/projects/project_tools.dart';
import 'package:pagashell/application/rdp/desktop_tools.dart';
import 'package:pagashell/application/session/session.dart';
import 'package:pagashell/application/session/session_controller.dart';
import 'package:pagashell/domain/ai/agent_skill.dart';
import 'package:pagashell/domain/ai/ai_catalog.dart'
    show mcpInstructions, operationDefinitions;
import 'package:pagashell/domain/entities/host.dart';
import 'package:pagashell/domain/mcp/mcp_models.dart';
import 'package:pagashell/domain/mcp/mcp_server_transport.dart';
import 'package:pagashell/domain/projects/code_project.dart';
import 'package:pagashell/domain/rdp/rdp_engine.dart';
import 'package:pagashell/domain/ssh/host_key.dart';
import 'package:pagashell/infrastructure/daemon/rust_daemon_client.dart';
import 'package:pagashell/infrastructure/db/app_database.dart';
import 'package:pagashell/infrastructure/db/drift_known_host_repository.dart';
import 'package:pagashell/infrastructure/storage/rust_agent_call_log.dart';
import 'package:pagashell/presentation/rdp/desktop_capture.dart';
import 'package:pagashell/presentation/rdp/rdp_surface.dart';
import 'package:pagashell/src/rust/frb_generated.dart';

import '../support/agent_ssh_fixture.dart';
import '../support/desktop_fixture.dart';
import '../support/fake_rdp_engine.dart';
import '../support/in_memory_binding.dart';
import '../support/mcp_stdio_probe.dart';
import '../support/project_ssh_server.dart';

// Compare the actual daemon response with the Flutter contract, including
// caller-specific schemas and hints. Tool order may differ by transport.
Future<Set<String>> _checkTools(
  StdioProbe client,
  List<McpToolDefinition> expected,
) async {
  final result = await client.call('tools/list');
  final tools = (result['tools'] as List).cast<ProjectJson>();
  final byName = {for (final tool in tools) tool['name'] as String: tool};
  expect(byName.length, tools.length);
  expect(byName.keys, unorderedEquals(expected.map((t) => t.name)));
  for (final tool in expected) {
    expect(byName[tool.name], tool.toJson(), reason: tool.name);
  }
  return byName.keys.toSet();
}

// Exercise the real PNG encoder and both transports with different pixel
// contents. A textual result, placeholder image or stale frame must fail.
Future<void> _readOnlyDesktop(
  StdioProbe client,
  SessionController tabs,
  DaemonSyncService sync, {
  Session? rdp,
}) async {
  final surface = RdpSurface();
  final desktop = DesktopFixture(
    tabs,
    Get.find<DesktopTools>(),
    existing: rdp,
    vnc: rdp == null,
    id: 'readonly-vnc',
    capture: DesktopCapture(surface).capture,
  )..size = (width: 4, height: 3);
  final id = desktop.session.id;
  final protocol = rdp == null ? 'vnc' : 'rdp';
  Future<ProjectJson> call(String name, [ProjectJson args = const {}]) =>
      client.call('tools/call', {
        'name': name,
        'arguments': {'session_id': id, ...args},
      });
  try {
    await sync.syncUiSessionsNow();
    final status =
        (await call('desktop_status'))['structuredContent'] as ProjectJson;
    expect(status['protocol'], protocol);
    expect(status['can_request_screenshot'], true);
    expect(status['can_request_input'], false);
    String? lastFrame;
    for (var index = 0; index < 2; index++) {
      final pixels = Uint8List.fromList([
        for (var n = 0; n < 12; n++) ...[
          n,
          rdp == null ? 40 : 90,
          index * 130,
          255,
        ],
      ]);
      await surface.apply(RdpFrame(width: 4, height: 3, rgba: pixels));
      desktop.revision = surface.generation;
      final pending = call(index == 0 ? 'desktop_screenshot' : 'desktop_wait', {
        'purpose': 'Inspect $protocol',
        if (lastFrame != null) ...{
          'observe': 'changes',
          'frame_id': lastFrame,
          'timeout_ms': 100,
        },
      });
      if (index == 0) {
        final request = await desktop.prompt();
        expect(request.canControl, false);
        expect(request.autoMouse, false);
        expect(desktop.captures, isEmpty);
        desktop.view.decide(request, DesktopGrant.observe);
      }
      final reply = await pending;
      expect(reply['isError'], isNot(true), reason: '$reply');
      final metadata = reply['structuredContent'] as ProjectJson;
      expect(metadata['access'], 'observe');
      expect(metadata['frame_id'], startsWith('frame-'));
      lastFrame = metadata['frame_id'] as String;
      expect((metadata['width'], metadata['height']), (4, 3));
      final image = (reply['content'] as List).cast<ProjectJson>().singleWhere(
        (item) => item['type'] == 'image',
      );
      expect(image['mimeType'], 'image/png');
      final png = base64Decode(image['data'] as String);
      final codec = await ui.instantiateImageCodec(png);
      final frame = await codec.getNextFrame();
      try {
        expect(
          Uint8List.sublistView((await frame.image.toByteData())!),
          pixels,
        );
      } finally {
        frame.image.dispose();
        codec.dispose();
      }
      desktop
        ..backgroundReady = true
        ..visible = false;
    }
    expect(desktop.captures, hasLength(2));
    for (final redraw in [false, true]) {
      if (redraw) desktop.revision++;
      final quiet = await call('desktop_wait', {
        'purpose': 'Monitor $protocol',
        'frame_id': lastFrame,
        'observe': 'changes',
        'timeout_ms': 100,
      });
      expect(quiet['isError'], isNot(true), reason: '$quiet');
      expect(
        (quiet['content'] as List).cast<ProjectJson>().map(
          (block) => block['type'],
        ),
        ['text'],
      );
      final metadata = quiet['structuredContent'] as ProjectJson;
      expect(metadata['unchanged'], true);
      expect(metadata['frame_id'], isNot(lastFrame));
      lastFrame = metadata['frame_id'] as String;
      expect(desktop.captures, hasLength(redraw ? 3 : 2));
    }
    expect(desktop.sent, isEmpty);
    expect((await call('desktop_release'))['isError'], isNot(true));
    expect(desktop.view.active, false);
  } finally {
    desktop.dispose();
    surface.dispose();
    await tabs.close(id);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final env = Platform.environment;
  final app = env['PAGASHELL_MCP_APP'];
  final library = env['PAGASHELL_TEST_NATIVE_LIBRARY'];
  final bin = env['PAGACODE_BIN'];
  final dir = env['PAGASHELL_DAEMON_DIR'];
  test(
    'packaged commands isolate projects and operations, enforce access and close on revocation',
    () async {
      final runtime = Directory(dir!);
      expect(runtime.isAbsolute && runtime.listSync().isEmpty, isTrue);
      final tmp = await Directory.systemTemp.createTemp('mcp-project-');
      addTearDown(() => tmp.delete(recursive: true));
      final root = await Directory('${tmp.path}/示例 项目').create();
      final file = File('${root.path}/demo.txt');
      await file.writeAsString('first line\n');
      final projectEnv = {'PAGACODE_CONFIG': '${tmp.path}/state/projects.json'};
      final registered = await Process.run(bin!, [
        'register',
        'demo',
        root.path,
        '--code',
        '--write',
      ], environment: projectEnv);
      expect(registered.exitCode, 0, reason: '${registered.stderr}');
      final (:host, :secret, :fingerprint) = await startProjectSshServer(
        bin,
        projectEnv,
      );
      await RustLib.init(externalLibrary: ExternalLibrary.open(library!));
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      final trust = DriftKnownHostRepository(db);
      // Match a cold UI launch. Missing services must reach the stream listener
      // without an uncaught bridge error, and the same client can then reconnect.
      final daemon = RustDaemonClient();
      expect(await daemon.tryConnectExisting(), isNull);
      var isolated = false;
      addTearDown(() async {
        if (isolated) {
          try {
            await daemon
                .request('daemon.shutdown')
                .timeout(const Duration(seconds: 2));
          } on Object {
            // The in-process services may have shut down already.
          }
        }
        Get.reset();
        await daemon.dispose();
        await db.close();
        RustLib.dispose();
      });

      Future<void> connectServices() async {
        expect(await daemon.ensureStarted(), pid);
        expect((await daemon.connect()).pid, pid);
        isolated = true;
      }

      await connectServices();

      List<File> logs(String source) {
        final files = Directory('$dir/logs')
            .listSync()
            .whereType<File>()
            .where(
              (f) =>
                  f.path.startsWith('$dir/logs/$source-') &&
                  f.path.endsWith('.json'),
            )
            .toList();
        files.sort((a, b) => b.path.compareTo(a.path));
        return files;
      }

      ProjectJson record(File f) =>
          jsonDecode(f.readAsStringSync()) as ProjectJson;
      Object? field(ProjectJson log, String path) => path
          .split('.')
          .fold<Object?>(log, (value, key) => (value as ProjectJson)[key]);

      Future<void> rejected(List<String> args) async {
        final result = await Process.run(
          app!,
          args,
        ).timeout(const Duration(seconds: 6));
        expect(result.exitCode, isNonZero);
        expect(result.stdout, isEmpty);
        expect(result.stderr, contains('PagaShell MCP'));
      }

      await rejected(['--mcp-stdio']); // Wait for an unlocked workspace.
      await trust.trustIfAbsent(
        SshHostKey(
          hostname: host.hostname,
          port: host.port,
          keyType: 'ssh-ed25519',
          fingerprint: fingerprint,
        ),
      );
      final rdp = FakeRdpEngine(
        identity: const SshHostKey(
          hostname: 'desktop.invalid',
          port: 3389,
          keyType: 'X.509 SHA-256',
          fingerprint: 'SHA256:local-only',
          protocol: ServerIdentityProtocol.rdp,
          certificateError: 'unknownIssuer',
        ),
      );
      InMemoryBinding(
        daemon: daemon,
        knownHosts: trust,
        rdpEngine: rdp,
      ).dependencies();
      final sync = Get.find<DaemonSyncService>();
      final projects = Get.find<CodeProjectsController>();
      final hosts = Get.find<HostController>();
      await sync.markUiReady();
      await hosts.save(host);
      await hosts.savePassword(host.id, secret);
      final project = CodeProject(
        id: CodeProject.randomId(),
        name: 'Demo',
        hostId: host.id,
        address: host.address,
        selector: 'demo',
        access: ProjectAccess.code,
        writable: true,
      );
      await projects.save(project);
      final statusOnly = CodeProject(
        id: CodeProject.randomId(),
        name: 'Status only',
        hostId: host.id,
        address: host.address,
        selector: 'demo',
      );
      await projects.save(statusOnly);
      await sync.syncSnapshotNow();
      await rejected(['--mcp-stdio', 'invalid']);
      await rejected(['--mcp-stdio', CodeProject.randomId()]);
      await rejected(['--mcp-stdio', project.id, 'extra']);

      // Codex discovers modern servers without a legacy initialize exchange.
      // A missing cache hint makes it discard the whole server's tool list.
      for (final command in [
        McpCommand.operations(app!),
        McpCommand.project(app, statusOnly),
      ]) {
        final modern = await StdioProbe.start(command);
        addTearDown(modern.close);
        const meta = {'io.modelcontextprotocol/protocolVersion': '2026-07-28'};
        for (final method in [
          'server/discover',
          'tools/list',
          'resources/list',
          'resources/templates/list',
          'prompts/list',
          if (command.projectId == null) 'resources/read',
        ]) {
          final result = await modern.call(method, {
            '_meta': meta,
            if (method == 'resources/read') 'uri': 'pagashell://hosts',
          });
          expect(result['resultType'], 'complete', reason: method);
          expect(result['ttlMs'], 0, reason: method);
          expect(result['cacheScope'], 'private', reason: method);
          final metadata = result['_meta'] as ProjectJson;
          expect(
            metadata['io.modelcontextprotocol/serverInfo'],
            containsPair('name', command.name),
          );
          if (method == 'tools/list') expect(result['tools'], isNotEmpty);
        }
        await modern.close();
      }

      final ops = await StdioProbe.start(McpCommand.operations(app));
      addTearDown(ops.close);
      final code = await StdioProbe.start(McpCommand.project(app, project));
      addTearDown(code.close);
      final status = await StdioProbe.start(
        McpCommand.project(app, statusOnly),
      );
      addTearDown(status.close);
      await status.initialize();
      expect(
        await _checkTools(
          status,
          ProjectCapabilities.pending(statusOnly).definitions,
        ),
        {'project_status'},
      );
      expect(
        (await status.call('tools/call', {'name': 'project_read'}))['isError'],
        isTrue,
      );
      // MCP writes asynchronously. The status request flushes queued records.
      await daemon.request('mcp.status');
      final refused = record(logs('mcp').first);
      expect(field(refused, 'details.scope'), 'project');
      expect(field(refused, 'audit.status'), 'denied');
      expect(field(refused, 'details.response.text'), 'access_denied');
      final init = await ops.initialize();
      expect(init['serverInfo'], containsPair('name', 'pagashell'));
      expect(
        init['instructions'],
        mcpInstructions(remoteCode: true, desktop: true),
      );
      expect(
        (await code.initialize())['serverInfo'],
        containsPair('name', project.clientName),
      );
      Future<Set<String>> checkOps({required bool readOnly}) => _checkTools(
        ops,
        operationDefinitions(
          readOnly: readOnly,
          remoteCode: true,
          desktop: true,
        ),
      );
      final opsTools = await checkOps(readOnly: true);
      expect(opsTools, contains('list_hosts'));
      expect(opsTools, contains('desktop_screenshot'));
      expect(opsTools, isNot(contains('desktop_mouse')));
      expect(opsTools, isNot(contains('desktop_keyboard')));
      expect(opsTools, isNot(contains('desktop_type')));
      expect(opsTools, isNot(contains('edit_remote_file')));
      expect(opsTools, isNot(contains('project_status')));
      final projectTools = await _checkTools(
        code,
        ProjectCapabilities.pending(project).definitions,
      );
      expect(projectTools, contains('project_status'));
      expect(projectTools, isNot(contains('desktop_screenshot')));
      expect(projectTools, isNot(contains('list_hosts')));
      expect(
        (await code.call('tools/call', {'name': 'list_hosts'}))['isError'],
        isTrue,
      );
      expect(
        (await ops.call('tools/call', {'name': 'project_status'}))['isError'],
        isTrue,
      );
      final hostsResult = await ops.call('tools/call', {'name': 'list_hosts'});
      expect(jsonEncode(hostsResult), contains(host.id));
      expect(jsonEncode(hostsResult), isNot(contains(secret)));
      expect((await code.call('resources/list'))['resources'], isEmpty);
      final resources =
          (await ops.call('resources/list'))['resources'] as List<dynamic>;
      expect(resources, contains(containsPair('uri', 'pagashell://hosts')));
      final prompts =
          (await ops.call('prompts/list'))['prompts'] as List<dynamic>;
      expect(prompts, hasLength(AgentSkill.builtIn.length));
      for (final skill in AgentSkill.builtIn) {
        final uri = 'pagashell://skills/${skill.id}';
        final name = 'ops_${skill.id}';
        expect(resources, contains(containsPair('uri', uri)));
        expect(prompts, contains(containsPair('name', name)));
        final resource = await ops.call('resources/read', {'uri': uri});
        expect(
          (resource['contents'] as List).single,
          containsPair('text', skill.instructions),
        );
        final prompt = await ops.call('prompts/get', {'name': name});
        final message = (prompt['messages'] as List).single as ProjectJson;
        expect(
          message['content'],
          containsPair('text', contains(skill.instructions)),
        );
        final result = await ops.call('tools/call', {
          'name': 'read_skill',
          'arguments': {'id': skill.id},
        });
        expect(
          (result['content'] as List).single,
          containsPair('text', skill.instructions),
        );
      }
      final controller = Get.find<McpServerController>();
      final calls = CallStatistics(
        controller,
        agentLog: const RustAgentCallLog(),
      );
      for (var i = 0; i < 52; i++) {
        final trace =
            AgentCallTrace(
                model: 'local-fixture',
                protocol: 'openai',
                apiKey: 'fixture-provider-key',
              )
              ..request(Uri.parse('https://provider.test/chat?key=private'), {
                'input': 'question $i',
              })
              ..response(200, {
                'answer': 'reply $i fixture-provider-key',
                'password': 'never-store-this',
              })
              ..finish();
        calls.recordAgent((
          timestamp: DateTime.fromMillisecondsSinceEpoch(1700000000000 + i),
          durationMs: i,
          outcome: [
            CallOutcome.success,
            CallOutcome.cancelled,
            CallOutcome.failed,
          ][i % 3],
        ), trace);
      }
      await calls.flush();
      expect(logs('agent'), hasLength(50));
      final saved = logs('agent').first.readAsStringSync();
      expect(saved, contains('question 51'));
      expect(saved, contains('reply 51'));
      expect(saved, isNot(contains('fixture-provider-key')));
      expect(saved, isNot(contains('key=private')));
      expect(saved, isNot(contains('never-store-this')));
      expect(field(record(logs('agent').last), 'audit.durationMs'), 2);
      // Fill the MCP window before the denial and project calls. Those newest
      // records must survive both further rotation and a service restart.
      for (var i = 0; i < 51; i++) {
        await ops.call('tools/call', {
          'name': 'list_hosts',
          'arguments': {'query': 'round-$i'},
        });
      }
      await daemon.request('mcp.status');
      expect(logs('mcp'), hasLength(50));
      expect(
        field(record(logs('mcp').last), 'details.request.arguments.query'),
        'round-1',
      );
      final tabs = Get.find<SessionController>();
      const pc = Host(
        id: 'desktop-test',
        name: 'Lab PC',
        hostname: 'desktop.invalid',
        username: 'tester',
        port: 3389,
        serviceType: ServiceType.rdp,
      );
      await hosts.save(pc);
      await hosts.savePassword(pc.id, 'local-only-fixture');
      await sync.syncSnapshotNow();
      final listed = await ops.call('tools/call', {
        'name': 'list_hosts',
        'arguments': {'query': pc.name, 'include_all': true},
      });
      expect(jsonEncode(listed), contains('supportsDesktop'));
      final opening = ops.call('tools/call', {
        'name': 'open_service',
        'arguments': {'name': pc.name, 'kind': 'remoteDesktop'},
        '_meta': {'progressToken': 'local-rdp'},
      });
      for (
        var i = 0;
        i < 100 && tabs.activeSession?.hostKeyReview == null;
        i++
      ) {
        await Future<void>.delayed(const Duration(milliseconds: 30));
      }
      final pending = tabs.activeSession!;
      expect(pending.phase, SessionPhase.hostKeyPending);
      expect(tabs.desktopOpening(pending.id)?.mcp, isTrue);
      expect(rdp.authentications, 0);
      tabs.confirmHostKey(
        pending.id,
        trust: true,
        expected: pending.hostKeyReview,
      );
      final opened = await opening;
      expect(opened['isError'], isNot(true), reason: '$opened');
      expect(ops.notifications, contains('notifications/progress'));
      expect(rdp.authentications, 1);
      expect(jsonEncode(opened), isNot(contains('local-only')));
      final message = (opened['content'] as List).first as ProjectJson;
      final connected = jsonDecode(message['text'] as String) as ProjectJson;
      expect(connected['ready'], isTrue);
      expect(connected['supportsDesktop'], true);
      expect(connected['session_id'], pending.id);
      // No explicit UI sync between the open reply and the first tool call.
      final live = await ops.call('tools/call', {
        'name': 'desktop_status',
        'arguments': {'session_id': pending.id},
      });
      expect(live['isError'], isNot(true), reason: '$live');
      expect(jsonEncode(live), contains('rdp'));
      await _readOnlyDesktop(
        ops,
        tabs,
        sync,
        rdp: tabs.sessionById(pending.id)!,
      );
      await _readOnlyDesktop(ops, tabs, sync);
      await controller.setAccessMode(McpAccessMode.fullAccess);
      expect(await checkOps(readOnly: false), contains('edit_remote_file'));
      expect(ops.notifications, contains('notifications/tools/list_changed'));
      final desktop = DesktopFixture(tabs, Get.find<DesktopTools>(), vnc: true);
      await sync.syncUiSessionsNow();
      final desktops = await ops.call('tools/call', {'name': 'list_sessions'});
      expect(jsonEncode(desktops), contains('supportsDesktop'));
      expect(await ops.tools(), contains('desktop_type'));
      final controlling = await StdioProbe.start(McpCommand.operations(app));
      addTearDown(controlling.close);
      await controlling.initialize();
      final observing = controlling.call('tools/call', {
        'name': 'desktop_screenshot',
        'arguments': {'session_id': desktop.session.id, 'purpose': 'inspect'},
      });
      desktop.view.decide(await desktop.prompt(), DesktopGrant.control);
      final observed = await observing;
      expect(observed['isError'], isNot(true), reason: '$observed');
      final image = (observed['content'] as List).last as ProjectJson;
      expect(image['type'], 'image');
      expect(image['mimeType'], 'image/png');
      expect(image['data'], DesktopFixture.image);
      desktop
        ..backgroundReady = true
        ..visible = false;
      final offstage = await controlling.call('tools/call', {
        'name': 'desktop_status',
        'arguments': {'session_id': desktop.session.id},
      });
      expect(offstage['structuredContent'], containsPair('visible', false));
      expect(offstage['structuredContent'], containsPair('background', true));
      const typed = 'remote-desktop-test-input';
      final response = await controlling.call('tools/call', {
        'name': 'desktop_type',
        'arguments': {
          'session_id': desktop.session.id,
          'purpose': 'test typing',
          'frame_id':
              (observed['structuredContent'] as ProjectJson)['frame_id'],
          'text': typed,
          'observe': 'same',
        },
      });
      expect(response['isError'], isNot(true), reason: '$response');
      expect(response['structuredContent'], containsPair('input_sent', true));
      expect(
        (response['structuredContent'] as ProjectJson)['frame_id'],
        isNot((observed['structuredContent'] as ProjectJson)['frame_id']),
      );
      expect((response['content'] as List).last, containsPair('type', 'image'));
      expect(desktop.sent.single.text, typed);
      await daemon.request('mcp.status');
      final desktopLogs = logs('mcp')
          .take(3)
          .map((f) => f.readAsStringSync())
          .join();
      expect(desktopLogs, contains('desktop_type'));
      expect(desktopLogs, contains('desktop_screenshot'));
      expect(desktopLogs, isNot(contains(typed)));
      expect(desktopLogs, isNot(contains(DesktopFixture.image)));
      expect(desktop.view.blocksLocalInput, isTrue);
      final beforeClick = desktop.captures.length;
      final click = await controlling.call('tools/call', {
        'name': 'desktop_mouse',
        'arguments': {
          'session_id': desktop.session.id,
          'purpose': 'test receipt only',
          'frame_id':
              (response['structuredContent'] as ProjectJson)['frame_id'],
          'action': 'click',
          'x': 10,
          'y': 20,
          'observe': 'none',
        },
      });
      expect(click['isError'], isNot(true), reason: '$click');
      expect(click['structuredContent'], containsPair('input_sent', true));
      expect((click['content'] as List).single, containsPair('type', 'text'));
      expect(desktop.captures, hasLength(beforeClick));
      expect(desktop.sent, hasLength(2));
      // Aborting one screenshot must not release the live client's grant.
      final owner = desktop.view.caller!;
      final cancelled = daemon.events.firstWhere(
        (event) =>
            event.event == 'mcp.desktop_revoked' &&
            event.data['clientId'] == owner.identity &&
            event.data['callbackId'] is int,
      );
      final capture = Completer<void>();
      desktop.pendingCapture = capture.future;
      final count = desktop.captures.length;
      await controlling.send('tools/call', {
        'name': 'desktop_screenshot',
        'arguments': {'session_id': desktop.session.id, 'purpose': 'inspect'},
      }, id: 'cancel-one');
      for (var i = 0; i < 100 && desktop.captures.length == count; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(desktop.captures.length, count + 1);
      await controlling.send('notifications/cancelled', {
        'requestId': 'cancel-one',
      });
      await cancelled.timeout(const Duration(seconds: 2));
      capture.complete();
      desktop.pendingCapture = null;
      await Future<void>.delayed(Duration.zero);
      expect(desktop.view.caller, owner);
      expect(desktop.view.continuous, isTrue);
      final resumed = await controlling.call('tools/call', {
        'name': 'desktop_screenshot',
        'arguments': {'session_id': desktop.session.id, 'purpose': 'resume'},
      });
      expect(resumed['isError'], isNot(true), reason: '$resumed');
      expect((resumed['content'] as List).last, containsPair('type', 'image'));
      // The original operations client stays connected throughout. Only the
      // client that owns the current grant should release it on disconnect.
      Future<void> disconnectOwner(StdioProbe client) async {
        await client.close();
        for (var i = 0; i < 100 && desktop.view.active; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
        expect(desktop.view.active, isFalse);
        expect(desktop.view.blocksLocalInput, isFalse);
      }

      await disconnectOwner(controlling);
      for (final mode in [DesktopGrant.observe, DesktopGrant.ask]) {
        desktop.visible = true;
        final client = await StdioProbe.start(McpCommand.operations(app));
        addTearDown(client.close);
        await client.initialize();
        final request = {
          'name': 'desktop_screenshot',
          'arguments': {'session_id': desktop.session.id, 'purpose': 'watch'},
        };
        final first = client.call('tools/call', request);
        desktop.view.decide(await desktop.prompt(), mode);
        expect((await first)['isError'], isNot(true));
        desktop.visible = false;
        final second = await client.call('tools/call', request);
        expect((second['content'] as List).last, containsPair('type', 'image'));
        expect(desktop.view.grant.value, mode);
        expect(desktop.view.blocksLocalInput, mode == DesktopGrant.ask);
        await disconnectOwner(client);
      }
      desktop.visible = true;
      final again = ops.call('tools/call', {
        'name': 'desktop_screenshot',
        'arguments': {'session_id': desktop.session.id, 'purpose': 'inspect'},
      });
      desktop.view.decide(await desktop.prompt(), DesktopGrant.control);
      expect((await again)['isError'], isNot(true));
      expect(desktop.view.blocksLocalInput, isTrue);
      await controller.setAccessMode(McpAccessMode.readOnly);
      expect(desktop.view.active, isFalse);
      desktop.dispose();
      tabs.sessions.remove(desktop.session);
      tabs.activeSessionId.value = null;
      await sync.syncUiSessionsNow();
      expect(
        (await ops.call('tools/call', {'name': 'edit_remote_file'}))['isError'],
        isTrue,
      );
      // Exercise stdio → daemon → UI → audit without executing a remote command.
      final shell = AgentSshFixture()..onExec = (exec) => exec.finish(code: 0);
      tabs.sessions.add(
        Session(
          id: 'audit-tab',
          host: host,
          phase: SessionPhase.ready,
          engineSession: shell,
        ),
      );
      await sync.syncUiSessionsNow();
      final audit = daemon.events.firstWhere(
        (event) =>
            event.event == 'mcp.audit' &&
            event.data['toolName'] == 'exec_ssh_command',
      );
      final blocked = await ops.call('tools/call', {
        'name': 'exec_ssh_command',
        'arguments': {
          'session_id': 'audit-tab',
          'command': 'systemctl restart mysql',
        },
      });
      expect(blocked['isError'], isTrue);
      expect(blocked.containsKey('auditStatus'), isFalse);
      expect(shell.execs, isEmpty);
      expect(
        (await audit.timeout(const Duration(seconds: 3))).data['status'],
        'denied',
      );
      final snapshot = await daemon.request('mcp.status');
      expect(snapshot['useSshTerminal'], isFalse);
      final records = (snapshot['auditLogs'] as List).cast<ProjectJson>();
      expect(
        records.singleWhere(
          (entry) => entry['toolName'] == 'exec_ssh_command',
        )['status'],
        'denied',
      );
      expect(Get.find<CallStatistics>().mcp.first.outcome, CallOutcome.denied);
      final denied = record(logs('mcp').first);
      expect(field(denied, 'audit.status'), 'denied');
      expect(field(denied, 'details.scope'), 'operations');
      expect(
        field(denied, 'details.request.arguments.command'),
        'systemctl restart mysql',
      );
      expect(field(denied, 'details.response.isError'), isTrue);
      expect(field(denied, 'details.response.text'), isNotEmpty);
      await tabs.close('audit-tab');
      await sync.syncUiSessionsNow();

      final menu = await daemon.request('tray.menu_state');
      expect(jsonEncode(menu).toLowerCase(), isNot(contains('mcp')));

      Future<ProjectJson> call(String op, [ProjectJson args = const {}]) async {
        final response = await code.call('tools/call', {
          'name': 'project_$op',
          'arguments': args,
        });
        expect(response['isError'], isNot(true), reason: '$response');
        final content =
            (response['content'] as List<dynamic>).single as ProjectJson;
        return jsonDecode(content['text'] as String) as ProjectJson;
      }

      expect((await call('status'))['project'], 'demo');
      final read = await call('read', {
        'files': [
          {'path': 'demo.txt'},
        ],
      });
      final row = (read['files'] as List<dynamic>).single as ProjectJson;
      expect(row['content'], 'first line\n');
      await daemon.request('mcp.status');
      final projectLog = record(logs('mcp').first);
      expect(field(projectLog, 'details.scope'), 'project');
      expect(field(projectLog, 'details.request.name'), 'project_read');
      expect(
        jsonDecode(field(projectLog, 'details.response.text') as String),
        read,
      );
      final preview = await call('preview', {
        'files': [
          {
            'path': 'demo.txt',
            'expected_sha256': row['sha256'],
            'edits': [
              {'old_text': 'first line', 'new_text': 'second line'},
            ],
          },
        ],
      });
      final change = {'change_id': preview['change_id']};
      final reviewing = Completer<ProjectReview>();
      final lateDecision = Completer<bool>();
      projects.onReview = (review) {
        reviewing.complete(review);
        return lateDecision.future;
      };
      await code.send('tools/call', {
        'name': 'project_apply',
        'arguments': change,
      }, id: 'pending');
      final review = await reviewing.future.timeout(const Duration(seconds: 8));
      expect(review.expired, isFalse);
      final expired = daemon.events.firstWhere(
        (e) => e.event == 'project.review_expired',
      );
      await code.send('notifications/cancelled', {'requestId': 'pending'});
      await expired.timeout(const Duration(seconds: 5));
      await Future<void>.delayed(Duration.zero);
      expect(review.expired, isTrue);
      lateDecision.complete(true);
      expect(await code.call('ping'), isEmpty);
      expect(await file.readAsString(), 'first line\n');

      final reviews = <ProjectTool>[];
      projects.onReview = (review) async {
        expect(review.caller, ProjectCaller.mcp);
        reviews.add(review.tool);
        return true;
      };
      await call('apply', change);
      expect(await file.readAsString(), 'second line\n');
      await call('rollback', change);
      expect(await file.readAsString(), 'first line\n');
      expect(reviews, [ProjectTool.apply, ProjectTool.rollback]);
      await projects.remove(project);
      expect(
        await code.process.exitCode.timeout(const Duration(seconds: 3)),
        0,
      );
      await rejected(['--mcp-stdio', project.id]);
      expect(await status.tools(), {'project_status'});
      expect(await ops.call('ping'), isEmpty);

      // Exercise a daemon-owned connection that closes with the last MCP client.
      expect(
        Get.find<AiSettingsController>().state.value.useSshTerminal,
        isTrue,
      );
      await projects.remove(statusOnly);
      final target = await startProjectSshServer(bin, projectEnv);
      await trust.trustIfAbsent(
        SshHostKey(
          hostname: target.host.hostname,
          port: target.host.port,
          keyType: 'ssh-ed25519',
          fingerprint: target.fingerprint,
        ),
      );
      await hosts.save(target.host);
      await hosts.savePassword(target.host.id, target.secret);
      await sync.syncSnapshotNow();
      expect((await daemon.request('mcp.status'))['useSshTerminal'], isFalse);
      // Without a project or forwarding rule, only connect_host needs credentials.
      final resolved = daemon.callbacks.firstWhere(
        (e) =>
            e.method == 'ui.resolve_host_secrets' &&
            e.params['hostId'] == target.host.id,
      );
      final connection = await ops.call('tools/call', {
        'name': 'connect_host',
        'arguments': {'host_id': target.host.id},
      });
      expect(connection['isError'], isNot(true), reason: '$connection');
      expect(jsonEncode(connection), isNot(contains(target.secret)));
      await resolved.timeout(const Duration(seconds: 3));
      final item =
          (connection['content'] as List<dynamic>).single as ProjectJson;
      final sessionId =
          (jsonDecode(item['text'] as String) as ProjectJson)['session_id']
              as String;
      expect(sessionId, startsWith('daemon-ssh-'));
      expect(tabs.sessions.where((s) => s.host.id == target.host.id), isEmpty);
      final command = await ops.call('tools/call', {
        'name': 'exec_ssh_command',
        'arguments': {'host_id': target.host.id, 'command': 'uptime'},
      });
      expect(command['isError'], isNot(true), reason: '$command');
      final result = (command['content'] as List).single as ProjectJson;
      final output = jsonDecode(result['text'] as String) as ProjectJson;
      expect(output['session_id'], sessionId);
      expect(output['stdout'], contains('fixture uptime'));
      expect(output['exitCode'], 0);
      expect(output['completionKnown'], isTrue);
      await Get.find<AiSettingsController>().setUseSshTerminal(false);
      await Get.find<AiSettingsController>().setUseSshTerminal(true);
      await sync.syncSnapshotNow();
      final readBack = await ops.call('tools/call', {
        'name': 'read_terminal_output',
        'arguments': {'session_id': sessionId},
      });
      expect(readBack['isError'], isNot(true), reason: '$readBack');
      expect(jsonEncode(readBack), contains('fixture uptime'));
      expect(tabs.sessions.where((s) => s.host.id == target.host.id), isEmpty);
      final sibling = await StdioProbe.start(McpCommand.operations(app));
      addTearDown(sibling.close);
      await sibling.initialize();
      await ops.close();
      final sessions = await sibling.call('tools/call', {
        'name': 'list_sessions',
      });
      expect(jsonEncode(sessions), contains(sessionId));
      await sibling.close();
      final reopened = await StdioProbe.start(McpCommand.operations(app));
      addTearDown(reopened.close);
      await reopened.initialize();
      final cleared = await reopened.call('tools/call', {
        'name': 'list_sessions',
      });
      expect(jsonEncode(cleared), isNot(contains(sessionId)));
      await reopened.close();
      final before = (await daemon.request('mcp.status'))['auditLogs'] as List;
      expect(before, hasLength(50));
      expect(logs('mcp'), hasLength(50));
      expect(logs('agent'), hasLength(50));
      for (final file in logs('mcp')) {
        final log = file.readAsStringSync();
        expect(log, isNot(contains(secret)));
        expect(log, isNot(contains(target.secret)));
      }
      await daemon.request('daemon.shutdown');
      expect(File('$dir/d.sock').existsSync(), isFalse);
      isolated = false;
      await daemon.disconnect();
      await connectServices();
      final after = await daemon.request('mcp.status');
      expect(after['auditLogs'], before);
      final restored = CallStatistics(
        controller,
        agentLog: const RustAgentCallLog(),
      );
      await restored.flush();
      expect(restored.agent, calls.agent);
      await daemon.request('mcp.clear_audit');
      expect(logs('mcp'), isEmpty);
      expect(logs('agent'), hasLength(50));
    },
    timeout: const Timeout(Duration(minutes: 4)),
    skip:
        Platform.isWindows ||
            app == null ||
            library == null ||
            bin == null ||
            dir == null
        ? 'Requires an isolated Unix runtime, PagaShell release runner and PagaCode'
        : false,
  );
}
