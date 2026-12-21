import 'dart:async';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:pagashell/application/gateways/gateway_controller.dart';
import 'package:pagashell/application/hosts/host_controller.dart';
import 'package:pagashell/application/projects/code_projects_controller.dart';
import 'package:pagashell/application/projects/project_client.dart';
import 'package:pagashell/application/projects/project_mcp_delegate.dart';
import 'package:pagashell/application/session/session_controller.dart';
import 'package:pagashell/domain/entities/host.dart';
import 'package:pagashell/domain/projects/code_project.dart';
import 'package:pagashell/infrastructure/db/app_database.dart';
import 'package:pagashell/infrastructure/db/drift_known_host_repository.dart';

import '../support/code_project_fixture.dart';
import '../support/in_memory_binding.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late AppDatabase db;
  late DriftKnownHostRepository trust;
  late ProjectEngine engine;
  late CodeProjectsController workspace;
  late HostController hosts;
  late CodeProject target;
  const host = Host(
    id: 'a',
    name: 'Demo',
    hostname: 'private.invalid',
    username: 'test',
  );

  setUp(() async {
    db = AppDatabase.forTesting(NativeDatabase.memory());
    trust = DriftKnownHostRepository(db);
    engine = ProjectEngine(ProjectStub());
    InMemoryBinding(sshEngine: engine, knownHosts: trust).dependencies();
    workspace = Get.find<CodeProjectsController>();
    hosts = Get.find<HostController>();
    await workspace.ready;
    await hosts.save(host);
    await hosts.savePassword(host.id, 'test');
    target = CodeProject(
      name: 'Demo',
      id: CodeProject.randomId(),
      address: host.address,
      hostId: host.id,
      selector: 'demo',
      access: ProjectAccess.view,
      writable: false,
      run: false,
    );
    await workspace.save(target);
  });

  tearDown(() async {
    await workspace.stopForExit();
    Get.reset();
    await db.close();
  });

  test('unattended tools cannot trust new or changed keys and never expose the engine error', () async {
    final client = await workspace.forAgent(target);
    final delegate = ProjectMcpDelegate(client);
    expect(engine.attempts, isEmpty);
    expect(
      (await delegate.callTool('project_status', {})).text,
      'ssh_host_key_untrusted',
    );
    expect(engine.authenticated, isEmpty);
    expect(await trust.listAll(), isEmpty);
    await workspace.connect(
      target,
      trust: (review) async => !review.hasChanged,
    );
    expect((await trust.listAll()).single.fingerprint, 'SHA256:test');
    expect(Get.find<SessionController>().sessions, isEmpty);
    await workspace.disconnect(target.id);
    expect(engine.authenticated.single.closed, 1);
    expect(engine.channel.closed, isTrue);
    engine.fingerprint = 'SHA256:different';
    await expectLater(
      workspace.connect(target, trust: (_) async => true),
      throwsA(
        isA<ProjectException>().having(
          (e) => e.code,
          'code',
          'ssh_host_key_changed',
        ),
      ),
    );
    expect((await trust.listAll()).single.fingerprint, 'SHA256:test');
    expect(engine.authenticated, hasLength(1));
    engine.simulateFailure = true;
    final agent = await workspace.forAgent(target);
    await expectLater(
      agent.call('project_status', {}, caller: ProjectCaller.agent),
      throwsA(
        isA<ProjectException>().having(
          (e) => e.code,
          'code',
          'ssh_connect_failed',
        ),
      ),
    );
  });

  test(
    'all gateway hops must be verified and a missing credential stops the dial',
    () async {
      final gateways = Get.find<GatewayController>();
      const first = Host(id: 'jump1', name: 'First', hostname: 'first.invalid');
      const second = Host(
        id: 'jump2',
        name: 'Second',
        hostname: 'second.invalid',
        gatewayId: 'jump1',
      );
      await gateways.save(first);
      await gateways.save(second);
      await gateways.savePassword(first.id, 'one');
      await gateways.savePassword(second.id, 'two');
      await hosts.save(host.copyWith(gatewayId: second.id));
      await hosts.clearPassword(host.id);
      await expectLater(
        workspace.connect(target),
        throwsA(
          isA<ProjectException>().having(
            (e) => e.code,
            'code',
            'ssh_credentials_unavailable',
          ),
        ),
      );
      expect(engine.attempts, isEmpty);
      await hosts.savePassword(host.id, 'test');
      final verified = <String>[];
      await workspace.connect(
        target,
        trust: (review) async {
          verified.add(review.presented.hostname);
          return true;
        },
      );
      expect(verified, [first.hostname, second.hostname, host.hostname]);
      expect(engine.gatewayUsed!.chain.map((g) => g.credentials.password), [
        'one',
        'two',
      ]);
      expect(await trust.listAll(), hasLength(3));
      expect(engine.authenticated, hasLength(1));
    },
  );

  test('revocation during fingerprint review cancels login and prevents later trust', () async {
    final decision = Completer<bool>();
    final started = Completer<void>();
    final opening = workspace.connect(
      target,
      trust: (_) {
        started.complete();
        return decision.future;
      },
    );
    final failed = expectLater(opening, throwsA(isA<ProjectException>()));
    await started.future.timeout(const Duration(seconds: 3));
    await workspace.disconnect(target.id);
    decision.complete(true);
    await failed;
    expect(engine.authenticated, isEmpty);
    expect(await trust.listAll(), isEmpty);
  });

  test('failed manual connect cleans up orphan client unless already held by Agent or MCP', () async {
    engine.simulateFailure = true;
    await expectLater(
      workspace.connect(target),
      throwsA(
        isA<ProjectException>().having(
          (e) => e.code,
          'code',
          'ssh_connect_failed',
        ),
      ),
    );
    expect(workspace.clients, isEmpty);

    final agent = await workspace.forAgent(target);
    await expectLater(
      workspace.connect(target),
      throwsA(
        isA<ProjectException>().having(
          (e) => e.code,
          'code',
          'ssh_connect_failed',
        ),
      ),
    );
    expect(workspace.clients[target.id], same(agent));
    expect(agent.active, isTrue);
  });
}
