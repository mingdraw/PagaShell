import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:pagashell/application/identities/identity_controller.dart';
import 'package:pagashell/domain/entities/identity.dart';
import 'package:pagashell/domain/ssh/ssh_engine.dart';
import 'package:pagashell/domain/ssh/ssh_public_key.dart';
import 'package:pagashell/infrastructure/db/in_memory_identity_repository.dart';
import 'package:pagashell/infrastructure/vault/in_memory_secret_store.dart';
import 'package:pagashell/presentation/components/app_dialog.dart';
import 'package:pagashell/presentation/components/app_select_field.dart';
import 'package:pagashell/presentation/components/app_text_form_field.dart';
import 'package:pagashell/presentation/identities/identity_edit_dialog.dart';
import 'package:pagashell/presentation/identities/ssh_key_generate_dialog.dart';
import 'package:pagashell/presentation/localization/app_translations.dart';
import 'package:pagashell/presentation/ssh/private_key_fields.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../support/fake_private_key_validator.dart';
import '../../support/shadcn_test_app.dart';

class _FakeKeyGenerator implements SshKeyGenerator {
  final List<({SshKeyAlgorithm algorithm, String comment, String? passphrase})>
  generateCalls = [];
  Completer<void>? generateGate;
  Completer<void>? deriveGate;
  String? generateError;
  int deriveCalls = 0;

  static const String samplePrivateKey =
      '-----BEGIN OPENSSH PRIVATE KEY-----\n'
      'SECRET-PRIVATE-KEY-MATERIAL-NEVER-DISPLAY\n'
      '-----END OPENSSH PRIVATE KEY-----\n';

  @override
  Future<GeneratedSshKeyPair> generateKeyPair({
    required SshKeyAlgorithm algorithm,
    String comment = '',
    String? passphrase,
  }) async {
    generateCalls.add((
      algorithm: algorithm,
      comment: comment,
      passphrase: passphrase,
    ));
    if (generateGate case final gate?) {
      await gate.future;
    }
    if (generateError case final error?) {
      throw SshEngineException(error);
    }
    final suffix = comment.isEmpty ? '' : ' $comment';
    return GeneratedSshKeyPair(
      privateKeyPem: samplePrivateKey,
      publicKeyOpenSsh: 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIGenKey$suffix',
      fingerprintSha256: 'SHA256:GeneratedFingerprint123456',
      algorithm: algorithm.label,
      comment: comment,
    );
  }

  @override
  Future<SshPublicKeyInfo> derivePublicKey(
    String privateKey, {
    String? passphrase,
  }) async {
    deriveCalls++;
    if (deriveGate case final gate?) await gate.future;
    final tag = privateKey.contains('replacement') ? 'Replaced' : 'Stored';
    return SshPublicKeyInfo(
      publicKeyOpenSsh:
          'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAI${tag}Key dev@pagashell',
      fingerprintSha256: 'SHA256:${tag}Fingerprint999',
      algorithm: 'ssh-ed25519',
      comment: 'dev@pagashell',
    );
  }
}

void main() {
  late InMemoryIdentityRepository identitiesRepo;
  late _FakeKeyGenerator keyGenerator;
  late IdentityController identityController;

  setUp(() {
    identitiesRepo = InMemoryIdentityRepository();
    keyGenerator = _FakeKeyGenerator();

    identityController = Get.put(
      IdentityController(
        repository: identitiesRepo,
        secretStore: InMemorySecretStore(),
        privateKeyValidator: FakePrivateKeyValidator(),
        keyGenerator: keyGenerator,
      ),
      permanent: true,
    );
  });

  tearDown(() {
    Get.reset();
    identitiesRepo.dispose();
  });

  Future<void> mountAndOpen(
    WidgetTester tester,
    VoidCallback Function(BuildContext context) action, {
    Locale? locale,
  }) async {
    tester.view.physicalSize = const Size(1100, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      ShadcnTestApp(
        locale: locale,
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

  testWidgets('生成密钥对对话框校验口令一致性、支持算法选择与生成中状态，且不暴露私钥内容', (tester) async {
    ({GeneratedSshKeyPair keyPair, String passphrase})? result;
    final gate = Completer<void>();
    keyGenerator.generateGate = gate;

    await mountAndOpen(
      tester,
      (context) => () {
        unawaited(
          showSshKeyGenerateDialog(
            context,
            initialComment: 'deploy@pagashell',
          ).then((value) => result = value),
        );
      },
    );

    expect(find.text('生成 SSH 密钥对'), findsOneWidget);
    expect(find.text('Ed25519（推荐）'), findsOneWidget);
    expect(
      tester
          .widget<AppTextFormField>(
            find.byKey(const ValueKey('ssh-keygen-comment')),
          )
          .controller
          .text,
      'deploy@pagashell',
    );

    // 口令不一致应被拦截。
    await tester.enterText(
      find.byKey(const ValueKey('ssh-keygen-passphrase')),
      'secret-1',
    );
    await tester.enterText(
      find.byKey(const ValueKey('ssh-keygen-confirm-passphrase')),
      'secret-2',
    );
    await tester.tap(find.byKey(const ValueKey('ssh-keygen-submit')));
    await tester.pumpAndSettle();
    expect(find.text('两次输入的口令不一致'), findsOneWidget);
    expect(keyGenerator.generateCalls, isEmpty);

    // 切换算法为 RSA 4096 并修正确认口令。
    await tester.tap(find.byKey(const ValueKey('ssh-keygen-algorithm')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('RSA 4096').last);
    await tester.pumpAndSettle();

    await tester.enterText(
      find.byKey(const ValueKey('ssh-keygen-confirm-passphrase')),
      'secret-1',
    );
    await tester.tap(find.byKey(const ValueKey('ssh-keygen-submit')));
    await tester.pump();

    expect(find.text('生成中…'), findsOneWidget);
    expect(
      tester
          .widget<shadcn.OutlineButton>(
            find.widgetWithText(shadcn.OutlineButton, '取消'),
          )
          .onPressed,
      isNull,
    );

    gate.complete();
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('ssh-key-generate-dialog')), findsNothing);
    expect(result, isNotNull);
    expect(result!.passphrase, 'secret-1');
    expect(result!.keyPair.privateKeyPem, _FakeKeyGenerator.samplePrivateKey);
    expect(
      keyGenerator.generateCalls.single.algorithm,
      SshKeyAlgorithm.rsa4096,
    );
    expect(keyGenerator.generateCalls.single.comment, 'deploy@pagashell');
    expect(keyGenerator.generateCalls.single.passphrase, 'secret-1');
    expect(find.textContaining('SECRET-PRIVATE-KEY-MATERIAL'), findsNothing);
  });

  testWidgets('新建私钥凭证支持生成密钥对、预览/复制/导出公钥(.pub)且界面隐藏私钥', (tester) async {
    String? copiedText;
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        copiedText = (call.arguments as Map)['text'] as String?;
      }
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );

    Uint8List? exportedBytes;
    String? exportedFileName;

    await mountAndOpen(
      tester,
      (context) =>
          () => unawaited(
            showIdentityEditDialog(
              context,
              savePublicKeyFile: (bytes, name) async {
                exportedBytes = bytes;
                exportedFileName = name;
                return true;
              },
            ),
          ),
    );

    await tester.enterText(
      find.widgetWithText(AppTextFormField, '名称'),
      'prod-key',
    );
    await tester.enterText(find.widgetWithText(AppTextFormField, '用户名'), 'ops');
    await tester.tap(find.widgetWithText(AppSelectField<AuthType>, '认证方式'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('私钥').last);
    await tester.pumpAndSettle();

    final generateButton = find.byKey(const ValueKey('generate-private-key'));
    expect(generateButton, findsOneWidget);
    final pasteBounds = tester.getRect(
      find.byKey(const ValueKey('paste-private-key')),
    );
    final importBounds = tester.getRect(
      find.byKey(const ValueKey('import-private-key')),
    );
    final generateBounds = tester.getRect(generateButton);
    expect(importBounds.top, pasteBounds.top);
    expect(
      importBounds.left - pasteBounds.right,
      closeTo(pasteBounds.left - generateBounds.right, 0.5),
    );
    await tester.tap(generateButton);
    await tester.pumpAndSettle();

    expect(find.text('生成 SSH 密钥对'), findsOneWidget);
    expect(
      tester
          .widget<AppTextFormField>(
            find.byKey(const ValueKey('ssh-keygen-comment')),
          )
          .controller
          .text,
      'ops@pagashell',
    );
    await tester.tap(find.byKey(const ValueKey('ssh-keygen-submit')));
    await tester.pumpAndSettle();

    // 公钥预览卡片展示指纹与 OpenSSH 公钥，不展示私钥。
    expect(
      find.byKey(const ValueKey('identity-public-key-card')),
      findsOneWidget,
    );
    expect(find.text('SHA256:GeneratedFingerprint123456'), findsOneWidget);
    expect(keyGenerator.deriveCalls, 0);
    expect(
      find.textContaining('AAAAC3NzaC1lZDI1NTE5AAAAIGenKey ops@pagashell'),
      findsOneWidget,
    );
    expect(find.textContaining('SECRET-PRIVATE-KEY-MATERIAL'), findsNothing);

    // 复制公钥
    await tester.ensureVisible(find.byKey(const ValueKey('copy-public-key')));
    await tester.tap(find.byKey(const ValueKey('copy-public-key')));
    await tester.pump();
    expect(
      copiedText,
      'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIGenKey ops@pagashell',
    );

    // 导出公钥 .pub
    await tester.ensureVisible(find.byKey(const ValueKey('export-public-key')));
    await tester.tap(find.byKey(const ValueKey('export-public-key')));
    await tester.pumpAndSettle();
    expect(exportedFileName, 'prod-key.pub');
    expect(
      utf8.decode(exportedBytes!),
      'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIGenKey ops@pagashell\n',
    );

    // 保存凭证后，密文保存在钥匙串中。
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(find.byType(AppDialog), findsNothing);
    final saved = (await identitiesRepo.getAll()).single;
    final creds = await identityController.credentialsOf(saved);
    expect(saved.name, 'prod-key');
    expect(creds?.privateKey, _FakeKeyGenerator.samplePrivateKey.trim());

    // 清理通知定时器。
    await tester.pump(const Duration(seconds: 6));
    await tester.pumpAndSettle();
  });

  testWidgets('公钥预览只接受当前请求，光标变化不重算，清空后丢弃迟到的错误', (tester) async {
    await mountAndOpen(
      tester,
      (context) =>
          () => unawaited(showIdentityEditDialog(context)),
    );
    await tester.tap(find.widgetWithText(AppSelectField<AuthType>, '认证方式'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('私钥').last);
    await tester.pumpAndSettle();
    final field = tester.widget<PrivateKeyFields>(
      find.byType(PrivateKeyFields),
    );
    const delay = Duration(milliseconds: 200);
    final first = keyGenerator.deriveGate = Completer<void>();
    field.privateKey.text = 'old';
    await tester.pump(delay);
    final last = keyGenerator.deriveGate = Completer<void>();
    field.privateKey.text = 'replacement';
    await tester.pump(delay);
    expect(keyGenerator.deriveCalls, 2);
    last.complete();
    await tester.pumpAndSettle();
    first.complete();
    await tester.pumpAndSettle();
    expect(find.text('SHA256:ReplacedFingerprint999'), findsOneWidget);
    field.privateKey.selection = const TextSelection.collapsed(offset: 2);
    await tester.pump(delay);
    expect(keyGenerator.deriveCalls, 2);
    final pending = keyGenerator.deriveGate = Completer<void>();
    field.passphrase.text = 'changed';
    await tester.pump(delay);
    expect(keyGenerator.deriveCalls, 3);
    field.privateKey.clear();
    pending.completeError(const SshEngineException('stale'));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('identity-public-key-card')),
      findsNothing,
    );
    expect(find.text('stale'), findsNothing);
    expect(find.text('正在解析公钥…'), findsNothing);
  });

  testWidgets('编辑已有 SSH 私钥凭证不显示公钥信息，仍可替换并保存私钥', (tester) async {
    final saved = await identityController.saveWithPrivateKey(
      name: 'rotatable-key',
      username: 'dev',
      privateKey: 'stored-private-key',
    );
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      return call.method == 'Clipboard.getData'
          ? {'text': 'replacement-private-key'}
          : null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );

    await mountAndOpen(
      tester,
      (context) =>
          () => unawaited(showIdentityEditDialog(context, identity: saved)),
    );

    final publicKeyCard = find.byKey(
      const ValueKey('identity-public-key-card'),
    );
    expect(find.text('编辑凭证'), findsOneWidget);
    expect(publicKeyCard, findsNothing);
    final exportButton = find.byKey(const ValueKey('export-private-key'));
    final importButton = find.byKey(const ValueKey('import-private-key'));
    final pasteButton = find.byKey(const ValueKey('paste-private-key'));
    final exportBounds = tester.getRect(exportButton);
    for (final key in [
      'generate-private-key',
      'import-private-key',
      'paste-private-key',
    ]) {
      final button = find.byKey(ValueKey(key));
      expect(button.hitTestable(), findsOneWidget);
      expect(tester.getCenter(button).dy, closeTo(exportBounds.center.dy, 0.5));
    }
    final importBounds = tester.getRect(importButton);
    expect(
      importBounds.left - tester.getRect(pasteButton).right,
      closeTo(exportBounds.left - importBounds.right, 0.5),
    );

    tester.view.physicalSize = const Size(440, 900);
    await tester.pumpAndSettle();
    expect(
      tester.getCenter(importButton).dy,
      tester.getCenter(exportButton).dy,
    );
    expect(
      tester.getCenter(pasteButton).dy,
      lessThan(tester.getCenter(importButton).dy),
    );
    expect(tester.takeException(), isNull);

    await tester.tap(pasteButton);
    await tester.pump(const Duration(milliseconds: 250));
    await tester.pumpAndSettle();

    expect(publicKeyCard, findsNothing);
    expect(keyGenerator.deriveCalls, 0);

    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(find.byType(AppDialog), findsNothing);
    final updated = (await identitiesRepo.getAll()).single;
    expect(updated.id, saved.id);
    final credentials = await identityController.credentialsOf(updated);
    expect(credentials?.privateKey, 'replacement-private-key');
  });

  testWidgets('英文凭证的私钥操作换行后仍靠左，密钥生成文案完整翻译', (tester) async {
    final saved = await identityController.saveWithPrivateKey(
      name: 'english-key',
      username: 'ops',
      privateKey: 'stored-private-key',
    );
    await mountAndOpen(
      tester,
      locale: AppTranslations.englishLocale,
      (context) =>
          () => unawaited(showIdentityEditDialog(context, identity: saved)),
    );

    expect(find.text('Edit credential'), findsOneWidget);
    final generateButton = find.byKey(const ValueKey('generate-private-key'));
    final firstButton = tester.getRect(generateButton);
    var previous = firstButton;
    var wrapped = false;
    for (final action in ['paste', 'import', 'export']) {
      final button = tester.getRect(
        find.byKey(ValueKey('$action-private-key')),
      );
      if (button.top > previous.top + 0.5) {
        wrapped = true;
        expect(button.left, closeTo(firstButton.left, 0.5));
      }
      previous = button;
    }
    expect(wrapped, isTrue);

    await tester.tap(generateButton);
    await tester.pumpAndSettle();
    expect(find.text('Generate SSH key pair'), findsOneWidget);
    expect(find.text('Key algorithm'), findsOneWidget);
    expect(find.text('Ed25519 (Recommended)'), findsOneWidget);
    expect(find.text('Confirm passphrase'), findsOneWidget);
    expect(find.text('Generate'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
