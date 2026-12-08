import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:pagashell/application/hosts/host_controller.dart';
import 'package:pagashell/application/identities/identity_controller.dart';
import 'package:pagashell/application/session/session_controller.dart';
import 'package:pagashell/domain/entities/host.dart';
import 'package:pagashell/domain/entities/identity.dart';
import 'package:pagashell/domain/ssh/host_key.dart';
import 'package:pagashell/domain/ssh/ssh_agent.dart';
import 'package:pagashell/domain/ssh/ssh_engine.dart';
import 'package:pagashell/domain/vault/secret_store.dart';
import 'package:pagashell/infrastructure/db/in_memory_folder_repository.dart';
import 'package:pagashell/infrastructure/db/in_memory_host_repository.dart';
import 'package:pagashell/infrastructure/db/in_memory_host_tree_repository.dart';
import 'package:pagashell/infrastructure/db/in_memory_identity_repository.dart';
import 'package:pagashell/infrastructure/vault/in_memory_secret_store.dart';
import 'package:pagashell/presentation/components/app_dialog.dart';
import 'package:pagashell/presentation/components/app_select_field.dart';
import 'package:pagashell/presentation/components/app_text_form_field.dart';
import 'package:pagashell/presentation/hosts/host_edit_dialog.dart';
import 'package:pagashell/presentation/identities/identity_edit_dialog.dart';
import 'package:pagashell/presentation/shell/connect_flow.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import 'support/fake_private_key_validator.dart';
import 'support/shadcn_test_app.dart';

/// 在协议边界记录凭据，真实 SSH 签名和连接清理由 Rust 测试验证。
class _CapturingEngine implements SshEngine {
  final List<(Host, SshCredentials)> calls = [];

  @override
  Future<SshEngineSession> connect(
    Host host,
    SshCredentials credentials, {
    HostKeyVerifier? verifyHostKey,
    Future<void>? cancelled,
    SshGateway? gateway,
  }) async {
    calls.add((host, credentials));
    throw const SshEngineException('测试桩不连接服务器');
  }
}

class _AgentKeys implements SshAgentKeyProvider {
  static const fingerprint =
      'SHA256:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA';

  @override
  Future<List<SshAgentKey>> listAgentKeys() async => const [
    SshAgentKey(
      fingerprint: fingerprint,
      algorithm: 'ssh-ed25519',
      comment: '测试 Agent 密钥',
    ),
  ];
}

class _FailingIdentityRepository extends InMemoryIdentityRepository {
  bool failNextWrite = false;

  @override
  Future<void> upsert(Identity identity) async {
    if (failNextWrite) {
      failNextWrite = false;
      throw StateError('sensitive-database-error');
    }
    await super.upsert(identity);
  }
}

class _FailingHostRepository extends InMemoryHostRepository {
  bool failNextWrite = false;

  @override
  Future<void> upsert(Host host) async {
    if (failNextWrite) {
      failNextWrite = false;
      throw StateError('test host write failed');
    }
    await super.upsert(host);
  }
}

void main() {
  late _FailingIdentityRepository identities;
  late _FailingHostRepository hosts;
  late InMemoryFolderRepository folders;
  late InMemorySecretStore secrets;
  late FakePrivateKeyValidator validator;
  late IdentityController controller;
  late _CapturingEngine engine;

  const host = Host(
    id: 'host',
    name: 'server',
    hostname: 'example.test',
    username: 'root',
  );

  setUp(() {
    identities = _FailingIdentityRepository();
    hosts = _FailingHostRepository();
    folders = InMemoryFolderRepository();
    secrets = InMemorySecretStore();
    validator = FakePrivateKeyValidator();
    engine = _CapturingEngine();
    controller = Get.put(
      IdentityController(
        repository: identities,
        secretStore: secrets,
        privateKeyValidator: validator,
      ),
      permanent: true,
    );
    Get.put(
      HostController(
        repository: hosts,
        secretStore: secrets,
        treeRepository: InMemoryHostTreeRepository(
          folders: folders,
          hosts: hosts,
        ),
        privateKeyValidator: validator,
      ),
      permanent: true,
    );
    Get.put(SessionController(engine: engine), permanent: true);
  });

  tearDown(() {
    Get.reset();
    identities.dispose();
    hosts.dispose();
    folders.dispose();
  });

  Future<void> mount(
    WidgetTester tester,
    VoidCallback Function(BuildContext) action,
  ) async {
    // Desktop dialog size: the private-key form intentionally has more fields.
    tester.view.physicalSize = const Size(1000, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      ShadcnTestApp(
        home: shadcn.Scaffold(
          child: Builder(
            builder: (context) => shadcn.OutlineButton(
              onPressed: action(context),
              child: const Text('打开'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开'));
    await tester.pumpAndSettle();
  }

  Future<void> selectPrivateKey(WidgetTester tester) async {
    await tester.tap(find.widgetWithText(AppSelectField<AuthType>, '认证方式'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('私钥').last);
    await tester.pumpAndSettle();
    expect(find.text('粘贴私钥'), findsOneWidget);
  }

  Future<void> selectAgent(WidgetTester tester) async {
    await tester.tap(find.widgetWithText(AppSelectField<AuthType>, '认证方式'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('SSH Agent').last);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('ssh-agent-fingerprint')), findsOneWidget);
  }

  Future<void> enterKey(WidgetTester tester) async {
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      return call.method == 'Clipboard.getData'
          ? {'text': 'test-private-key'}
          : null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );
    final pasteKey = find.byKey(const ValueKey('paste-private-key'));
    await tester.ensureVisible(pasteKey);
    await tester.tap(pasteKey);
    await tester.pumpAndSettle();
    await tester.enterText(
      find.widgetWithText(AppTextFormField, '私钥口令（可选）'),
      'test-phrase',
    );
  }

  testWidgets('创建私钥凭证后仅钥匙串持有密钥和口令', (tester) async {
    await mount(
      tester,
      (context) =>
          () => showIdentityEditDialog(context),
    );
    await selectPrivateKey(tester);
    await tester.enterText(
      find.widgetWithText(AppTextFormField, '名称'),
      'deploy-key',
    );
    await tester.enterText(
      find.widgetWithText(AppTextFormField, '用户名'),
      'deploy',
    );
    await enterKey(tester);
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(find.byType(AppDialog), findsNothing);
    final identity = (await identities.getAll()).single;
    final credentials = await controller.credentialsOf(identity);
    expect(identity.name, 'deploy-key');
    expect(identity.authType, AuthType.privateKey);
    expect(credentials?.username, 'deploy');
    expect(credentials?.privateKey, 'test-private-key');
    expect(credentials?.passphrase, 'test-phrase');
  });

  testWidgets('编辑私钥凭证不预填密文，留空保留原值', (tester) async {
    final identity = await controller.saveWithPrivateKey(
      name: 'key',
      username: 'deploy',
      privateKey: 'stored-key',
      passphrase: 'stored-phrase',
    );
    await mount(
      tester,
      (context) =>
          () => showIdentityEditDialog(context, identity: identity),
    );
    final phraseField = tester.widget<AppTextFormField>(
      find.widgetWithText(AppTextFormField, '私钥口令（可选）'),
    );
    expect(find.text('已保存；留空保持原私钥与口令'), findsOneWidget);
    expect(phraseField.controller.text, isEmpty);
    await tester.enterText(
      find.widgetWithText(AppTextFormField, '名称'),
      'renamed-key',
    );
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect((await identities.getAll()).single.name, 'renamed-key');
    final credentials = await controller.credentialsOf(identity);
    expect(credentials?.privateKey, 'stored-key');
    expect(credentials?.passphrase, 'stored-phrase');
    expect(validator.calls, hasLength(1));
  });

  testWidgets('私钥解析失败时留在表单并且不保存凭证', (tester) async {
    validator.error = '私钥格式无效或口令错误，请检查私钥与口令';
    await mount(
      tester,
      (context) =>
          () => showIdentityEditDialog(context),
    );
    await selectPrivateKey(tester);
    await enterKey(tester);
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(find.byType(AppDialog), findsOneWidget);
    expect(find.text(validator.error!), findsOneWidget);
    expect(await identities.getAll(), isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets('保存期间禁止取消、点击遮罩或 Escape 退出', (tester) async {
    final completion = Completer<void>();
    validator.pause = completion;
    await mount(
      tester,
      (context) =>
          () => showIdentityEditDialog(context),
    );
    await selectPrivateKey(tester);
    await enterKey(tester);
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<shadcn.OutlineButton>(
            find.widgetWithText(shadcn.OutlineButton, '取消'),
          )
          .onPressed,
      isNull,
    );
    await tester.tapAt(const Offset(5, 5));
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.byType(AppDialog), findsOneWidget);
    expect(await identities.getAll(), isEmpty);
    completion.complete();
    await tester.pumpAndSettle();
    expect(find.byType(AppDialog), findsNothing);
    expect(await identities.getAll(), hasLength(1));
  });

  testWidgets('即时私钥连接传递密钥和口令，默认不保存', (tester) async {
    await mount(
      tester,
      (context) =>
          () => connectToHost(context, host),
    );
    await selectPrivateKey(tester);
    await enterKey(tester);
    await tester.tap(find.text('连接'));
    await tester.pumpAndSettle();
    final credentials = engine.calls.single.$2;
    expect(credentials.authType, AuthType.privateKey);
    expect(credentials.privateKey, 'test-private-key');
    expect(credentials.passphrase, 'test-phrase');
    expect(await identities.getAll(), isEmpty);
    expect(await hosts.getAll(), isEmpty);
  });

  testWidgets('即时私钥可保存为凭证并绑定服务，下次无需输入', (tester) async {
    late Future<void> connecting;
    await mount(
      tester,
      (context) => () {
        connecting = connectToHost(context, host);
      },
    );
    await selectPrivateKey(tester);
    await enterKey(tester);
    await tester.tap(find.text('保存为凭证，供其他服务复用'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('连接'));
    await tester.pumpAndSettle();
    await connecting;
    await tester.pumpAndSettle();
    final identity = (await identities.getAll()).single;
    final storedHost = (await hosts.getAll()).single;
    expect(storedHost.identityId, identity.id);
    expect(engine.calls.single.$1.identityId, identity.id);
    final credentials = await controller.credentialsOf(identity);
    expect(credentials?.privateKey, 'test-private-key');
    expect(credentials?.passphrase, 'test-phrase');

    // forceNew bypasses the existing test session and exercises the saved binding.
    await mount(
      tester,
      (context) =>
          () => connectToHost(context, storedHost, forceNew: true),
    );
    expect(find.byType(AppDialog), findsNothing);
    expect(engine.calls, hasLength(2));
    expect(engine.calls.last.$2.privateKey, 'test-private-key');
    expect(engine.calls.last.$2.username, 'root');
  });

  testWidgets('即时凭证保存的数据库故障显示安全提示并停止连接', (tester) async {
    identities.failNextWrite = true;
    await mount(
      tester,
      (context) =>
          () => connectToHost(context, host),
    );
    await selectPrivateKey(tester);
    await enterKey(tester);
    await tester.tap(find.text('保存为凭证，供其他服务复用'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('连接'));
    await tester.pumpAndSettle();
    expect(find.text('无法准备连接，请重试'), findsOneWidget);
    expect(find.byType(AppDialog), findsOneWidget);
    expect(
      tester
          .widget<AppTextFormField>(
            find.widgetWithText(AppTextFormField, '私钥口令（可选）'),
          )
          .controller
          .text,
      'test-phrase',
    );
    expect(find.textContaining('sensitive-database-error'), findsNothing);
    expect(await identities.getAll(), isEmpty);
    expect(await hosts.getAll(), isEmpty);
    expect(engine.calls, isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets('选择已有私钥凭证使用凭证用户名并持久化绑定', (tester) async {
    late Future<void> connecting;
    final identity = await controller.saveWithPrivateKey(
      name: 'deploy-key',
      username: 'deploy',
      privateKey: 'stored-key',
      passphrase: 'stored-phrase',
    );
    await mount(
      tester,
      (context) => () {
        connecting = connectToHost(context, host);
      },
    );
    await tester.tap(find.widgetWithText(AppSelectField<String>, '凭证'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('deploy-key（deploy · 私钥）').last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('连接'));
    await tester.pumpAndSettle();
    await connecting;
    await tester.pumpAndSettle();
    expect(engine.calls.single.$2.username, 'deploy');
    expect(engine.calls.single.$2.privateKey, 'stored-key');
    expect((await hosts.getAll()).single.identityId, identity.id);
  });

  testWidgets('已经绑定私钥或 Agent 凭证的服务保留已有凭证选项', (tester) async {
    final privateKey = await controller.saveWithPrivateKey(
      name: 'deploy-key',
      username: 'deploy',
      privateKey: 'stored-key',
    );
    final agent = await controller.saveWithAgent(
      name: 'agent-key',
      username: 'ops',
    );
    final savedHost = host.copyWith(identityId: privateKey.id);
    await hosts.upsert(savedHost);
    await mount(
      tester,
      (context) =>
          () => showHostEditDialog(context, host: savedHost),
    );
    expect(find.text('deploy-key（deploy）'), findsOneWidget);
    expect(find.text('已有凭证'), findsOneWidget);
    expect(find.byKey(const ValueKey('paste-private-key')), findsNothing);

    await tester.tap(find.text('deploy-key（deploy）'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('agent-key（ops）'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    final updated = (await hosts.getAll()).single;
    expect(updated.identityId, agent.id);
    expect(updated.sshAuth, isNull);
    expect(
      (await controller.credentialsOf(privateKey))?.privateKey,
      'stored-key',
    );

    await mount(
      tester,
      (context) =>
          () => showHostEditDialog(context, host: updated),
    );
    expect(find.text('已有凭证'), findsOneWidget);
    expect(find.text('agent-key（ops）'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('SSH 服务直接设置 Agent 并保存后连接', (tester) async {
    final savedHost = host.copyWith(username: 'ops');
    await hosts.upsert(savedHost);
    await mount(
      tester,
      (context) =>
          () => showHostEditDialog(
            context,
            host: savedHost,
            onConnect: (host) => connectToHost(context, host),
          ),
    );
    await tester.tap(find.text('账号密码'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('SSH Agent'));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('host-username')), findsOneWidget);
    expect(find.text('新建凭证'), findsNothing);
    await tester.enterText(
      find.byKey(const ValueKey('ssh-agent-fingerprint')),
      _AgentKeys.fingerprint,
    );
    await tester.tap(find.byKey(const ValueKey('host-save-connect')));
    await tester.pumpAndSettle();
    final stored = (await hosts.getAll()).single;
    expect(stored.identityId, isNull);
    expect(stored.sshAuth, SshServiceAuth.agent);
    expect(stored.sshAgentFingerprint, _AgentKeys.fingerprint);
    expect(await identities.getAll(), isEmpty);
    final credentials = engine.calls.single.$2;
    expect(credentials.authType, AuthType.agent);
    expect(credentials.username, 'ops');
    expect(credentials.agentFingerprint, _AgentKeys.fingerprint);
    await mount(
      tester,
      (context) =>
          () => showHostEditDialog(context, host: stored),
    );
    expect(find.text('SSH Agent'), findsOneWidget);
    expect(find.text(_AgentKeys.fingerprint), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('SSH 服务私钥独立保存，复制后删除原服务仍能连接', (tester) async {
    final hostController = Get.find<HostController>();
    await hosts.upsert(host);
    await hostController.savePassword(host.id, 'old-password');
    await mount(
      tester,
      (context) =>
          () => showHostEditDialog(context, host: host),
    );
    await tester.tap(find.text('账号密码'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('私钥'));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('generate-private-key')), findsNothing);
    expect(find.text('公钥部署'), findsNothing);
    await enterKey(tester);
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();

    final stored = (await hosts.getAll()).single;
    expect(stored.sshAuth, SshServiceAuth.privateKey);
    expect(stored.identityId, isNull);
    expect(await hostController.passwordOf(stored.id), isNull);
    expect(await identities.getAll(), isEmpty);
    await mount(
      tester,
      (context) =>
          () => showHostEditDialog(context, host: stored),
    );
    expect(find.text('已保存；留空保持原私钥与口令'), findsOneWidget);
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();

    await mount(
      tester,
      (context) =>
          () => showHostEditDialog(context, copyFrom: stored),
    );
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    final copied = (await hosts.getAll()).singleWhere(
      (item) => item.id != stored.id,
    );
    await hostController.remove(stored.id);
    expect(await secrets.read(servicePrivateKeySecretRef(stored.id)), isNull);
    await mount(
      tester,
      (context) =>
          () => connectToHost(context, copied),
    );
    final credentials = engine.calls.single.$2;
    expect(credentials.privateKey, 'test-private-key');
    expect(credentials.passphrase, 'test-phrase');
    expect(await identities.getAll(), isEmpty);
    expect(tester.takeException(), isNull);
  });

  test('服务私钥保存失败时恢复原密码，重试后可切换为 Agent', () async {
    final hostController = Get.find<HostController>();
    await hosts.upsert(host);
    await hostController.savePassword(host.id, 'old-password');
    final privateKeyHost = host.copyWith(sshAuth: SshServiceAuth.privateKey);
    hosts.failNextWrite = true;
    await expectLater(
      hostController.saveWithServiceAuth(
        privateKeyHost,
        previous: host,
        privateKey: 'test-private-key',
      ),
      throwsStateError,
    );
    expect((await hosts.getAll()).single.sshAuth, isNull);
    expect(await hostController.passwordOf(host.id), 'old-password');
    expect(await secrets.read(servicePrivateKeySecretRef(host.id)), isNull);
    await hostController.saveWithServiceAuth(
      privateKeyHost,
      previous: host,
      privateKey: 'test-private-key',
    );
    await hostController.saveWithServiceAuth(
      privateKeyHost.copyWith(sshAuth: SshServiceAuth.agent),
      previous: privateKeyHost,
    );
    final stored = (await hosts.getAll()).single;
    expect(
      (await hostController.credentialsOf(stored))?.authType,
      AuthType.agent,
    );
    expect(await secrets.read(servicePrivateKeySecretRef(host.id)), isNull);
  });

  testWidgets('即时连接可选择 Agent 密钥，绑定的凭证可直接复用', (tester) async {
    Get.put<SshAgentKeyProvider>(_AgentKeys());
    await mount(
      tester,
      (context) =>
          () => connectToHost(context, host),
    );
    await selectAgent(tester);
    await tester.tap(find.byKey(const ValueKey('choose-ssh-agent-key')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('测试 Agent 密钥'));
    await tester.pumpAndSettle();
    expect(find.text(_AgentKeys.fingerprint), findsOneWidget);
    expect(find.text('粘贴私钥'), findsNothing);
    await tester.tap(find.text('保存为凭证，供其他服务复用'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('连接'));
    await tester.pumpAndSettle();

    final identity = (await identities.getAll()).single;
    final savedHost = (await hosts.getAll()).single;
    expect(savedHost.identityId, identity.id);
    expect(identity.secretRef, isNull);
    expect(identity.agentFingerprint, _AgentKeys.fingerprint);
    expect(engine.calls.single.$2.authType, AuthType.agent);
    expect(engine.calls.single.$2.agentFingerprint, _AgentKeys.fingerprint);

    await mount(
      tester,
      (context) =>
          () => connectToHost(context, savedHost, forceNew: true),
    );
    expect(find.byType(AppDialog), findsNothing);
    expect(engine.calls, hasLength(2));
    final credentials = engine.calls.last.$2;
    expect(credentials.authType, AuthType.agent);
    expect(credentials.username, 'root');
    expect(credentials.agentFingerprint, _AgentKeys.fingerprint);
    expect(credentials.privateKey, isNull);
    expect(tester.takeException(), isNull);
  });

  testWidgets('编辑 Agent 凭证时校验指纹，可清空为自动选择密钥', (tester) async {
    final identity = await controller.saveWithAgent(
      name: 'Agent 凭证',
      username: 'test',
      agentFingerprint: _AgentKeys.fingerprint,
    );
    await mount(
      tester,
      (context) =>
          () => showIdentityEditDialog(context, identity: identity),
    );
    final fingerprint = find.byKey(const ValueKey('ssh-agent-fingerprint'));
    expect(
      tester.widget<AppTextFormField>(fingerprint).controller.text,
      _AgentKeys.fingerprint,
    );
    await tester.enterText(fingerprint, 'not-a-fingerprint');
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(find.text('请输入有效的 SHA256 公钥指纹'), findsOneWidget);
    expect(
      (await identities.getAll()).single.agentFingerprint,
      _AgentKeys.fingerprint,
    );
    await tester.enterText(fingerprint, '');
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(find.byType(AppDialog), findsNothing);
    final saved = (await identities.getAll()).single;
    expect(saved.authType, AuthType.agent);
    expect(saved.agentFingerprint, isNull);
    expect(saved.secretRef, isNull);
    expect(tester.takeException(), isNull);
  });

  testWidgets('保留的未实现认证类型不会使编辑对话框崩溃', (tester) async {
    const identity = Identity(
      id: 'legacy',
      name: 'legacy',
      username: 'root',
      authType: AuthType.keyboardInteractive,
    );
    await mount(
      tester,
      (context) =>
          () => showIdentityEditDialog(context, identity: identity),
    );
    expect(find.text('暂不支持此认证方式'), findsOneWidget);
    expect(
      tester
          .widget<shadcn.PrimaryButton>(
            find.widgetWithText(shadcn.PrimaryButton, '保存'),
          )
          .onPressed,
      isNull,
    );
    expect(tester.takeException(), isNull);
  });
}
