import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:pagashell/application/settings/app_password_controller.dart';
import 'package:pagashell/infrastructure/vault/in_memory_secret_store.dart';
import 'package:pagashell/presentation/localization/app_translations.dart';
import 'package:pagashell/presentation/settings/app_password.dart';

import 'support/shadcn_test_app.dart';

class _Store extends InMemorySecretStore {
  bool fail = false;
  int readCount = 0;
  Completer<String?>? pendingRead;

  @override
  Future<String?> read(String ref) {
    readCount++;
    if (pendingRead case final pending?) {
      return pending.future;
    }
    if (fail) throw StateError('unavailable');
    return super.read(ref);
  }
}

AppPasswordController _controller(_Store store) => AppPasswordController(
  store: store,
  derive: ({required password}) async => password == 'first' ? 'a' : 'b',
  verify: ({required password, required verifier}) async =>
      password == (verifier == 'a' ? 'first' : 'second'),
);

void main() {
  tearDown(Get.reset);
  test(
    'default off, change and disable both require the current password',
    () async {
      final store = _Store();
      final controller = _controller(store);
      expect(await controller.requiresUnlock(), isFalse);
      expect(
        await controller.change(current: '', replacement: 'first'),
        isTrue,
      );
      final restarted = _controller(store);
      expect(await restarted.requiresUnlock(), isTrue);
      expect(
        await restarted.change(current: 'wrong', replacement: null),
        isFalse,
      );
      expect(
        await restarted.change(current: 'wrong', replacement: 'second'),
        isFalse,
      );
      expect(await restarted.unlock('first'), isTrue);
      expect(
        await restarted.change(current: 'first', replacement: 'second'),
        isTrue,
      );
      expect(await controller.unlock('first'), isFalse);
      expect(
        await controller.change(current: 'second', replacement: null),
        isTrue,
      );
      expect(await restarted.requiresUnlock(), isFalse);
    },
  );

  testWidgets(
    'startup does not mount the workspace on store failure or incorrect password',
    (tester) async {
      await tester.runAsync(AppTranslations.load);
      final store = _Store();
      final controller = _controller(store);
      await controller.change(current: '', replacement: 'first');
      store.fail = true;
      var starts = 0;
      await tester.pumpWidget(
        AppPasswordGate(
          controller: controller,
          child: Builder(
            builder: (_) {
              starts++;
              return const SizedBox();
            },
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(starts, 0);
      store.fail = false;
      await tester.tap(find.text('重试'.tr));
      await tester.pumpAndSettle();
      for (final input in ['wrong', 'first']) {
        expect(starts, 0);
        await tester.enterText(find.byType(EditableText), input);
        await tester.tap(find.text('解锁'.tr));
        await tester.pumpAndSettle();
      }
      expect(starts, 1);
    },
  );

  testWidgets('security settings validate confirmation and save the password', (
    tester,
  ) async {
    final controller = Get.put(_controller(_Store()));
    await tester.pumpWidget(const ShadcnTestApp(home: AppPasswordSection()));
    await tester.tap(find.text('启用主密码'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(EditableText).first, 'first');
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(find.text('两次输入的主密码不一致'), findsOneWidget);
    await tester.enterText(find.byType(EditableText).last, 'first');
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(controller.enabled.value, isTrue);
    expect(find.text('停用主密码'), findsOneWidget);
  });

  testWidgets(
    'preResolvedUnlocked mounts child on frame 0 without re-reading store',
    (tester) async {
      final store = _Store();
      final controller = _controller(store);
      var starts = 0;
      await tester.pumpWidget(
        AppPasswordGate(
          controller: controller,
          preResolvedUnlocked: true,
          child: Builder(
            builder: (_) {
              starts++;
              return const SizedBox();
            },
          ),
        ),
      );
      expect(starts, 1);
      expect(store.readCount, 0);
    },
  );

  testWidgets('initialRequiresUnlock reuses in-flight check cleanly', (
    tester,
  ) async {
    await tester.runAsync(AppTranslations.load);
    final store = _Store()..pendingRead = Completer<String?>();
    final controller = _controller(store);
    final initialCheck = controller.requiresUnlock();
    var starts = 0;
    await tester.pumpWidget(
      AppPasswordGate(
        controller: controller,
        initialRequiresUnlock: initialCheck,
        child: Builder(
          builder: (_) {
            starts++;
            return const SizedBox();
          },
        ),
      ),
    );
    expect(starts, 0);
    expect(store.readCount, 1);

    store.pendingRead!.complete('a');
    await tester.pumpAndSettle();
    expect(starts, 0);
    expect(store.readCount, 1);
    expect(find.text('解锁'.tr), findsOneWidget);
  });
}
