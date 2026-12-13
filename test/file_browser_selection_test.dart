import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:pagashell/presentation/components/app_list_row.dart';
import 'package:pagashell/presentation/sftp/file_browser_pane.dart';
import 'package:pagashell/presentation/theme/app_theme.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import 'support/shadcn_test_app.dart';

List<FileBrowserEntry> _entries(FileBrowserSide side, [int count = 4]) => [
  for (var index = 0; index < count; index++)
    FileBrowserEntry(
      path: '/${side.name}/${index == 0 ? 'folder' : '$index.txt'}',
      name: index == 0 ? 'folder' : '$index.txt',
      isDir: index == 0,
      size: 100,
    ),
];

class _Fixture {
  _Fixture({int count = 4})
    : local = _entries(FileBrowserSide.local, count),
      remote = _entries(FileBrowserSide.remote, count);

  List<FileBrowserEntry> local;
  final List<FileBrowserEntry> remote;
  final rebuild = ValueNotifier(0);
  final transfers = <(FileBrowserSide, List<FileBrowserEntry>)>[];
  final drops = <(FileTransferDrag, String)>[];
  bool active = true;
  bool loading = false;
  String sessionId = 's';
  String? error;
  String? directory;

  Future<void> open(WidgetTester tester) async {
    tester.view.physicalSize = const Size(1200, 600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(rebuild.dispose);
    await tester.pumpWidget(
      ShadcnTestApp(
        home: ValueListenableBuilder<int>(
          valueListenable: rebuild,
          builder: (context, value, _) => Row(
            children: [
              for (final side in FileBrowserSide.values)
                Expanded(
                  child: FileBrowserPane(
                    key: ValueKey(side),
                    sessionId: sessionId,
                    side: side,
                    cwd: directory ?? '/${side.name}',
                    entries: side == FileBrowserSide.local ? local : remote,
                    active: active,
                    loading: loading,
                    error: error,
                    onNavigate: (_) {},
                    onRefresh: () {},
                    onOpen: (_) {},
                    onTransfer: (entries) => transfers.add((side, entries)),
                    onDrop: (data, directory) => drops.add((data, directory)),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }
}

Finder _pane(FileBrowserSide side) =>
    find.byKey(ValueKey('sftp-${side.name}-pane'));
Finder _list(FileBrowserSide side) =>
    find.byKey(ValueKey('sftp-${side.name}-file-list'));
Finder _box(FileBrowserSide side) =>
    find.byKey(ValueKey('sftp-${side.name}-selection-box'));
Finder _row(FileBrowserSide side, String name) =>
    find.byKey(ValueKey('sftp-${side.name}-row-/${side.name}/$name'));

Draggable<FileTransferDrag> _firstFile(WidgetTester tester) =>
    tester.widget(find.byKey(const ValueKey('sftp-local-/local/1.txt')));

Set<String> _selected(WidgetTester tester, FileBrowserSide side) => tester
    .widgetList<AppSurfaceAction>(
      find.descendant(of: _pane(side), matching: find.byType(AppSurfaceAction)),
    )
    .where((row) => row.selected)
    .map((row) => (row.key! as ValueKey<String>).value.split('-row-').last)
    .toSet();

ScrollPosition _scroll(WidgetTester tester, FileBrowserSide side) => tester
    .state<ScrollableState>(
      find.descendant(of: _list(side), matching: find.byType(Scrollable)),
    )
    .position;

void main() {
  tearDown(Get.reset);

  testWidgets('键盘定位和反向缩选覆盖屏外文件，已交给传输的列表独立于后续选择', (tester) async {
    const side = FileBrowserSide.local;
    final fixture = _Fixture(count: 10000);
    await fixture.open(tester);
    final expected = fixture.local.skip(1).map((e) => e.name).toList()..sort();
    await tester.tap(_row(side, 'folder'));
    await tester.pump(kDoubleTapTimeout);
    await tester.sendKeyEvent(LogicalKeyboardKey.end);
    await tester.pump();
    expect(_selected(tester, side), {'/local/${expected.last}'});
    _scroll(tester, side).jumpTo(0);
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.end);
    expect(tester.binding.hasScheduledFrame, isTrue);
    await tester.pump();
    expect(_selected(tester, side), {'/local/${expected.last}'});
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.pumpAndSettle();
    expect(_selected(tester, side), {
      '/local/${expected[expected.length - 2]}',
    });
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.home);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await tester.pumpAndSettle();
    final send = findAppIconButton('上传所选文件');
    await tester.tap(send);
    await tester.pumpAndSettle();
    final selection = fixture.transfers.single.$2;
    expect(selection, hasLength(9998));
    expect(selection.first.name, expected.first);
    expect(selection.last.name, expected[expected.length - 2]);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyA);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pumpAndSettle();
    await tester.tap(send);
    await tester.pumpAndSettle();
    expect(fixture.transfers.last.$2, hasLength(10000));
    expect(fixture.transfers.last.$2.first.name, 'folder');
    expect(selection.map((e) => e.name), expected.take(expected.length - 1));
  });

  testWidgets('首次按 End 等底栏显示后定位，后续跨屏扩选在下一帧显示目标行', (tester) async {
    const side = FileBrowserSide.local;
    final fixture = _Fixture(count: 100);
    await fixture.open(tester);
    await tester.tap(_row(side, 'folder'));
    await tester.pump(kDoubleTapTimeout);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(_selected(tester, side), isEmpty);
    await tester.sendKeyEvent(LogicalKeyboardKey.end);
    await tester.pumpAndSettle();
    final bottom = tester.getBottomLeft(_list(side)).dy;
    expect(
      tester.getBottomLeft(_row(side, '99.txt')).dy,
      closeTo(bottom, 0.01),
    );
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.home);
    await tester.pump();
    expect(_firstFile(tester).data!.files, hasLength(100));
    expect(_scroll(tester, side).pixels, 0);
    await tester.sendKeyEvent(LogicalKeyboardKey.end);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await tester.pump();
    expect(_selected(tester, side), {'/local/99.txt'});
    expect(
      tester.getBottomLeft(_row(side, '99.txt')).dy,
      closeTo(bottom, 0.01),
    );
  });

  testWidgets('扩选复用高亮未变的行，拖动和右键上传各自保留当时的选区', (tester) async {
    const side = FileBrowserSide.local;
    final fixture = _Fixture();
    await fixture.open(tester);
    final first = _row(side, '1.txt');
    final last = _row(side, '3.txt');
    await tester.tap(first);
    await tester.pump(kDoubleTapTimeout);
    final selected = tester.widget(first);
    final normal = tester.widget(last);
    final single = _firstFile(tester).data!.files;
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await tester.pumpAndSettle();
    expect(tester.widget(first), same(selected));
    expect(tester.widget(last), same(normal));
    final pair = _firstFile(tester).data!.files;
    expect(pair.map((e) => e.name), ['1.txt', '2.txt']);
    await tester.tap(first, buttons: kSecondaryMouseButton);
    await tester.pumpAndSettle();
    expect(find.text('复制名称'), findsNothing);
    await tester.tap(find.widgetWithText(shadcn.MenuButton, '上传'));
    await tester.pumpAndSettle();
    await tester.tap(last);
    await tester.pump(kDoubleTapTimeout);
    expect(_selected(tester, side), {'/local/3.txt'});
    expect(single.single.name, '1.txt');
    expect(pair.map((e) => e.name), ['1.txt', '2.txt']);
    expect(fixture.transfers.single.$2, pair);
  });

  testWidgets('切换激活状态保留文件列表，更换会话或读目录出错时更新拖动数据', (tester) async {
    const side = FileBrowserSide.local;
    final fixture = _Fixture();
    await fixture.open(tester);
    await tester.tap(_row(side, '1.txt'));
    await tester.pump(kDoubleTapTimeout);
    final list = tester.widget(_list(side));
    final row = tester.widget(_row(side, '3.txt'));
    for (final active in [false, true]) {
      fixture.active = active;
      fixture.rebuild.value++;
      await tester.pumpAndSettle();
      expect(tester.widget(_list(side)), same(list));
      expect(tester.widget(_row(side, '3.txt')), same(row));
    }
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pumpAndSettle();
    expect(_selected(tester, side), {'/local/2.txt'});
    fixture.sessionId = 'another';
    fixture.rebuild.value++;
    await tester.pumpAndSettle();
    expect(_selected(tester, side), isEmpty);
    expect(_firstFile(tester).data!.sessionId, 'another');
    for (final error in ['error', null]) {
      fixture.error = error;
      fixture.rebuild.value++;
      await tester.pumpAndSettle();
      expect(_firstFile(tester).maxSimultaneousDrags, error == null ? 1 : 0);
    }
  });

  testWidgets('缩放时文件行随列宽阈值显示大小和更新时间', (tester) async {
    final fixture = _Fixture();
    await fixture.open(tester);
    final row = _row(FileBrowserSide.local, '1.txt');
    Finder cell(String value) =>
        find.descendant(of: row, matching: find.text(value));
    for (final width in [300.0, 250.0, 400.0]) {
      tester.view.physicalSize = Size(width * 2, 600);
      await tester.pumpAndSettle();
      expect(
        cell('100 B'),
        width >= AppTheme.fileSizeColumnMinPaneWidth
            ? findsOneWidget
            : findsNothing,
      );
      expect(
        cell('—'),
        width >= AppTheme.fileModifiedColumnMinPaneWidth
            ? findsOneWidget
            : findsNothing,
      );
    }
  });

  testWidgets('反向多选和排序保持屏幕顺序，目录变化不会改写拖动快照', (tester) async {
    const side = FileBrowserSide.local;
    final fixture = _Fixture();
    await fixture.open(tester);
    Future<void> click(String name) async {
      await tester.tap(_row(side, name));
      await tester.pump(kDoubleTapTimeout);
    }

    await click('3.txt');
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await click('1.txt');
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    List<FileBrowserEntry> snapshot() => _firstFile(tester).data!.files;
    final original = snapshot();
    expect(original.map((e) => e.name), ['1.txt', '3.txt']);
    expect(() => original.clear(), throwsUnsupportedError);
    await tester.tap(find.byKey(const ValueKey('sftp-local-sort-name')));
    await tester.pumpAndSettle();
    expect(snapshot().map((e) => e.name), ['3.txt', '1.txt']);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await tester.pumpAndSettle();
    expect(snapshot().map((e) => e.name), ['2.txt', '1.txt']);
    fixture.local = [fixture.local[0], fixture.local[1], fixture.local[3]];
    fixture.rebuild.value++;
    await tester.pumpAndSettle();
    expect(snapshot().single.name, '1.txt');
    expect(original.map((e) => e.name), ['1.txt', '3.txt']);
  });

  testWidgets('全选后反向框选多段、取消和补回间隙保留大小及传输顺序', (tester) async {
    const side = FileBrowserSide.local;
    final fixture = _Fixture(count: 9);
    await fixture.open(tester);
    await tester.tap(_row(side, 'folder'));
    await tester.pump(kDoubleTapTimeout);
    const ctrl = LogicalKeyboardKey.controlLeft;
    await tester.sendKeyDownEvent(ctrl);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyA);
    await tester.pumpAndSettle();
    final origin = tester.getTopLeft(_list(side));
    Future<void> box(int last, int first, {bool cancel = false}) async {
      final mouse = await tester.startGesture(
        origin + Offset(3, last * 34.0 + 24),
        kind: PointerDeviceKind.mouse,
      );
      await mouse.moveTo(origin + Offset(90, first * 34.0 + 10));
      await tester.pump();
      if (cancel) {
        await mouse.cancel();
      } else {
        await mouse.up();
      }
      await tester.pump();
    }

    await box(6, 5);
    await box(3, 2);
    await box(8, 0, cancel: true);
    expect(find.text('已选 5 项 · 400 B'), findsOneWidget);
    await tester.tap(findAppIconButton('上传所选文件'));
    final files = fixture.transfers.single.$2;
    const indices = [0, 1, 4, 7, 8];
    for (final index in [4, 2, 0, 3, 1, 2]) {
      expect(files[index], same(fixture.local[indices[index]]));
    }
    await box(7, 1);
    expect(_selected(tester, side), {
      for (final i in [0, 2, 3, 5, 6, 8]) fixture.local[i].path,
    });
    await tester.sendKeyUpEvent(ctrl);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await box(7, 1);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    expect(find.text('已选 9 项 · 800 B'), findsOneWidget);
    expect(files, [for (final i in indices) fixture.local[i]]);
  });

  testWidgets('大选区刷新大小和排序后按路径保留选择，目录大小不计入总量', (tester) async {
    const side = FileBrowserSide.local;
    final fixture = _Fixture(count: 1001);
    await fixture.open(tester);
    await tester.tap(_row(side, 'folder'));
    await tester.pump(kDoubleTapTimeout);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyA);
    await tester.pumpAndSettle();
    expect(find.text('已选 1001 项 · 97.7 KB'), findsOneWidget);
    await tester.tap(_row(side, '1.txt'));
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pump(kDoubleTapTimeout);
    expect(find.text('已选 1000 项 · 97.6 KB'), findsOneWidget);
    fixture.local = [
      for (final file in fixture.local)
        if (file.name == '2.txt')
          FileBrowserEntry(
            name: file.name,
            path: file.path,
            isDir: false,
            size: 2048,
          )
        else
          file,
    ];
    fixture.rebuild.value++;
    await tester.pumpAndSettle();
    final expected = '已选 1000 项 · ${formatFileSize(998 * 100 + 2048)}';
    expect(find.text(expected), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('sftp-local-sort-name')));
    await tester.pumpAndSettle();
    expect(find.text(expected), findsOneWidget);
  });

  testWidgets('切换并取消锚点后 Shift 可继续扩选，Ctrl+Shift 合并已有选项', (tester) async {
    const side = FileBrowserSide.local;
    final fixture = _Fixture();
    await fixture.open(tester);
    Future<void> click(String name) async {
      await tester.tap(_row(side, name));
      await tester.pump(kDoubleTapTimeout);
    }

    await click('folder');
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await click('2.txt');
    await click('2.txt');
    expect(_selected(tester, side), {'/local/folder'});
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await click('3.txt');
    expect(_selected(tester, side), {
      '/local/folder',
      '/local/2.txt',
      '/local/3.txt',
    });
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await click('1.txt');
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    expect(_selected(tester, side), {'/local/1.txt', '/local/2.txt'});
  });

  testWidgets('本地磁盘切换和 Alt 方向键独立于文件列表内容', (tester) async {
    const side = FileBrowserSide.local;
    var parentCalls = 0;
    final navigations = <String>[];
    await tester.pumpWidget(
      ShadcnTestApp(
        home: shadcn.Theme(
          data: AppTheme.darkFor(
            TargetPlatform.windows,
            overridePlatform: true,
          ),
          child: FileBrowserPane(
            sessionId: 'drives',
            side: side,
            cwd: r'C:\home',
            roots: const ['C:\\', 'D:\\'],
            entries: _entries(side, 1),
            loading: false,
            error: null,
            onNavigate: navigations.add,
            onRefresh: () {},
            onOpen: (_) {},
            onTransfer: (_) {},
            onDrop: (_, _) {},
            onUp: () => parentCalls++,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('sftp-local-drive-switcher')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
    await tester.tap(find.text('D:\\'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
    expect(navigations, ['D:\\']);
    await tester.tap(_row(side, 'folder'));
    const alt = LogicalKeyboardKey.altLeft;
    await tester.sendKeyDownEvent(alt);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await tester.sendKeyUpEvent(alt);
    expect(parentCalls, 2);
    await tester.pump(kDoubleTapTimeout);
  });

  testWidgets('全选后筛选、退格和刷新只保留仍匹配的原选区，锚点按路径恢复', (tester) async {
    const side = FileBrowserSide.local;
    final fixture = _Fixture();
    await fixture.open(tester);
    await tester.tap(_row(side, '2.txt'));
    await tester.pump(kDoubleTapTimeout);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyA);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pumpAndSettle();
    expect(_selected(tester, side), hasLength(4));
    await tester.tap(find.byKey(const ValueKey('sftp-local-filter-toggle')));
    await tester.pumpAndSettle();
    final filter = find.byKey(const ValueKey('sftp-local-filter'));
    Future<void> query(String value) async {
      await tester.enterText(filter, value);
      await tester.pumpAndSettle();
    }

    await query('TXT');
    await query(' .Txt ');
    final kept = {'/local/1.txt', '/local/2.txt', '/local/3.txt'};
    expect(_selected(tester, side), kept);
    final original = tester
        .widget<Draggable<FileTransferDrag>>(
          find.byKey(const ValueKey('sftp-local-/local/1.txt')),
        )
        .data!
        .files;
    fixture.local = _entries(side, 5);
    fixture.rebuild.value++;
    await tester.pumpAndSettle();
    expect(_row(side, '4.txt'), findsOneWidget);
    expect(_selected(tester, side), kept);
    await query('');
    expect(_row(side, 'folder'), findsOneWidget);
    expect(_selected(tester, side), kept);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.tap(_row(side, '4.txt'));
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await tester.pump(kDoubleTapTimeout);
    expect(_selected(tester, side), {
      '/local/2.txt',
      '/local/3.txt',
      '/local/4.txt',
    });
    expect(original.map((e) => e.path), kept.toList());
    await tester.tap(find.byKey(const ValueKey('sftp-local-filter-toggle')));
    await tester.pumpAndSettle();
    await query('none');
    expect(find.text('无匹配文件'), findsOneWidget);
    await query('');
    expect(_selected(tester, side), isEmpty);
    expect(_row(side, 'folder'), findsOneWidget);
  });

  testWidgets('目录刷新保留所选路径，传输使用刷新后的文件元数据', (tester) async {
    const side = FileBrowserSide.local;
    final fixture = _Fixture();
    await fixture.open(tester);
    await tester.tap(_row(side, '1.txt'));
    await tester.pump(kDoubleTapTimeout);
    final send = findAppIconButton('上传所选文件');
    await tester.tap(send);
    await tester.pump();
    final first = fixture.transfers.single.$2;
    expect(first.single.size, 100);

    fixture.local = [
      for (final entry in fixture.local)
        if (entry.name == '1.txt')
          FileBrowserEntry(
            name: entry.name,
            path: entry.path,
            isDir: false,
            size: 2048,
          )
        else
          entry,
    ];
    fixture.rebuild.value++;
    await tester.pump();
    expect(_selected(tester, side), {'/local/1.txt'});
    expect(find.text(formatFileSize(2048)), findsOneWidget);
    expect(_firstFile(tester).data!.files.single.size, 2048);
    await tester.tap(send);
    await tester.pump();
    expect(fixture.transfers.last.$2.single.size, 2048);
    expect(first.single.size, 100);
  });

  for (final side in FileBrowserSide.values) {
    testWidgets('${side.name} 空白处反向画框实时选择文件和目录，收小选框更新高亮且不发起传输', (tester) async {
      final fixture = _Fixture();
      await fixture.open(tester);
      final bounds = tester.getRect(_list(side));
      final mouse = await tester.startGesture(
        bounds.topLeft + const Offset(200, 160),
        kind: PointerDeviceKind.mouse,
      );
      await mouse.moveTo(bounds.topLeft + const Offset(30, 4));
      await tester.pump();
      expect(_selected(tester, side), {
        '/${side.name}/folder',
        '/${side.name}/1.txt',
        '/${side.name}/2.txt',
        '/${side.name}/3.txt',
      });
      expect(_box(side), findsOneWidget);
      await mouse.moveTo(bounds.topLeft + const Offset(60, 70));
      await tester.pump();
      expect(_selected(tester, side), {
        '/${side.name}/2.txt',
        '/${side.name}/3.txt',
      });
      await mouse.up();
      await tester.pump();
      expect(_box(side), findsNothing);
      expect(_selected(tester, side), {
        '/${side.name}/2.txt',
        '/${side.name}/3.txt',
      });
      expect(fixture.transfers, isEmpty);
      expect(fixture.drops, isEmpty);
      final other = side == FileBrowserSide.local
          ? FileBrowserSide.remote
          : FileBrowserSide.local;
      expect(_selected(tester, other), isEmpty);
      await tester.tap(
        findAppIconButton(side == FileBrowserSide.local ? '上传所选文件' : '下载所选文件'),
      );
      await tester.pump();
      expect(fixture.transfers.single.$1, side);
      expect(fixture.transfers.single.$2.map((entry) => entry.name), [
        '2.txt',
        '3.txt',
      ]);
    });

    testWidgets('${side.name} 左侧空白边缘可正向框选，框选整组之后仍可拖到另一侧传输', (tester) async {
      final fixture = _Fixture();
      await fixture.open(tester);
      final bounds = tester.getRect(_list(side));
      final mouse = await tester.startGesture(
        bounds.topLeft + const Offset(3, 4),
        kind: PointerDeviceKind.mouse,
      );
      await mouse.moveTo(bounds.topLeft + const Offset(100, 64));
      await tester.pump();
      expect(_selected(tester, side), {
        '/${side.name}/folder',
        '/${side.name}/1.txt',
      });
      await mouse.up();
      await tester.pump();
      final other = side == FileBrowserSide.local
          ? FileBrowserSide.remote
          : FileBrowserSide.local;
      final drag = await tester.startGesture(
        tester.getCenter(_row(side, 'folder')),
        kind: PointerDeviceKind.mouse,
      );
      await drag.moveBy(const Offset(20, 0));
      await tester.pump();
      await drag.moveTo(
        tester.getBottomRight(_list(other)) - const Offset(60, 60),
      );
      await tester.pump();
      await drag.up();
      await tester.pumpAndSettle();
      expect(fixture.drops, hasLength(1));
      expect(fixture.drops.single.$1.files.map((entry) => entry.name), [
        'folder',
        '1.txt',
      ]);
      expect(fixture.drops.single.$1.files.first.isDir, isTrue);
      expect(_box(side), findsNothing);
    });
  }

  for (final modifier in [
    LogicalKeyboardKey.metaLeft,
    LogicalKeyboardKey.controlLeft,
    LogicalKeyboardKey.shiftLeft,
  ]) {
    testWidgets('${modifier.keyLabel} 框选在原选择上切换或扩展，再次移动不会重复切换', (tester) async {
      const side = FileBrowserSide.local;
      final fixture = _Fixture();
      await fixture.open(tester);
      await tester.tap(_row(side, '1.txt'));
      await tester.pump();
      await tester.sendKeyDownEvent(modifier);
      final bounds = tester.getRect(_list(side));
      final mouse = await tester.startGesture(
        bounds.topLeft + const Offset(3, 36),
        kind: PointerDeviceKind.mouse,
      );
      await mouse.moveTo(bounds.topLeft + const Offset(100, 100));
      await tester.pump();
      final expected = modifier == LogicalKeyboardKey.shiftLeft
          ? {'/local/1.txt', '/local/2.txt'}
          : {'/local/2.txt'};
      expect(_selected(tester, side), expected);
      final width = tester.getSize(_box(side)).width;
      final row = tester.widget(_row(side, '2.txt'));
      await mouse.moveTo(bounds.topLeft + const Offset(110, 99));
      await tester.pump();
      expect(tester.getSize(_box(side)).width, greaterThan(width));
      expect(tester.widget(_row(side, '2.txt')), same(row));
      expect(_selected(tester, side), expected);
      await mouse.up();
      await tester.sendKeyUpEvent(modifier);
      await tester.pumpAndSettle();
      await tester.tapAt(
        bounds.bottomRight - const Offset(30, 30),
        kind: PointerDeviceKind.mouse,
      );
      await tester.pump();
      expect(_selected(tester, side), isEmpty);
    });
  }

  for (final upward in [true, false]) {
    testWidgets('长列表框选到${upward ? '上' : '下'}边缘自动滚动，松开后停止', (tester) async {
      const side = FileBrowserSide.local;
      final fixture = _Fixture(count: 80);
      await fixture.open(tester);
      final position = _scroll(tester, side);
      if (upward) {
        position.jumpTo(500);
        await tester.pump();
      }
      final bounds = tester.getRect(_list(side));
      final mouse = await tester.startGesture(
        bounds.centerLeft + const Offset(3, 0),
        kind: PointerDeviceKind.mouse,
      );
      await mouse.moveTo(
        Offset(bounds.left + 100, upward ? bounds.top + 1 : bounds.bottom - 1),
      );
      await tester.pump();
      final before = position.pixels;
      final selectedBefore = _selected(tester, side);
      await tester.pump(const Duration(milliseconds: 240));
      expect(position.pixels, upward ? lessThan(before) : greaterThan(before));
      expect(_selected(tester, side), isNot(selectedBefore));
      await mouse.up();
      await tester.pump();
      final stopped = position.pixels;
      final selection = _selected(tester, side);
      await tester.pump(const Duration(milliseconds: 300));
      expect(position.pixels, stopped);
      expect(_selected(tester, side), selection);
      expect(_box(side), findsNothing);
    });
  }

  for (final stop in ['取消指针', 'Escape', '失焦', '切换标签', '刷新', '切换目录', '关闭面板']) {
    testWidgets('框选与自动滚动在$stop后结束', (tester) async {
      const side = FileBrowserSide.local;
      final fixture = _Fixture(count: 80);
      await fixture.open(tester);
      if (stop == '取消指针') {
        await tester.tap(_row(side, '1.txt'));
        await tester.pump();
      }
      final position = _scroll(tester, side);
      final bounds = tester.getRect(_list(side));
      final mouse = await tester.startGesture(
        bounds.topLeft + const Offset(3, 100),
        kind: PointerDeviceKind.mouse,
      );
      await mouse.moveTo(bounds.bottomLeft + const Offset(100, -1));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 80));
      expect(position.pixels, greaterThan(0));
      switch (stop) {
        case '取消指针':
          await mouse.cancel();
        case 'Escape':
          await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        case '失焦':
          FocusManager.instance.primaryFocus!.unfocus();
          await tester.pump();
        case '切换标签':
          fixture.active = false;
          fixture.rebuild.value++;
        case '刷新':
          fixture.loading = true;
          fixture.rebuild.value++;
        case '切换目录':
          fixture.directory = '/changed';
          fixture.rebuild.value++;
        case '关闭面板':
          await tester.pumpWidget(const SizedBox.shrink());
      }
      await tester.pump();
      final stopped = position.pixels;
      await tester.pump(const Duration(milliseconds: 300));
      expect(position.pixels, stopped);
      expect(_box(side), findsNothing);
      if (stop == '取消指针') {
        expect(_selected(tester, side), {'/local/1.txt'});
      }
      if (stop != '取消指针') await mouse.up();
      expect(tester.takeException(), isNull);
    });
  }
}
