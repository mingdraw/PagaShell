import 'dart:async';

import 'package:file_drop/file_drop.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:pagashell/application/session/session.dart';
import 'package:pagashell/application/settings/settings_controller.dart';
import 'package:pagashell/application/sftp/local_file_controller.dart';
import 'package:pagashell/application/sftp/sftp_controller.dart';
import 'package:pagashell/application/transfer/transfer_controller.dart';
import 'package:pagashell/domain/entities/file_entry.dart';
import 'package:pagashell/domain/entities/host.dart';
import 'package:pagashell/domain/entities/local_file_entry.dart';
import 'package:pagashell/domain/ssh/ssh_engine.dart';
import 'package:pagashell/presentation/components/app_dialog.dart';
import 'package:pagashell/presentation/components/app_list_row.dart';
import 'package:pagashell/presentation/components/app_text_form_field.dart';
import 'package:pagashell/presentation/sftp/file_browser_pane.dart';
import 'package:pagashell/presentation/sftp/sftp_panel.dart';
import 'package:pagashell/presentation/theme/app_theme.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import 'support/fake_sftp_session.dart';
import 'support/in_memory_local_file_repository.dart';
import 'support/in_memory_settings_repository.dart';
import 'support/native_file_drop.dart';
import 'support/shadcn_test_app.dart';

SftpDirEntry _file(String name, int size) =>
    SftpDirEntry(name: name, isDir: false, size: size);

class _TargetSession extends FakeSftpSession implements TransferTargetSource {
  final targets = <String, bool>{};
  final checked = <String>[];

  @override
  Future<bool?> targetIsDir(String path) async {
    checked.add(path);
    return targets[path];
  }
}

class _SnapshotSession extends _TargetSession {
  int reads = 0;
  Completer<void>? gate;

  @override
  Future<List<SftpDirEntry>> listDir(String path) async {
    reads++;
    final snapshot = await super.listDir(path);
    await gate?.future;
    return snapshot;
  }
}

class _SnapshotLocal extends InMemoryLocalFileRepository
    implements TransferTargetSource {
  int reads = 0;
  Completer<void>? gate;

  @override
  Future<bool?> targetIsDir(String path) async => null;

  @override
  Future<List<LocalFileEntry>> listDirectory(String path) async {
    reads++;
    final pending = gate;
    gate = null;
    final snapshot = await super.listDirectory(path);
    await pending?.future;
    return snapshot;
  }
}

class _PendingUploadSession extends FakeSftpSession {
  _PendingUploadSession({required super.localFiles});
  final progress = StreamController<SftpTransferProgress>();

  void disposeUpload() => unawaited(progress.close());

  @override
  Stream<SftpTransferProgress> upload(String localPath, String remotePath) {
    uploads.add((localPath, remotePath));
    return progress.stream;
  }
}

class _RetryUploadSession extends FakeSftpSession {
  _RetryUploadSession({required super.localFiles});
  final attempts = <StreamController<SftpTransferProgress>>[];

  void disposeUploads() {
    for (final attempt in attempts) {
      unawaited(attempt.close());
    }
  }

  @override
  Stream<SftpTransferProgress> upload(String localPath, String remotePath) {
    uploads.add((localPath, remotePath));
    final attempt = StreamController<SftpTransferProgress>();
    attempts.add(attempt);
    return attempt.stream;
  }
}

class _TrackingDeleteSession extends FakeSftpSession {
  _TrackingDeleteSession({required super.localFiles});

  final removedKinds = <(String, bool)>[];

  @override
  Future<void> remove(String path, {required bool isDir}) async {
    removedKinds.add((path, isDir));
    await super.remove(path, isDir: isDir);
  }
}

class _DeniedMkdirSession extends FakeSftpSession {
  @override
  Future<void> createDir(String path) async =>
      throw const SshEngineException('远程目录不可写');
}

class _PermissionSession extends FakeSftpSession
    implements SftpPermissionsSource {
  final changes = <(String, int)>[];
  @override
  Future<void> changeMode(String path, int mode) async =>
      changes.add((path, mode));
}

void main() {
  tearDown(Get.reset);

  const host = Host(id: 'h1', name: 'web-01', hostname: '10.0.0.5');

  Future<FakeSftpSession> pumpPanel(
    WidgetTester tester, {
    InMemoryLocalFileRepository? files,
    LocalDirectoryPicker directoryPicker = getDirectoryPath,
    shadcn.ThemeData? theme,
    Locale? locale,
    bool active = true,
    FakeSftpSession? sshEngine,
    Host? service,
  }) async {
    Get.put(TransferController());
    final localFiles = files ?? InMemoryLocalFileRepository();
    final engine = sshEngine ?? FakeSftpSession(localFiles: localFiles);
    final session = Session(
      id: service == null ? 's1' : 'sftp-${service.id}',
      host: service ?? host,
      phase: SessionPhase.ready,
      engineSession: engine,
    );
    await tester.pumpWidget(
      ShadcnTestApp(
        theme: theme,
        locale: locale,
        home: shadcn.Scaffold(
          child: SftpPanel(
            session: session,
            localFiles: localFiles,
            directoryPicker: directoryPicker,
            active: active,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    return engine;
  }

  Finder pane(String side) => find.byKey(ValueKey('sftp-$side-pane'));
  FileBrowserPane browserPane(WidgetTester tester, FileBrowserSide side) =>
      tester
          .widgetList<FileBrowserPane>(find.byType(FileBrowserPane))
          .singleWhere((pane) => pane.side == side);
  Finder mkdirButton(String side) =>
      find.byKey(ValueKey('sftp-$side-new-folder'));

  Finder editPath(String side) => find.byKey(ValueKey('sftp-$side-edit-path'));
  Finder pathInput(String side) =>
      find.byKey(ValueKey('sftp-$side-path-input'));
  Finder recentDirectories(String side) =>
      find.byKey(ValueKey('sftp-$side-recent-directories'));

  Future<void> submitPath(WidgetTester tester, String side, String path) async {
    if (pathInput(side).evaluate().isEmpty) {
      await tester.tap(editPath(side));
      await tester.pumpAndSettle();
    }
    await tester.enterText(pathInput(side), path);
    await tester.tap(find.byKey(ValueKey('sftp-$side-path-submit')));
    await tester.pumpAndSettle();
  }

  SettingsController registerSettings() =>
      Get.put(SettingsController(repository: InMemorySettingsRepository()));

  Finder pathSegment(String side, String path) => find.descendant(
    of: pane(side),
    matching: find.byKey(ValueKey('sftp-path-segment-$path')),
  );

  Finder fileIn(String side, String name) =>
      find.descendant(of: pane(side), matching: find.text(name));

  String controllerTag(WidgetTester tester) {
    final finder = find.byType(SftpPanel);
    final panel = tester.widget<SftpPanel>(finder);
    return 'sftp-${panel.session.id}-${identityHashCode(tester.state(finder))}';
  }

  LocalFileController localController(WidgetTester tester) =>
      Get.find<LocalFileController>(tag: controllerTag(tester));

  SftpController remoteController(WidgetTester tester) =>
      Get.find<SftpController>(tag: controllerTag(tester));

  Future<void> openLocalDownloads(WidgetTester tester) async {
    await tester.tap(fileIn('local', 'downloads'));
    await tester.pump(const Duration(milliseconds: 80));
    await tester.tap(fileIn('local', 'downloads'));
    await tester.pumpAndSettle();
  }

  testWidgets('远程权限八进制与复选框联动，软链接没有权限修改入口', (tester) async {
    final engine = _PermissionSession();
    engine.fs['/home/test'] = const [
      SftpDirEntry(
        name: 'script.sh',
        isDir: false,
        size: 42,
        permissions: 0x1a4,
      ),
      SftpDirEntry(
        name: 'shortcut',
        isDir: false,
        size: 42,
        permissions: 0x1ff,
        isSymlink: true,
        symlinkTarget: 'script.sh',
      ),
    ];
    await pumpPanel(tester, sshEngine: engine);
    Future<void> menu(String name) async {
      final click = await tester.startGesture(
        tester.getCenter(fileIn('remote', name)),
        kind: PointerDeviceKind.mouse,
        buttons: kSecondaryMouseButton,
      );
      await click.up();
      await tester.pumpAndSettle();
    }

    await menu('shortcut');
    expect(find.text('权限设置…'), findsNothing);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    await menu('script.sh');
    await tester.tap(find.text('权限设置…'));
    await tester.pumpAndSettle();
    final input = find.byKey(const ValueKey('sftp-mode-input'));
    String text() => tester.widget<AppTextFormField>(input).controller.text;
    expect(text(), '0644');
    await tester.tap(find.byKey(const ValueKey('sftp-permission-6-x')));
    await tester.pumpAndSettle();
    expect(text(), '0744');
    await tester.enterText(input, '0750');
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<shadcn.Checkbox>(
            find.byKey(const ValueKey('sftp-permission-3-x')),
          )
          .state,
      shadcn.CheckboxState.checked,
    );
    await tester.tap(find.byKey(const ValueKey('sftp-save-mode')));
    await tester.pumpAndSettle();
    expect(engine.changes, [('/home/test/script.sh', 488)]);
  });

  testWidgets('取消路径编辑后，点击另一侧标题可以继续使用同一个路径快捷键', (tester) async {
    await pumpPanel(tester);

    Future<void> openPath(String side, String path) async {
      await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyL);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
      await tester.pumpAndSettle();
      expect(pathInput(side), findsOneWidget);
      final field = tester.widget<shadcn.TextField>(pathInput(side));
      expect(field.focusNode!.hasFocus, isTrue);
      final controller = field.controller!;
      expect(controller.selection.textInside(controller.text), path);
      expect(pathInput(side == 'local' ? 'remote' : 'local'), findsNothing);
    }

    await tester.tap(
      fileIn('local', 'upload.txt'),
      kind: PointerDeviceKind.mouse,
    );
    await tester.pumpAndSettle();
    await openPath('local', '/local');
    await tester.tap(find.byKey(const ValueKey('sftp-local-path-cancel')));
    await tester.pumpAndSettle();

    await tester.tap(find.text('远程文件'), kind: PointerDeviceKind.mouse);
    await tester.pumpAndSettle();
    await openPath('remote', '/home/test');
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();

    await tester.tap(find.text('本地文件'), kind: PointerDeviceKind.mouse);
    await tester.pumpAndSettle();
    await openPath('local', '/local');

    await tester.tap(find.text('远程文件'), kind: PointerDeviceKind.mouse);
    await tester.pumpAndSettle();
    expect(pathInput('local'), findsNothing);
    await openPath('remote', '/home/test');
  });

  testWidgets('远程历史只显示已记录的目录，筛选框聚焦也可用快捷键选中路径', (tester) async {
    await pumpPanel(tester);
    final recent = recentDirectories('remote');
    final edit = editPath('remote');
    expect(edit.hitTestable(), findsOneWidget);
    expect(
      find.descendant(of: edit, matching: findAppIcon(AppIcons.pencil)),
      findsOneWidget,
    );
    expect(
      find.descendant(of: edit, matching: find.byType(Text)),
      findsNothing,
    );
    expect(
      find.descendant(of: recent, matching: find.text('最近目录')),
      findsOneWidget,
    );
    await tester.tap(recent);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    expect(find.text('暂无最近目录'), findsOneWidget);
    expect(find.text('输入路径'), findsNothing);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    await tester.tap(fileIn('remote', 'logs'));
    await tester.pump(const Duration(milliseconds: 80));
    await tester.tap(fileIn('remote', 'logs'));
    await tester.pumpAndSettle();
    expect(fileIn('remote', 'app.log'), findsOneWidget);
    expect(remoteController(tester).recentDirectories, isEmpty);
    await tester.tap(find.byKey(const ValueKey('sftp-remote-filter-toggle')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('sftp-remote-filter')), findsOneWidget);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyL);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pumpAndSettle();
    final field = tester.widget<shadcn.TextField>(pathInput('remote'));
    expect(
      field.controller!.selection.textInside(field.controller!.text),
      '/home/test/logs',
    );
    await submitPath(tester, 'remote', '/home/test');
    expect(remoteController(tester).recentDirectories, ['/home/test']);
    await tester.tap(fileIn('remote', 'logs'));
    await tester.pump(const Duration(milliseconds: 80));
    await tester.tap(fileIn('remote', 'logs'));
    await tester.pumpAndSettle();
    await tester.tap(recent);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    await tester.tap(find.text('/home/test'));
    await tester.pumpAndSettle();
    expect(fileIn('remote', 'readme.txt'), findsOneWidget);
    expect(remoteController(tester).recentDirectories, ['/home/test']);
  });

  testWidgets('手动打开的本地目录可在其他服务选用，远程历史各自独立', (tester) async {
    final settings = registerSettings();
    final files = InMemoryLocalFileRepository();
    await pumpPanel(tester, files: files);
    await openLocalDownloads(tester);
    await tester.tap(pathSegment('local', '/local'));
    await tester.pumpAndSettle();
    expect(settings.recentLocalDirectories, isEmpty);
    await submitPath(tester, 'local', '/missing');
    expect(settings.recentLocalDirectories, isEmpty);
    await submitPath(tester, 'local', '/local/downloads');
    await submitPath(tester, 'remote', '/home/test/logs');
    expect(settings.recentLocalDirectories, ['/local/downloads']);
    expect(remoteController(tester).recentDirectories, ['/home/test/logs']);

    await pumpPanel(
      tester,
      files: files,
      service: const Host(id: 'other', name: 'web-02', hostname: '10.0.0.6'),
    );
    expect(localController(tester).cwd.value, '/local');
    expect(remoteController(tester).recentDirectories, isEmpty);
    await tester.tap(recentDirectories('local'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    await tester.tap(find.text('/local/downloads'));
    await tester.pumpAndSettle();
    expect(localController(tester).cwd.value, '/local/downloads');
    expect(settings.recentLocalDirectories, ['/local/downloads']);
  });

  Set<String> selectedPaths(String side) => find
      .descendant(of: pane(side), matching: find.byType(AppSurfaceAction))
      .evaluate()
      .map((element) => element.widget as AppSurfaceAction)
      .where((row) => row.selected)
      .map((row) => (row.key! as ValueKey<String>).value)
      .toSet();

  Future<void> selectFile(WidgetTester tester, String side, String name) async {
    await tester.tap(fileIn(side, name));
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pumpAndSettle();
  }

  Future<void> pumpUntil(WidgetTester tester, bool Function() ready) async {
    for (var index = 0; index < 100 && !ready(); index++) {
      await tester.pump(const Duration(milliseconds: 20));
    }
    expect(ready(), isTrue, reason: '等待文件夹传输异步步骤完成');
    await tester.pump();
  }

  Future<void> dragFile(
    WidgetTester tester,
    Finder source,
    Offset target,
  ) async {
    final gesture = await tester.startGesture(tester.getCenter(source));
    await gesture.moveBy(const Offset(15, 0));
    await tester.pump();
    await gesture.moveTo(target);
    await tester.pump();
    await gesture.up();
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  }

  testWidgets('外部多文件拖到远程空白区上传到当前目录并刷新列表', (tester) async {
    final files = InMemoryLocalFileRepository()
      ..fs['/external'] = []
      ..putFile('/external/100% + 中文.txt', 10)
      ..putFile('/external/.hidden.txt', 20);
    final engine = await pumpPanel(tester, files: files);
    await nativeFileDrop(
      tester,
      tester.getBottomRight(pane('remote')) - const Offset(20, 30),
      [
        {'path': '/external/100% + 中文.txt', 'isDirectory': false},
        {'path': '/external/.hidden.txt', 'isDirectory': false},
        {'path': '/external/.hidden.txt', 'isDirectory': false},
      ],
    );
    expect(engine.uploads, [
      ('/external/100% + 中文.txt', '/home/test/100% + 中文.txt'),
      ('/external/.hidden.txt', '/home/test/.hidden.txt'),
    ]);
    expect(fileIn('remote', '100% + 中文.txt'), findsOneWidget);
    expect(fileIn('remote', '.hidden.txt'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('拖入路径文本或网页链接不会高亮远程面板或上传文件', (tester) async {
    final files = InMemoryLocalFileRepository()
      ..fs['/external'] = []
      ..putFile('/external/a.txt', 10);
    final engine = await pumpPanel(tester, files: files);
    final remote = pane('remote');
    final decoration = tester.widget<Container>(remote).decoration;
    await nativeFileDrop(
      tester,
      tester.getBottomRight(remote) - const Offset(20, 30),
      [
        {
          'kind': 'string',
          'mimeType': 'text/plain',
          'value': '/external/a.txt',
        },
        {
          'kind': 'string',
          'mimeType': 'text/uri-list',
          'value': 'https://example.com/',
        },
      ],
      beforeDrop: () async {
        expect(tester.widget<Container>(remote).decoration, decoration);
      },
    );
    expect(engine.uploads, isEmpty);
    expect(Get.find<TransferController>().tasks, isEmpty);
    expect(find.text('无法读取拖入的文件，请检查访问权限'), findsNothing);
  });

  testWidgets('混合拖入时跳过文本、网址和相对路径，继续上传本地文件', (tester) async {
    final files = InMemoryLocalFileRepository()
      ..fs['/external'] = []
      ..putFile('/external/a.txt', 10)
      ..putFile('/external/b.txt', 20);
    final engine = await pumpPanel(tester, files: files);
    await nativeFileDrop(tester, tester.getCenter(pane('remote')), [
      {'kind': 'string', 'mimeType': 'text/plain', 'value': '/external/a.txt'},
      {
        'kind': 'string',
        'mimeType': 'text/uri-list',
        'value': 'https://example.com/',
      },
      {'path': 'relative.txt', 'isDirectory': false},
      {'path': '/external/b.txt', 'isDirectory': false},
    ]);
    expect(engine.uploads, [('/external/b.txt', '/home/test/b.txt')]);
    expect(find.text('无法读取拖入的文件，请检查访问权限'), findsNothing);
  });

  testWidgets('外部文件和文件夹拖到远程文件夹行，递归上传且保留空目录', (tester) async {
    final files = InMemoryLocalFileRepository()
      ..fs['/external'] = []
      ..putFile('/external/a.txt', 10);
    await files.createDirectory('/external/folder');
    await files.createDirectory('/external/folder/empty');
    files.putFile('/external/folder/nested.txt', 20);
    final engine = await pumpPanel(tester, files: files);
    await nativeFileDrop(tester, tester.getCenter(fileIn('remote', 'logs')), [
      {'path': '/external/folder', 'isDirectory': true},
      {'path': '/external/a.txt', 'isDirectory': false},
    ]);
    expect(engine.uploads, [
      ('/external/folder/nested.txt', '/home/test/logs/folder/nested.txt'),
      ('/external/a.txt', '/home/test/logs/a.txt'),
    ]);
    expect(engine.fs['/home/test/logs/folder/empty'], isEmpty);
    final tasks = Get.find<TransferController>().tasks;
    expect(tasks, hasLength(2));
    expect(tasks.last.isDirectory, isTrue);
    expect(tasks.last.currentPath.value, '/external/folder/nested.txt');
    expect(find.byKey(const ValueKey('sftp-path-/home/test')), findsOneWidget);
    expect(fileIn('remote', 'a.txt'), findsNothing);
    expect(tester.takeException(), isNull);
    await tester.pump(const Duration(seconds: 6));
    await tester.pumpAndSettle();
  });

  testWidgets('外部多文件同名冲突复用跳过及后续相同操作规则', (tester) async {
    final files = InMemoryLocalFileRepository()
      ..fs['/external'] = []
      ..putFile('/external/a.txt', 10)
      ..putFile('/external/b.txt', 20)
      ..putFile('/external/new.txt', 30);
    final engine = await pumpPanel(tester, files: files);
    engine.fs['/home/test']!.addAll([_file('a.txt', 1), _file('b.txt', 2)]);
    await nativeFileDrop(
      tester,
      tester.getBottomRight(pane('remote')) - const Offset(20, 30),
      [
        {'path': '/external/a.txt', 'isDirectory': false},
        {'path': '/external/b.txt', 'isDirectory': false},
        {'path': '/external/new.txt', 'isDirectory': false},
      ],
    );
    expect(find.text('覆盖「a.txt」？'), findsOneWidget);
    await tester.tap(find.text('后续文件采用相同操作'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('跳过'));
    await tester.pumpAndSettle();
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pumpAndSettle();
    expect(engine.uploads, [('/external/new.txt', '/home/test/new.txt')]);
    expect(find.byType(AppDialog), findsNothing);
  });

  testWidgets('外部拖到本地、后台标签或弹框遮挡区域不上传', (tester) async {
    final files = InMemoryLocalFileRepository()
      ..fs['/external'] = []
      ..putFile('/external/a.txt', 10);
    final engine = await pumpPanel(tester, files: files, active: false);
    await nativeFileDrop(tester, tester.getCenter(pane('remote')), [
      {'path': '/external/a.txt', 'isDirectory': false},
    ]);
    expect(engine.uploads, isEmpty);
    final panel = tester.widget<SftpPanel>(find.byType(SftpPanel));
    await tester.pumpWidget(
      ShadcnTestApp(
        home: shadcn.Scaffold(
          child: SftpPanel(session: panel.session, localFiles: files),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await nativeFileDrop(tester, tester.getCenter(pane('local')), [
      {'path': '/external/a.txt', 'isDirectory': false},
    ]);
    expect(engine.uploads, isEmpty);
    await tester.tap(mkdirButton('remote'));
    await tester.pumpAndSettle();
    await nativeFileDrop(tester, tester.getCenter(pane('remote')), [
      {'path': '/external/a.txt', 'isDirectory': false},
    ]);
    expect(engine.uploads, isEmpty);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
  });

  testWidgets('外部拖入悬停时弹窗打开，取消高亮且不上传', (tester) async {
    final files = InMemoryLocalFileRepository()
      ..fs['/external'] = []
      ..putFile('/external/a.txt', 10);
    final engine = await pumpPanel(tester, files: files);
    final remote = pane('remote');
    final decoration = tester.widget<Container>(remote).decoration;
    await nativeFileDrop(
      tester,
      tester.getBottomRight(remote) - const Offset(20, 30),
      [
        {'path': '/external/a.txt', 'isDirectory': false},
      ],
      beforeDrop: () async {
        expect(tester.widget<Container>(remote).decoration, isNot(decoration));
        await tester.tap(mkdirButton('remote'));
        await tester.pumpAndSettle();
      },
    );
    expect(engine.uploads, isEmpty);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(tester.widget<Container>(remote).decoration, decoration);
    expect(tester.takeException(), isNull);
  });

  testWidgets('外部拖到工具栏不会命中已滚出列表的目录行', (tester) async {
    final files = InMemoryLocalFileRepository()
      ..fs['/external'] = []
      ..putFile('/external/a.txt', 10);
    final engine = await pumpPanel(tester, files: files);
    engine.fs['/home/test']!.addAll(
      List.generate(30, (index) => _file('file-$index', 1)),
    );
    await tester.tap(findAppIconButton('刷新').last);
    await tester.pumpAndSettle();
    final list = tester.widget<ListView>(
      find.descendant(of: pane('remote'), matching: find.byType(ListView)),
    );
    list.controller!.jumpTo(100);
    await tester.pump();
    await nativeFileDrop(
      tester,
      tester.getTopLeft(pane('remote')) + const Offset(100, 20),
      [
        {'path': '/external/a.txt', 'isDirectory': false},
      ],
    );
    expect(engine.uploads, [('/external/a.txt', '/home/test/a.txt')]);
    expect(tester.takeException(), isNull);
  });

  testWidgets('macOS 拖入文件权限保持到上传取消，且只释放一次', (tester) async {
    final files = InMemoryLocalFileRepository()
      ..fs['/external'] = []
      ..putFile('/external/a.txt', 10);
    final engine = _PendingUploadSession(localFiles: files);
    addTearDown(engine.disposeUpload);
    final calls = <String>[];
    mockNativeFileDrop((call) async {
      calls.add(call.method);
      return true;
    });
    await pumpPanel(tester, files: files, sshEngine: engine);
    await nativeFileDrop(tester, tester.getCenter(pane('remote')), [
      {
        'path': '/external/a.txt',
        'isDirectory': false,
        'appleBookmark': Uint8List.fromList([1, 2, 3]),
      },
    ]);
    expect(calls, ['startAccessingSecurityScopedResource']);
    final controller = Get.find<TransferController>();
    await tester.runAsync(() => controller.cancel(controller.tasks.single.id));
    await tester.pumpAndSettle();
    expect(remoteController(tester).recentDirectories, isEmpty);
    expect(calls, [
      'startAccessingSecurityScopedResource',
      'stopAccessingSecurityScopedResource',
    ]);
    controller.clearFinished();
    await tester.pumpAndSettle();
    expect(calls, hasLength(2));
  });

  testWidgets('失败保留红色进度条，图标重试重新授权，成功保留绿色进度条并刷新列表', (tester) async {
    final files = InMemoryLocalFileRepository()
      ..fs['/external'] = []
      ..putFile('/external/retry.txt', 100);
    final engine = _RetryUploadSession(localFiles: files);
    addTearDown(engine.disposeUploads);
    final calls = <String>[];
    mockNativeFileDrop((call) async {
      calls.add(call.method);
      return true;
    });
    await pumpPanel(tester, files: files, sshEngine: engine);
    await nativeFileDrop(tester, tester.getCenter(pane('remote')), [
      {
        'path': '/external/retry.txt',
        'isDirectory': false,
        'appleBookmark': Uint8List.fromList([4, 5, 6]),
      },
    ]);
    final controller = Get.find<TransferController>();
    final task = controller.tasks.single;
    engine.attempts.first.add(
      const SftpTransferProgress(transferred: 25, total: 100),
    );
    await tester.pump();
    expect(remoteController(tester).recentDirectories, isEmpty);
    await tester.runAsync(() async {
      engine.attempts.first.addError(const SshEngineException('写入远程文件失败'));
      await Future<void>.delayed(Duration.zero);
    });
    await tester.pumpAndSettle();
    expect(remoteController(tester).recentDirectories, isEmpty);
    await tester.tap(findAppIconButton('展开传输进度'));
    await tester.pumpAndSettle();
    final bar = find.byKey(ValueKey('sftp-transfer-progress-${task.id}'));
    final colors = shadcn.Theme.of(tester.element(bar)).colorScheme;
    var indicator = tester.widget<shadcn.LinearProgressIndicator>(bar);
    expect(indicator.value, 0.25);
    expect(
      shadcn.ComponentTheme.maybeOf<shadcn.LinearProgressIndicatorTheme>(
        tester.element(bar),
      )!.color,
      colors.destructive,
    );
    expect(find.text('写入远程文件失败'), findsOneWidget);
    final sizeLabel = find.byKey(ValueKey('sftp-transfer-label-${task.id}'));
    final failureLabel = find.byKey(ValueKey('sftp-transfer-error-${task.id}'));
    final path = find.byKey(ValueKey('sftp-transfer-path-${task.id}'));
    expect(tester.widget<Text>(sizeLabel).data, '100 B');
    expect(
      tester.getRect(sizeLabel).left,
      greaterThan(tester.getRect(bar).right),
    );
    expect(
      tester.getRect(failureLabel).top,
      greaterThan(tester.getRect(bar).bottom),
    );
    expect(
      tester.getCenter(failureLabel).dy,
      closeTo(tester.getCenter(path).dy, 0.5),
    );
    expect(
      tester.getRect(path).right,
      lessThanOrEqualTo(tester.getRect(failureLabel).left),
    );
    expect(tester.widget<Text>(failureLabel).style!.color, colors.destructive);
    final row = find.byKey(ValueKey('sftp-transfer-row-${task.id}'));
    final fileName = find.descendant(
      of: row,
      matching: find.text(task.fileName),
    );
    expect(tester.widget<Text>(fileName).style!.color, colors.destructive);
    final action = find.byKey(ValueKey('sftp-transfer-action-${task.id}'));
    expect(
      tester.getRect(action).right,
      lessThan(tester.getRect(fileName).left),
    );
    expect(
      find.descendant(of: action, matching: findAppIcon(AppIcons.circleAlert)),
      findsOneWidget,
    );
    final centerY = tester
        .getCenter(find.byKey(ValueKey('sftp-transfer-content-${task.id}')))
        .dy;
    expect(tester.getCenter(sizeLabel).dy, closeTo(centerY, 0.5));
    expect(tester.getCenter(bar).dy, closeTo(centerY, 0.5));
    expect(
      tester
          .getCenter(find.byKey(ValueKey('sftp-transfer-name-${task.id}')))
          .dy,
      closeTo(centerY, 0.5),
    );
    expect(
      tester.getCenter(findAppIconButton('重试传输')).dy,
      closeTo(centerY, 0.5),
    );
    task.error.value = List.filled(20, '写入远程文件失败').join('，');
    await tester.pumpAndSettle();
    expect(tester.getSize(failureLabel).width, lessThanOrEqualTo(220));
    expect(tester.widget<Text>(failureLabel).overflow, TextOverflow.ellipsis);
    expect(tester.widget<Text>(sizeLabel).data, '100 B');
    expect(tester.getSize(bar).width, greaterThan(0));
    expect(tester.takeException(), isNull);
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: Offset.zero);
    await mouse.moveTo(tester.getCenter(action));
    await tester.pump();
    expect(
      find.descendant(
        of: findAppIconButton('重试传输'),
        matching: findAppIcon(AppIcons.rotateCw),
      ),
      findsOneWidget,
    );
    await tester.tap(findAppIconButton('重试传输'));
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pump();
    expect(task.status.value, TransferStatus.running);
    expect(controller.tasks, [task]);
    expect(findAppIconButton('重试传输'), findsNothing);
    expect(find.text('写入远程文件失败'), findsNothing);
    expect(
      find.byKey(ValueKey('sftp-transfer-error-${task.id}')),
      findsNothing,
    );
    expect(engine.uploads, [
      ('/external/retry.txt', '/home/test/retry.txt'),
      ('/external/retry.txt', '/home/test/retry.txt'),
    ]);
    expect(calls, [
      'startAccessingSecurityScopedResource',
      'stopAccessingSecurityScopedResource',
      'startAccessingSecurityScopedResource',
    ]);
    engine.attempts.last.add(
      const SftpTransferProgress(transferred: 10, total: 25, verifying: true),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text('正在校验断点 40% · 10 B / 25 B'), findsOneWidget);
    expect(tester.widget<shadcn.LinearProgressIndicator>(bar).value, 0.25);
    expect(tester.widget<Text>(sizeLabel).data, '100 B');
    engine.fs['/home/test']!.add(_file('retry.txt', 100));
    await tester.runAsync(() async {
      engine.attempts.last.add(
        const SftpTransferProgress(transferred: 100, total: 100),
      );
      await engine.attempts.last.close();
      await Future<void>.delayed(Duration.zero);
    });
    await tester.pumpAndSettle();
    indicator = tester.widget<shadcn.LinearProgressIndicator>(bar);
    expect(indicator.value, 1);
    expect(
      shadcn.ComponentTheme.maybeOf<shadcn.LinearProgressIndicatorTheme>(
        tester.element(bar),
      )!.color,
      StatusColors.ready,
    );
    expect(tester.widget<Text>(fileName).style!.color, StatusColors.ready);
    expect(
      find.descendant(of: action, matching: findAppIcon(AppIcons.circleCheck)),
      findsOneWidget,
    );
    expect(fileIn('remote', 'retry.txt'), findsOneWidget);
    expect(remoteController(tester).recentDirectories, ['/home/test']);
    expect(findAppIconButton('重试传输'), findsNothing);
    expect(calls.last, 'stopAccessingSecurityScopedResource');
    expect(calls, hasLength(4));
    await mouse.removePointer();
    expect(tester.takeException(), isNull);
  });

  testWidgets('传输中最前方图标悬停变为 x，使用 text 图标按钮且点击可停止', (tester) async {
    final engine = _PendingUploadSession(
      localFiles: InMemoryLocalFileRepository(),
    );
    addTearDown(engine.disposeUpload);
    await pumpPanel(tester, sshEngine: engine);
    final controller = Get.find<TransferController>();
    final task = controller.startUpload(
      sessionId: 's1',
      engineSession: engine,
      localPath: '/local/upload.txt',
      remotePath: '/home/test/upload.txt',
    );
    engine.progress.add(
      const SftpTransferProgress(transferred: 25, total: 100),
    );
    await tester.pump();
    await tester.tap(findAppIconButton('展开传输进度'));
    await tester.pumpAndSettle();
    final action = find.byKey(ValueKey('sftp-transfer-action-${task.id}'));
    final row = find.byKey(ValueKey('sftp-transfer-row-${task.id}'));
    final fileName = find.descendant(
      of: row,
      matching: find.text(task.fileName),
    );
    expect(
      tester.getRect(action).right,
      lessThan(tester.getRect(fileName).left),
    );
    expect(
      find.descendant(of: action, matching: findAppIcon(AppIcons.upload)),
      findsOneWidget,
    );
    final button = tester.widget<shadcn.IconButton>(
      find.descendant(
        of: findAppIconButton('停止传输'),
        matching: find.byType(shadcn.IconButton),
      ),
    );
    expect(button.variance, shadcn.ButtonVariance.text);
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: Offset.zero);
    await mouse.moveTo(tester.getCenter(action));
    await tester.pump();
    expect(
      find.descendant(of: action, matching: findAppIcon(AppIcons.x)),
      findsOneWidget,
    );
    await mouse.moveTo(Offset.zero);
    await tester.pump();
    expect(
      find.descendant(of: action, matching: findAppIcon(AppIcons.upload)),
      findsOneWidget,
    );
    await mouse.moveTo(tester.getCenter(action));
    await tester.pump();
    await tester.tap(findAppIconButton('停止传输'));
    await tester.pumpAndSettle();
    expect(task.status.value, TransferStatus.cancelled);
    expect(findAppIconButton('停止传输'), findsNothing);
    await mouse.removePointer();
    expect(tester.takeException(), isNull);
  });

  testWidgets('双栏按左本地右远程布局，列表占满可用高度', (tester) async {
    await pumpPanel(tester);
    expect(find.text('本地文件'), findsOneWidget);
    expect(find.text('远程文件'), findsOneWidget);
    expect(fileIn('local', 'upload.txt'), findsOneWidget);
    expect(fileIn('remote', 'readme.txt'), findsOneWidget);
    final local = tester.getRect(pane('local'));
    final remote = tester.getRect(pane('remote'));
    expect(local.top, remote.top);
    expect(local.right, lessThan(remote.left));
    expect(local.height, greaterThan(300));
    expect(findAppIcon(AppIcons.ellipsis), findsNothing);
    expect(find.text('拖拽文件到另一侧传输，双击文件夹打开'), findsNothing);
  });

  testWidgets('两侧文件鼠标按下立即选中，连续多选不等待双击判定或背景动画', (tester) async {
    final files = InMemoryLocalFileRepository()..putFile('/local/a.txt', 10);
    await pumpPanel(tester, files: files);
    for (final (side, name, path) in [
      ('local', 'a.txt', '/local/a.txt'),
      ('remote', 'readme.txt', '/home/test/readme.txt'),
    ]) {
      final gesture = await tester.startGesture(
        tester.getCenter(fileIn(side, name)),
      );
      await tester.pump();
      expect(selectedPaths(side), {'sftp-$side-row-$path'});
      final row = find.byKey(ValueKey('sftp-$side-row-$path'));
      final box = tester.widget<shadcn.OverflowDecoratedBox>(
        find
            .descendant(
              of: row,
              matching: find.byType(shadcn.OverflowDecoratedBox),
            )
            .first,
      );
      expect(
        (box.decoration as BoxDecoration).color,
        AppTheme.fileSelectionBackground(tester.element(row)),
      );
      await gesture.up();
      await tester.pump();
    }
    await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
    await tester.tap(fileIn('local', 'upload.txt'));
    await tester.pump();
    await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
    expect(selectedPaths('local'), hasLength(2));
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pumpAndSettle();
  });

  testWidgets('任务右侧显示总大小，标题总速率响应更新且只统计本标签', (tester) async {
    await pumpPanel(tester);
    final controller = Get.find<TransferController>();
    TransferTask task(String id, String session, double speed) {
      final value = TransferTask(
        id: id,
        sessionId: session,
        kind: TransferKind.upload,
        fileName: '$id.txt',
        remotePath: '/$id.txt',
        localPath: '/local/$id.txt',
      );
      value.total.value = 8192;
      value.bytesPerSecond.value = speed;
      return value;
    }

    final first = task('first', 's1', 1024);
    final second = task('second', 's1', 2048);
    first.transferred.value = 1024;
    second.transferred.value = 2048;
    controller.tasks.addAll([first, second, task('other', 's2', 8192)]);
    await tester.pumpAndSettle();
    expect(find.text('总速率 3.0 KB/s'), findsOneWidget);
    await tester.tap(findAppIconButton('展开传输进度'));
    await tester.pumpAndSettle();
    expect(find.text('1.0 KB/s'), findsNothing);
    expect(find.text('2.0 KB/s'), findsNothing);
    expect(find.text('8.0 KB'), findsNWidgets(2));
    expect(
      tester
          .widget<shadcn.LinearProgressIndicator>(
            find.byKey(const ValueKey('sftp-transfer-progress-first')),
          )
          .value,
      0.125,
    );
    first.bytesPerSecond.value = 512;
    second.status.value = TransferStatus.queued;
    await tester.pumpAndSettle();
    double? overallFraction() => tester
        .widget<FractionallySizedBox>(
          find.byKey(const ValueKey('sftp-transfer-overall-progress')),
        )
        .widthFactor;
    expect(overallFraction(), 3072 / 16384);
    expect(find.text('总速率 512 B/s'), findsOneWidget);
    first.transferred.value = 4096;
    await tester.pumpAndSettle();
    expect(overallFraction(), 6144 / 16384);
    second.total.value = 0;
    await tester.pumpAndSettle();
    expect(overallFraction(), .5);
    second.total.value = 4096;
    second.transferred.value = 6000;
    await tester.pumpAndSettle();
    expect(overallFraction(), 8192 / 12288);
    second.status.value = TransferStatus.done;
    await tester.pumpAndSettle();
    expect(overallFraction(), .5);
    expect(find.text('总速率 512 B/s'), findsOneWidget);
    expect(find.text('512 B/s'), findsNothing);
    expect(find.text('2.0 KB/s'), findsNothing);
    expect(formatTransferRate(1024 * 1024), '1.0 MB/s');
    expect(formatTransferRate(double.nan), '0 B/s');
  });

  testWidgets('同 ID 替换后传输条和展开行只显示新任务的进度', (tester) async {
    await pumpPanel(tester);
    final controller = Get.find<TransferController>();
    TransferTask task(String name) => TransferTask(
      id: 'same',
      sessionId: 's1',
      kind: TransferKind.upload,
      fileName: name,
      remotePath: '/$name',
      localPath: '/local/$name',
    )..total.value = 100;
    final old = task('before')..transferred.value = 5;
    controller.tasks.add(old);
    await tester.pumpAndSettle();
    await tester.tap(findAppIconButton('展开传输进度'));
    await tester.pumpAndSettle();
    expect(find.text('before'), findsOneWidget);
    final replacement = task('after')..transferred.value = 75;
    controller.tasks[0] = replacement;
    await tester.pumpAndSettle();
    old.status.value = TransferStatus.failed;
    old.bytesPerSecond.value = 2048;
    replacement.bytesPerSecond.value = 512;
    await tester.pumpAndSettle();
    expect(find.text('before'), findsNothing);
    expect(find.text('after'), findsOneWidget);
    expect(find.text('失败 1'), findsNothing);
    expect(find.text('总速率 512 B/s'), findsOneWidget);
    final bar = find.byKey(const ValueKey('sftp-transfer-overall-progress'));
    expect(tester.widget<FractionallySizedBox>(bar).widthFactor, .75);
    replacement.status.value = TransferStatus.cancelled;
    await tester.pumpAndSettle();
    expect(find.text('已取消'), findsOneWidget);
    expect(find.text('传输进度 · 1 项 · 0 项进行中'), findsOneWidget);
    expect(bar, findsNothing);
    await tester.tap(findAppIconButton('清除已完成'));
    await tester.pumpAndSettle();
    expect(find.text('暂无传输任务'), findsOneWidget);
  });

  testWidgets('两侧右键上传下载有图标，本地右键提供重命名和删除', (tester) async {
    await pumpPanel(tester);
    for (final (side, name, command, icon) in [
      ('local', 'upload.txt', '上传', AppIcons.upload),
      ('remote', 'readme.txt', '下载', AppIcons.download),
    ]) {
      await tester.tap(fileIn(side, name), buttons: kSecondaryMouseButton);
      await tester.pumpAndSettle();
      final item = find.widgetWithText(shadcn.MenuButton, command);
      expect(item, findsOneWidget);
      expect(
        find.descendant(of: item, matching: findAppIcon(icon)),
        findsOneWidget,
      );
      expect(find.text('重命名'), findsOneWidget);
      expect(find.text('删除'), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
    }
  });

  testWidgets('选中文件按住右键只打开文件菜单，空白处只打开目录菜单', (tester) async {
    await pumpPanel(tester);

    Future<void> rightClick(Offset position) async {
      final gesture = await tester.startGesture(
        position,
        kind: PointerDeviceKind.mouse,
        buttons: kSecondaryMouseButton,
      );
      await tester.pump(const Duration(milliseconds: 180));
      await gesture.up();
      await tester.pumpAndSettle();
    }

    Finder menuItem(String label) =>
        find.widgetWithText(shadcn.MenuButton, label);
    for (final (side, name, transfer) in [
      ('local', 'upload.txt', '上传'),
      ('remote', 'readme.txt', '下载'),
    ]) {
      await selectFile(tester, side, name);
      final selected = selectedPaths(side);
      await rightClick(tester.getCenter(fileIn(side, name)));
      expect(find.byType(shadcn.MenuPopup), findsOneWidget);
      expect(menuItem(transfer), findsOneWidget);
      expect(menuItem('重命名'), findsOneWidget);
      expect(menuItem('复制当前路径'), findsNothing);
      expect(selectedPaths(side), selected);

      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      final list = find.byKey(ValueKey('sftp-$side-file-list'));
      await rightClick(tester.getRect(list).bottomCenter - const Offset(0, 24));
      expect(find.byType(shadcn.MenuPopup), findsOneWidget);
      expect(menuItem('复制当前路径'), findsOneWidget);
      expect(menuItem('新建目录'), findsOneWidget);
      expect(menuItem(transfer), findsNothing);

      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
    }
  });

  testWidgets('本地右键重命名和删除操作本地文件，取消删除保留文件', (tester) async {
    final files = InMemoryLocalFileRepository();
    final engine = await pumpPanel(tester, files: files);
    await tester.tap(
      fileIn('local', 'upload.txt'),
      buttons: kSecondaryMouseButton,
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('重命名'));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.widgetWithText(AppTextFormField, '名称'),
      'renamed.txt',
    );
    await tester.tap(find.text('确定'));
    await tester.pumpAndSettle();
    expect(fileIn('local', 'upload.txt'), findsNothing);
    expect(fileIn('local', 'renamed.txt'), findsOneWidget);
    expect(
      files.fs['/local']!
          .singleWhere((entry) => entry.name == 'renamed.txt')
          .path,
      '/local/renamed.txt',
    );
    for (final cancel in [true, false]) {
      await tester.tap(
        fileIn('local', 'renamed.txt'),
        buttons: kSecondaryMouseButton,
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('删除'));
      await tester.pumpAndSettle();
      expect(find.text('删除「renamed.txt」？'), findsOneWidget);
      await tester.tap(find.text(cancel ? '取消' : '删除'));
      await tester.pumpAndSettle();
      expect(
        fileIn('local', 'renamed.txt'),
        cancel ? findsOneWidget : findsNothing,
      );
    }
    expect(engine.removed, isEmpty);
    expect(fileIn('remote', 'readme.txt'), findsOneWidget);
  });

  for (final local in [true, false]) {
    testWidgets('${local ? '本地' : '远程'}多选文件和目录后右键批量删除，取消不产生更改', (tester) async {
      final files = InMemoryLocalFileRepository()
        ..putFile('/local/downloads/nested.txt', 10);
      final engine = _TrackingDeleteSession(localFiles: files);
      await pumpPanel(tester, files: files, sshEngine: engine);
      final side = local ? 'local' : 'remote';
      final directory = local ? 'downloads' : 'logs';
      final name = local ? 'upload.txt' : 'readme.txt';
      await selectFile(tester, side, directory);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
      await selectFile(tester, side, name);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
      final selected = selectedPaths(side);
      expect(selected, hasLength(2));
      for (final cancel in [true, false]) {
        await tester.tap(
          fileIn(side, directory),
          buttons: kSecondaryMouseButton,
        );
        await tester.pumpAndSettle();
        expect(selectedPaths(side), selected);
        await tester.tap(find.text('删除'));
        await tester.pumpAndSettle();
        expect(find.text('删除选中的 2 项？'), findsOneWidget);
        expect(find.text('将递归删除所选目录及其全部内容，此操作不可撤销。'), findsOneWidget);
        await tester.tap(find.text(cancel ? '取消' : '删除'));
        await tester.pumpAndSettle();
        if (cancel) {
          expect(fileIn(side, directory), findsOneWidget);
          expect(fileIn(side, name), findsOneWidget);
          expect(engine.removedKinds, isEmpty);
        }
      }
      expect(fileIn(side, directory), findsNothing);
      expect(fileIn(side, name), findsNothing);
      if (local) {
        expect(files.fs.containsKey('/local/downloads'), isFalse);
        expect(engine.removedKinds, isEmpty);
        expect(fileIn('remote', 'readme.txt'), findsOneWidget);
      } else {
        expect(engine.removedKinds, [
          ('/home/test/logs', true),
          ('/home/test/readme.txt', false),
        ]);
        expect(fileIn('local', 'upload.txt'), findsOneWidget);
      }
    });

    testWidgets('${local ? '本地' : '远程'}右键未选中的文件仅删除该文件', (tester) async {
      final files = InMemoryLocalFileRepository()
        ..putFile('/local/a.txt', 1)
        ..putFile('/local/b.txt', 2);
      final engine = _TrackingDeleteSession(localFiles: files)
        ..fs['/home/test']!.addAll([_file('a.txt', 1), _file('b.txt', 2)]);
      await pumpPanel(tester, files: files, sshEngine: engine);
      final side = local ? 'local' : 'remote';
      final other = local ? 'upload.txt' : 'readme.txt';
      await selectFile(tester, side, 'a.txt');
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await selectFile(tester, side, 'b.txt');
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      expect(selectedPaths(side), hasLength(2));
      await tester.tap(fileIn(side, other), buttons: kSecondaryMouseButton);
      await tester.pumpAndSettle();
      expect(selectedPaths(side), hasLength(1));
      await tester.tap(find.text('删除'));
      await tester.pumpAndSettle();
      expect(find.text('删除「$other」？'), findsOneWidget);
      await tester.tap(find.text('删除'));
      await tester.pumpAndSettle();
      expect(fileIn(side, other), findsNothing);
      expect(fileIn(side, 'a.txt'), findsOneWidget);
      expect(fileIn(side, 'b.txt'), findsOneWidget);
      if (!local) {
        expect(engine.removedKinds, [('/home/test/readme.txt', false)]);
      }
    });
  }

  testWidgets('远程删除确认期间连接更替，不对旧连接或新连接执行删除', (tester) async {
    final files = InMemoryLocalFileRepository();
    final first = _TrackingDeleteSession(localFiles: files);
    await pumpPanel(tester, files: files, sshEngine: first);
    await selectFile(tester, 'remote', 'logs');
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await selectFile(tester, 'remote', 'readme.txt');
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await tester.tap(fileIn('remote', 'logs'), buttons: kSecondaryMouseButton);
    await tester.pumpAndSettle();
    await tester.tap(find.text('删除'));
    await tester.pumpAndSettle();
    expect(find.text('删除选中的 2 项？'), findsOneWidget);
    final tag =
        'sftp-s1-${identityHashCode(tester.state(find.byType(SftpPanel)))}';
    final replacement = _TrackingDeleteSession(localFiles: files);
    Get.find<SftpController>(tag: tag).replaceEngine(replacement);
    await tester.tap(find.text('删除'));
    await tester.pumpAndSettle();
    expect(first.removedKinds, isEmpty);
    expect(replacement.removedKinds, isEmpty);
  });

  testWidgets('英文界面 Shift 多选文件时显示批量删除确认', (tester) async {
    final files = InMemoryLocalFileRepository()
      ..putFile('/local/a.txt', 1)
      ..putFile('/local/b.txt', 2);
    await pumpPanel(tester, files: files, locale: const Locale('en', 'US'));
    await selectFile(tester, 'local', 'a.txt');
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await selectFile(tester, 'local', 'b.txt');
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await tester.tap(fileIn('local', 'a.txt'), buttons: kSecondaryMouseButton);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Delete'));
    await tester.pumpAndSettle();
    expect(find.text('Delete 2 selected items?'), findsOneWidget);
    expect(find.text('This action cannot be undone.'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(fileIn('local', 'a.txt'), findsOneWidget);
    expect(fileIn('local', 'b.txt'), findsOneWidget);
  });

  testWidgets('本地隐藏文件和目录默认不可见，开关显示后关闭会清除隐藏文件选择', (tester) async {
    final files = InMemoryLocalFileRepository()..putFile('/local/.secret', 10);
    files.fs['/local']!.add(
      const LocalFileEntry(
        path: '/local/.hidden-folder',
        name: '.hidden-folder',
        isDir: true,
        size: 0,
      ),
    );
    final engine = await pumpPanel(tester, files: files);
    engine.fs['/home/test']!.add(_file('.remote-secret', 2));
    await tester.tap(findAppIconButton('刷新').last);
    await tester.pumpAndSettle();
    expect(fileIn('local', '.secret'), findsNothing);
    expect(fileIn('local', '.hidden-folder'), findsNothing);
    expect(fileIn('remote', '.remote-secret'), findsOneWidget);
    final toggle = find.descendant(
      of: pane('local'),
      matching: find.byType(shadcn.Switch),
    );
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(fileIn('local', '.secret'), findsOneWidget);
    expect(fileIn('local', '.hidden-folder'), findsOneWidget);
    await selectFile(tester, 'local', '.secret');
    expect(selectedPaths('local'), hasLength(1));
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(fileIn('local', '.secret'), findsNothing);
    expect(selectedPaths('local'), isEmpty);
    expect(
      localController(tester).entries.any((entry) => entry.name == '.secret'),
      isTrue,
    );
  });

  testWidgets('本地刷新只改变系统隐藏属性时，开关和选择仍使用新目录快照', (tester) async {
    final files = InMemoryLocalFileRepository()
      ..putFile('/local/report.txt', 10);
    await pumpPanel(tester, files: files);
    await selectFile(tester, 'local', 'report.txt');
    final list = files.fs['/local']!;
    final index = list.indexWhere((entry) => entry.name == 'report.txt');
    final original = list[index];
    list[index] = LocalFileEntry(
      path: original.path,
      name: original.name,
      isDir: original.isDir,
      size: original.size,
      modified: original.modified,
      isHidden: true,
    );
    await localController(tester).refreshDirectory();
    await tester.pumpAndSettle();
    expect(fileIn('local', 'report.txt'), findsNothing);
    expect(selectedPaths('local'), isEmpty);
    final toggle = find.descendant(
      of: pane('local'),
      matching: find.byType(shadcn.Switch),
    );
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(fileIn('local', 'report.txt'), findsOneWidget);
    expect(selectedPaths('local'), isEmpty);
    list[index] = original;
    await localController(tester).refreshDirectory();
    await tester.pumpAndSettle();
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(fileIn('local', 'report.txt'), findsOneWidget);
  });

  testWidgets('远程隐藏开关保留筛选与排序，全选后只传可见项，已经开始的拖动保留原快照', (tester) async {
    final engine = FakeSftpSession();
    engine.fs['/home/test'] = [
      _file('b.log', 30),
      _file('.hidden.log', 20),
      _file('a.log', 10),
      _file('other.txt', 90),
    ];
    await pumpPanel(tester, sshEngine: engine);
    final toggle = find.descendant(
      of: pane('remote'),
      matching: find.byType(shadcn.Switch),
    );
    Future<void> tap(Finder target) async {
      await tester.tap(target);
      await tester.pumpAndSettle();
    }

    List<FileBrowserEntry> dragFiles() => tester
        .widget<Draggable<FileTransferDrag>>(
          find.byKey(const ValueKey('sftp-remote-/home/test/b.log')),
        )
        .data!
        .files;
    final sort = find.byKey(const ValueKey('sftp-remote-sort-size'));
    await tap(sort);
    await tap(find.byKey(const ValueKey('sftp-remote-filter-toggle')));
    await tester.enterText(
      find.byKey(const ValueKey('sftp-remote-filter')),
      'LOG',
    );
    await tester.pumpAndSettle();
    await selectFile(tester, 'remote', 'b.log');
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyA);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pumpAndSettle();
    final before = dragFiles();
    expect(before.map((e) => e.name), ['b.log', '.hidden.log', 'a.log']);
    await tap(toggle);
    expect(fileIn('remote', '.hidden.log'), findsNothing);
    expect(fileIn('remote', 'other.txt'), findsNothing);
    expect(dragFiles().map((e) => e.name), ['b.log', 'a.log']);
    await tap(toggle);
    expect(fileIn('remote', '.hidden.log'), findsOneWidget);
    expect(dragFiles().map((e) => e.name), ['b.log', 'a.log']);
    await tap(toggle);
    await tap(sort);
    await tap(toggle);
    expect(dragFiles().map((e) => e.name), ['a.log', 'b.log']);
    expect(before.map((e) => e.name), ['b.log', '.hidden.log', 'a.log']);
    double top(String name) => tester.getTopLeft(fileIn('remote', name)).dy;
    expect(top('a.log'), lessThan(top('.hidden.log')));
    expect(top('.hidden.log'), lessThan(top('b.log')));
    engine.fs['/home/test']![1] = _file('.changed.log', 60);
    await remoteController(tester).refreshDirectory();
    await tester.pumpAndSettle();
    await tap(toggle);
    await tap(toggle);
    expect(fileIn('remote', '.hidden.log'), findsNothing);
    expect(top('b.log'), lessThan(top('.changed.log')));
    expect(dragFiles().map((e) => e.name), ['a.log', 'b.log']);
  });

  testWidgets('同名弹框使用标准标题和按钮大小', (tester) async {
    const name = 'scm-service-main.jar';
    final files = InMemoryLocalFileRepository()..putFile('/local/$name', 10);
    final engine = await pumpPanel(tester, files: files);
    await tester.tap(mkdirButton('remote'));
    await tester.pumpAndSettle();
    final standardButtonHeight = tester
        .getSize(find.widgetWithText(shadcn.OutlineButton, '取消'))
        .height;
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    engine.fs['/home/test']!.add(_file(name, 2));
    await selectFile(tester, 'local', name);
    await tester.tap(findAppIconButton('上传所选文件'));
    await tester.pumpAndSettle();
    for (final label in ['取消', '跳过', '覆盖']) {
      final button = find.ancestor(
        of: find.text(label),
        matching: find.byWidgetPredicate(
          (widget) =>
              widget is shadcn.OutlineButton || widget is shadcn.PrimaryButton,
        ),
      );
      expect(tester.getSize(button).height, standardButtonHeight);
    }
    final title = tester.element(find.text('覆盖「$name」？'));
    expect(DefaultTextStyle.of(title).style.fontSize, 18);
    expect(tester.takeException(), isNull);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
  });

  for (final modifier in [
    LogicalKeyboardKey.metaLeft,
    LogicalKeyboardKey.controlLeft,
  ]) {
    testWidgets('${modifier.keyLabel} 多选可批量上传，普通单击替换选择', (tester) async {
      final files = InMemoryLocalFileRepository()
        ..putFile('/local/a.txt', 10)
        ..putFile('/local/b.txt', 20);
      final engine = await pumpPanel(tester, files: files);
      await selectFile(tester, 'local', 'a.txt');
      await tester.sendKeyDownEvent(modifier);
      await selectFile(tester, 'local', 'b.txt');
      await tester.sendKeyUpEvent(modifier);
      expect(selectedPaths('local'), hasLength(2));
      await tester.tap(findAppIconButton('上传所选文件'));
      await tester.pumpAndSettle();
      expect(engine.uploads, [
        ('/local/a.txt', '/home/test/a.txt'),
        ('/local/b.txt', '/home/test/b.txt'),
      ]);
      await selectFile(tester, 'local', 'upload.txt');
      expect(selectedPaths('local'), {'sftp-local-row-/local/upload.txt'});
      expect(selectedPaths('remote'), isEmpty);
    });
  }

  for (final dark in [true, false]) {
    testWidgets('${dark ? '深色' : '浅色'}主题下两侧多选行显示独立背景与文字颜色', (tester) async {
      final files = InMemoryLocalFileRepository()..putFile('/local/a.txt', 10);
      await pumpPanel(
        tester,
        files: files,
        theme: dark ? AppTheme.shadcnDark : AppTheme.shadcnLight,
      );
      await selectFile(tester, 'local', 'a.txt');
      await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
      await selectFile(tester, 'local', 'upload.txt');
      await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
      await selectFile(tester, 'remote', 'readme.txt');

      Color? backgroundOf(String path) {
        final row = find.byKey(ValueKey(path));
        final box = tester.widget<shadcn.OverflowDecoratedBox>(
          find
              .descendant(
                of: row,
                matching: find.byType(shadcn.OverflowDecoratedBox),
              )
              .first,
        );
        return (box.decoration as BoxDecoration).color;
      }

      final context = tester.element(fileIn('local', 'a.txt'));
      final background = AppTheme.fileSelectionBackground(context);
      final foreground = AppTheme.fileSelectionForeground(context);
      final colors = shadcn.Theme.of(context).colorScheme;
      expect(background, isNot(colors.background));
      expect(background, isNot(colors.accent));
      for (final (side, name, path) in [
        ('local', 'a.txt', '/local/a.txt'),
        ('local', 'upload.txt', '/local/upload.txt'),
        ('remote', 'readme.txt', '/home/test/readme.txt'),
      ]) {
        expect(backgroundOf('sftp-$side-row-$path'), background);
        expect(
          tester.widget<Text>(fileIn(side, name)).style?.color,
          foreground,
        );
      }
      await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
      await selectFile(tester, 'local', 'a.txt');
      await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
      expect(backgroundOf('sftp-local-row-/local/a.txt'), isNot(background));
      expect(backgroundOf('sftp-local-row-/local/upload.txt'), background);
      expect(backgroundOf('sftp-remote-row-/home/test/readme.txt'), background);
    });
  }

  testWidgets('Shift 可按首尾范围选择，反向选择仍按列表顺序批量下载', (tester) async {
    final engine = await pumpPanel(tester);
    engine.fs['/home/test']!.addAll([_file('a.txt', 1), _file('b.txt', 2)]);
    await tester.tap(findAppIconButton('刷新').last);
    await tester.pumpAndSettle();
    await selectFile(tester, 'remote', 'readme.txt');
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await selectFile(tester, 'remote', 'a.txt');
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    expect(selectedPaths('remote'), hasLength(3));
    await tester.tap(findAppIconButton('下载所选文件'));
    await tester.pumpAndSettle();
    expect(engine.downloads, [
      ('/home/test/a.txt', '/local/a.txt'),
      ('/home/test/b.txt', '/local/b.txt'),
      ('/home/test/readme.txt', '/local/readme.txt'),
    ]);
  });

  testWidgets('Cmd/Ctrl 切换选择，Shift 扩展；全选和 Escape 清除仅作用于当前侧', (tester) async {
    final files = InMemoryLocalFileRepository()
      ..putFile('/local/a.txt', 10)
      ..putFile('/local/b.txt', 20)
      ..putFile('/local/c.txt', 30);
    await pumpPanel(tester, files: files);
    await selectFile(tester, 'local', 'a.txt');
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await selectFile(tester, 'local', 'c.txt');
    await selectFile(tester, 'local', 'a.txt');
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    expect(selectedPaths('local'), {'sftp-local-row-/local/c.txt'});
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await selectFile(tester, 'local', 'b.txt');
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    expect(selectedPaths('local'), {
      'sftp-local-row-/local/a.txt',
      'sftp-local-row-/local/b.txt',
    });
    await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyA);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
    await tester.pumpAndSettle();
    expect(selectedPaths('local'), hasLength(5));
    expect(selectedPaths('remote'), isEmpty);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(selectedPaths('local'), isEmpty);
  });

  testWidgets('多选文件拖到另一侧时传输整组选中项', (tester) async {
    final files = InMemoryLocalFileRepository()..putFile('/local/a.txt', 10);
    final engine = await pumpPanel(tester, files: files);
    await selectFile(tester, 'local', 'a.txt');
    await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
    await selectFile(tester, 'local', 'upload.txt');
    await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
    await dragFile(
      tester,
      fileIn('local', 'a.txt'),
      tester.getCenter(pane('remote')),
    );
    expect(engine.uploads, [
      ('/local/a.txt', '/home/test/a.txt'),
      ('/local/upload.txt', '/home/test/upload.txt'),
    ]);
  });

  testWidgets('目录和文件可混合多选上传，目录作为单个汇总任务', (tester) async {
    final files = InMemoryLocalFileRepository()
      ..putFile('/local/downloads/a.txt', 10);
    final engine = await pumpPanel(tester, files: files);
    await selectFile(tester, 'local', 'downloads');
    await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
    await selectFile(tester, 'local', 'upload.txt');
    await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
    await tester.tap(findAppIconButton('上传所选文件'));
    await pumpUntil(
      tester,
      () =>
          engine.uploads.length == 2 &&
          Get.find<TransferController>().tasks.every(
            (task) => task.status.value == TransferStatus.done,
          ),
    );
    expect(engine.uploads, [
      ('/local/downloads/a.txt', '/home/test/downloads/a.txt'),
      ('/local/upload.txt', '/home/test/upload.txt'),
    ]);
    final tasks = Get.find<TransferController>().tasks;
    expect(tasks, hasLength(2));
    expect(tasks.last.isDirectory, isTrue);
    expect(tasks.last.transferred.value, 10);
    expect(tasks.last.total.value, 10);
  });

  for (final upload in [true, false]) {
    testWidgets('${upload ? '本地' : '远程'}目录可拖到另一侧目录行递归传输', (tester) async {
      final files = InMemoryLocalFileRepository()
        ..putFile('/local/downloads/a.txt', 10);
      final engine = await pumpPanel(tester, files: files);
      await dragFile(
        tester,
        fileIn(upload ? 'local' : 'remote', upload ? 'downloads' : 'logs'),
        tester.getCenter(
          fileIn(upload ? 'remote' : 'local', upload ? 'logs' : 'downloads'),
        ),
      );
      if (upload) {
        expect(engine.uploads, [
          ('/local/downloads/a.txt', '/home/test/logs/downloads/a.txt'),
        ]);
      } else {
        expect(engine.downloads, [
          ('/home/test/logs/app.log', '/local/downloads/logs/app.log'),
        ]);
        expect(
          (await files.entryAt('/local/downloads/logs/app.log')).size,
          2048,
        );
      }
      final task = Get.find<TransferController>().tasks.single;
      await pumpUntil(
        tester,
        () => task.status.value != TransferStatus.running,
      );
      expect(task.isDirectory, isTrue);
      expect(task.status.value, TransferStatus.done);
    });
  }

  testWidgets('远程目录右键可下载，目录菜单保留打开和其他操作', (tester) async {
    final files = InMemoryLocalFileRepository();
    final engine = await pumpPanel(tester, files: files);
    await tester.tap(fileIn('remote', 'logs'), buttons: kSecondaryMouseButton);
    await tester.pumpAndSettle();
    expect(find.widgetWithText(shadcn.MenuButton, '打开'), findsOneWidget);
    final download = find.widgetWithText(shadcn.MenuButton, '下载');
    expect(
      find.descendant(of: download, matching: findAppIcon(AppIcons.download)),
      findsOneWidget,
    );
    await tester.tap(download);
    await pumpUntil(
      tester,
      () =>
          Get.find<TransferController>().tasks.isNotEmpty &&
          Get.find<TransferController>().tasks.single.status.value ==
              TransferStatus.done,
    );
    expect(engine.downloads, [
      ('/home/test/logs/app.log', '/local/logs/app.log'),
    ]);
    expect(fileIn('local', 'logs'), findsOneWidget);
  });

  testWidgets('系统文件选择取消不上传，再次多选可上传到当前远程目录', (tester) async {
    final files = InMemoryLocalFileRepository()
      ..fs['/external'] = []
      ..putFile('/external/a.txt', 10)
      ..putFile('/external/中文 + 100%.txt', 20);
    final engine = await pumpPanel(tester, files: files);
    final requests = <String>[];
    mockNativeFileDrop((call) async {
      requests.add(call.method);
      if (requests.length == 1) return null;
      return ['/external/a.txt', '/external/中文 + 100%.txt'];
    });
    await tester.tap(findAppIconButton('上传文件'));
    await tester.pumpAndSettle();
    expect(engine.uploads, isEmpty);
    await tester.tap(findAppIconButton('上传文件'));
    await tester.pumpAndSettle();
    expect(requests, ['openFiles', 'openFiles']);
    expect(engine.uploads, [
      ('/external/a.txt', '/home/test/a.txt'),
      ('/external/中文 + 100%.txt', '/home/test/中文 + 100%.txt'),
    ]);
  });

  testWidgets('上传文件夹按钮使用系统选择器并递归上传所选目录', (tester) async {
    final files = InMemoryLocalFileRepository()
      ..putFile('/local/downloads/a.txt', 10);
    final requests = <MethodCall>[];
    mockNativeFileDrop((call) async {
      requests.add(call);
      return '/local/downloads';
    });
    final engine = await pumpPanel(tester, files: files);
    await tester.tap(findAppIconButton('上传文件夹'));
    await pumpUntil(
      tester,
      () =>
          Get.find<TransferController>().tasks.isNotEmpty &&
          Get.find<TransferController>().tasks.single.status.value ==
              TransferStatus.done,
    );
    expect(requests.single.method, 'getDirectoryPath');
    expect(
      requests.single.arguments,
      containsPair('initialDirectory', '/local'),
    );
    expect(
      requests.single.arguments,
      containsPair('confirmButtonText', '上传文件夹'),
    );
    expect(engine.uploads, [
      ('/local/downloads/a.txt', '/home/test/downloads/a.txt'),
    ]);
    expect(Get.find<TransferController>().tasks.single.isDirectory, isTrue);
  });

  testWidgets('文件夹传输路径随当前文件更新，单文件路径固定，路径和进度不重叠', (tester) async {
    final files = InMemoryLocalFileRepository()
      ..putFile('/local/downloads/a.txt', 10)
      ..putFile('/local/downloads/b.txt', 20);
    final engine = _RetryUploadSession(localFiles: files);
    addTearDown(engine.disposeUploads);
    await pumpPanel(tester, files: files, sshEngine: engine);
    await selectFile(tester, 'local', 'downloads');
    await tester.tap(findAppIconButton('上传所选文件'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
    final task = Get.find<TransferController>().tasks.single;
    expect(engine.attempts, hasLength(2));
    await tester.tap(findAppIconButton('展开传输进度'));
    await tester.pump();
    final path = find.byKey(ValueKey('sftp-transfer-path-${task.id}'));
    engine.attempts.first.add(
      const SftpTransferProgress(transferred: 5, total: 10),
    );
    await tester.pump();
    expect(tester.widget<Text>(path).data, '/local/downloads/a.txt');
    engine.attempts.last.add(
      const SftpTransferProgress(transferred: 5, total: 20),
    );
    await tester.pump();
    await tester.pump();
    expect(tester.widget<Text>(path).data, '/local/downloads/b.txt');
    engine.attempts.first.add(
      const SftpTransferProgress(transferred: 10, total: 10),
    );
    unawaited(engine.attempts.first.close());
    await tester.pump();
    final bar = find.byKey(ValueKey('sftp-transfer-progress-${task.id}'));
    expect(tester.getRect(path).top, greaterThan(tester.getRect(bar).bottom));
    engine.attempts.last.add(
      const SftpTransferProgress(transferred: 20, total: 20),
    );
    unawaited(engine.attempts.last.close());
    await pumpUntil(tester, () => task.status.value == TransferStatus.done);
    expect(task.status.value, TransferStatus.done);
    expect(tester.widget<Text>(path).data, '/local/downloads/b.txt');
    await selectFile(tester, 'local', 'upload.txt');
    await tester.tap(findAppIconButton('上传所选文件'));
    await tester.pump();
    final single = Get.find<TransferController>().tasks.first;
    final singlePath = find.byKey(ValueKey('sftp-transfer-path-${single.id}'));
    expect(tester.widget<Text>(singlePath).data, '/local/upload.txt');
    engine.attempts.last.add(
      const SftpTransferProgress(transferred: 100, total: 100),
    );
    unawaited(engine.attempts.last.close());
    await tester.pumpAndSettle();
    expect(tester.widget<Text>(singlePath).data, '/local/upload.txt');
    expect(tester.takeException(), isNull);
  });

  testWidgets('超出并发上限的文件显示等待状态，停止后不会启动', (tester) async {
    final files = InMemoryLocalFileRepository();
    final engine = _RetryUploadSession(localFiles: files);
    addTearDown(engine.disposeUploads);
    await pumpPanel(tester, files: files, sshEngine: engine);
    final controller = Get.find<TransferController>();
    for (var index = 0; index < 4; index++) {
      controller.startUpload(
        sessionId: 's1',
        engineSession: engine,
        localPath: '/local/file-$index',
        remotePath: '/home/test/file-$index',
      );
    }
    await tester.pump();
    expect(engine.attempts, hasLength(3));
    final waiting = controller.tasks.first;
    expect(waiting.status.value, TransferStatus.queued);
    await tester.tap(findAppIconButton('展开传输进度'));
    await tester.pump();
    expect(find.text('等待传输'), findsOneWidget);
    final action = find.byKey(ValueKey('sftp-transfer-action-${waiting.id}'));
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: tester.getCenter(action));
    await tester.pump();
    await tester.tap(action);
    await tester.pump();
    expect(waiting.status.value, TransferStatus.cancelled);
    expect(engine.attempts, hasLength(3));
    await mouse.removePointer();
    await tester.runAsync(() => controller.cancelSession('s1'));
  });

  testWidgets('同一帧内连续完成的上传只刷新一次，列目录时完成更多文件仍能看到末项', (tester) async {
    final engine = _SnapshotSession();
    await pumpPanel(tester, sshEngine: engine);
    final source = browserPane(tester, FileBrowserSide.local);
    final browser = remoteController(tester);
    final initial = engine.reads;
    final gate = engine.gate = Completer<void>();
    void send(String prefix) => source.onTransfer([
      for (var i = 0; i < 24; i++)
        FileBrowserEntry(
          name: '$prefix-$i',
          path: '/local/$prefix-$i',
          isDir: false,
          size: 100,
        ),
    ]);
    send('first');
    await tester.pump();
    await tester.pump();
    expect(engine.uploads, hasLength(24));
    expect(engine.reads, initial + 1);
    expect(browser.loading.value, isTrue);
    send('second');
    await tester.pump();
    await tester.pump();
    expect(engine.uploads, hasLength(48));
    expect(engine.reads, initial + 1);
    gate.complete();
    await tester.pumpAndSettle();
    expect(browser.entries.map((entry) => entry.name), contains('second-23'));
    expect(browser.entries, hasLength(50));
    expect(engine.reads, initial + 2);
    expect(browser.recentDirectories, ['/home/test']);
    send('last');
    await tester.pumpAndSettle();
    expect(engine.reads, initial + 3);
    expect(browser.entries, hasLength(74));
    expect(tester.takeException(), isNull);
  });

  testWidgets('等待上传刷新时切换目录或读取失败，不重复导航或覆盖错误', (tester) async {
    final engine = _SnapshotSession();
    await pumpPanel(tester, sshEngine: engine);
    final browser = remoteController(tester);
    Future<Completer<void>> uploadWhileReading(String name) async {
      final gate = engine.gate = Completer<void>();
      unawaited(browser.refreshDirectory());
      await tester.pump();
      browserPane(tester, FileBrowserSide.local).onTransfer([
        FileBrowserEntry(
          name: name,
          path: '/local/$name',
          isDir: false,
          size: 10,
        ),
      ]);
      await tester.pump();
      await tester.pump();
      expect(browser.loading.value, isTrue);
      return gate;
    }

    final stale = await uploadWhileReading('first');
    engine.gate = null;
    await browser.enter('logs');
    final reads = engine.reads;
    stale.complete();
    await tester.pumpAndSettle();
    expect(engine.reads, reads);
    expect(browser.cwd.value, '/home/test/logs');
    expect(fileIn('remote', 'app.log'), findsOneWidget);

    final failed = await uploadWhileReading('second');
    failed.completeError(const SshEngineException('读取目录失败'));
    await tester.pumpAndSettle();
    expect(engine.uploads, hasLength(2));
    expect(engine.reads, reads + 1);
    expect(browser.error.value, '读取目录失败');
    expect(tester.takeException(), isNull);
  });

  testWidgets('本地读取期间下载完成不阻塞上传刷新，读取结束后能看到最后一个文件', (tester) async {
    final settings = registerSettings();
    final local = _SnapshotLocal();
    final engine = await pumpPanel(tester, files: local);
    final browser = localController(tester);
    final initial = local.reads;
    final gate = local.gate = Completer<void>();
    final loading = browser.refreshDirectory();
    await tester.pump();
    expect(local.reads, initial + 1);
    engine.fs['/home/test']!.add(_file('new.txt', 22));
    final source = browserPane(tester, FileBrowserSide.local);
    source.onTransfer([
      source.entries.singleWhere((e) => e.name == 'upload.txt'),
    ]);
    browserPane(tester, FileBrowserSide.remote).onTransfer([
      for (final entry in engine.fs['/home/test']!.where((e) => !e.isDir))
        FileBrowserEntry(
          name: entry.name,
          path: '/home/test/${entry.name}',
          isDir: false,
          size: entry.size,
        ),
    ]);
    await tester.pump();
    await tester.pump();
    expect(engine.downloads, hasLength(2));
    expect(browser.loading.value, isTrue);
    expect(fileIn('remote', 'upload.txt'), findsOneWidget);
    // Windows 会额外列目录，按不区分大小写的规则检查重名。
    final beforeRelease = local.reads;
    gate.complete();
    await loading;
    await tester.pumpAndSettle();
    expect(fileIn('local', 'new.txt'), findsOneWidget);
    expect(fileIn('local', 'readme.txt'), findsOneWidget);
    expect(browser.entries, hasLength(4));
    expect(local.reads, beforeRelease + 1);
    expect(settings.recentLocalDirectories, ['/local']);
  });

  testWidgets('重复上传同一接收文件，跳过保留原任务，覆盖只显示最新进度', (tester) async {
    final files = InMemoryLocalFileRepository();
    final engine = _RetryUploadSession(localFiles: files);
    addTearDown(engine.disposeUploads);
    await pumpPanel(tester, files: files, sshEngine: engine);
    final controller = Get.find<TransferController>();
    void send(String folder) =>
        browserPane(tester, FileBrowserSide.local).onTransfer([
          FileBrowserEntry(
            name: 'a.txt',
            path: '/$folder/a.txt',
            isDir: false,
            size: 100,
          ),
        ]);
    send('old');
    await tester.pump();
    final old = controller.tasks.single;
    final closed = Completer<void>();
    engine.attempts.single.onCancel = () => closed.future;
    engine.attempts.single.add(
      const SftpTransferProgress(transferred: 20, total: 100),
    );
    engine.fs['/home/test']!.add(_file('a.txt', 20));
    await tester.pump();
    for (final decision in ['跳过', '取消', '覆盖']) {
      send('new');
      await tester.pumpAndSettle();
      expect(find.text('覆盖「a.txt」？'), findsOneWidget);
      expect(controller.tasks, [old]);
      expect(old.status.value, TransferStatus.running);
      await tester.tap(find.text(decision));
      await tester.pumpAndSettle();
    }
    final latest = controller.tasks.single;
    expect(old.status.value, TransferStatus.cancelled);
    expect(engine.attempts.first.hasListener, isFalse);
    expect(latest.status.value, TransferStatus.queued);
    expect(engine.attempts, hasLength(1));
    closed.complete();
    await pumpUntil(
      tester,
      () => latest.status.value == TransferStatus.running,
    );
    expect(engine.uploads, [
      ('/old/a.txt', '/home/test/a.txt'),
      ('/new/a.txt', '/home/test/a.txt'),
    ]);
    expect(latest.transferred.value, 0);
    await tester.tap(findAppIconButton('展开传输进度'));
    engine.attempts.last.add(
      const SftpTransferProgress(transferred: 7, total: 50),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
    expect(
      find.byKey(ValueKey('sftp-transfer-progress-${old.id}')),
      findsNothing,
    );
    expect(
      find.byKey(ValueKey('sftp-transfer-progress-${latest.id}')),
      findsOneWidget,
    );
    expect(latest.transferred.value, 7);
    expect(controller.summaryOf('s1').count, 1);
    await tester.runAsync(() => controller.cancelSession('s1'));
  });

  testWidgets('批量重复提交同一组目标，检查路径时只采用最新来源', (tester) async {
    final files = InMemoryLocalFileRepository();
    final engine = _RetryUploadSession(localFiles: files);
    addTearDown(engine.disposeUploads);
    await pumpPanel(tester, files: files, sshEngine: engine);
    final controller = Get.find<TransferController>();
    final source = browserPane(tester, FileBrowserSide.local);
    for (final folder in ['first', 'last']) {
      source.onTransfer([
        for (var i = 0; i < 64; i++)
          FileBrowserEntry(
            name: '$i.txt',
            path: '/$folder/$i.txt',
            isDir: false,
            size: 10,
          ),
      ]);
    }
    await tester.pump();
    expect(controller.tasks, hasLength(64));
    expect(
      controller.tasks.every((task) => task.localPath.startsWith('/last/')),
      isTrue,
    );
    expect(engine.attempts, hasLength(3));
    await tester.runAsync(() => controller.cancelSession('s1'));
  });

  testWidgets('面板批量取消会解绑已结束项，失败项仍可重试并刷新目标目录', (tester) async {
    final files = InMemoryLocalFileRepository();
    final engine = _RetryUploadSession(localFiles: files);
    addTearDown(engine.disposeUploads);
    await pumpPanel(tester, files: files, sshEngine: engine);
    final controller = Get.find<TransferController>();
    final source = browserPane(tester, FileBrowserSide.local);
    final items = [
      for (var i = 0; i < 64; i++)
        FileBrowserEntry(
          name: 'batch-$i.txt',
          path: '/local/batch-$i.txt',
          isDir: false,
          size: 10,
        ),
    ];
    source.onTransfer(items);
    await tester.pump();
    expect(controller.tasks, hasLength(64));
    expect(engine.attempts, hasLength(3));
    final failed = controller.tasks.last;
    await tester.runAsync(() async {
      engine.attempts.first.addError(const SshEngineException('失败'));
      await Future<void>.delayed(Duration.zero);
    });
    await tester.pumpAndSettle();
    expect(failed.status.value, TransferStatus.failed);
    expect(engine.attempts, hasLength(4));
    await tester.tap(find.byKey(const ValueKey('sftp-transfer-cancel-all')));
    await tester.pump();
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pumpAndSettle();
    expect(engine.attempts, hasLength(4));
    expect(
      controller.tasks.where(
        (task) => task.status.value == TransferStatus.cancelled,
      ),
      hasLength(63),
    );
    expect(remoteController(tester).recentDirectories, isEmpty);
    await tester.tap(find.byKey(const ValueKey('sftp-transfer-retry-all')));
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pumpAndSettle();
    expect(engine.attempts, hasLength(5));
    expect(engine.uploads.last, engine.uploads.first);
    engine.fs['/home/test']!.add(_file('batch-0.txt', 10));
    engine.attempts.last.add(
      const SftpTransferProgress(transferred: 10, total: 10),
    );
    unawaited(engine.attempts.last.close());
    await tester.pumpAndSettle();
    expect(failed.status.value, TransferStatus.done);
    expect(remoteController(tester).recentDirectories, ['/home/test']);
    expect(fileIn('remote', 'batch-0.txt'), findsOneWidget);
  });

  testWidgets('目录内同名文件支持跳过且后续沿用决定，保留已有目录内容', (tester) async {
    final files = InMemoryLocalFileRepository()
      ..putFile('/local/downloads/a.txt', 10)
      ..putFile('/local/downloads/b.txt', 20)
      ..putFile('/local/downloads/new.txt', 30);
    final engine = await pumpPanel(tester, files: files);
    await engine.createDir('/home/test/downloads');
    engine.fs['/home/test/downloads']!.addAll([
      _file('a.txt', 1),
      _file('b.txt', 2),
    ]);
    await selectFile(tester, 'local', 'downloads');
    await tester.tap(findAppIconButton('上传所选文件'));
    await tester.pumpAndSettle();
    expect(find.text('覆盖「a.txt」？'), findsOneWidget);
    await tester.tap(find.text('后续文件采用相同操作'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('跳过'));
    await pumpUntil(
      tester,
      () =>
          Get.find<TransferController>().tasks.single.status.value ==
          TransferStatus.done,
    );
    await tester.pumpAndSettle();
    expect(find.byType(AppDialog), findsNothing);
    expect(engine.uploads, [
      ('/local/downloads/new.txt', '/home/test/downloads/new.txt'),
    ]);
    expect(
      engine.fs['/home/test/downloads']!
          .firstWhere((entry) => entry.name == 'a.txt')
          .size,
      1,
    );
    expect(Get.find<TransferController>().tasks.single.transferred.value, 30);
    expect(remoteController(tester).recentDirectories, ['/home/test']);
  });

  testWidgets('目录传输全部跳过且未写入任何目录时，不记录历史', (tester) async {
    final files = InMemoryLocalFileRepository()
      ..putFile('/local/downloads/a.txt', 10);
    final engine = await pumpPanel(tester, files: files);
    await engine.createDir('/home/test/downloads');
    engine.fs['/home/test/downloads']!.add(_file('a.txt', 1));
    await selectFile(tester, 'local', 'downloads');
    await tester.tap(findAppIconButton('上传所选文件'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('跳过'));
    final task = Get.find<TransferController>().tasks.single;
    await pumpUntil(tester, () => task.status.value == TransferStatus.done);
    expect(engine.uploads, isEmpty);
    expect(remoteController(tester).recentDirectories, isEmpty);
  });

  testWidgets('多选后文件菜单的上传命令传输全部所选文件', (tester) async {
    final files = InMemoryLocalFileRepository()..putFile('/local/a.txt', 10);
    final engine = await pumpPanel(tester, files: files);
    await selectFile(tester, 'local', 'a.txt');
    await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
    await selectFile(tester, 'local', 'upload.txt');
    await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
    final row = find.byKey(const ValueKey('sftp-local-row-/local/a.txt'));
    await tester.tap(row, buttons: kSecondaryMouseButton);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.text('上传'));
    await tester.pumpAndSettle();
    expect(engine.uploads, [
      ('/local/a.txt', '/home/test/a.txt'),
      ('/local/upload.txt', '/home/test/upload.txt'),
    ]);
  });

  testWidgets('键盘 Shift+End 选择范围，Home 返回首项', (tester) async {
    final files = InMemoryLocalFileRepository()
      ..putFile('/local/a.txt', 10)
      ..putFile('/local/b.txt', 10);
    await pumpPanel(tester, files: files);
    await selectFile(tester, 'local', 'a.txt');
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.end);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await tester.pumpAndSettle();
    expect(selectedPaths('local'), hasLength(3));
    await tester.sendKeyEvent(LogicalKeyboardKey.home);
    await tester.pumpAndSettle();
    expect(selectedPaths('local'), {'sftp-local-row-/local/downloads'});
  });

  testWidgets('批量下载取消目录授权时结束整个批次，不逐个重复请求授权', (tester) async {
    final files = InMemoryLocalFileRepository()
      ..deniedDirectories.add('/local/downloads');
    var selections = 0;
    final engine = await pumpPanel(
      tester,
      files: files,
      directoryPicker: ({initialDirectory, confirmButtonText}) async {
        selections++;
        return null;
      },
    );
    engine.fs['/home/test']!.add(_file('a.txt', 10));
    await tester.tap(findAppIconButton('刷新').last);
    await tester.pumpAndSettle();
    await selectFile(tester, 'remote', 'a.txt');
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await selectFile(tester, 'remote', 'readme.txt');
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await dragFile(
      tester,
      fileIn('remote', 'a.txt'),
      tester.getCenter(fileIn('local', 'downloads')),
    );
    expect(selections, 1);
    expect(engine.downloads, isEmpty);
    expect(Get.find<TransferController>().tasks, isEmpty);
  });

  testWidgets('刷新保留有效多选，切换目录清空选择', (tester) async {
    final files = InMemoryLocalFileRepository()..putFile('/local/a.txt', 10);
    await pumpPanel(tester, files: files);
    await selectFile(tester, 'local', 'a.txt');
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await selectFile(tester, 'local', 'upload.txt');
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    files.fs['/local']!.removeWhere((entry) => entry.name == 'a.txt');
    await tester.tap(findAppIconButton('刷新').first);
    await tester.pumpAndSettle();
    expect(selectedPaths('local'), {'sftp-local-row-/local/upload.txt'});
    await openLocalDownloads(tester);
    expect(selectedPaths('local'), isEmpty);
    await tester.tap(pathSegment('local', '/local'));
    await tester.pumpAndSettle();
    expect(selectedPaths('local'), isEmpty);
  });

  testWidgets('单路径检查能发现等待确认期间新增的同名文件，无须重新列目录', (tester) async {
    final files = InMemoryLocalFileRepository()..putFile('/local/a.txt', 10);
    final engine = _TargetSession()..targets['/home/test/a.txt'] = false;
    await pumpPanel(tester, files: files, sshEngine: engine);
    engine.listFailure = const SshEngineException('不应重新列目录');
    await selectFile(tester, 'local', 'a.txt');
    await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
    await selectFile(tester, 'local', 'upload.txt');
    await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
    await tester.tap(findAppIconButton('上传所选文件'));
    await tester.pumpAndSettle();
    expect(engine.checked, ['/home/test/a.txt']);
    expect(find.text('覆盖「a.txt」？'), findsOneWidget);
    engine.targets['/home/test/upload.txt'] = false;
    await tester.tap(find.text('跳过'));
    await tester.pumpAndSettle();
    expect(engine.checked, ['/home/test/a.txt', '/home/test/upload.txt']);
    expect(find.text('覆盖「upload.txt」？'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(engine.uploads, isEmpty);
  });

  testWidgets('批量传输跳过当前同名文件后继续下一项', (tester) async {
    final files = InMemoryLocalFileRepository()..putFile('/local/a.txt', 10);
    final engine = await pumpPanel(tester, files: files);
    engine.fs['/home/test']!.add(_file('a.txt', 5));
    await selectFile(tester, 'local', 'a.txt');
    await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
    await selectFile(tester, 'local', 'upload.txt');
    await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
    await tester.tap(findAppIconButton('上传所选文件'));
    await tester.pumpAndSettle();
    expect(find.text('覆盖「a.txt」？'), findsOneWidget);
    expect(engine.uploads, isEmpty);
    await tester.tap(find.text('跳过'));
    await tester.pumpAndSettle();
    expect(engine.uploads, [('/local/upload.txt', '/home/test/upload.txt')]);
  });

  for (final source in ['local', 'remote']) {
    for (final overwrite in [true, false]) {
      testWidgets('$source 批量${overwrite ? '覆盖' : '跳过'}后续冲突，新批次重新询问', (
        tester,
      ) async {
        final files = InMemoryLocalFileRepository()
          ..putFile('/local/a.txt', 10)
          ..putFile('/local/b.txt', 20);
        final engine = await pumpPanel(tester, files: files);
        engine.fs['/home/test']!.addAll([_file('a.txt', 1), _file('b.txt', 2)]);
        await tester.tap(findAppIconButton('刷新').last);
        await tester.pumpAndSettle();
        final names = [
          'a.txt',
          'b.txt',
          source == 'local' ? 'upload.txt' : 'readme.txt',
        ];
        await selectFile(tester, source, names.first);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
        for (final name in names.skip(1)) {
          await selectFile(tester, source, name);
        }
        await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
        final command = source == 'local' ? '上传所选文件' : '下载所选文件';
        await tester.tap(findAppIconButton(command));
        await tester.pumpAndSettle();
        expect(find.text('覆盖「a.txt」？'), findsOneWidget);
        await tester.tap(find.text('后续文件采用相同操作'));
        await tester.pumpAndSettle();
        await tester.tap(find.text(overwrite ? '覆盖' : '跳过'));
        await tester.pumpAndSettle();
        expect(find.byType(AppDialog), findsNothing);
        final transfers = source == 'local' ? engine.uploads : engine.downloads;
        expect(transfers, hasLength(overwrite ? 3 : 1));
        if (!overwrite) {
          expect(transfers.single.$1, endsWith(names.last));
        }
        await tester.tap(findAppIconButton(command));
        await tester.pumpAndSettle();
        expect(find.text('覆盖「a.txt」？'), findsOneWidget);
        expect(
          tester.widget<shadcn.Checkbox>(find.byType(shadcn.Checkbox)).state,
          shadcn.CheckboxState.unchecked,
        );
        await tester.tap(find.text('取消'));
        await tester.pumpAndSettle();
        expect(transfers, hasLength(overwrite ? 3 : 1));
      });
    }
  }

  testWidgets('未勾选时逐项询问，取消会停止本批次的剩余文件', (tester) async {
    final files = InMemoryLocalFileRepository()
      ..putFile('/local/a.txt', 10)
      ..putFile('/local/b.txt', 20);
    final engine = await pumpPanel(tester, files: files);
    engine.fs['/home/test']!.addAll([_file('a.txt', 1), _file('b.txt', 2)]);
    await selectFile(tester, 'local', 'a.txt');
    await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
    await selectFile(tester, 'local', 'b.txt');
    await selectFile(tester, 'local', 'upload.txt');
    await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
    await tester.tap(findAppIconButton('上传所选文件'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('跳过'));
    await tester.pumpAndSettle();
    expect(find.text('覆盖「b.txt」？'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(engine.uploads, isEmpty);
  });

  testWidgets('本地和远程文件按相同格式显示更新时间，未知时间显示横线', (tester) async {
    final files = InMemoryLocalFileRepository()
      ..putFile('/local/a.txt', 10, modified: DateTime(2026, 10, 13, 7, 8, 9));
    final engine = await pumpPanel(tester, files: files);
    engine.fs['/home/test']!.add(
      SftpDirEntry(
        name: 'dated.txt',
        isDir: false,
        size: 20,
        modified: DateTime(2026, 10, 12, 17, 18, 19),
      ),
    );
    await tester.tap(findAppIconButton('刷新').last);
    await tester.pumpAndSettle();
    expect(
      find.descendant(of: pane('local'), matching: find.text('更新时间')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: pane('remote'), matching: find.text('更新时间')),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: pane('local'),
        matching: find.text('2026-10-13 07:08:09'),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: pane('remote'),
        matching: find.text('2026-10-12 17:18:19'),
      ),
      findsOneWidget,
    );
    final unknown = find.byKey(
      const ValueKey('sftp-remote-row-/home/test/readme.txt'),
    );
    expect(
      find.descendant(of: unknown, matching: find.text('—')),
      findsOneWidget,
    );
    expect(
      formatFileModified(DateTime(2026, 10, 13, 7, 8, 9).toUtc()),
      '2026-10-13 07:08:09',
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('没有已完成任务时清理按钮仍有手形指针、悬停变色和提示', (tester) async {
    final highlightStrategy = FocusManager.instance.highlightStrategy;
    FocusManager.instance.highlightStrategy =
        FocusHighlightStrategy.alwaysTraditional;
    addTearDown(
      () => FocusManager.instance.highlightStrategy = highlightStrategy,
    );
    await pumpPanel(tester);
    final clear = findAppIconButton('清除已完成');
    final icon = find.descendant(
      of: clear,
      matching: findAppIcon(AppIcons.listX),
    );
    final idleColor = IconTheme.of(tester.element(icon)).color;
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: Offset.zero);
    await mouse.moveTo(tester.getCenter(clear));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));
    await tester.pump(const Duration(milliseconds: 250));
    expect(
      tester.binding.mouseTracker.debugDeviceActiveCursor(1),
      SystemMouseCursors.click,
    );
    expect(IconTheme.of(tester.element(icon)).color, isNot(idleColor));
    expect(
      find.descendant(of: clear, matching: find.byType(shadcn.Tooltip)),
      findsOneWidget,
    );
    expect(
      find.widgetWithText(shadcn.TooltipContainer, '清除已完成'),
      findsOneWidget,
    );
    await mouse.removePointer();
    await tester.pumpAndSettle();
    await tester.tap(clear);
    await tester.pumpAndSettle();
    final controller = Get.find<TransferController>();
    expect(controller.tasks, isEmpty);
    final running = TransferTask(
      id: 'running',
      sessionId: 's1',
      kind: TransferKind.upload,
      fileName: 'running.txt',
      remotePath: '/running.txt',
      localPath: '/local/running.txt',
    );
    controller.tasks.add(running);
    await tester.pumpAndSettle();
    await tester.tap(clear);
    await tester.pumpAndSettle();
    expect(controller.tasks, [running]);
    expect(tester.takeException(), isNull);
  });

  testWidgets('传输进度区默认高度稳定，可折叠展开且清理仅影响本标签', (tester) async {
    await pumpPanel(tester);
    final progress = find.byKey(const ValueKey('sftp-transfer-progress'));
    for (final label in ['展开传输进度', '清除已完成']) {
      final button = tester.widget<shadcn.IconButton>(
        find.descendant(
          of: findAppIconButton(label),
          matching: find.byType(shadcn.IconButton),
        ),
      );
      expect(button.variance, shadcn.ButtonVariance.text);
    }
    expect(tester.getSize(progress).height, 36);
    expect(find.byKey(const ValueKey('sftp-transfer-list')), findsNothing);
    final controller = Get.find<TransferController>();
    final foreign = TransferTask(
      id: 'other',
      sessionId: 's2',
      kind: TransferKind.upload,
      fileName: 'other.txt',
      remotePath: '/other.txt',
      localPath: '/local/other.txt',
    );
    foreign.status.value = TransferStatus.done;
    controller.tasks.add(foreign);
    for (var index = 0; index < 20; index++) {
      final task = TransferTask(
        id: 'test-$index',
        sessionId: 's1',
        kind: TransferKind.upload,
        fileName: 'test-$index.txt',
        remotePath: '/test-$index.txt',
        localPath: '/local/test-$index.txt',
      );
      task.status.value = TransferStatus.done;
      controller.tasks.add(task);
    }
    await tester.pumpAndSettle();
    expect(tester.getSize(progress).height, 36);
    expect(find.text('传输进度 · 20 项 · 0 项进行中'), findsOneWidget);
    await tester.tap(findAppIconButton('展开传输进度'));
    await tester.pumpAndSettle();
    expect(tester.getSize(progress).height, 240);
    await tester.tap(findAppIconButton('折叠传输进度'));
    await tester.pumpAndSettle();
    expect(tester.getSize(progress).height, 36);
    expect(find.byKey(const ValueKey('sftp-transfer-list')), findsNothing);
    await tester.tap(findAppIconButton('展开传输进度'));
    await tester.pumpAndSettle();
    expect(tester.getSize(progress).height, 240);
    final clear = findAppIconButton('清除已完成');
    expect(find.text('清除已完成'), findsNothing);
    expect(
      find.descendant(of: clear, matching: findAppIcon(AppIcons.listX)),
      findsOneWidget,
    );
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: Offset.zero);
    await mouse.moveTo(tester.getCenter(clear));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));
    await tester.pump(const Duration(milliseconds: 200));
    expect(
      find.widgetWithText(shadcn.TooltipContainer, '清除已完成'),
      findsOneWidget,
    );
    await mouse.removePointer();
    await tester.pumpAndSettle();
    await tester.tap(clear);
    await tester.pumpAndSettle();
    expect(controller.tasks, [foreign]);
    expect(tester.getSize(progress).height, 240);
    expect(find.text('暂无传输任务'), findsOneWidget);
    controller.tasks.add(
      TransferTask(
        id: 'first-after-clear',
        sessionId: 's1',
        kind: TransferKind.upload,
        fileName: 'new.txt',
        remotePath: '/new.txt',
        localPath: '/local/new.txt',
      )..status.value = TransferStatus.done,
    );
    await tester.pumpAndSettle();
    expect(find.text('暂无传输任务'), findsNothing);
    expect(find.text('new.txt'), findsOneWidget);
    expect(find.text('other.txt'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('上下拖动分隔线实时调整进度区，折叠展开保留高度与文件选择', (tester) async {
    final engine = await pumpPanel(tester);
    await selectFile(tester, 'local', 'upload.txt');
    final selection = selectedPaths('local');
    final progress = find.byKey(const ValueKey('sftp-transfer-progress'));
    final handle = find.byKey(const ValueKey('sftp-transfer-resize-handle'));
    await tester.tap(findAppIconButton('展开传输进度'));
    await tester.pumpAndSettle();
    expect(find.byType(shadcn.VerticalResizableDragger), findsOneWidget);
    final initialHeight = tester.getSize(progress).height;
    final fileHeight = tester.getSize(pane('local')).height;
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: Offset.zero);
    final start = tester.getCenter(handle);
    await mouse.moveTo(start);
    await tester.pump();
    expect(
      tester.binding.mouseTracker.debugDeviceActiveCursor(1),
      SystemMouseCursors.resizeRow,
    );
    await mouse.down(start);
    await mouse.moveTo(start - const Offset(0, 60));
    await tester.pump();
    expect(tester.getSize(progress).height, closeTo(initialHeight + 60, 0.1));
    await mouse.moveTo(start - const Offset(0, 100));
    await tester.pump();
    expect(tester.getSize(progress).height, closeTo(initialHeight + 100, 0.1));
    expect(
      tester.getSize(pane('local')).height,
      closeTo(fileHeight - 100, 0.1),
    );
    expect(
      tester.getSize(pane('remote')).height,
      closeTo(fileHeight - 100, 0.1),
    );
    await mouse.up();
    await mouse.removePointer();
    await tester.pumpAndSettle();
    await tester.tap(findAppIconButton('折叠传输进度'));
    await tester.pumpAndSettle();
    expect(
      tester.getSize(progress).height,
      AppTheme.transferProgressCollapsedHeight,
    );
    await tester.tap(findAppIconButton('展开传输进度'));
    await tester.pumpAndSettle();
    expect(tester.getSize(progress).height, closeTo(initialHeight + 100, 0.1));
    await tester.dragFrom(tester.getCenter(handle), const Offset(0, 40));
    await tester.pumpAndSettle();
    expect(tester.getSize(progress).height, closeTo(initialHeight + 60, 0.1));
    expect(selectedPaths('local'), selection);
    expect(engine.uploads, isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets('仅展开时支持拖动，折叠不可拖动，窗口缩小时保留文件列表空间', (tester) async {
    tester.view.physicalSize = const Size(1200, 700);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await pumpPanel(tester);
    final progress = find.byKey(const ValueKey('sftp-transfer-progress'));
    final handle = find.byKey(const ValueKey('sftp-transfer-resize-handle'));
    expect(
      tester
          .widget<shadcn.ResizablePanel>(
            find.byKey(const ValueKey('sftp-transfer-resizable')),
          )
          .direction,
      Axis.vertical,
    );
    expect(handle, findsNothing);
    final collapsedBoundary =
        tester.getTopLeft(progress) + const Offset(400, 1);
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: collapsedBoundary);
    await tester.pump();
    expect(
      tester.binding.mouseTracker.debugDeviceActiveCursor(1),
      isNot(SystemMouseCursors.resizeRow),
    );
    await tester.dragFrom(collapsedBoundary, const Offset(0, -124));
    await tester.pumpAndSettle();
    expect(
      tester.getSize(progress).height,
      AppTheme.transferProgressCollapsedHeight,
    );
    expect(findAppIconButton('展开传输进度'), findsOneWidget);
    expect(handle, findsNothing);
    await mouse.removePointer();
    await tester.tap(findAppIconButton('展开传输进度'));
    await tester.pumpAndSettle();
    await tester.dragFrom(tester.getCenter(handle), const Offset(0, -16));
    await tester.pumpAndSettle();
    expect(tester.getSize(progress).height, 256);
    expect(findAppIconButton('折叠传输进度'), findsOneWidget);
    await tester.dragFrom(tester.getCenter(handle), const Offset(0, -1000));
    await tester.pumpAndSettle();
    final maxHeight =
        tester.getSize(find.byType(SftpPanel)).height -
        AppTheme.fileBrowserMinHeight;
    expect(tester.getSize(progress).height, maxHeight);
    expect(tester.getSize(pane('local')).height, AppTheme.fileBrowserMinHeight);
    expect(
      tester.getSize(pane('remote')).height,
      AppTheme.fileBrowserMinHeight,
    );
    tester.view.physicalSize = const Size(1200, 260);
    await tester.pumpAndSettle();
    expect(tester.getSize(progress).height, 80);
    expect(tester.getSize(pane('local')).height, AppTheme.fileBrowserMinHeight);
    expect(tester.takeException(), isNull);
    tester.view.physicalSize = const Size(1200, 700);
    await tester.pumpAndSettle();
    expect(tester.getSize(progress).height, maxHeight);
    await tester.dragFrom(
      tester.getCenter(handle),
      Offset(0, maxHeight - AppTheme.transferProgressMinHeight),
    );
    await tester.pumpAndSettle();
    expect(tester.getSize(progress).height, AppTheme.transferProgressMinHeight);
    await tester.dragFrom(tester.getCenter(handle), const Offset(0, 200));
    await tester.pumpAndSettle();
    expect(
      tester.getSize(progress).height,
      AppTheme.transferProgressCollapsedHeight,
    );
    expect(findAppIconButton('展开传输进度'), findsOneWidget);
    expect(handle, findsNothing);
    await tester.dragFrom(
      tester.getTopLeft(progress) + const Offset(400, 1),
      const Offset(0, -100),
    );
    await tester.pumpAndSettle();
    expect(
      tester.getSize(progress).height,
      AppTheme.transferProgressCollapsedHeight,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('传输记录从顶部排列，文件名进度条保持居中且路径显示在下一行', (tester) async {
    await pumpPanel(tester);
    final controller = Get.find<TransferController>();
    for (var count = 1; count <= 2; count++) {
      final task = TransferTask(
        id: 'center-$count',
        sessionId: 's1',
        kind: TransferKind.upload,
        fileName: 'center-$count.txt',
        remotePath: '/center-$count.txt',
        localPath: '/local/center-$count.txt',
      );
      task.status.value = TransferStatus.done;
      controller.tasks.add(task);
      if (count == 1) await tester.tap(findAppIconButton('展开传输进度'));
      await tester.pumpAndSettle();
      final list = tester.getRect(
        find.byKey(const ValueKey('sftp-transfer-list')),
      );
      final first = tester.getRect(
        find.byKey(const ValueKey('sftp-transfer-row-center-1')),
      );
      final content = tester.getRect(
        find.byKey(ValueKey('sftp-transfer-content-center-$count')),
      );
      expect(first.top, closeTo(list.top, 0.5));
      expect(
        tester
            .getCenter(find.byKey(ValueKey('sftp-transfer-name-${task.id}')))
            .dy,
        closeTo(content.center.dy, 0.5),
      );
      expect(
        tester
            .getCenter(
              find.byKey(ValueKey('sftp-transfer-progress-${task.id}')),
            )
            .dy,
        closeTo(content.center.dy, 0.5),
      );
      final path = find.byKey(ValueKey('sftp-transfer-path-${task.id}'));
      expect(tester.widget<Text>(path).data, '/local/center-$count.txt');
      expect(tester.getRect(path).top, greaterThanOrEqualTo(content.bottom));
    }
    expect(tester.takeException(), isNull);
  });

  testWidgets('本地目录可进入与返回，不改变远程目录', (tester) async {
    await pumpPanel(tester);
    await tester.tap(fileIn('local', 'downloads'));
    await tester.pump(const Duration(milliseconds: 80));
    await tester.tap(fileIn('local', 'downloads'));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('sftp-path-/local/downloads')),
      findsOneWidget,
    );
    expect(find.byKey(const ValueKey('sftp-path-/home/test')), findsOneWidget);
    await tester.tap(pathSegment('local', '/local'));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('sftp-path-/local')), findsOneWidget);
  });

  testWidgets('受限目录直接请求系统授权，不出现 Flutter 授权弹框', (tester) async {
    final files = InMemoryLocalFileRepository()
      ..deniedDirectories.add('/local/downloads');
    final selections = <(String?, String?)>[];
    await pumpPanel(
      tester,
      files: files,
      directoryPicker: ({initialDirectory, confirmButtonText}) async {
        selections.add((initialDirectory, confirmButtonText));
        files.deniedDirectories.remove(initialDirectory);
        return initialDirectory;
      },
    );
    await openLocalDownloads(tester);
    expect(find.byType(AppDialog), findsNothing);
    expect(selections, [('/local/downloads', '授权访问')]);
    expect(
      find.byKey(const ValueKey('sftp-path-/local/downloads')),
      findsOneWidget,
    );
    expect(find.byKey(const ValueKey('sftp-path-/home/test')), findsOneWidget);
    expect(localController(tester).permissionDeniedPath.value, isNull);
    expect(tester.takeException(), isNull);
  });

  testWidgets('取消系统授权后保留原目录，可通过授权按钮重试', (tester) async {
    final files = InMemoryLocalFileRepository()
      ..deniedDirectories.add('/local/downloads');
    var selections = 0;
    await pumpPanel(
      tester,
      files: files,
      directoryPicker: ({initialDirectory, confirmButtonText}) async {
        selections++;
        return null;
      },
    );
    await openLocalDownloads(tester);
    expect(selections, 1);
    expect(find.byKey(const ValueKey('sftp-path-/local')), findsOneWidget);
    expect(fileIn('local', 'upload.txt'), findsOneWidget);
    expect(find.text('需要授权才能访问此文件夹'), findsOneWidget);
    await tester.tap(find.widgetWithText(shadcn.OutlineButton, '授权访问'));
    await tester.pumpAndSettle();
    expect(find.byType(AppDialog), findsNothing);
    expect(selections, 2);
    expect(find.byKey(const ValueKey('sftp-path-/local')), findsOneWidget);
    expect(fileIn('local', 'downloads'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('选择窗口返回后仍无权限时保留提示，不反复弹窗', (tester) async {
    final files = InMemoryLocalFileRepository()
      ..deniedDirectories.add('/local/downloads');
    var selections = 0;
    await pumpPanel(
      tester,
      files: files,
      directoryPicker: ({initialDirectory, confirmButtonText}) async {
        selections++;
        return initialDirectory;
      },
    );
    await openLocalDownloads(tester);
    expect(selections, 1);
    expect(find.text('授权访问文件夹'), findsNothing);
    expect(find.text('需要授权才能访问此文件夹'), findsOneWidget);
    expect(find.byKey(const ValueKey('sftp-path-/local')), findsOneWidget);
  });

  testWidgets('普通目录读取失败不提示授权', (tester) async {
    final files = InMemoryLocalFileRepository()..fs.remove('/local/downloads');
    var selections = 0;
    await pumpPanel(
      tester,
      files: files,
      directoryPicker: ({initialDirectory, confirmButtonText}) async {
        selections++;
        return initialDirectory;
      },
    );
    await openLocalDownloads(tester);
    expect(find.text('无法读取本地目录，请重试'), findsOneWidget);
    expect(find.text('授权访问文件夹'), findsNothing);
    expect(find.text('授权访问'), findsNothing);
    expect(selections, 0);
  });

  testWidgets('首次打开用户目录受限时自动请求系统授权并加载', (tester) async {
    final files = InMemoryLocalFileRepository()
      ..deniedDirectories.add('/local');
    final selections = <String?>[];
    await pumpPanel(
      tester,
      files: files,
      directoryPicker: ({initialDirectory, confirmButtonText}) async {
        selections.add(initialDirectory);
        files.deniedDirectories.remove(initialDirectory);
        return initialDirectory;
      },
    );
    expect(selections, ['/local']);
    expect(find.byType(AppDialog), findsNothing);
    expect(find.byKey(const ValueKey('sftp-path-/local')), findsOneWidget);
    expect(fileIn('local', 'upload.txt'), findsOneWidget);
  });

  testWidgets('系统选择窗口出错时提示重试并保留原目录', (tester) async {
    final files = InMemoryLocalFileRepository()
      ..deniedDirectories.add('/local/downloads');
    await pumpPanel(
      tester,
      files: files,
      directoryPicker: ({initialDirectory, confirmButtonText}) async =>
          throw PlatformException(code: 'picker_failed'),
    );
    await openLocalDownloads(tester);
    expect(find.byKey(const ValueKey('sftp-path-/local')), findsOneWidget);
    expect(find.text('无法打开目录选择窗口，请重试'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pump(const Duration(seconds: 6));
    await tester.pumpAndSettle();
  });

  testWidgets('初始授权取消后展示用户目录路径，并保留重试入口', (tester) async {
    final files = InMemoryLocalFileRepository()
      ..deniedDirectories.add('/local');
    var selections = 0;
    await pumpPanel(
      tester,
      files: files,
      directoryPicker: ({initialDirectory, confirmButtonText}) async {
        selections++;
        return null;
      },
    );
    expect(selections, 1);
    expect(find.byKey(const ValueKey('sftp-path-/local')), findsOneWidget);
    expect(find.widgetWithText(shadcn.OutlineButton, '授权访问'), findsOneWidget);
  });

  testWidgets('迟到的授权选择不能覆盖后续导航', (tester) async {
    final files = InMemoryLocalFileRepository()
      ..deniedDirectories.add('/local/downloads');
    final selection = Completer<String?>();
    await pumpPanel(
      tester,
      files: files,
      directoryPicker: ({initialDirectory, confirmButtonText}) =>
          selection.future,
    );
    await openLocalDownloads(tester);
    await localController(tester).navigate('/local');
    files.deniedDirectories.clear();
    selection.complete('/local/downloads');
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('sftp-path-/local')), findsOneWidget);
    expect(fileIn('local', 'upload.txt'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('关闭面板后忽略系统选择窗口的授权结果', (tester) async {
    final files = InMemoryLocalFileRepository()
      ..deniedDirectories.add('/local/downloads');
    final selection = Completer<String?>();
    await pumpPanel(
      tester,
      files: files,
      directoryPicker: ({initialDirectory, confirmButtonText}) =>
          selection.future,
    );
    await openLocalDownloads(tester);
    final local = localController(tester);
    await tester.pumpWidget(
      ShadcnTestApp(home: const shadcn.Scaffold(child: SizedBox.shrink())),
    );
    files.deniedDirectories.clear();
    selection.complete('/local/downloads');
    await tester.pumpAndSettle();
    expect(local.isClosed, isTrue);
    expect(local.cwd.value, '/local');
    expect(tester.takeException(), isNull);
  });

  testWidgets('会话替换后忽略旧面板的授权选择', (tester) async {
    final files = InMemoryLocalFileRepository()
      ..deniedDirectories.add('/local/downloads');
    final selection = Completer<String?>();
    await pumpPanel(
      tester,
      files: files,
      directoryPicker: ({initialDirectory, confirmButtonText}) =>
          selection.future,
    );
    await openLocalDownloads(tester);
    final oldLocal = localController(tester);
    await tester.pumpWidget(
      ShadcnTestApp(
        home: shadcn.Scaffold(
          child: SftpPanel(
            localFiles: InMemoryLocalFileRepository(),
            session: Session(
              id: 's2',
              host: host,
              phase: SessionPhase.ready,
              engineSession: FakeSftpSession(),
            ),
          ),
        ),
      ),
    );
    files.deniedDirectories.clear();
    selection.complete('/local/downloads');
    await tester.pumpAndSettle();
    expect(oldLocal.isClosed, isTrue);
    expect(find.byKey(const ValueKey('sftp-path-/local')), findsOneWidget);
    expect(fileIn('local', 'upload.txt'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('下载到受限目录行时先授权，再使用原落点传输', (tester) async {
    final files = InMemoryLocalFileRepository()
      ..deniedDirectories.add('/local/downloads');
    final engine = await pumpPanel(
      tester,
      files: files,
      directoryPicker: ({initialDirectory, confirmButtonText}) async {
        files.deniedDirectories.remove(initialDirectory);
        return initialDirectory;
      },
    );
    await dragFile(
      tester,
      fileIn('remote', 'readme.txt'),
      tester.getCenter(fileIn('local', 'downloads')),
    );
    expect(find.byType(AppDialog), findsNothing);
    expect(engine.downloads, [
      ('/home/test/readme.txt', '/local/downloads/readme.txt'),
    ]);
    expect(find.byKey(const ValueKey('sftp-path-/local')), findsOneWidget);
  });

  testWidgets('取消下载目录授权不传输，重新拖拽可授权后下载', (tester) async {
    final files = InMemoryLocalFileRepository()
      ..deniedDirectories.add('/local/downloads');
    var selections = 0;
    final engine = await pumpPanel(
      tester,
      files: files,
      directoryPicker: ({initialDirectory, confirmButtonText}) async {
        if (++selections == 1) return null;
        files.deniedDirectories.remove(initialDirectory);
        return initialDirectory;
      },
    );
    await dragFile(
      tester,
      fileIn('remote', 'readme.txt'),
      tester.getCenter(fileIn('local', 'downloads')),
    );
    expect(engine.downloads, isEmpty);
    expect(Get.find<TransferController>().tasks, isEmpty);
    await dragFile(
      tester,
      fileIn('remote', 'readme.txt'),
      tester.getCenter(fileIn('local', 'downloads')),
    );
    expect(engine.downloads, [
      ('/home/test/readme.txt', '/local/downloads/readme.txt'),
    ]);
  });

  testWidgets('授权时选了其他目录，不改变下载落点或开始传输', (tester) async {
    final files = InMemoryLocalFileRepository()
      ..deniedDirectories.add('/local/downloads');
    final engine = await pumpPanel(
      tester,
      files: files,
      directoryPicker: ({initialDirectory, confirmButtonText}) async =>
          '/local',
    );
    await dragFile(
      tester,
      fileIn('remote', 'readme.txt'),
      tester.getCenter(fileIn('local', 'downloads')),
    );
    expect(engine.downloads, isEmpty);
    expect(Get.find<TransferController>().tasks, isEmpty);
    expect(find.byKey(const ValueKey('sftp-path-/local')), findsOneWidget);
    expect(find.text('需要授权才能访问此文件夹'), findsOneWidget);
    await tester.pump(const Duration(seconds: 6));
    await tester.pumpAndSettle();
  });

  testWidgets('本地文件拖到远程空白处上传，完成后刷新远程列表', (tester) async {
    final engine = await pumpPanel(tester);
    await dragFile(
      tester,
      fileIn('local', 'upload.txt'),
      tester.getCenter(pane('remote')),
    );
    expect(engine.uploads, [('/local/upload.txt', '/home/test/upload.txt')]);
    expect(fileIn('remote', 'upload.txt'), findsOneWidget);
    expect(
      Get.find<TransferController>().tasks.single.status.value,
      TransferStatus.done,
    );
  });

  testWidgets('远程文件拖到本地空白处下载，完成后刷新本地列表', (tester) async {
    final engine = await pumpPanel(tester);
    await dragFile(
      tester,
      fileIn('remote', 'readme.txt'),
      tester.getCenter(pane('local')),
    );
    expect(engine.downloads, [('/home/test/readme.txt', '/local/readme.txt')]);
    expect(fileIn('local', 'readme.txt'), findsOneWidget);
  });

  testWidgets('拖到另一侧的文件夹行，传入该文件夹且保留当前目录', (tester) async {
    final settings = registerSettings();
    final engine = await pumpPanel(tester);
    await dragFile(
      tester,
      fileIn('local', 'upload.txt'),
      tester.getCenter(fileIn('remote', 'logs')),
    );
    expect(remoteController(tester).recentDirectories, ['/home/test/logs']);
    expect(settings.recentLocalDirectories, isEmpty);
    await dragFile(
      tester,
      fileIn('remote', 'readme.txt'),
      tester.getCenter(fileIn('local', 'downloads')),
    );
    expect(engine.uploads, [
      ('/local/upload.txt', '/home/test/logs/upload.txt'),
    ]);
    expect(engine.downloads, [
      ('/home/test/readme.txt', '/local/downloads/readme.txt'),
    ]);
    expect(settings.recentLocalDirectories, ['/local/downloads']);
    expect(remoteController(tester).recentDirectories, ['/home/test/logs']);
    expect(find.byKey(const ValueKey('sftp-path-/local')), findsOneWidget);
    expect(find.byKey(const ValueKey('sftp-path-/home/test')), findsOneWidget);
  });

  testWidgets('同侧拖放不发起传输', (tester) async {
    final engine = await pumpPanel(tester);
    await dragFile(
      tester,
      fileIn('local', 'upload.txt'),
      tester.getCenter(pane('local')),
    );
    expect(engine.uploads, isEmpty);
    expect(Get.find<TransferController>().tasks, isEmpty);
  });

  testWidgets('同名文件先确认覆盖，取消不下载，确认后才开始', (tester) async {
    final engine = await pumpPanel(tester);
    engine.localFiles!.putFile('/local/readme.txt', 50);
    await dragFile(
      tester,
      fileIn('remote', 'readme.txt'),
      tester.getCenter(pane('local')),
    );
    expect(find.text('覆盖「readme.txt」？'), findsOneWidget);
    expect(engine.downloads, isEmpty);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(Get.find<TransferController>().tasks, isEmpty);
    await dragFile(
      tester,
      fileIn('remote', 'readme.txt'),
      tester.getCenter(pane('local')),
    );
    await tester.tap(find.text('覆盖'));
    await tester.pumpAndSettle();
    expect(engine.downloads, [('/home/test/readme.txt', '/local/readme.txt')]);
  });

  testWidgets('初始定位家目录并列出内容（目录在前）', (tester) async {
    await pumpPanel(tester);

    expect(find.byKey(const ValueKey('sftp-path-/home/test')), findsOneWidget);
    expect(find.text('logs'), findsOneWidget);
    expect(find.text('readme.txt'), findsOneWidget);
    expect(find.text('42 B'), findsOneWidget);
  });

  testWidgets('双击目录进入，点击 Breadcrumb 返回祖先目录', (tester) async {
    await pumpPanel(tester);

    await tester.tap(fileIn('remote', 'logs'));
    await tester.pump(const Duration(milliseconds: 80));
    await tester.tap(fileIn('remote', 'logs'));
    await tester.pumpAndSettle();

    expect(
      find.byKey(const ValueKey('sftp-path-/home/test/logs')),
      findsOneWidget,
    );
    expect(find.text('app.log'), findsOneWidget);

    await tester.tap(pathSegment('remote', '/home/test'));
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('sftp-path-/home/test')), findsOneWidget);
    expect(find.text('readme.txt'), findsOneWidget);
  });

  testWidgets('两侧 Breadcrumb 可跳过多层到根目录，互不影响', (tester) async {
    final files = InMemoryLocalFileRepository()..fs['/'] = [];
    final engine = await pumpPanel(tester, files: files);
    engine.fs['/'] = [];
    expect(find.byType(shadcn.Breadcrumb), findsNWidgets(2));
    expect(findAppIconButton('上级目录'), findsNothing);
    await openLocalDownloads(tester);
    await tester.tap(pathSegment('local', '/'));
    await tester.pumpAndSettle();
    expect(localController(tester).cwd.value, '/');
    expect(find.byKey(const ValueKey('sftp-path-/home/test')), findsOneWidget);
    await tester.tap(pathSegment('remote', '/'));
    await tester.pumpAndSettle();
    expect(
      find.descendant(
        of: pane('remote'),
        matching: find.byKey(const ValueKey('sftp-path-/')),
      ),
      findsOneWidget,
    );
    expect(localController(tester).cwd.value, '/');
    expect(tester.takeException(), isNull);
  });

  testWidgets('本地 Breadcrumb 跳转受限祖先目录仍直接请求系统授权', (tester) async {
    final files = InMemoryLocalFileRepository()..deniedDirectories.add('/');
    final selections = <String?>[];
    await pumpPanel(
      tester,
      files: files,
      directoryPicker: ({initialDirectory, confirmButtonText}) async {
        selections.add(initialDirectory);
        expect(confirmButtonText, '授权访问');
        files.deniedDirectories.remove('/');
        files.fs['/'] = [];
        return '/';
      },
    );
    await tester.tap(pathSegment('local', '/'));
    await tester.pumpAndSettle();
    expect(selections, ['/']);
    expect(localController(tester).cwd.value, '/');
    expect(find.byType(AppDialog), findsNothing);
  });

  testWidgets('通过工具栏新建目录并出现在列表', (tester) async {
    final engine = await pumpPanel(tester);

    await tester.tap(mkdirButton('remote'));
    await tester.pumpAndSettle();
    final dialog = tester.widget<AppDialog>(find.byType(AppDialog));
    expect(dialog.maxWidth, AppTheme.folderDialogMaxWidth);
    final card = find.ancestor(
      of: find.widgetWithText(AppTextFormField, '名称'),
      matching: find.byType(shadcn.Card),
    );
    expect(tester.getSize(card).width, lessThanOrEqualTo(380));
    await tester.tap(find.text('确定'));
    await tester.pumpAndSettle();
    expect(find.text('必填'), findsOneWidget);
    expect(engine.fs.containsKey('/home/test/deploy'), isFalse);
    await tester.enterText(
      find.widgetWithText(AppTextFormField, '名称'),
      'deploy',
    );
    await tester.tap(find.text('确定'));
    await tester.pumpAndSettle();

    expect(engine.fs.containsKey('/home/test/deploy'), isTrue);
    expect(find.text('deploy'), findsOneWidget);
  });

  testWidgets('单次新建远程目录失败只弹提示，文件面板仍可操作', (tester) async {
    await pumpPanel(tester, sshEngine: _DeniedMkdirSession());
    final mkdir = mkdirButton('remote');
    await tester.tap(mkdir);
    await tester.pumpAndSettle();
    await tester.enterText(find.widgetWithText(AppTextFormField, '名称'), 'new');
    await tester.tap(find.text('确定'));
    await tester.pumpAndSettle();

    expect(find.text('远程目录不可写'), findsOneWidget);
    final pane = browserPane(tester, FileBrowserSide.remote);
    expect(pane.error, isNull);
    await tester.tap(mkdir);
    await tester.pumpAndSettle();
    expect(find.widgetWithText(AppTextFormField, '名称'), findsOneWidget);
    await tester.pump(const Duration(seconds: 6));
    await tester.pumpAndSettle();
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('两侧新建目录图标位于同一工具栏行，本地可创建或改名重试', (tester) async {
    final files = InMemoryLocalFileRepository()
      ..putFile('/local/downloads/existing.txt', 20);
    final engine = await pumpPanel(tester, files: files);
    await openLocalDownloads(tester);
    const directory = '/local/downloads';
    expect(localController(tester).cwd.value, directory);

    expect(findAppIconButton('新建目录'), findsNWidgets(2));
    for (final (side, title) in [('local', '本地文件'), ('remote', '远程文件')]) {
      expect(
        tester.getCenter(mkdirButton(side)).dy,
        closeTo(tester.getCenter(find.text(title)).dy, 0.5),
      );
    }
    await tester.tap(mkdirButton('local'));
    await tester.pumpAndSettle();
    expect(find.text('新建目录'), findsOneWidget);
    final name = find.widgetWithText(AppTextFormField, '名称');
    final confirm = find.widgetWithText(shadcn.PrimaryButton, '确定');
    await tester.enterText(name, '../outside');
    await tester.tap(confirm);
    await tester.pumpAndSettle();
    expect(find.text('请输入有效的目录名称'), findsOneWidget);
    expect(fileIn('local', 'existing.txt'), findsOneWidget);

    await tester.enterText(name, 'existing.txt');
    await tester.tap(confirm);
    await tester.pumpAndSettle();
    expect(find.text('目标位置已存在同名文件或目录'), findsOneWidget);
    expect((await files.entryAt('$directory/existing.txt')).size, 20);

    await tester.enterText(name, 'notes');
    await tester.tap(confirm);
    await tester.pumpAndSettle();
    expect(find.byType(AppDialog), findsNothing);
    expect(fileIn('local', 'notes'), findsOneWidget);
    expect((await files.entryAt('$directory/notes')).isDir, isTrue);
    expect(await files.listDirectory('$directory/notes'), isEmpty);
    expect(engine.uploads, isEmpty);

    final list = find.byKey(const ValueKey('sftp-local-file-list'));
    await tester.tapAt(
      tester.getRect(list).bottomCenter - const Offset(0, 24),
      buttons: kSecondaryMouseButton,
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.widgetWithText(shadcn.MenuButton, '新建目录'));
    await tester.pumpAndSettle();
    await tester.enterText(name, 'cancelled');
    await tester.tap(find.widgetWithText(shadcn.OutlineButton, '取消'));
    await tester.pumpAndSettle();
    expect(
      (await files.listDirectory(directory)).map((entry) => entry.name),
      unorderedEquals(['existing.txt', 'notes']),
    );
  });

  testWidgets('删除文件需确认并刷新列表', (tester) async {
    final engine = await pumpPanel(tester);

    // 打开 readme.txt 行的菜单选删除。
    await tester.tap(
      fileIn('remote', 'readme.txt'),
      buttons: kSecondaryMouseButton,
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.text('删除'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(shadcn.PrimaryButton, '删除'));
    await tester.pumpAndSettle();

    expect(engine.removed, ['/home/test/readme.txt']);
    expect(find.text('readme.txt'), findsNothing);
  });

  testWidgets('取消删除保留文件和当前目录', (tester) async {
    final engine = await pumpPanel(tester);
    await tester.tap(
      fileIn('remote', 'readme.txt'),
      buttons: kSecondaryMouseButton,
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.text('删除'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(engine.removed, isEmpty);
    expect(find.text('readme.txt'), findsOneWidget);
    expect(find.byKey(const ValueKey('sftp-path-/home/test')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('面板移除释放浏览控制器但保持 SSH 会话', (tester) async {
    final engine = await pumpPanel(tester);
    final panel = tester.state(find.byType(SftpPanel));
    final tag = 'sftp-s1-${identityHashCode(panel)}';
    final controller = Get.find<SftpController>(tag: tag);
    final localController = Get.find<LocalFileController>(tag: tag);
    await tester.pumpWidget(
      ShadcnTestApp(home: const shadcn.Scaffold(child: SizedBox.shrink())),
    );
    await tester.pumpAndSettle();
    expect(Get.isRegistered<SftpController>(tag: tag), isFalse);
    expect(controller.isClosed, isTrue);
    expect(localController.isClosed, isTrue);
    expect(engine.closes, 0);
  });

  testWidgets('会话替换重新绑定浏览状态，不沿用旧连接', (tester) async {
    final files = InMemoryLocalFileRepository();
    final firstEngine = _PendingUploadSession(localFiles: files);
    addTearDown(firstEngine.disposeUpload);
    await pumpPanel(tester, files: files, sshEngine: firstEngine);
    await selectFile(tester, 'local', 'upload.txt');
    await tester.tap(findAppIconButton('上传所选文件'));
    await tester.pumpAndSettle();
    final task = Get.find<TransferController>().tasks.single;
    expect(task.status.value, TransferStatus.running);
    final oldBrowser = remoteController(tester);
    final replacement = FakeSftpSession();
    replacement.fs['/home/test'] = [_file('replacement.txt', 10)];
    await tester.pumpWidget(
      ShadcnTestApp(
        home: shadcn.Scaffold(
          child: SftpPanel(
            localFiles: InMemoryLocalFileRepository(),
            session: Session(
              id: 's2',
              host: host,
              phase: SessionPhase.ready,
              engineSession: replacement,
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('replacement.txt'), findsOneWidget);
    expect(find.text('readme.txt'), findsNothing);
    expect(oldBrowser.isClosed, isTrue);
    replacement.fs['/home/test']!.add(_file('late.txt', 10));
    unawaited(firstEngine.progress.close());
    await tester.pumpAndSettle();
    expect(task.status.value, TransferStatus.done);
    expect(remoteController(tester).recentDirectories, isEmpty);
    expect(find.text('late.txt'), findsNothing);
    expect(oldBrowser.recentDirectories, isEmpty);
    expect(firstEngine.closes, 0);
    expect(tester.takeException(), isNull);
  });

  testWidgets('左右双栏支持拖拽调宽，传输汇总条点击任意文字区即可展开折叠', (tester) async {
    tester.view.physicalSize = const Size(1200, 700);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await pumpPanel(tester);
    final localWidthBefore = tester.getSize(pane('local')).width;
    final remoteWidthBefore = tester.getSize(pane('remote')).width;
    expect(localWidthBefore, closeTo(remoteWidthBefore, 2));

    await tester.dragFrom(
      tester.getCenter(find.byKey(const ValueKey('sftp-panes-resize-handle'))),
      const Offset(80, 0),
    );
    await tester.pumpAndSettle();
    expect(tester.getSize(pane('local')).width, greaterThan(localWidthBefore));
    expect(tester.getSize(pane('remote')).width, lessThan(remoteWidthBefore));

    await tester.dragFrom(
      tester.getCenter(find.byKey(const ValueKey('sftp-panes-resize-handle'))),
      const Offset(450, 0),
    );
    await tester.pumpAndSettle();
    final moreActions = find.byKey(
      const ValueKey('sftp-remote-toolbar-overflow'),
    );
    expect(
      find.byKey(const ValueKey('sftp-remote-edit-path')).hitTestable(),
      findsOneWidget,
    );
    expect(recentDirectories('remote').hitTestable(), findsOneWidget);
    expect(
      tester.getCenter(moreActions).dy,
      closeTo(tester.getCenter(find.text('远程文件')).dy, 0.5),
    );
    await tester.tap(moreActions);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.widgetWithText(shadcn.MenuButton, '新建目录'));
    await tester.pumpAndSettle();
    expect(find.byType(AppDialog), findsOneWidget);
    await tester.tap(find.widgetWithText(shadcn.OutlineButton, '取消'));
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('sftp-transfer-list')), findsNothing);
    final controller = Get.find<TransferController>();
    controller.tasks.add(
      TransferTask(
          id: 'hdr-1',
          sessionId: 's1',
          kind: TransferKind.upload,
          fileName: 'a.bin',
          remotePath: '/a.bin',
          localPath: '/local/a.bin',
        )
        ..total.value = 100
        ..transferred.value = 40,
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey('sftp-transfer-header-toggle')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('sftp-transfer-list')), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('sftp-transfer-header-toggle')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('sftp-transfer-list')), findsNothing);
  });

  testWidgets('文件列表表头支持按名称、大小、更新时间排序且目录始终置顶', (tester) async {
    final files = InMemoryLocalFileRepository()
      ..putFile('/local/small.txt', 10, modified: DateTime(2026, 1, 1))
      ..putFile('/local/big.txt', 5000, modified: DateTime(2026, 3, 1))
      ..putFile('/local/mid.txt', 500, modified: DateTime(2026, 2, 1));
    await pumpPanel(tester, files: files);

    double dyOf(String name) => tester.getTopLeft(fileIn('local', name)).dy;

    // 默认目录在前
    expect(dyOf('downloads'), lessThan(dyOf('big.txt')));

    // 点击大小：降序（big -> mid -> upload(2048? wait small/mid/big)），目录仍在最前
    await tester.tap(find.byKey(const ValueKey('sftp-local-sort-size')));
    await tester.pumpAndSettle();
    expect(dyOf('downloads'), lessThan(dyOf('big.txt')));
    expect(dyOf('big.txt'), lessThan(dyOf('mid.txt')));
    expect(dyOf('mid.txt'), lessThan(dyOf('small.txt')));

    // 再次点击大小：升序
    await tester.tap(find.byKey(const ValueKey('sftp-local-sort-size')));
    await tester.pumpAndSettle();
    expect(dyOf('downloads'), lessThan(dyOf('small.txt')));
    expect(dyOf('small.txt'), lessThan(dyOf('mid.txt')));
    expect(dyOf('mid.txt'), lessThan(dyOf('big.txt')));

    // 点击更新时间：最新优先
    await tester.tap(find.byKey(const ValueKey('sftp-local-sort-modified')));
    await tester.pumpAndSettle();
    expect(dyOf('downloads'), lessThan(dyOf('big.txt')));
    expect(dyOf('big.txt'), lessThan(dyOf('mid.txt')));
    expect(dyOf('mid.txt'), lessThan(dyOf('small.txt')));

    // 点击名称：A-Z，再点 Z-A
    await tester.tap(find.byKey(const ValueKey('sftp-local-sort-name')));
    await tester.pumpAndSettle();
    expect(dyOf('big.txt'), lessThan(dyOf('mid.txt')));
    await tester.tap(find.byKey(const ValueKey('sftp-local-sort-name')));
    await tester.pumpAndSettle();
    expect(dyOf('small.txt'), lessThan(dyOf('mid.txt')));
    expect(dyOf('mid.txt'), lessThan(dyOf('big.txt')));
  });

  testWidgets('增减筛选词保留排序，移除已不匹配的选择', (tester) async {
    final files = InMemoryLocalFileRepository()
      ..putFile('/local/log-1.txt', 10)
      ..putFile('/local/log-2.txt', 30)
      ..putFile('/local/note.txt', 20);
    await pumpPanel(tester, files: files);
    await tester.tap(find.byKey(const ValueKey('sftp-local-sort-size')));
    await tester.pumpAndSettle();
    await selectFile(tester, 'local', 'log-1.txt');
    await tester.tap(find.byKey(const ValueKey('sftp-local-filter-toggle')));
    await tester.pumpAndSettle();
    final filter = find.byKey(const ValueKey('sftp-local-filter'));
    final first = fileIn('local', 'log-1.txt');
    final second = fileIn('local', 'log-2.txt');
    Future<void> query(String text) async {
      await tester.enterText(filter, text);
      await tester.pumpAndSettle();
    }

    await query('LOG');
    expect(
      find.byKey(const ValueKey('sftp-local-selection-bar')),
      findsOneWidget,
    );
    await query('LOG-2');
    expect(first, findsNothing);
    expect(second, findsOneWidget);
    expect(
      find.byKey(const ValueKey('sftp-local-selection-bar')),
      findsNothing,
    );
    await query('LOG');
    expect(tester.getTopLeft(second).dy, lessThan(tester.getTopLeft(first).dy));
    await query('NOTE');
    expect(second, findsNothing);
    expect(fileIn('local', 'note.txt'), findsOneWidget);
  });

  testWidgets('支持路径直达、键盘导航、取消多选与键盘批量删除', (tester) async {
    final files = InMemoryLocalFileRepository()
      ..putFile('/local/a.txt', 120)
      ..putFile('/local/b.txt', 240);
    await pumpPanel(tester, files: files);

    // 远程输入路径模式：Esc 取消不跳转
    await tester.tap(find.byKey(const ValueKey('sftp-remote-edit-path')));
    await tester.pumpAndSettle();
    final remoteInput = find.byKey(const ValueKey('sftp-remote-path-input'));
    expect(remoteInput, findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(remoteInput, findsNothing);
    expect(find.byKey(const ValueKey('sftp-path-/home/test')), findsOneWidget);

    // 远程输入路径直达 /home/test/logs
    await tester.tap(find.byKey(const ValueKey('sftp-remote-edit-path')));
    await tester.pumpAndSettle();
    await tester.enterText(remoteInput, '/home/test/logs');
    await tester.tap(find.byKey(const ValueKey('sftp-remote-path-submit')));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('sftp-path-/home/test/logs')),
      findsOneWidget,
    );
    expect(find.text('app.log'), findsOneWidget);

    // 选中本地 downloads 目录后按 Enter 进入，按 Backspace 返回上一级
    await selectFile(tester, 'local', 'downloads');
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('sftp-path-/local/downloads')),
      findsOneWidget,
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.backspace);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('sftp-path-/local')), findsOneWidget);

    // 底部显示多选摘要并支持取消选择；Delete 可批量删除。
    await selectFile(tester, 'local', 'a.txt');
    await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
    await selectFile(tester, 'local', 'b.txt');
    await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
    expect(
      find.byKey(const ValueKey('sftp-local-selection-bar')),
      findsOneWidget,
    );
    expect(find.text('已选 2 项 · 360 B'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('sftp-local-selection-clear')));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('sftp-local-selection-bar')),
      findsNothing,
    );

    await selectFile(tester, 'local', 'a.txt');
    await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
    await selectFile(tester, 'local', 'b.txt');
    await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.delete);
    await tester.pumpAndSettle();
    await tester.tap(find.text('删除'));
    await tester.pumpAndSettle();
    expect(fileIn('local', 'a.txt'), findsNothing);
    expect(fileIn('local', 'b.txt'), findsNothing);
  });
}
