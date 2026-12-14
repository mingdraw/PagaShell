import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:integration_test/integration_test.dart';
import 'package:pagashell/app.dart';
import 'package:pagashell/application/hosts/host_controller.dart';
import 'package:pagashell/application/session/recording_library.dart';
import 'package:pagashell/application/session/session.dart';
import 'package:pagashell/application/session/session_controller.dart';
import 'package:pagashell/application/settings/app_password_controller.dart';
import 'package:pagashell/infrastructure/db/app_database.dart';
import 'package:pagashell/infrastructure/db/drift_settings_repository.dart';
import 'package:pagashell/infrastructure/terminal/rust_local_terminal_engine.dart';
import 'package:pagashell/infrastructure/terminal/rust_terminal_recording.dart';
import 'package:pagashell/infrastructure/vault/in_memory_secret_store.dart';
import 'package:pagashell/presentation/hosts/host_edit_dialog.dart';
import 'package:pagashell/presentation/settings/app_password.dart';
import 'package:pagashell/src/rust/api/app_password.dart' as native;
import 'package:pagashell/src/rust/frb_generated.dart';
import 'package:pagashell/terminal/core.dart';

import '../test/support/in_memory_binding.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(RustLib.init);
  tearDown(Get.reset);

  testWidgets('Argon2id 解锁后保存并连接回环 Telnet 服务，录制并在独立内核回放', (tester) async {
    final password = AppPasswordController(
      store: InMemorySecretStore(),
      derive: native.createAppPassword,
      verify: native.verifyAppPassword,
    );
    const key = '测试口令-password';
    expect(await password.change(current: '', replacement: key), isTrue);
    expect(await password.unlock('incorrect'), isFalse);
    const player = RustTerminalPlaybackEngine();
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    final directory = await Directory.systemTemp.createTemp('paga-cast-');
    addTearDown(() => directory.delete(recursive: true));
    final library = RecordingLibrary(
      DriftSettingsRepository(db),
      player,
      () async => directory.path,
    );
    await tester.pumpWidget(
      AppPasswordGate(
        controller: password,
        child: PagaShellApp(
          binding: InMemoryBinding(
            localTerminalEngine: const RustLocalTerminalEngine(),
            recordingsLibrary: library,
          ),
        ),
      ),
    );
    Future<void> waitFor(bool Function() predicate) async {
      final timeout = Stopwatch()..start();
      while (!predicate() && timeout.elapsed < const Duration(seconds: 12)) {
        await tester.pump(const Duration(milliseconds: 35));
      }
      expect(predicate(), isTrue);
    }

    await waitFor(() => find.byType(EditableText).evaluate().isNotEmpty);
    expect(Get.isRegistered<SessionController>(), isFalse);
    await tester.enterText(find.byType(EditableText), key);
    await tester.tap(find.text('解锁'.tr));
    final local = find.byKey(const ValueKey('open-local-terminal'));
    await waitFor(() => local.evaluate().isNotEmpty);
    await tester.pumpAndSettle();
    final sessions = Get.find<SessionController>();
    addTearDown(sessions.closeAll);
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(server.close);
    final accepted = server.first;
    unawaited(showHostEditDialog(tester.element(local)));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Telnet'));
    await tester.pumpAndSettle();
    final dialog = find.byType(HostEditDialog);
    final fields = find.descendant(
      of: dialog,
      matching: find.byType(EditableText),
    );
    await tester.enterText(fields.at(1), '127.0.0.1');
    await tester.enterText(fields.at(2), server.port.toString());
    await tester.tap(find.byKey(const ValueKey('host-save-connect')));
    await waitFor(() => sessions.activeSession?.phase == SessionPhase.ready);
    final socket = await accepted.timeout(const Duration(seconds: 4));
    addTearDown(socket.destroy);
    final session = sessions.activeSession!;
    expect(session.kind, SessionKind.terminal);
    expect(
      (await Get.find<HostController>().findSaved(session.host.id))?.port,
      server.port,
    );
    expect(session.isTelnet, isTrue);
    await waitFor(
      () => find.byKey(const ValueKey('terminal-record')).evaluate().isNotEmpty,
    );
    await tester.tap(find.byKey(const ValueKey('terminal-record')));
    await waitFor(() => find.text('开始录制'.tr).evaluate().isNotEmpty);
    await tester.pumpAndSettle();
    await tester.tap(find.text('开始录制'.tr));
    await waitFor(() => library.entries.isNotEmpty);
    final path = library.entries.single.path;
    expect(File(path).parent.path, directory.path);
    expect(library.isActive(path), isTrue);
    socket.add([255, 251, 1, ...utf8.encode('\x1b[32m中文 Telnet\x1b[0m\r\n')]);
    await socket.flush();
    await waitFor(
      () => session.terminal!.buffer.getText().contains('中文 Telnet'),
    );
    session.terminal!.textInput('unseen-input\r');
    final received = <int>[];
    final input = Completer<void>();
    socket.listen((data) {
      received.addAll(data);
      if (!input.isCompleted && received.length >= 17) input.complete();
    });
    await input.future.timeout(const Duration(seconds: 4));
    expect(received, [255, 253, 1, ...utf8.encode('unseen-input\r\n')]);
    await sessions.stopRecording(session.id);
    expect(library.isActive(path), isFalse);
    await sessions.close(session.id);
    expect(await File(path).readAsString(), isNot(contains('unseen-input')));
    final replay = await player.openRecording(path);
    addTearDown(replay.dispose);
    final terminal = Terminal();
    addTearDown(terminal.dispose);
    terminal.applyFrame((await replay.render(replay.duration, restart: true))!);
    expect(terminal.buffer.getText(), contains('中文 Telnet'));
    final external = File.fromUri(directory.uri.resolve('third-party.cast'));
    await external.writeAsString('invalid');
    await expectLater(library.open(external.path), throwsA(anything));
    expect(library.entries, hasLength(1));
    await external.writeAsString(
      '{"version":2,"width":80,"height":24,"title":"Example"}\n'
      '[0.1,"o","external playback"]\n',
    );
    final imported = await library.open(external.path);
    addTearDown(imported.dispose);
    expect(library.entries.first.external, isTrue);
    expect(library.entries, hasLength(2));
    await external.delete();
    sessions.openRecordings();
    final play = find.byKey(ValueKey('play-$path'));
    await waitFor(() => play.evaluate().isNotEmpty);
    await waitFor(() => find.text('录制文件已不存在'.tr).evaluate().isNotEmpty);
    await tester.tap(find.byKey(ValueKey('manage-$path')));
    final delete = find.text('删除文件'.tr);
    await waitFor(() => delete.hitTestable().evaluate().isNotEmpty);
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(delete);
    final confirmation = find.text('永久删除录制文件？'.tr);
    await waitFor(() => confirmation.evaluate().isNotEmpty);
    final cancel = find.text('取消'.tr);
    await waitFor(() => cancel.hitTestable().evaluate().isNotEmpty);
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(cancel);
    await waitFor(
      () =>
          confirmation.evaluate().isEmpty &&
          play.hitTestable().evaluate().isNotEmpty,
    );
    expect(library.entries, hasLength(2));
    await tester.tap(play);
    await waitFor(() => find.text('重新播放'.tr).evaluate().isNotEmpty);
    expect(sessions.activeSession?.kind, SessionKind.recordings);
  });
}
