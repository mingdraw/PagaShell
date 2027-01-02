import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:pagashell/app.dart';
import 'package:pagashell/application/ai/agent_controller.dart';
import 'package:pagashell/application/ai/ai_settings_controller.dart';
import 'package:pagashell/application/hosts/host_controller.dart';
import 'package:pagashell/application/projects/code_projects_controller.dart';
import 'package:pagashell/application/projects/project_client.dart';
import 'package:pagashell/application/projects/project_tools.dart';
import 'package:pagashell/application/session/session.dart';
import 'package:pagashell/application/session/session_controller.dart';
import 'package:pagashell/application/settings/settings_controller.dart';
import 'package:pagashell/domain/entities/settings_tab.dart';
import 'package:pagashell/domain/mcp/mcp_models.dart';
import 'package:pagashell/domain/projects/code_node.dart';
import 'package:pagashell/domain/projects/code_project.dart';
import 'package:pagashell/domain/repositories/known_host_repository.dart';
import 'package:pagashell/domain/ssh/host_key.dart';
import 'package:pagashell/presentation/ai/agent_panel.dart';
import 'package:pagashell/presentation/components/app_dialog.dart';
import 'package:pagashell/presentation/components/app_text_form_field.dart';
import 'package:pagashell/presentation/localization/app_translations.dart';
import 'package:pagashell/presentation/projects/project_center.dart';
import 'package:pagashell/presentation/projects/project_review.dart';
import 'package:pagashell/presentation/shell/widgets/workspace_header_actions.dart';

import 'support/code_project_fixture.dart';
import 'support/fake_ai_connect.dart';
import 'support/in_memory_agent_conversation_repository.dart';
import 'support/in_memory_ai_settings_repository.dart';
import 'support/in_memory_binding.dart';
import 'support/shadcn_test_app.dart';
import 'support/widget_capture.dart';

class _KnownHost extends Fake implements KnownHostRepository {
  @override
  Future<SshHostKey?> find(
    String hostname,
    int port, {
    ServerIdentityProtocol protocol = ServerIdentityProtocol.ssh,
  }) async => SshHostKey(
    hostname: hostname,
    port: port,
    keyType: 'ssh-ed25519',
    fingerprint: 'SHA256:test',
  );
}

void main() {
  setUpAll(() async {
    for (final (family, asset) in [
      geistSans,
      geistMono,
      lucideIcons,
      cascadiaMono,
    ]) {
      await (FontLoader(family)..addFont(rootBundle.load(asset))).load();
    }
    final font = File('/System/Library/Fonts/STHeiti Light.ttc');
    if (font.existsSync()) {
      final bytes = ByteData.sublistView(await font.readAsBytes());
      for (final family in ['PingFang SC', 'Microsoft YaHei UI']) {
        await (FontLoader(family)..addFont(Future.value(bytes))).load();
      }
    }
  });

  final captureKey = GlobalKey();
  Future<void> capture(WidgetTester tester, String name) =>
      captureWidget(tester, captureKey, 'project-$name');

  tearDown(() {
    Get.reset();
    Get.locale = null;
    Get.fallbackLocale = null;
    Get.clearTranslations();
  });

  Future<ProjectFixture> pump(
    WidgetTester tester, {
    Size size = const Size(740, 560),
    Locale? locale,
    ProjectFixture? fixture,
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    final fx = fixture ?? ProjectFixture();
    await fx.workspace.ready;
    addTearDown(fx.dispose);
    await tester.pumpWidget(
      RepaintBoundary(
        key: captureKey,
        child: ShadcnTestApp(locale: locale, home: ProjectCenter(fx.workspace)),
      ),
    );
    await tester.pumpAndSettle();
    return fx;
  }

  Finder key(String name) => find.byKey(ValueKey(name));
  Future<void> tap(WidgetTester tester, String id) async {
    await tester.ensureVisible(key(id));
    await tester.pumpAndSettle();
    await tester.tap(key(id));
    await tester.pumpAndSettle();
  }

  testWidgets('远端代码开发标签弹框添加项目，按需独立连接，关闭视图保留连接，关闭实验撤权', (tester) async {
    tester.view.physicalSize = const Size(1220, 720);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final fx = ProjectFixture();
    addTearDown(fx.dispose);
    final engine = ProjectEngine(fx.stub);
    await tester.pumpWidget(
      RepaintBoundary(
        key: captureKey,
        child: PagaShellApp(
          binding: InMemoryBinding(sshEngine: engine, knownHosts: _KnownHost()),
          platform: TargetPlatform.macOS,
        ),
      ),
    );
    await tester.pumpAndSettle();
    final sessions = Get.find<SessionController>();
    final settings = Get.find<SettingsController>();
    final projects = Get.find<CodeProjectsController>();
    expect(projects.enabled, same(settings.experimentalRemoteCode));
    sessions.openSettings(tab: SettingsTab.experimental);
    await tester.pumpAndSettle();
    expect(key('experimental-code-projects'), findsNothing);
    expect(key('experimental-remote-code'), findsOneWidget);
    await capture(tester, 'settings');
    await tap(tester, 'settings-open-code-projects');
    final id = SessionController.remoteCodeSessionId;
    expect(sessions.activeSessionId.value, id);
    expect(sessions.activeSession!.kind, SessionKind.remoteCode);
    expect(sessions.canReconnect(id), false);
    expect(sessions.canSplitTerminal(id), false);
    expect(find.byType(AppDialog), findsNothing);
    expect(find.textContaining('pagacode.exe register'), findsOneWidget);
    expect(find.textContaining('pagacode.exe daemon init'), findsOneWidget);
    expect(find.textContaining('pagacode.exe daemon start'), findsOneWidget);
    expect(find.textContaining('pagacode.exe ssh enable'), findsNothing);
    await capture(tester, 'workspace');
    await tap(tester, 'project-mode-ssh');
    expect(find.textContaining('pagacode.exe ssh enable'), findsOneWidget);
    await tap(tester, 'project-mode-page');
    expect(
      find.textContaining('pagacode.exe daemon init --relay'),
      findsOneWidget,
    );
    await tap(tester, 'project-mode-direct');
    await tap(tester, 'project-platform-mac');
    expect(find.textContaining('/Users/dev/src/demo'), findsOneWidget);
    await tap(tester, 'project-platform-linux');
    expect(find.textContaining('/srv/code/demo'), findsOneWidget);
    final hosts = Get.find<HostController>();
    await hosts.save(fx.session.host);
    await hosts.savePassword(fx.session.host.id, 'test-only');
    await tester.pumpAndSettle();
    await tap(tester, 'project-add');
    expect(key('project-port'), findsNothing);
    expect(key('project-editor-dialog'), findsOneWidget);
    tester.widget<AppTextFormField>(key('project-name')).controller.text =
        'Windows demo';
    tester.widget<AppTextFormField>(key('project-selector')).controller.text =
        r'C:\Work space\项目';
    await tap(tester, 'project-save');
    expect(find.byType(AppDialog), findsNothing);
    expect(engine.attempts, isEmpty);
    sessions.openSettings();
    await tester.pumpAndSettle();
    await tap(tester, 'open-code-projects');
    expect(sessions.activeSessionId.value, id);
    expect(
      sessions.sessions.where((s) => s.kind == SessionKind.remoteCode),
      hasLength(1),
    );
    expect(find.text('Windows demo'), findsOneWidget);
    final project = projects.projects.single;
    expect(project.selector, r'C:\Work space\项目');
    await tap(tester, 'project-connect-${project.id}');
    final live = projects.clients[project.id]!;
    expect(engine.authenticated, hasLength(1));
    expect(
      sessions.sessions.any((s) => s.host.id == fx.session.host.id),
      isFalse,
    );
    expect(live.capabilities.os, 'windows');
    expect(find.textContaining('Windows x64'), findsOneWidget);
    expect(find.textContaining('内存索引'), findsNothing);
    expect(
      (fx.stub.frames.first['args'] as ProjectJson)['project'],
      project.selector,
    );
    await sessions.close(id);
    await tester.pumpAndSettle();
    expect(live.connected, isTrue);
    expect(find.byType(ProjectCenter), findsNothing);
    await tap(tester, 'open-code-projects');
    await capture(tester, 'workspace-project');
    await tap(tester, 'project-agent-${project.id}');
    await tester.tap(
      find.descendant(
        of: find.byType(AppDialog),
        matching: find.text('在 Agent 中引用'),
      ),
    );
    await tester.pumpAndSettle();
    final agent = Get.find<AgentController>();
    expect(agent.project, same(live));
    expect(key('agent-exit-project'), findsOneWidget);
    await tap(tester, 'agent-exit-project');
    expect(agent.project, isNull);
    sessions.openSettings();
    await tester.pumpAndSettle();
    Future<void> openContextMenu() async {
      await tester.tap(key('agent-add-context'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump(const Duration(milliseconds: 300));
    }

    final input = tester
        .widget<AppTextFormField>(key('agent-input'))
        .controller;
    await tester.enterText(key('agent-input'), '保留这份草稿');
    await tester.pump();
    await openContextMenu();
    final directory = key('agent-mention-project-${project.id}');
    expect(
      find.descendant(of: directory, matching: find.text(project.name)),
      findsOneWidget,
    );
    expect(
      find.descendant(of: directory, matching: find.text(project.selector)),
      findsOneWidget,
    );
    await tester.tap(directory);
    await tester.pumpAndSettle();
    expect(key('agent-mention-popover'), findsNothing);
    expect(input.text, '保留这份草稿');
    expect(agent.project, isNull);
    expect(
      find.descendant(
        of: find.byType(AppDialog),
        matching: find.textContaining(
          '${project.address}\n${project.selector}',
        ),
      ),
      findsOneWidget,
    );
    await tester.tap(
      find.descendant(
        of: find.byType(AppDialog),
        matching: find.text('在 Agent 中引用'),
      ),
    );
    await tester.pumpAndSettle();
    expect(input.text, isEmpty);
    expect(agent.project, same(live));
    expect(key('agent-add-context'), findsNothing);
    expect(find.text('临时项目对话 · Windows demo'), findsOneWidget);
    await tester.enterText(key('agent-input'), '检查 @');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(key('agent-mention-popover'), findsNothing);
    await tap(tester, 'agent-exit-project');
    await openContextMenu();
    await tester.tap(key('agent-manage-projects'));
    await tester.pumpAndSettle();
    expect(key('agent-mention-popover'), findsNothing);
    expect(sessions.activeSessionId.value, id);
    expect(
      sessions.sessions.where((s) => s.kind == SessionKind.remoteCode),
      hasLength(1),
    );
    expect(find.byType(AppDialog), findsNothing);
    await settings.setExperimentalRemoteCode(false);
    await tester.pumpAndSettle();
    expect(sessions.sessionById(id), isNull);
    expect(key('open-code-projects'), findsNothing);
    expect(live.connected, false);
    expect(engine.authenticated.single.closed, 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets('节点落库后同步失败，在原弹窗重试不会创建重复节点或凭据', (tester) async {
    final attempts = <String>[];
    final fx = await pump(
      tester,
      fixture: ProjectFixture(
        syncCodeNodeSecrets: (id) async {
          attempts.add(id);
          if (attempts.length == 1) {
            throw const ProjectException('disconnected');
          }
        },
      ),
    );
    await tap(tester, 'node-add');
    void field(String id, String value) =>
        tester.widget<AppTextFormField>(key(id)).controller.text = value;
    field('node-name', 'Office');
    field('node-hostname', '192.168.1.50');
    field('node-token', 'pc_first');
    await tap(tester, 'node-save');
    expect(key('node-editor-dialog'), findsOneWidget);
    final first = fx.nodeRepo.list.single;
    field('node-token', 'pc_retry');
    await tap(tester, 'node-save');
    expect(key('node-editor-dialog'), findsNothing);
    expect(attempts, [first.id, first.id]);
    expect(fx.nodeRepo.list.single.id, first.id);
    expect(await fx.secrets.read(first.secretRef), 'pc_retry');
  });

  for (final locale in AppTranslations.supportedLocales) {
    testWidgets('节点弹窗在 800×600 可滚动，粘贴初始化输出并返回项目 $locale', (tester) async {
      await tester.runAsync(AppTranslations.load);
      final fx = await pump(tester, size: const Size(800, 600), locale: locale);
      fx.services.clear();
      await tester.pumpAndSettle();
      final token = 'pc_${'a' * 64}';
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method != 'Clipboard.getData') return null;
        return {
          'text':
              'PagaCode Daemon initialized\r\n  Listen      : 0.0.0.0:9432\r\n  Fingerprint : SHA256:never-auto-trust\r\n  Access Token: $token (shown once)',
        };
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
      );
      void field(String name, String text) {
        tester.widget<AppTextFormField>(key(name)).controller.text = text;
      }

      await capture(tester, 'guide-$locale');
      await tap(tester, 'project-add');
      expect(key('project-node'), findsOneWidget);
      field('project-name', 'Mobile');
      await tap(tester, 'project-new-node');
      expect(key('node-save').hitTestable(), findsOneWidget);
      await tap(tester, 'node-paste-init');
      expect(
        tester.widget<AppTextFormField>(key('node-hostname')).controller.text,
        isEmpty,
      );
      expect(
        tester.widget<AppTextFormField>(key('node-port')).controller.text,
        '9432',
      );
      field('node-name', 'Studio');
      field('node-hostname', '192.168.1.50');
      await tester.ensureVisible(key('node-token'));
      await tester.pumpAndSettle();
      expect(key('node-token').hitTestable(), findsOneWidget);
      expect(key('node-save').hitTestable(), findsOneWidget);
      expect(
        tester
            .widget<EditableText>(
              find.descendant(
                of: key('node-token'),
                matching: find.byType(EditableText),
              ),
            )
            .obscureText,
        isTrue,
      );
      await capture(tester, 'node-$locale');
      await tap(tester, 'node-save');
      expect(key('node-editor-dialog'), findsNothing);
      final node = fx.workspace.nodes.single;
      expect(await fx.secrets.read(node.secretRef), token);
      expect(node.toJson().toString(), isNot(contains(token)));
      expect(node.toJson().toString(), isNot(contains('never-auto-trust')));
      expect(key('project-save').hitTestable(), findsOneWidget);
      await tester.ensureVisible(key('project-selector'));
      field('project-selector', 'demo');
      await tester.pumpAndSettle();
      await capture(tester, 'node-project-$locale');
      await tap(tester, 'project-save');
      final project = fx.workspace.projects.single;
      expect(project.nodeId, node.id);
      expect(project.name, 'Mobile');
      expect(project.hostId, isEmpty);
      expect(project.backend, CodeProjectBackend.node);
      await tap(tester, 'view-nodes');
      await capture(tester, 'nodes-$locale');
      await tap(tester, 'node-edit-${node.id}');
      expect(
        tester.widget<AppTextFormField>(key('node-token')).controller.text,
        isEmpty,
      );
      field('node-hostname', '192.168.1.52');
      await tap(tester, 'node-save');
      expect(
        fx.workspace.projects.single.address,
        contains('192.168.1.52:9432'),
      );
      expect(await fx.secrets.read(node.secretRef), token);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('单机反连粘贴后直接新建 Page 网关，保存并切换成内网跳板', (tester) async {
    tester.view.physicalSize = const Size(800, 600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    final binding = InMemoryBinding();
    binding.dependencies();
    final workspace = Get.find<CodeProjectsController>();
    await workspace.ready;
    await tester.pumpWidget(
      RepaintBoundary(
        key: captureKey,
        child: ShadcnTestApp(home: ProjectCenter(workspace)),
      ),
    );
    await tester.pumpAndSettle();
    final token = 'pc_${'b' * 64}';
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method != 'Clipboard.getData') return null;
      return {
        'text':
            'PagaCode Daemon initialized\n  Relay       : relay.test:7443 (client_id: office)\n  Access Token: $token (shown once)',
      };
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );
    await tap(tester, 'node-add');
    await tap(tester, 'node-paste-init');
    expect(key('node-hostname'), findsNothing);
    expect(key('node-topology'), findsOneWidget);
    await capture(tester, 'reverse');
    await tap(tester, 'node-new-gateway');
    expect(
      tester.widget<AppTextFormField>(key('host-address')).controller.text,
      'relay.test',
    );
    expect(
      tester.widget<AppTextFormField>(key('page-client-id')).controller.text,
      'office',
    );
    expect(
      tester.widget<AppTextFormField>(key('host-password')).controller.text,
      isEmpty,
    );
    await tester.enterText(key('page-fingerprint'), 'ab' * 32);
    await tester.enterText(key('host-password'), 'page-access');
    await tester.pumpAndSettle();
    await tester.tap(find.text('保存').hitTestable().last);
    await tester.pumpAndSettle();
    await tap(tester, 'node-save');
    final node = workspace.nodes.single;
    expect(node.reverse, isTrue);
    final gw = workspace.gateways!.hosts.single;
    expect(node.gatewayId, gw.id);
    expect(await workspace.gateways!.passwordOf(gw.id), 'page-access');
    expect(await binding.secretStore.read(node.secretRef), token);
    await tap(tester, 'node-edit-${node.id}');
    await tap(tester, 'node-topology');
    await tester.tap(find.text('经内网跳板转发').hitTestable().last);
    await tester.pumpAndSettle();
    await tester.ensureVisible(key('node-hostname'));
    await tester.enterText(key('node-hostname'), '10.0.0.50');
    await tester.ensureVisible(key('node-token'));
    await tester.pumpAndSettle();
    await capture(tester, 'forward');
    await tap(tester, 'node-save');
    expect(workspace.nodes.single.mode, CodeNodeMode.pageForward);
    expect(workspace.nodes.single.hostname, '10.0.0.50');
    expect(tester.takeException(), isNull);
  });

  testWidgets('添加项目时删除保存的 SSH 服务后保留草稿，且不自动换用其他账号', (tester) async {
    final fx = await pump(tester);
    await tap(tester, 'project-add');
    for (final id in ['project-name', 'project-selector']) {
      tester.widget<AppTextFormField>(key(id)).controller.text = 'demo';
    }
    fx.services.clear();
    await tester.pumpAndSettle();
    await tap(tester, 'project-save');
    expect(fx.workspace.projects, isEmpty);
    fx.services.add(fx.session.host.copyWith(username: 'another'));
    await tester.pumpAndSettle();
    await tap(tester, 'project-save');
    expect(fx.workspace.projects, isEmpty);
    expect(find.text('请选择已保存的 SSH 服务'), findsOneWidget);
    expect(
      tester.widget<AppTextFormField>(key('project-name')).controller.text,
      'demo',
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'project center creates a status-only project and shows its MCP settings',
    (tester) async {
      final fx = await pump(tester, size: const Size(620, 500));
      await tap(tester, 'project-add');
      await capture(tester, 'editor');
      expect(key('project-write'), findsNothing);
      await tap(tester, 'project-save');
      expect(fx.workspace.projects, isEmpty);
      for (final id in ['project-name', 'project-selector']) {
        await tester.ensureVisible(key(id));
        final field = tester.widget<AppTextFormField>(key(id));
        field.controller.text = id == 'project-name'
            ? 'demo'
            : '/srv/demo-project';
        await tester.pumpAndSettle();
      }
      await tap(tester, 'project-save');
      final project = fx.workspace.projects.single;
      expect(project.access, ProjectAccess.status);
      expect(project.writable, false);
      expect(project.run, false);
      expect(fx.workspace.clients, isEmpty);
      await tap(tester, 'project-mcp-${project.id}');
      expect(fx.opens, 0);
      expect(find.byType(AppDialog), findsNothing);
      expect(key('project-mcp-toggle'), findsNothing);
      expect(key('mcp-client-json'), findsOneWidget);
      expect(key('mcp-client-prompt'), findsOneWidget);
      for (final client in ['codex', 'antigravity', 'claude']) {
        expect(key('mcp-client-$client'), findsNothing);
      }
      expect(key('mcp-copy-config'), findsOneWidget);
      final command = McpCommand.project(Platform.resolvedExecutable, project);
      expect(
        tester.widget<Text>(key('mcp-json-preview')).data,
        command.clientJson,
      );
      expect(find.text('复制配置'), findsOneWidget);
      expect(find.textContaining('bearer_token_env_var'), findsNothing);
      expect(find.textContaining('令牌'), findsNothing);
      await capture(tester, 'mcp');
      final clipboard = <String>[];
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') {
          clipboard.add(
            (call.arguments as Map<dynamic, dynamic>)['text'] as String,
          );
        }
        return null;
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
      );
      for (final format in ['prompt', 'json']) {
        await tap(tester, 'mcp-client-$format');
        expect(clipboard, isEmpty);
        final content = tester.widget<Text>(key('mcp-$format-preview')).data!;
        if (format == 'prompt') {
          expect(find.text('复制提示词'), findsOneWidget);
          expect(content, contains('只添加或更新 ${project.clientName}'));
          expect(content, contains('不要更改项目权限或审批设置'));
          expect(
            content,
            contains('${project.clientName} 的工具列表是否包含 project_status'),
          );
          expect(content, isNot(contains('list_hosts')));
          expect(content, endsWith('\n\n${command.clientJson}'));
        } else {
          expect(content, command.clientJson);
        }
        expect(content, isNot(contains(project.address)));
        expect(content, isNot(contains(project.selector)));
        await capture(tester, 'mcp-$format');
        await tap(tester, 'mcp-copy-config');
        expect(clipboard.single, content);
        clipboard.clear();
        await tester.pump(const Duration(seconds: 6));
        await tester.pumpAndSettle();
      }
      expect(fx.opens, 0);
      expect(fx.workspace.clients, isEmpty);
      expect(fx.repo.list.single.toJson(), project.toJson());
      await tap(tester, 'project-back');
      await tap(tester, 'project-edit-${project.id}');
      expect(key('project-editor-dialog'), findsOneWidget);
      expect(key('project-port'), findsNothing);
      expect(key('project-ssh'), findsOneWidget);
      tester.widget<AppTextFormField>(key('project-name')).controller.text =
          'renamed';
      await tap(tester, 'project-save');
      expect(fx.workspace.projects.single.name, 'renamed');
      expect(fx.workspace.projects.single.id, project.id);
      expect(fx.workspace.clients, isEmpty);
      expect(find.text('renamed'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  for (final (locale, access, hint) in [
    (AppTranslations.englishLocale, ProjectAccess.code, 'full project ID'),
    (AppTranslations.traditionalChineseLocale, ProjectAccess.view, '完整專案 ID'),
  ]) {
    testWidgets('项目 MCP 提示词仅包含当前项目的启动配置，保留已有权限 $locale', (tester) async {
      final fx = await pump(tester, locale: locale);
      final project = fx.project(access: access, selector: '/private/checkout');
      final other = fx.project(selector: '/private/other');
      await fx.workspace.save(project);
      await fx.workspace.save(other);
      await tester.pumpAndSettle();
      final before = [for (final p in fx.repo.list) p.toJson()];
      await tap(tester, 'project-mcp-${project.id}');
      await tap(tester, 'mcp-client-prompt');
      final prompt = tester.widget<Text>(key('mcp-prompt-preview')).data!;
      expect(prompt, contains(hint));
      expect(prompt, contains(project.clientName));
      expect(prompt, contains('project_status'));
      expect(
        prompt,
        endsWith(
          McpCommand.project(Platform.resolvedExecutable, project).clientJson,
        ),
      );
      for (final value in [
        other.id,
        other.clientName,
        project.address,
        project.selector,
        'list_hosts',
      ]) {
        expect(prompt, isNot(contains(value)));
      }
      expect([for (final p in fx.repo.list) p.toJson()], before);
      expect(fx.opens, 0);
      expect(fx.workspace.clients, isEmpty);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets(
    'project inspector searches on a live channel and stops displaying results on disconnect',
    (tester) async {
      final fx = await pump(tester);
      final p = await fx.bind();
      await tester.pumpAndSettle();
      await capture(tester, 'center');
      await tap(tester, 'project-inspect-${p.id}');
      await tap(tester, 'project-search');
      expect(find.text('demo.rs'), findsOneWidget);
      await capture(tester, 'search');
      fx.stub.responses['graph'] = {
        'revision': 'b' * 32,
        'result_sha256': 'c' * 64,
        'resolution': 'syntax',
        'roots': [0],
        'nodes': [
          {
            'path': 'demo.rs',
            'lang': 'rust',
            'name': 'demo.rs',
            'kind': 'file',
            'line': 1,
            'end_line': 5,
          },
          {
            'path': 'demo.rs',
            'lang': 'rust',
            'name': 'hello',
            'kind': 'function',
            'line': 2,
            'end_line': 4,
          },
        ],
        'edges': [
          {'from': 0, 'to': 1, 'line': 2, 'kind': 'contains'},
        ],
        'incomplete': false,
        'truncated': false,
      };
      await tester.tap(find.text('关联'));
      await tester.pumpAndSettle();
      expect(fx.stub.frames.last['args'], {'path': 'demo.rs'});
      expect(find.textContaining('包含  hello'), findsOneWidget);
      await capture(tester, 'graph');
      await tap(tester, 'project-back');
      await tester.tap(find.text('片段'));
      await tester.pumpAndSettle();
      expect(find.byType(AppDialog), findsNothing);
      expect(find.text(fx.stub.text), findsOneWidget);
      final old = fx.stub.text;
      final previousHash = fx.stub.sha;
      fx.stub.text = 'fn updated() {}';
      fx.stub.sha = 'b' * 64;
      await tap(tester, 'project-refresh-detail');
      final request = fx.stub.frames.last['args'] as ProjectJson;
      final file = (request['files'] as List<dynamic>).single as ProjectJson;
      expect(file['if_sha256'], previousHash);
      expect(find.text(old), findsNothing);
      expect(find.text(fx.stub.text), findsOneWidget);
      await tap(tester, 'project-back');
      expect(find.text('demo.rs'), findsOneWidget);
      await tester.tap(find.text('文件'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('正文').last);
      await tester.pumpAndSettle();
      await tap(tester, 'project-search');
      final error = find.byKey(const ValueKey('project-inspector-error'));
      expect(error, findsOneWidget);
      expect(tester.widget<Text>(error).data, '输入搜索文本');
      expect(
        fx.stub.frames.where(
          (f) =>
              f['op'] == 'search' &&
              (f['args'] as ProjectJson)['kind'] == 'text',
        ),
        isEmpty,
      );
      await fx.workspace.disconnect(p.id);
      await tester.pumpAndSettle();
      expect(find.text('demo.rs'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'review displays the actual patch and can be denied on a short window',
    (tester) async {
      final fx = await pump(tester, size: const Size(650, 420));
      final review = showProjectReview(
        ProjectReview(
          fx.project(),
          ProjectTool.apply,
          ProjectCaller.mcp,
          'demo.rs',
          diff: '--- demo.rs\n+++ demo.rs\n@@ -1 +1 @@\n-old\n+new\n',
        ),
      );
      await tester.pumpAndSettle();
      expect(key('project-approve'), findsOneWidget);
      await capture(tester, 'review');
      await tap(tester, 'project-deny');
      expect(await review, false);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('revocation removes the visible diff and cannot be approved', (
    tester,
  ) async {
    final fx = await pump(tester);
    final p = await fx.bind();
    final delegate = ProjectToolSession(fx.workspace.clients[p.id]!);
    fx.workspace.onReview = showProjectReview;
    final result = delegate.callTool('project_apply', {'change_id': 'pending'});
    await tester.pumpAndSettle();
    expect(key('project-approve'), findsOneWidget);
    delegate.revoke();
    await tester.pumpAndSettle();
    expect(key('project-approve'), findsNothing);
    expect(find.text('demo.rs'), findsNothing);
    await tap(tester, 'project-expired-close');
    expect((await result).isError, true);
    expect(fx.stub.ops, isNot(contains('apply')));
  });

  testWidgets(
    'temporary Agent chat shows project-only suggestions and hides history and terminal context',
    (tester) async {
      final fx = ProjectFixture();
      addTearDown(fx.dispose);
      final p = await fx.bind();
      final settings = Get.put(
        AiSettingsController(
          repository: InMemoryAiSettingsRepository(),
          secretStore: fx.secrets,
        ),
      );
      await settings.ready;
      final connect = FakeAiConnect((_) => openAiReply('example'));
      addTearDown(connect.dispose);
      final agent = Get.put(
        AgentController(
          settings: settings,
          connect: connect,
          secretStore: fx.secrets,
          sessions: fx.sessions,
          conversations: InMemoryAgentConversationRepository(),
          projects: fx.workspace,
        ),
      );
      expect(agent.selectProject(fx.workspace.clients[p.id]), true);
      await tester.pumpWidget(
        RepaintBoundary(
          key: captureKey,
          child: const ShadcnTestApp(
            home: Center(child: SizedBox(width: 380, child: AgentPanel())),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(key('agent-history'), findsNothing);
      expect(key('agent-add-context'), findsNothing);
      expect(find.text('查看当前项目的可用能力'), findsOneWidget);
      expect(find.text('请补充远端项目路径'), findsNothing);
      expect(find.text('全面巡检服务器状态与资源瓶颈'), findsNothing);
      await capture(tester, 'agent');
      await tap(tester, 'agent-exit-project');
      expect(key('agent-history'), findsOneWidget);
      expect(key('agent-add-context'), findsOneWidget);
      expect(agent.project, isNull);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('project header follows the experimental flag', (tester) async {
    final fx = ProjectFixture();
    Get.put<CodeProjectsController>(fx.workspace);
    addTearDown(fx.sessions.onClose);
    await tester.pumpWidget(
      ShadcnTestApp(home: Obx(() => WorkspaceHeaderTrailingActions())),
    );
    await tester.pumpAndSettle();
    expect(key('open-code-projects'), findsOneWidget);
    fx.workspace.enabled.value = false;
    await tester.pumpAndSettle();
    expect(key('open-code-projects'), findsNothing);
  });
}
