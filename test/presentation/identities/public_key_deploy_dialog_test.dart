import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:pagashell/app.dart';
import 'package:pagashell/application/folders/folder_controller.dart';
import 'package:pagashell/application/gateways/gateway_controller.dart';
import 'package:pagashell/application/hosts/host_controller.dart';
import 'package:pagashell/application/identities/identity_controller.dart';
import 'package:pagashell/application/identities/identity_folder_controller.dart';
import 'package:pagashell/application/identities/public_key_deploy_controller.dart';
import 'package:pagashell/application/session/session.dart';
import 'package:pagashell/application/session/session_controller.dart';
import 'package:pagashell/domain/entities/host.dart';
import 'package:pagashell/domain/repositories/known_host_repository.dart';
import 'package:pagashell/domain/ssh/host_key.dart';
import 'package:pagashell/domain/ssh/ssh_engine.dart';
import 'package:pagashell/domain/ssh/ssh_public_key.dart';
import 'package:pagashell/presentation/components/app_icon.dart';
import 'package:pagashell/presentation/components/app_menu.dart';
import 'package:pagashell/presentation/identities/identity_manager_dialog.dart';
import 'package:pagashell/presentation/identities/public_key_deploy_dialog.dart';
import 'package:pagashell/presentation/localization/app_translations.dart';
import 'package:pagashell/presentation/settings/settings_page.dart';
import 'package:pagashell/presentation/shell/command_palette.dart';
import 'package:pagashell/presentation/shell/widgets/sidebar.dart';
import 'package:pagashell/presentation/theme/app_theme.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../support/in_memory_binding.dart';

class _InMemoryKnownHosts implements KnownHostRepository {
  final Map<String, SshHostKey> _records = {};

  String _key(String hostname, int port, ServerIdentityProtocol protocol) =>
      '${protocol.name}:$hostname:$port';

  @override
  Future<List<SshHostKey>> listAll() async => _records.values.toList();

  @override
  Future<SshHostKey?> find(
    String hostname,
    int port, {
    ServerIdentityProtocol protocol = ServerIdentityProtocol.ssh,
  }) async => _records[_key(hostname, port, protocol)];

  @override
  Future<bool> trustIfAbsent(SshHostKey hostKey) async {
    final k = _key(hostKey.hostname, hostKey.port, hostKey.protocol);
    final existing = _records[k];
    if (existing != null) return existing.matches(hostKey);
    _records[k] = hostKey;
    return true;
  }

  @override
  Future<bool> removeIfMatches(SshHostKey hostKey) async {
    final k = _key(hostKey.hostname, hostKey.port, hostKey.protocol);
    final existing = _records[k];
    if (existing == null || !existing.matches(hostKey)) return false;
    _records.remove(k);
    return true;
  }
}

class _FakeDeploySession implements SshEngineSession, PublicKeyDeploySession {
  _FakeDeploySession({
    required this.host,
    required this.onDeploy,
    required this.onListRemoteKeys,
    required this.onGenerateRemoteKey,
  });

  final Host host;
  final Future<PublicKeyDeployStatus> Function(Host host, String publicKey)
  onDeploy;
  final Future<List<RemotePublicKeyEntry>> Function(Host host) onListRemoteKeys;
  final Future<RemotePublicKeyEntry> Function(
    Host host,
    SshKeyAlgorithm algorithm,
    String? fileName,
    String comment,
  )
  onGenerateRemoteKey;

  @override
  Future<String> canonicalize(String path) async => path;

  @override
  Future<void> createDir(String path) async {}

  @override
  Stream<SftpTransferProgress> download(String remotePath, String localPath) =>
      const Stream.empty();

  @override
  Future<List<SftpDirEntry>> listDir(String path) async => const [];

  @override
  Future<void> remove(String path, {required bool isDir}) async {}

  @override
  Future<void> rename(String oldPath, String newPath) async {}

  @override
  void resizeTerminal(int width, int height) {}

  @override
  Stream<SftpTransferProgress> upload(String localPath, String remotePath) =>
      const Stream.empty();

  @override
  void write(String data) {}

  @override
  Future<PublicKeyDeployStatus> deployPublicKey(String publicKey) =>
      onDeploy(host, publicKey);

  @override
  Future<List<RemotePublicKeyEntry>> listRemotePublicKeys() =>
      onListRemoteKeys(host);

  @override
  Future<RemotePublicKeyEntry> generateRemoteKeyPair({
    required SshKeyAlgorithm algorithm,
    String? fileName,
    String comment = '',
  }) => onGenerateRemoteKey(host, algorithm, fileName, comment);

  @override
  Future<void> close() async {}
}

class _FakeDeployEngine
    implements SshEngine, PrivateKeyValidator, SshKeyGenerator {
  final List<({Host host, SshCredentials credentials})> connectCalls = [];
  final Map<String, SshHostKey> presentedHostKeys = {};
  final Map<String, PublicKeyDeployStatus> deployStatuses = {};
  final Map<String, int> failDeployCounts = {};
  final Map<String, List<RemotePublicKeyEntry>> remoteKeysByHostId = {};
  final Map<String, Completer<void>> deployGatesByHostId = {};
  final remoteReads = <String, Completer<List<RemotePublicKeyEntry>>>{};
  final pendingDerivations = <String, Completer<void>>{};

  @override
  Future<void> validatePrivateKey(
    String privateKey, {
    String? passphrase,
  }) async {}

  @override
  Future<GeneratedSshKeyPair> generateKeyPair({
    required SshKeyAlgorithm algorithm,
    String comment = '',
    String? passphrase,
  }) async => GeneratedSshKeyPair(
    privateKeyPem: '-----BEGIN OPENSSH PRIVATE KEY-----\nGEN\n-----END OPENSSH PRIVATE KEY-----\n',
    publicKeyOpenSsh: 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIGen $comment'
        .trim(),
    fingerprintSha256: 'SHA256:GenFingerprint',
    algorithm: algorithm.label,
    comment: comment,
  );

  @override
  Future<SshPublicKeyInfo> derivePublicKey(
    String privateKey, {
    String? passphrase,
  }) async {
    final tag = privateKey.contains('second') ? 'Second' : 'Local';
    if (pendingDerivations[tag] case final gate?) await gate.future;
    return SshPublicKeyInfo(
      publicKeyOpenSsh:
          'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAI${tag}Key ops@local',
      fingerprintSha256: 'SHA256:${tag}KeyFingerprint',
      algorithm: 'ssh-ed25519',
      comment: 'ops@local',
    );
  }

  @override
  Future<SshEngineSession> connect(
    Host host,
    SshCredentials credentials, {
    HostKeyVerifier? verifyHostKey,
    Future<void>? cancelled,
    SshGateway? gateway,
  }) async {
    connectCalls.add((host: host, credentials: credentials));
    final presented = presentedHostKeys[host.id];
    if (presented != null && verifyHostKey != null) {
      final allowed = await verifyHostKey(presented);
      if (!allowed) {
        throw const SshEngineException('已拒绝主机指纹');
      }
    }
    return _FakeDeploySession(
      host: host,
      onDeploy: (target, publicKey) async {
        final gate = deployGatesByHostId[target.id];
        if (gate != null && !gate.isCompleted) {
          await gate.future;
        }
        final remainingFails = failDeployCounts[target.id] ?? 0;
        if (remainingFails > 0) {
          failDeployCounts[target.id] = remainingFails - 1;
          throw const SshEngineException(
            '写入远端 ~/.ssh/authorized_keys 失败，请检查权限或磁盘空间',
          );
        }
        return deployStatuses[target.id] ?? PublicKeyDeployStatus.deployed;
      },
      onListRemoteKeys: (source) async =>
          remoteReads[source.id]?.future ??
          List<RemotePublicKeyEntry>.of(
            remoteKeysByHostId[source.id] ?? const [],
          ),
      onGenerateRemoteKey: (source, algorithm, fileName, comment) async {
        final baseName = (fileName ?? algorithm.defaultFileName).replaceFirst(
          RegExp(r'\.pub$'),
          '',
        );
        final entry = RemotePublicKeyEntry(
          fileName: '$baseName.pub',
          remotePath: '~/.ssh/$baseName.pub',
          publicKeyOpenSsh:
              'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIRemoteNew $comment'.trim(),
          fingerprintSha256: 'SHA256:RemoteNewKey123',
          algorithm: 'ssh-ed25519',
          comment: comment,
        );
        remoteKeysByHostId.putIfAbsent(source.id, () => []).add(entry);
        return entry;
      },
    );
  }
}

void main() {
  late _FakeDeployEngine engine;
  late _InMemoryKnownHosts knownHosts;

  setUp(() {
    engine = _FakeDeployEngine();
    knownHosts = _InMemoryKnownHosts();
  });

  tearDown(() {
    Get.locale = AppTranslations.defaultLocale;
    Get.reset();
  });

  Future<void> pumpApp(
    WidgetTester tester, {
    Size size = const Size(1280, 900),
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      PagaShellApp(
        binding: InMemoryBinding(sshEngine: engine, knownHosts: knownHosts),
        platform: TargetPlatform.macOS,
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('Mode 1 本地私钥部署：工作区双栏页签、排除 RDP、展示网关链、用户名不一致警告、验证并切换凭证与清空结果', (
    tester,
  ) async {
    await pumpApp(tester);
    final identities = Get.find<IdentityController>();
    final hosts = Get.find<HostController>();
    final gateways = Get.find<GatewayController>();
    final sessions = Get.find<SessionController>();

    const gw = Host(
      id: 'gw-1',
      name: '跳板机',
      hostname: 'jump.test',
      username: 'jump',
    );
    await gateways.save(gw);
    await gateways.savePassword(gw.id, 'jump-pass');

    final localKey = await identities.saveWithPrivateKey(
      name: 'ops-ed25519',
      username: 'ops',
      privateKey: 'local-private-key',
    );

    const host1 = Host(
      id: 'h-1',
      name: 'web-01',
      hostname: '10.0.0.1',
      username: 'ops',
      gatewayId: 'gw-1',
    );
    const host2 = Host(
      id: 'h-2',
      name: 'db-01',
      hostname: '10.0.0.2',
      username: 'root',
    );
    const rdpHost = Host(
      id: 'h-rdp',
      name: 'win-box',
      hostname: '10.0.0.9',
      port: 3389,
      username: 'administrator',
      serviceType: ServiceType.rdp,
    );
    await hosts.save(host1);
    await hosts.savePassword(host1.id, 'pass-1');
    await hosts.save(host2);
    await hosts.savePassword(host2.id, 'pass-2');
    await hosts.save(rdpHost);
    await hosts.savePassword(rdpHost.id, 'pass-rdp');
    await tester.pumpAndSettle();

    engine.deployStatuses[host1.id] = PublicKeyDeployStatus.deployed;
    engine.deployStatuses[host2.id] = PublicKeyDeployStatus.alreadyPresent;

    unawaited(
      showPublicKeyDeployDialog(
        tester.element(find.text('服务')),
        initialIdentity: localKey,
      ),
    );
    await tester.pumpAndSettle();

    // 以工作区单例页签打开，不弹出遮挡式弹窗。
    expect(
      find.byKey(const ValueKey('public-key-deploy-dialog')),
      findsNothing,
    );
    final panel = find.byKey(const ValueKey('public-key-deploy-center'));
    expect(panel, findsOneWidget);
    expect(
      find.byKey(const ValueKey('deploy-center-two-pane')),
      findsOneWidget,
    );
    expect(sessions.activeSession?.kind, SessionKind.publicKeyDeploy);
    expect(
      sessions.activeSession?.id,
      SessionController.globalPublicKeyDeploySessionId,
    );

    expect(find.text('就绪'), findsOneWidget);
    expect(find.text('SHA256:LocalKeyFingerprint'), findsOneWidget);
    expect(find.byKey(const ValueKey('deploy-target-h-1')), findsOneWidget);
    expect(find.byKey(const ValueKey('deploy-target-h-2')), findsOneWidget);
    expect(
      find.descendant(of: panel, matching: find.text('经 跳板机')),
      findsOneWidget,
    );
    expect(find.byKey(const ValueKey('deploy-target-h-rdp')), findsNothing);
    expect(
      find.descendant(of: panel, matching: find.text('win-box')),
      findsNothing,
    );

    // 搜索过滤与清空
    await tester.enterText(
      find.byKey(const ValueKey('deploy-target-search')),
      'web',
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('deploy-target-h-1')), findsOneWidget);
    expect(find.byKey(const ValueKey('deploy-target-h-2')), findsNothing);
    await tester.enterText(
      find.byKey(const ValueKey('deploy-target-search')),
      '',
    );
    await tester.pumpAndSettle();

    // 全选 / 清空 / 勾选两台并开启切换凭证选项 -> db-01 触发用户名不一致警告。
    await tester.tap(find.byKey(const ValueKey('deploy-targets-select-all')));
    await tester.pumpAndSettle();
    expect(find.text('已选 2 台'), findsOneWidget);
    expect(find.text('开始部署 (2)'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('deploy-targets-clear')));
    await tester.pumpAndSettle();
    expect(find.text('已选 0 台'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('deploy-targets-select-all')));
    await tester.pumpAndSettle();
    expect(find.text('已选 2 台'), findsOneWidget);

    await tester.ensureVisible(
      find.byKey(const ValueKey('deploy-option-switch')),
    );
    await tester.tap(find.byKey(const ValueKey('deploy-option-switch')));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('deploy-username-mismatch-warning')),
      findsOneWidget,
    );
    expect(find.textContaining('db-01'), findsWidgets);

    // 开始部署
    await tester.tap(find.byKey(const ValueKey('deploy-start')));
    await tester.pumpAndSettle();

    expect(find.text('已完成 · 2 成功'), findsOneWidget);
    expect(find.text('已部署 1'), findsOneWidget);
    expect(find.text('已存在 1'), findsOneWidget);
    expect(find.byKey(const ValueKey('deploy-result-h-1')), findsOneWidget);
    expect(find.byKey(const ValueKey('deploy-result-h-2')), findsOneWidget);
    expect(find.text('已部署'), findsOneWidget);
    expect(find.text('已存在（已跳过）'), findsOneWidget);
    expect(find.text('免密验证通过'), findsNWidgets(2));
    expect(find.text('已切换凭证'), findsNWidgets(2));

    expect((await hosts.findSaved(host1.id))?.identityId, localKey.id);
    expect((await hosts.findSaved(host2.id))?.identityId, localKey.id);
    expect(await hosts.passwordOf(host1.id), isNull);
    expect(await hosts.passwordOf(host2.id), isNull);

    // 清空结果恢复就绪态
    await tester.tap(find.byKey(const ValueKey('deploy-clear-results')));
    await tester.pumpAndSettle();
    expect(find.text('就绪'), findsOneWidget);
    expect(find.byKey(const ValueKey('deploy-result-h-1')), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('目标目录可展开嵌套目录、整组选中和半选，搜索不会缩小目录的勾选范围', (tester) async {
    await pumpApp(tester);
    final folders = Get.find<FolderController>();
    final hosts = Get.find<HostController>();
    final production = await folders.create(name: '生产环境');
    final nested = await folders.create(name: '数据库', parentId: production.id);
    final desktopOnly = await folders.create(name: '远程桌面');
    for (final host in [
      Host(
        id: 'f-web',
        name: 'web-prod',
        hostname: 'web.test',
        folderId: production.id,
      ),
      Host(
        id: 'f-db',
        name: 'db-prod',
        hostname: 'db.test',
        folderId: nested.id,
      ),
      Host(
        id: 'f-win',
        name: 'win-prod',
        hostname: 'win.test',
        folderId: nested.id,
        serviceType: ServiceType.rdp,
      ),
      Host(
        id: 'f-vnc',
        name: 'vnc-prod',
        hostname: 'vnc.test',
        folderId: desktopOnly.id,
        serviceType: ServiceType.vnc,
      ),
      const Host(id: 'f-root', name: 'standalone', hostname: 'standalone.test'),
    ]) {
      await hosts.save(host);
    }
    await tester.pumpAndSettle();
    Get.find<PublicKeyDeployController>().openDeployCenter();
    await tester.pumpAndSettle();

    Finder folderRow(String id) =>
        find.byKey(ValueKey('deploy-target-folder-$id'));
    Finder folderCheck(String id) =>
        find.byKey(ValueKey('deploy-target-folder-select-$id'));
    Finder target(String id) => find.byKey(ValueKey('deploy-target-$id'));
    shadcn.CheckboxState stateOf(String id) =>
        tester.widget<shadcn.Checkbox>(folderCheck(id)).state;
    final search = find.byKey(const ValueKey('deploy-target-search'));

    // 默认折叠，未分组服务仍在根级，只含桌面的目录不显示。
    expect(folderRow(production.id), findsOneWidget);
    expect(folderRow(nested.id), findsNothing);
    expect(folderRow(desktopOnly.id), findsNothing);
    expect(target('f-root'), findsOneWidget);
    expect(target('f-web'), findsNothing);
    expect(stateOf(production.id), shadcn.CheckboxState.unchecked);

    await tester.tap(folderRow(production.id));
    await tester.pumpAndSettle();
    expect(target('f-web'), findsOneWidget);
    expect(target('f-db'), findsNothing);
    await tester.tap(folderRow(nested.id));
    await tester.pumpAndSettle();
    expect(target('f-win'), findsNothing);

    await tester.tap(target('f-db'));
    await tester.pumpAndSettle();
    expect(stateOf(nested.id), shadcn.CheckboxState.checked);
    expect(stateOf(production.id), shadcn.CheckboxState.indeterminate);
    expect(find.text('已选 1 台'), findsOneWidget);

    await tester.tap(folderRow(production.id));
    await tester.pumpAndSettle();
    expect(target('f-db'), findsNothing);
    expect(stateOf(production.id), shadcn.CheckboxState.indeterminate);

    // 搜索自动展开命中路径。即使只看到 web，目录勾选仍包含子目录里的 db。
    await tester.enterText(search, 'web-prod');
    await tester.pumpAndSettle();
    expect(target('f-web'), findsOneWidget);
    expect(target('f-db'), findsNothing);
    expect(stateOf(production.id), shadcn.CheckboxState.indeterminate);
    await tester.tap(folderCheck(production.id));
    await tester.pumpAndSettle();
    expect(stateOf(production.id), shadcn.CheckboxState.checked);
    expect(find.text('已选 2 台'), findsOneWidget);

    await tester.enterText(search, '');
    await tester.pumpAndSettle();
    expect(target('f-web'), findsNothing);
    expect(stateOf(production.id), shadcn.CheckboxState.checked);
    await tester.tap(folderCheck(production.id));
    await tester.pumpAndSettle();
    expect(stateOf(production.id), shadcn.CheckboxState.unchecked);
    expect(find.text('已选 0 台'), findsOneWidget);

    await tester.enterText(search, '生产环境');
    await tester.pumpAndSettle();
    expect(target('f-web'), findsOneWidget);
    expect(target('f-db'), findsOneWidget);
    expect(target('f-root'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Mode 2 服务间互信：目录勾选排除源主机、源服务生成密钥、部分失败保留成功项并重试及安全验证命令', (
    tester,
  ) async {
    await pumpApp(tester);
    final hosts = Get.find<HostController>();
    final folder = await Get.find<FolderController>().create(name: '互信服务');

    final hostA = Host(
      id: 'h-a',
      name: 'bastion-a',
      hostname: '10.1.0.1',
      username: 'ubuntu',
      folderId: folder.id,
    );
    final hostB1 = Host(
      id: 'h-b1',
      name: 'app-b1',
      hostname: '10.1.0.2',
      port: 2222,
      username: 'deploy',
      folderId: folder.id,
    );
    final hostB2 = Host(
      id: 'h-b2',
      name: 'app-b2',
      hostname: '10.1.0.3',
      username: 'root',
      folderId: folder.id,
    );
    await hosts.save(hostA);
    await hosts.savePassword(hostA.id, 'pass-a');
    await hosts.save(hostB1);
    await hosts.savePassword(hostB1.id, 'pass-b1');
    await hosts.save(hostB2);
    await hosts.savePassword(hostB2.id, 'pass-b2');
    await tester.pumpAndSettle();

    engine.remoteKeysByHostId[hostA.id] = [
      const RemotePublicKeyEntry(
        fileName: 'id_ed25519.pub',
        remotePath: '~/.ssh/id_ed25519.pub',
        publicKeyOpenSsh:
            'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIExistingA ubuntu@bastion-a',
        fingerprintSha256: 'SHA256:ExistingAFingerprint',
        algorithm: 'ssh-ed25519',
        comment: 'ubuntu@bastion-a',
      ),
    ];
    engine.failDeployCounts[hostB2.id] = 1;

    Get.find<PublicKeyDeployController>().openDeployCenter(
      initialSourceHost: hostA,
    );
    await tester.pumpAndSettle();

    // 验证安全提示与边界说明
    expect(
      find.text('仅读取或生成源服务 ~/.ssh/*.pub 公钥，私钥始终留在源服务器，不会离开源服务器'),
      findsOneWidget,
    );
    expect(
      find.text(
        '仅追加源服务公钥到目标服务 ~/.ssh/authorized_keys（chmod 700/600），不会修改源服务 known_hosts 或跳过主机指纹校验。',
      ),
      findsOneWidget,
    );

    // 源服务 A 不可作为部署目标
    final folderRow = find.byKey(ValueKey('deploy-target-folder-${folder.id}'));
    await tester.tap(folderRow);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('deploy-target-h-a')), findsNothing);
    expect(find.byKey(const ValueKey('deploy-target-h-b1')), findsOneWidget);
    expect(find.byKey(const ValueKey('deploy-target-h-b2')), findsOneWidget);
    expect(find.text('id_ed25519.pub'), findsOneWidget);

    // 在源服务生成新密钥
    await tester.tap(find.byKey(const ValueKey('deploy-generate-remote-key')));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('remote-key-generate-dialog')),
      findsOneWidget,
    );
    await tester.enterText(
      find.byKey(const ValueKey('remote-keygen-filename')),
      'id_trust_ed25519',
    );
    await tester.tap(find.byKey(const ValueKey('remote-keygen-submit')));
    await tester.pumpAndSettle();

    expect(find.text('id_trust_ed25519.pub'), findsOneWidget);
    expect(find.text('SHA256:RemoteNewKey123'), findsOneWidget);

    // 折叠后勾选整组并部署：包含隐藏的 B1、B2，排除同目录的源服务 A。
    await tester.tap(folderRow);
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(ValueKey('deploy-target-folder-select-${folder.id}')),
    );
    await tester.pumpAndSettle();
    expect(find.text('已选 2 台'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('deploy-start')));
    await tester.pumpAndSettle();
    expect(
      Get.find<PublicKeyDeployController>().activeRunTargetIds,
      unorderedEquals([hostB1.id, hostB2.id]),
    );
    await tester.tap(folderRow);
    await tester.pumpAndSettle();

    expect(find.text('部分失败 · 1 失败'), findsOneWidget);
    expect(find.text('已部署 1'), findsOneWidget);
    expect(find.text('失败 1'), findsOneWidget);
    expect(
      find.text('ssh -i ~/.ssh/id_trust_ed25519 -p 2222 deploy@10.1.0.2'),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('deploy-verify-cmd-h-b1')),
      findsOneWidget,
    );
    expect(find.textContaining('StrictHostKeyChecking'), findsNothing);

    // 点击重试失败项 -> 保留 B1 结果并仅重试 B2，最终全部成功
    await tester.tap(find.byKey(const ValueKey('deploy-retry-failed')));
    await tester.pumpAndSettle();
    expect(find.text('已完成 · 2 成功'), findsOneWidget);
    expect(
      find.text('ssh -i ~/.ssh/id_trust_ed25519 -p 2222 deploy@10.1.0.2'),
      findsOneWidget,
    );
    expect(
      find.text('ssh -i ~/.ssh/id_trust_ed25519 root@10.1.0.3'),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('deploy-verify-cmd-h-b2')),
      findsOneWidget,
    );

    await tester.pump(const Duration(seconds: 6));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('缺失凭据弹窗仅本次使用不落库；首次主机指纹可信任，变更指纹被阻止', (tester) async {
    await pumpApp(tester);
    final identities = Get.find<IdentityController>();
    final hosts = Get.find<HostController>();

    final localKey = await identities.saveWithPrivateKey(
      name: 'deploy-key',
      username: 'root',
      privateKey: 'local-key',
    );
    const newHost = Host(
      id: 'h-new',
      name: 'fresh-node',
      hostname: '10.2.0.1',
      username: 'root',
    );
    const changedHost = Host(
      id: 'h-changed',
      name: 'changed-node',
      hostname: '10.2.0.2',
      username: 'root',
    );
    await hosts.save(newHost);
    // 不给 newHost 保存密码，触发一次性凭据弹窗。
    await hosts.save(changedHost);
    await hosts.savePassword(changedHost.id, 'changed-pass');
    await tester.pumpAndSettle();

    await knownHosts.trustIfAbsent(
      const SshHostKey(
        hostname: '10.2.0.2',
        port: 22,
        keyType: 'ssh-ed25519',
        fingerprint: 'SHA256:old-fingerprint',
      ),
    );
    engine.presentedHostKeys[newHost.id] = const SshHostKey(
      hostname: '10.2.0.1',
      port: 22,
      keyType: 'ssh-ed25519',
      fingerprint: 'SHA256:fresh-fingerprint',
    );
    engine.presentedHostKeys[changedHost.id] = const SshHostKey(
      hostname: '10.2.0.2',
      port: 22,
      keyType: 'ssh-ed25519',
      fingerprint: 'SHA256:tampered-fingerprint',
    );

    Get.find<PublicKeyDeployController>().openDeployCenter(
      initialIdentity: localKey,
    );
    await tester.pumpAndSettle();

    // 关闭部署后验证以聚焦首次连接凭据与指纹确认流程。
    await tester.ensureVisible(
      find.byKey(const ValueKey('deploy-option-verify')),
    );
    await tester.tap(find.byKey(const ValueKey('deploy-option-verify')));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey('deploy-targets-select-all')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('deploy-start')));
    await tester.pumpAndSettle();

    // 1. changed-node 按名称排在前面，弹出变更指纹阻止窗口（无“信任并连接”按钮）。
    expect(
      find.byKey(const ValueKey('deploy-host-key-dialog')),
      findsOneWidget,
    );
    expect(find.text('主机指纹已变更，连接已阻止'), findsOneWidget);
    expect(find.text('信任并连接'), findsNothing);
    await tester.tap(find.text('拒绝连接'));
    await tester.pumpAndSettle();

    // 2. fresh-node 缺失凭据，弹出一次性凭据输入窗口。
    expect(
      find.byKey(const ValueKey('deploy-credential-dialog')),
      findsOneWidget,
    );
    expect(find.text('仅用于本次免密部署操作，不会保存到本地存储。'), findsOneWidget);
    await tester.enterText(
      find.byKey(const ValueKey('deploy-cred-password')),
      'one-shot-secret',
    );
    await tester.tap(find.byKey(const ValueKey('deploy-cred-submit')));
    await tester.pumpAndSettle();

    // 3. fresh-node 首次连接弹出主机指纹核验窗口。
    expect(
      find.byKey(const ValueKey('deploy-host-key-dialog')),
      findsOneWidget,
    );
    expect(find.text('SHA256:fresh-fingerprint'), findsOneWidget);
    await tester.tap(find.text('信任并连接'));
    await tester.pumpAndSettle();

    expect(find.text('部分失败 · 1 失败'), findsOneWidget);
    expect(find.text('已部署 1'), findsOneWidget);
    // 一次性凭据绝不落库或进入钥匙串。
    expect(await hosts.passwordOf(newHost.id), isNull);
    expect((await hosts.findSaved(newHost.id))?.identityId, isNull);
    // 首次信任指纹已持久化。
    expect(
      (await knownHosts.find('10.2.0.1', 22))?.fingerprint,
      'SHA256:fresh-fingerprint',
    );
    // 变更指纹绝未被覆盖。
    expect(
      (await knownHosts.find('10.2.0.2', 22))?.fingerprint,
      'SHA256:old-fingerprint',
    );
  });

  testWidgets('顶栏按钮、命令面板、侧栏右键菜单、凭证管理与编辑弹窗均聚焦唯一页签并关闭遮挡弹窗', (tester) async {
    await pumpApp(tester);
    final identities = Get.find<IdentityController>();
    final hosts = Get.find<HostController>();
    final sessions = Get.find<SessionController>();

    final keyIdentity = await identities.saveWithPrivateKey(
      name: 'ssh-key-id',
      username: 'ops',
      privateKey: 'local-key-data',
    );
    await identities.saveWithPrivateKey(
      name: 'ssh-key-second',
      username: 'deploy',
      privateKey: 'second-key-data',
    );
    final pwdIdentity = await identities.saveWithPassword(
      name: 'ssh-pwd-id',
      username: 'root',
      password: 'pwd',
    );
    const sshHost = Host(
      id: 'h-ssh',
      name: 'linux-node',
      hostname: '10.3.0.1',
      username: 'ops',
    );
    const rdpHost = Host(
      id: 'h-rdp-menu',
      name: 'windows-node',
      hostname: '10.3.0.2',
      port: 3389,
      username: 'admin',
      serviceType: ServiceType.rdp,
    );
    await hosts.save(sshHost);
    await hosts.savePassword(sshHost.id, 'ssh-pass');
    await hosts.save(rdpHost);
    await tester.pumpAndSettle();

    int deployTabCount() => sessions.sessions
        .where((s) => s.kind == SessionKind.publicKeyDeploy)
        .length;

    // 1. 顶栏快捷按钮直接打开单例页签
    final headerButton = find.byKey(
      const ValueKey('global-public-key-deploy-header-button'),
    );
    expect(headerButton, findsOneWidget);
    await tester.tap(headerButton);
    await tester.pumpAndSettle();
    expect(deployTabCount(), 1);
    expect(sessions.activeSession?.kind, SessionKind.publicKeyDeploy);
    expect(
      find.byKey(const ValueKey('public-key-deploy-center')),
      findsOneWidget,
    );

    // 2. 侧边栏 SSH 私钥凭证右键菜单显示“免密部署”，密码凭证不显示，且动态切换预设。
    final deployAction = find.widgetWithText(shadcn.MenuButton, '免密部署');
    await tester.tap(find.text('ssh-pwd-id'), buttons: kSecondaryButton);
    await tester.pumpAndSettle();
    expect(deployAction, findsNothing);
    await tester.tapAt(const Offset(5, 5));
    await tester.pumpAndSettle();

    await tester.tap(find.text('ssh-key-second'), buttons: kSecondaryButton);
    await tester.pumpAndSettle();
    expect(deployAction, findsOneWidget);
    await tester.tap(deployAction);
    await tester.pumpAndSettle();
    expect(deployTabCount(), 1);
    expect(find.text('SHA256:SecondKeyFingerprint'), findsOneWidget);

    // 3. 侧边栏 SSH 服务右键菜单显示“免密部署”并切至 Mode 2 预设，RDP 服务不显示该入口。
    await tester.tap(find.text('windows-node'), buttons: kSecondaryButton);
    await tester.pumpAndSettle();
    expect(deployAction, findsNothing);
    await tester.tapAt(const Offset(5, 5));
    await tester.pumpAndSettle();

    await tester.tap(
      find.descendant(
        of: find.byType(Sidebar),
        matching: find.text('linux-node'),
      ),
      buttons: kSecondaryButton,
    );
    await tester.pumpAndSettle();
    expect(deployAction, findsOneWidget);
    await tester.tap(deployAction);
    await tester.pumpAndSettle();
    expect(deployTabCount(), 1);
    expect(
      find.text('仅读取或生成源服务 ~/.ssh/*.pub 公钥，私钥始终留在源服务器，不会离开源服务器'),
      findsOneWidget,
    );

    // 4. 凭证管理弹窗点击“免密部署”先关闭管理弹窗再定位到唯一页签与该凭证。
    unawaited(showIdentityManagerDialog(tester.element(find.text('凭证'))));
    await tester.pumpAndSettle();
    expect(find.text('凭证管理'), findsOneWidget);
    expect(
      find.byKey(ValueKey('identity-manager-deploy-${keyIdentity.id}')),
      findsOneWidget,
    );
    expect(
      find.byKey(ValueKey('identity-manager-deploy-${pwdIdentity.id}')),
      findsNothing,
    );
    await tester.tap(
      find.byKey(ValueKey('identity-manager-deploy-${keyIdentity.id}')),
    );
    await tester.pumpAndSettle();
    expect(find.text('凭证管理'), findsNothing);
    expect(deployTabCount(), 1);
    expect(find.text('SHA256:LocalKeyFingerprint'), findsOneWidget);

    // 5. 命令面板快捷打开“免密部署”
    openSettingsPage();
    await tester.pumpAndSettle();
    expect(sessions.activeSession?.kind, SessionKind.settings);

    unawaited(showCommandPalette(tester.element(find.byType(PagaShellApp))));
    await tester.pumpAndSettle();
    final paletteInput = find.byKey(const ValueKey('command-palette-input'));
    final paletteAction = find.byKey(
      const ValueKey('palette-action-open-public-key-deploy'),
    );
    for (final query in ['公钥', 'public key']) {
      await tester.enterText(paletteInput, query);
      await tester.pumpAndSettle();
      expect(paletteAction, findsNothing);
    }
    await tester.enterText(paletteInput, '免密部署');
    await tester.pumpAndSettle();
    expect(paletteAction, findsOneWidget);
    await tester.tap(paletteAction);
    await tester.pumpAndSettle();
    expect(deployTabCount(), 1);
    expect(sessions.activeSession?.kind, SessionKind.publicKeyDeploy);
    expect(tester.takeException(), isNull);
  });

  testWidgets('部署期间切换页签与关闭重开均保留运行态与结果，顶栏状态点实时同步', (tester) async {
    await pumpApp(tester);
    final identities = Get.find<IdentityController>();
    final hosts = Get.find<HostController>();
    final sessions = Get.find<SessionController>();

    final localKey = await identities.saveWithPrivateKey(
      name: 'persist-key',
      username: 'ops',
      privateKey: 'local-private-key',
    );
    const targetHost = Host(
      id: 'h-persist',
      name: 'persist-node',
      hostname: '10.9.0.1',
      username: 'ops',
    );
    await hosts.save(targetHost);
    await hosts.savePassword(targetHost.id, 'pass-p');
    await tester.pumpAndSettle();

    final gate = Completer<void>();
    engine.deployGatesByHostId[targetHost.id] = gate;

    Get.find<PublicKeyDeployController>().openDeployCenter(
      initialIdentity: localKey,
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey('deploy-target-h-persist')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('deploy-start')));
    await tester.pump();
    await tester.pump();

    // 部署中：头部展示取消按钮、顶栏出现琥珀色运行圆点
    expect(find.byKey(const ValueKey('deploy-cancel')), findsOneWidget);
    final headerDotFinder = find.byKey(
      const ValueKey('global-public-key-deploy-status-dot'),
    );
    expect(headerDotFinder, findsOneWidget);
    expect(
      (tester.widget<Container>(headerDotFinder).decoration! as BoxDecoration)
          .color,
      StatusColors.connecting,
    );

    // 切换到设置页签，后台部署完成后切回
    openSettingsPage();
    await tester.pumpAndSettle();
    expect(sessions.activeSession?.kind, SessionKind.settings);

    gate.complete();
    await tester.pumpAndSettle();
    expect(
      (tester.widget<Container>(headerDotFinder).decoration! as BoxDecoration)
          .color,
      StatusColors.ready,
    );

    // 切回免密部署：结果仍完整展示
    await tester.tap(
      find.byKey(const ValueKey('global-public-key-deploy-header-button')),
    );
    await tester.pumpAndSettle();
    expect(find.text('已完成 · 1 成功'), findsOneWidget);
    expect(
      find.byKey(const ValueKey('deploy-result-h-persist')),
      findsOneWidget,
    );

    // 关闭页签后重新通过顶栏按钮打开：结果与状态继续保留
    await sessions.close(SessionController.globalPublicKeyDeploySessionId);
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('public-key-deploy-center')),
      findsNothing,
    );

    await tester.tap(
      find.byKey(const ValueKey('global-public-key-deploy-header-button')),
    );
    await tester.pumpAndSettle();
    expect(find.text('已完成 · 1 成功'), findsOneWidget);
    expect(
      find.byKey(const ValueKey('deploy-result-h-persist')),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('窄窗部署目标按需构建，滚动可勾选末项，搜索和全选覆盖未构建的服务', (tester) async {
    await pumpApp(tester, size: const Size(860, 800));
    Get.find<HostController>().hosts.assignAll([
      for (var i = 0; i < 300; i++)
        Host(
          id: 'h$i',
          name: 'node-$i',
          hostname: 'host-$i.test',
          sortOrder: i,
        ),
    ]);
    await tester.pumpAndSettle();
    Get.find<PublicKeyDeployController>().openDeployCenter();
    await tester.pumpAndSettle();
    final view = find.byKey(const ValueKey('deploy-center-narrow-scroll'));
    final last = find.byKey(const ValueKey('deploy-target-h299'));
    expect(last, findsNothing);
    final scroll = tester.widget<CustomScrollView>(view).controller!;
    scroll.jumpTo(scroll.position.maxScrollExtent);
    await tester.pumpAndSettle();
    expect(last.hitTestable(), findsOneWidget);
    await tester.tap(last);
    await tester.pumpAndSettle();
    scroll.jumpTo(0);
    await tester.pumpAndSettle();
    final search = find.byKey(const ValueKey('deploy-target-search'));
    await tester.ensureVisible(search);
    await tester.pumpAndSettle();
    expect(find.text('已选 1 台'), findsOneWidget);
    await tester.enterText(search, 'host-111.test');
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('deploy-target-h111')), findsOneWidget);
    expect(last, findsNothing);
    await tester.enterText(search, '');
    await tester.pumpAndSettle();
    final select = find.byKey(const ValueKey('deploy-targets-select-all'));
    await tester.ensureVisible(select);
    await tester.pumpAndSettle();
    await tester.tap(select);
    await tester.pumpAndSettle();
    expect(find.text('已选 300 台'), findsOneWidget);
    expect(last, findsNothing);
  });

  testWidgets('响应式宽窄屏切换无溢出，英文语言下核心文案完整翻译', (tester) async {
    await pumpApp(tester, size: const Size(1280, 900));
    final identities = Get.find<IdentityController>();
    final hosts = Get.find<HostController>();

    await identities.saveWithPrivateKey(
      name: 'resp-key',
      username: 'ops',
      privateKey: 'local-private-key',
    );
    await hosts.save(
      const Host(
        id: 'h-resp',
        name: 'resp-node',
        hostname: '10.8.0.1',
        username: 'ops',
      ),
    );
    await tester.pumpAndSettle();

    Get.find<PublicKeyDeployController>().openDeployCenter();
    await tester.pumpAndSettle();

    // 宽屏 (>= 820) 双栏布局
    expect(
      find.byKey(const ValueKey('deploy-center-two-pane')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('deploy-center-narrow-scroll')),
      findsNothing,
    );

    // 窄屏 (< 820) 单列滚动布局，无 RenderFlex 溢出
    tester.view.physicalSize = const Size(860, 800);
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('deploy-center-narrow-scroll')),
      findsOneWidget,
    );
    expect(find.byKey(const ValueKey('deploy-center-two-pane')), findsNothing);
    expect(tester.takeException(), isNull);

    // 切回宽屏并切换为英文语言环境验证完整翻译
    tester.view.physicalSize = const Size(1280, 900);
    unawaited(Get.updateLocale(AppTranslations.englishLocale));
    await tester.pumpAndSettle();

    expect(find.text('Passwordless SSH Setup'), findsNWidgets(2));
    expect(find.text('Ready'), findsOneWidget);
    expect(find.text('Local private-key credential'), findsOneWidget);
    expect(
      find.text('Remote SSH service (server-to-server trust)'),
      findsOneWidget,
    );
    expect(find.text('Deployment policy & security boundary'), findsOneWidget);
    expect(find.text('Target SSH services'), findsOneWidget);
    expect(find.text('Start deployment'), findsOneWidget);
    final startButton = find.byKey(const ValueKey('deploy-start'));
    for (final key in ['copy-public-key', 'export-public-key']) {
      expect(
        tester.getSize(find.byKey(ValueKey(key))).height,
        tester.getSize(startButton).height,
      );
    }

    // 源服务操作在下拉框下方，英文按钮在窄窗口也留有完整点击区域。
    tester.view.physicalSize = const Size(860, 800);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('deploy-mode-remote')));
    await tester.pumpAndSettle();
    final source = tester.getRect(
      find.byKey(const ValueKey('deploy-source-host-select')),
    );
    final load = tester.getRect(
      find.byKey(const ValueKey('deploy-load-remote-keys')),
    );
    final generate = tester.getRect(
      find.byKey(const ValueKey('deploy-generate-remote-key')),
    );
    expect(load.top, greaterThan(source.bottom));
    expect(generate.top, greaterThan(source.bottom));
    expect(load.overlaps(generate), isFalse);
    expect(load.height, tester.getSize(startButton).height);
    expect(generate.height, tester.getSize(startButton).height);
  });

  testWidgets('Mode 1 无本地私钥凭证时展示空状态与新建私钥凭证入口', (tester) async {
    await pumpApp(tester);
    Get.find<PublicKeyDeployController>().openDeployCenter();
    await tester.pumpAndSettle();

    expect(find.text('暂无已保存的 SSH 私钥凭证，请先新建私钥凭证后再部署公钥。'), findsOneWidget);
    expect(
      find.byKey(const ValueKey('deploy-create-identity')),
      findsOneWidget,
    );
    expect(
      tester
          .widget<shadcn.PrimaryButton>(
            find.byKey(const ValueKey('deploy-start')),
          )
          .onPressed,
      isNull,
    );
  });

  testWidgets('本地私钥选择按目录展开，只显示 SSH 私钥凭证', (tester) async {
    await pumpApp(tester);
    final folders = Get.find<IdentityFolderController>();
    final identities = Get.find<IdentityController>();
    final parent = await folders.create(name: '生产凭证');
    final nested = await folders.create(name: '应用密钥', parentId: parent.id);
    final passwordFolder = await folders.create(name: '密码凭证');
    final first = await identities.saveWithPrivateKey(
      name: 'first-key',
      username: 'ops',
      privateKey: 'local-key',
    );
    final second = await identities.saveWithPrivateKey(
      name: 'second-key',
      username: 'ops',
      privateKey: 'second-key',
      folderId: nested.id,
    );
    final password = await identities.saveWithPassword(
      name: 'ssh-password',
      username: 'ops',
      password: 'test-password',
      folderId: nested.id,
    );
    await identities.saveWithPassword(
      name: 'rdp-password',
      username: 'ops',
      password: 'test-password',
      serviceType: ServiceType.rdp,
      folderId: passwordFolder.id,
    );
    folders.expanded.clear();
    await tester.pumpAndSettle();
    Get.find<PublicKeyDeployController>().openDeployCenter(
      initialIdentity: first,
    );
    await tester.pumpAndSettle();

    final select = find.byKey(const ValueKey('deploy-local-identity-select'));
    final parentRow = find.byKey(
      ValueKey('deploy-local-identity-folder-${parent.id}'),
    );
    final nestedRow = find.byKey(
      ValueKey('deploy-local-identity-folder-${nested.id}'),
    );
    final secondOption = find.byKey(
      ValueKey('deploy-local-identity-option-${second.id}'),
    );
    await tester.tap(select);
    await tester.pumpAndSettle();
    expect(nestedRow, findsNothing);
    expect(
      find.byKey(ValueKey('deploy-local-identity-folder-${passwordFolder.id}')),
      findsNothing,
    );
    await tester.tap(parentRow);
    await tester.pumpAndSettle();
    expect(secondOption, findsNothing);
    await tester.tap(nestedRow);
    await tester.pumpAndSettle();
    expect(
      find.byKey(ValueKey('deploy-local-identity-option-${password.id}')),
      findsNothing,
    );
    await tester.tap(secondOption);
    await tester.pumpAndSettle();
    expect(find.text('SHA256:SecondKeyFingerprint'), findsOneWidget);
    expect(folders.expanded, isEmpty);

    await tester.tap(select);
    await tester.pumpAndSettle();
    expect(secondOption, findsOneWidget);
  });

  testWidgets('更换源主机后，迟到的旧请求不能清掉新主机公钥或恢复旧选择', (tester) async {
    await pumpApp(tester);
    final hosts = Get.find<HostController>();
    final deploy = Get.find<PublicKeyDeployController>();
    const first = Host(
      id: 'first',
      name: 'A',
      hostname: 'a.test',
      username: 'ops',
    );
    const second = Host(
      id: 'second',
      name: 'B',
      hostname: 'b.test',
      username: 'ops',
    );
    for (final host in [first, second]) {
      await hosts.save(host);
      await hosts.savePassword(host.id, 'test');
    }
    final oldKeys = Completer<List<RemotePublicKeyEntry>>();
    engine.remoteReads[first.id] = oldKeys;
    engine.remoteKeysByHostId[second.id] = const [
      RemotePublicKeyEntry(
        fileName: 'second.pub',
        remotePath: '~/.ssh/second.pub',
        publicKeyOpenSsh: 'ssh-ed25519 TEST second',
        fingerprintSha256: 'SHA256:Second',
        algorithm: 'ssh-ed25519',
      ),
    ];
    deploy.openDeployCenter(initialSourceHost: first);
    await tester.pumpAndSettle();
    expect(find.text('读取中…'), findsOneWidget);
    deploy.openDeployCenter(initialSourceHost: second);
    await tester.pumpAndSettle();
    expect(find.text('second.pub'), findsOneWidget);
    oldKeys.complete(const []);
    await tester.pumpAndSettle();
    expect(find.text('second.pub'), findsOneWidget);
    expect(find.text('读取中…'), findsNothing);
    expect(find.byKey(const ValueKey('deploy-target-second')), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('旧私钥的解析晚于新私钥完成时仍保留新凭证的公钥', (tester) async {
    await pumpApp(tester);
    final identities = Get.find<IdentityController>();
    final deploy = Get.find<PublicKeyDeployController>();
    final first = await identities.saveWithPrivateKey(
      name: 'old',
      username: 'ops',
      privateKey: 'first',
    );
    final second = await identities.saveWithPrivateKey(
      name: 'new',
      username: 'ops',
      privateKey: 'second',
    );
    final gate = Completer<void>();
    engine.pendingDerivations['Local'] = gate;
    deploy.openDeployCenter(initialIdentity: first);
    await tester.pumpAndSettle();
    expect(find.text('正在解析公钥…'), findsOneWidget);
    deploy.openDeployCenter(initialIdentity: second);
    await tester.pumpAndSettle();
    expect(find.text('SHA256:SecondKeyFingerprint'), findsOneWidget);
    gate.complete();
    await tester.pumpAndSettle();
    expect(find.text('SHA256:SecondKeyFingerprint'), findsOneWidget);
    expect(find.text('SHA256:LocalKeyFingerprint'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('切换来源模式或更换源主机后重置上次部署结果，禁止跨上下文重试失败项', (tester) async {
    await pumpApp(tester);
    final identities = Get.find<IdentityController>();
    final hosts = Get.find<HostController>();
    final folder = await Get.find<FolderController>().create(name: '源服务目录');

    final localKey = await identities.saveWithPrivateKey(
      name: 'ops-key',
      username: 'ops',
      privateKey: 'local-private-key',
    );
    const hostA = Host(
      id: 'h-src-a',
      name: 'node-a',
      hostname: '10.4.0.1',
      username: 'ops',
    );
    final hostB = Host(
      id: 'h-src-b',
      name: 'node-b',
      hostname: '10.4.0.2',
      username: 'ops',
      folderId: folder.id,
    );
    await hosts.save(hostA);
    await hosts.savePassword(hostA.id, 'pass-a');
    await hosts.save(hostB);
    await hosts.savePassword(hostB.id, 'pass-b');
    await tester.pumpAndSettle();

    engine.failDeployCounts[hostB.id] = 1;
    engine.remoteKeysByHostId[hostB.id] = const [
      RemotePublicKeyEntry(
        fileName: 'id_ed25519.pub',
        remotePath: '~/.ssh/id_ed25519.pub',
        publicKeyOpenSsh:
            'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAINodeBKey ops@node-b',
        fingerprintSha256: 'SHA256:NodeBFingerprint',
        algorithm: 'ssh-ed25519',
        comment: 'ops@node-b',
      ),
    ];

    Get.find<PublicKeyDeployController>().openDeployCenter(
      initialIdentity: localKey,
    );
    await tester.pumpAndSettle();

    // 在 Mode 1 中对 node-b 部署失败，出现“重试失败项”按钮。
    await tester.tap(find.byKey(ValueKey('deploy-target-folder-${folder.id}')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('deploy-target-h-src-b')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('deploy-start')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('deploy-retry-failed')), findsOneWidget);

    // 切换到 Mode 2 并选择原先失败的 node-b 作为源主机：旧结果与“重试失败项”必须立即清除。
    await tester.tap(find.byKey(const ValueKey('deploy-mode-remote')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('deploy-retry-failed')), findsNothing);
    expect(find.byKey(const ValueKey('deploy-result-h-src-b')), findsNothing);

    await tester.tap(find.byKey(const ValueKey('deploy-source-host-select')));
    await tester.pumpAndSettle();
    final sourceOption = find.byKey(
      const ValueKey('deploy-source-host-option-h-src-b'),
    );
    expect(sourceOption, findsNothing);
    await tester.tap(
      find.byKey(ValueKey('deploy-source-host-folder-${folder.id}')),
    );
    await tester.pumpAndSettle();
    await tester.tap(sourceOption);
    await tester.pumpAndSettle();
    expect(find.text('SHA256:NodeBFingerprint'), findsOneWidget);
    expect(find.byKey(const ValueKey('deploy-retry-failed')), findsNothing);
    expect(find.byKey(const ValueKey('deploy-target-h-src-b')), findsNothing);
  });

  testWidgets('删除当前所选私钥凭证或源 SSH 服务后立即隐藏过期预览并禁用部署', (tester) async {
    await pumpApp(tester);
    final identities = Get.find<IdentityController>();
    final hosts = Get.find<HostController>();

    final firstKey = await identities.saveWithPrivateKey(
      name: 'first-key',
      username: 'ops',
      privateKey: 'local-key',
    );
    await identities.saveWithPrivateKey(
      name: 'second-key',
      username: 'deploy',
      privateKey: 'second-key',
    );
    const sourceHost = Host(
      id: 'h-del-src',
      name: 'src-node',
      hostname: '10.6.0.1',
      username: 'ops',
    );
    const targetHost = Host(
      id: 'h-del-dst',
      name: 'dst-node',
      hostname: '10.6.0.2',
      username: 'ops',
    );
    await hosts.save(sourceHost);
    await hosts.savePassword(sourceHost.id, 'pass-src');
    await hosts.save(targetHost);
    await hosts.savePassword(targetHost.id, 'pass-dst');
    await tester.pumpAndSettle();

    // Mode 1: 选中 firstKey 与 targetHost，确认可部署后删除 firstKey。
    Get.find<PublicKeyDeployController>().openDeployCenter(
      initialIdentity: firstKey,
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('deploy-target-h-del-dst')));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('deploy-local-public-key-card')),
      findsOneWidget,
    );
    expect(
      tester
          .widget<shadcn.PrimaryButton>(
            find.byKey(const ValueKey('deploy-start')),
          )
          .onPressed,
      isNotNull,
    );

    await identities.remove(firstKey.id);
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('deploy-local-public-key-card')),
      findsNothing,
    );
    expect(
      tester
          .widget<shadcn.PrimaryButton>(
            find.byKey(const ValueKey('deploy-start')),
          )
          .onPressed,
      isNull,
    );

    // Mode 2: 读取 sourceHost 公钥并选中 targetHost，确认可部署后删除 sourceHost。
    engine.remoteKeysByHostId[sourceHost.id] = const [
      RemotePublicKeyEntry(
        fileName: 'id_ed25519.pub',
        remotePath: '~/.ssh/id_ed25519.pub',
        publicKeyOpenSsh:
            'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAISrcKey ops@src-node',
        fingerprintSha256: 'SHA256:SrcHostKey',
        algorithm: 'ssh-ed25519',
        comment: 'ops@src-node',
      ),
    ];
    Get.find<PublicKeyDeployController>().openDeployCenter(
      initialSourceHost: sourceHost,
    );
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('deploy-remote-public-key-card')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('remote-key-id_ed25519.pub')),
      findsOneWidget,
    );
    expect(
      tester
          .widget<shadcn.PrimaryButton>(
            find.byKey(const ValueKey('deploy-start')),
          )
          .onPressed,
      isNotNull,
    );

    await hosts.remove(sourceHost.id);
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('deploy-remote-public-key-card')),
      findsNothing,
    );
    expect(
      find.byKey(const ValueKey('remote-key-id_ed25519.pub')),
      findsNothing,
    );
    expect(
      tester
          .widget<shadcn.PrimaryButton>(
            find.byKey(const ValueKey('deploy-start')),
          )
          .onPressed,
      isNull,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('关闭页签后：运行中带新预设重开保留原任务并提示，完成后带不同预设重开清理顶栏旧状态', (tester) async {
    await pumpApp(tester);
    final identities = Get.find<IdentityController>();
    final hosts = Get.find<HostController>();
    final sessions = Get.find<SessionController>();
    final deploy = Get.find<PublicKeyDeployController>();

    final firstKey = await identities.saveWithPrivateKey(
      name: 'run-key-1',
      username: 'ops',
      privateKey: 'local-key',
    );
    final secondKey = await identities.saveWithPrivateKey(
      name: 'run-key-2',
      username: 'deploy',
      privateKey: 'second-key',
    );
    const targetHost = Host(
      id: 'h-reopen',
      name: 'reopen-node',
      hostname: '10.7.0.1',
      username: 'ops',
    );
    await hosts.save(targetHost);
    await hosts.savePassword(targetHost.id, 'pass-reopen');
    await tester.pumpAndSettle();

    final gate = Completer<void>();
    engine.deployGatesByHostId[targetHost.id] = gate;

    deploy.openDeployCenter(initialIdentity: firstKey);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('deploy-target-h-reopen')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('deploy-start')));
    await tester.pump();
    await tester.pump();
    expect(deploy.isDeploying.value, isTrue);

    // 1. 部署进行中关闭页签，再用不同凭证预设重开：应恢复正在运行的 firstKey 任务并提示，不混用 secondKey。
    await sessions.close(SessionController.globalPublicKeyDeploySessionId);
    await tester.pumpAndSettle();

    deploy.openDeployCenter(initialIdentity: secondKey);
    await tester.pump();
    await tester.pump();
    expect(find.byKey(const ValueKey('deploy-cancel')), findsOneWidget);
    expect(find.text('SHA256:LocalKeyFingerprint'), findsOneWidget);
    expect(find.text('SHA256:SecondKeyFingerprint'), findsNothing);
    expect(find.text('已有正在进行的免密部署任务，请等待完成或先取消'), findsOneWidget);

    // 等待部署完成，检查顶栏与面板状态均为完成态。
    gate.complete();
    await tester.pumpAndSettle();
    expect(find.text('已完成 · 1 成功'), findsOneWidget);
    expect(
      find.byKey(const ValueKey('global-public-key-deploy-status-dot')),
      findsOneWidget,
    );

    // 2. 完成后关闭页签并用相同预设重开：保留结果与选中目标。
    await sessions.close(SessionController.globalPublicKeyDeploySessionId);
    await tester.pumpAndSettle();
    deploy.openDeployCenter(initialIdentity: firstKey);
    await tester.pumpAndSettle();
    expect(find.text('已完成 · 1 成功'), findsOneWidget);
    expect(
      find.byKey(const ValueKey('deploy-result-h-reopen')),
      findsOneWidget,
    );
    expect(find.text('已选 1 台'), findsOneWidget);

    // 3. 完成后关闭页签并用不同预设重开：同步清理不匹配的旧结果与顶栏状态圆点。
    await sessions.close(SessionController.globalPublicKeyDeploySessionId);
    await tester.pumpAndSettle();
    deploy.openDeployCenter(initialIdentity: secondKey);
    await tester.pumpAndSettle();
    expect(find.text('SHA256:SecondKeyFingerprint'), findsOneWidget);
    expect(find.text('就绪'), findsOneWidget);
    expect(find.byKey(const ValueKey('deploy-result-h-reopen')), findsNothing);
    expect(
      find.byKey(const ValueKey('global-public-key-deploy-status-dot')),
      findsNothing,
    );
    expect(deploy.hasActiveRunResults, isFalse);

    await tester.pump(const Duration(seconds: 6));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('右键菜单免密部署入口展示 shieldKey 图标', (tester) async {
    final menuItems = appMenuItems([('deploy-public-key', '免密部署')], (_) {});
    expect(menuItems, hasLength(1));
    expect(menuItems.single.hasLeading, isTrue);

    await tester.pumpWidget(
      shadcn.ShadcnApp(
        theme: AppTheme.shadcnLight,
        home: shadcn.DropdownMenu(children: menuItems),
      ),
    );
    final iconFinder = find.byWidgetPredicate(
      (widget) => widget is AppIcon && widget.icon == AppIcons.shieldKey,
    );
    expect(iconFinder, findsOneWidget);
  });
}
