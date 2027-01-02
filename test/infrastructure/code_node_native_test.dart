// Opt-in loopback test of the production FFI bridge, node transport and CLI.
import 'dart:convert';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show ExternalLibrary;
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:pagashell/application/daemon/daemon_sync_service.dart';
import 'package:pagashell/application/projects/code_node_init.dart';
import 'package:pagashell/application/projects/code_projects_controller.dart';
import 'package:pagashell/application/projects/project_client.dart';
import 'package:pagashell/application/projects/project_tools.dart';
import 'package:pagashell/domain/mcp/mcp_models.dart';
import 'package:pagashell/domain/projects/code_node.dart';
import 'package:pagashell/domain/projects/code_project.dart';
import 'package:pagashell/domain/ssh/host_key.dart';
import 'package:pagashell/infrastructure/daemon/rust_daemon_client.dart';
import 'package:pagashell/infrastructure/db/app_database.dart';
import 'package:pagashell/infrastructure/db/drift_known_host_repository.dart';
import 'package:pagashell/src/rust/frb_generated.dart';

import '../support/in_memory_binding.dart';
import '../support/mcp_stdio_probe.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final env = Platform.environment;
  final bin = env['PAGACODE_BIN'];
  final app = env['PAGASHELL_MCP_APP'];
  final library = env['PAGASHELL_TEST_NATIVE_LIBRARY'];
  final dir = env['PAGASHELL_DAEMON_DIR'];
  test(
    'real node verifies before binding and keeps patch approval and rollback over FFI',
    () async {
      final runtime = Directory(dir!);
      expect(runtime.isAbsolute && runtime.listSync().isEmpty, isTrue);
      final tmp = await Directory.systemTemp.createTemp('pagacode-node-');
      addTearDown(() => tmp.delete(recursive: true));
      final root = await Directory('${tmp.path}/示例 项目').create();
      final source = File('${root.path}/demo.txt');
      const original = 'first line\r\n远程开发\r\n';
      await source.writeAsBytes(utf8.encode(original));
      final config = {'PAGACODE_CONFIG': '${tmp.path}/state/projects.json'};
      Future<String> run(List<String> args) async {
        final result = await Process.run(bin!, args, environment: config);
        expect(result.exitCode, 0, reason: '${result.stderr}');
        return result.stdout as String;
      }

      final reservation = await ServerSocket.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      final port = reservation.port;
      await reservation.close();
      await run(['register', 'demo', root.path, '--code', '--write']);
      final init = CodeNodeInit.parse(
        await run(['daemon', 'init', '--listen', '127.0.0.1:$port']),
      )!;
      final status = await run(['daemon', 'start']);
      addTearDown(() => run(['daemon', 'stop']));
      expect(status.contains(init.token), isFalse);
      final fingerprint = RegExp(r'SHA256:[0-9a-f]{64}')
          .firstMatch(status)![0]!;
      await RustLib.init(externalLibrary: ExternalLibrary.open(library!));
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      final trust = DriftKnownHostRepository(db);
      final daemon = RustDaemonClient();
      var isolated = false;
      addTearDown(() async {
        if (isolated) {
          await daemon
              .request('daemon.shutdown')
              .timeout(const Duration(seconds: 3));
        }
        Get.reset();
        await daemon.dispose();
        await db.close();
        RustLib.dispose();
      });
      expect(await daemon.tryConnectExisting(), isNull);
      expect(await daemon.ensureStarted(), pid);
      expect((await daemon.connect()).pid, pid);
      isolated = true;
      InMemoryBinding(daemon: daemon, knownHosts: trust).dependencies();
      final sync = Get.find<DaemonSyncService>();
      await sync.markUiReady();
      final projects = Get.find<CodeProjectsController>();
      final node = CodeNode(
        id: CodeProject.randomId(),
        name: 'Local',
        mode: CodeNodeMode.direct,
        hostname: init.hostname,
        port: init.port,
      );
      await projects.saveNode(node, newToken: init.token);
      await sync.syncSnapshotNow();
      var reviews = 0;
      await projects.testNode(
        node,
        trust: (review) async {
          reviews++;
          expect(review.presented.protocol, ServerIdentityProtocol.pagacode);
          return review.presented.fingerprint == fingerprint &&
              !review.hasChanged;
        },
      );
      expect(reviews, 1);
      expect(projects.clients, isEmpty);
      final project = CodeProject(
        id: CodeProject.randomId(),
        name: 'Demo',
        nodeId: node.id,
        address: node.address(),
        selector: 'demo',
        access: ProjectAccess.code,
        writable: true,
      );
      await projects.save(project);
      await sync.syncSnapshotNow();
      await projects.connect(project);
      Future<void> verifyEdits(
        ProjectCaller caller,
        Future<ProjectJson> Function(String, ProjectJson) call,
      ) async {
        final approvals = <ProjectTool>[];
        projects.onReview = (review) async {
          expect(review.caller, caller);
          approvals.add(review.tool);
          return review.diff?.contains('变更') == true;
        };
        final result = await call('read', {
          'files': [
            {'path': 'demo.txt'},
          ],
        });
        final row = (result['files'] as List).single as Map;
        expect(row['content'], original);
        final preview = await call('preview', {
          'files': [
            {
              'path': 'demo.txt',
              'expected_sha256': row['sha256'],
              'edits': [
                {'old_text': '远程开发', 'new_text': '远程变更'},
              ],
            },
          ],
        });
        final change = {'change_id': preview['change_id']};
        expect((await call('apply', change))['count'], 1);
        expect(await source.readAsString(), contains('远程变更'));
        expect((await call('rollback', change))['count'], 1);
        expect(await source.readAsBytes(), utf8.encode(original));
        expect(approvals, [ProjectTool.apply, ProjectTool.rollback]);
      }

      final client = projects.clients[project.id]!;
      await verifyEdits(
        ProjectCaller.desktop,
        (op, args) =>
            client.call('project_$op', args, caller: ProjectCaller.desktop),
      );
      if (app != null) {
        // Force the packaged stdio command to establish its own trusted
        // channel without a live desktop project or a trust prompt.
        await projects.disconnect(project.id);
        final command = McpCommand.project(app, project);
        expect(command.clientJson.contains(init.token), isFalse);
        final probe = await StdioProbe.start(command);
        addTearDown(probe.close);
        await probe.initialize();
        await verifyEdits(ProjectCaller.mcp, (op, args) async {
          final response = await probe.call('tools/call', {
            'name': 'project_$op',
            'arguments': args,
          });
          expect(response['isError'], isNot(true), reason: '$response');
          final item = (response['content'] as List).single as ProjectJson;
          return jsonDecode(item['text'] as String) as ProjectJson;
        });
        await projects.saveNode(node, newToken: init.token);
        expect(
          await probe.process.exitCode.timeout(const Duration(seconds: 3)),
          0,
        );
        expect(reviews, 1);
      }
      await projects.remove(project);
      await projects.removeNode(node);
      expect(projects.clients, isEmpty);
    },
    skip: bin == null || library == null || dir == null
        ? 'Set PAGACODE_BIN, PAGASHELL_TEST_NATIVE_LIBRARY and an empty PAGASHELL_DAEMON_DIR'
        : false,
  );
}
