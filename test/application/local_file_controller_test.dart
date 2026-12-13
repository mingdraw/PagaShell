import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:pagashell/application/sftp/local_file_controller.dart';
import 'package:pagashell/domain/entities/local_file_entry.dart';
import 'package:pagashell/domain/repositories/local_file_repository.dart';

import '../support/in_memory_local_file_repository.dart';

class _DelayedFiles extends InMemoryLocalFileRepository {
  final pending = <String, Completer<List<LocalFileEntry>>>{};

  @override
  Future<List<LocalFileEntry>> listDirectory(String path) =>
      (pending[path] ??= Completer<List<LocalFileEntry>>()).future;
}

class _RemovingFiles extends InMemoryLocalFileRepository {
  final attempts = <String>[];
  final failures = <String>{};
  Completer<void>? gate;

  @override
  Future<void> remove(String path, {required bool isDir}) async {
    attempts.add(path);
    await gate?.future;
    if (failures.contains(path)) throw StateError('delete denied');
    await super.remove(path, isDir: isDir);
  }
}

void main() {
  test('默认过滤点开头和系统隐藏条目，开关保留原始目录和完整条目', () async {
    final files = InMemoryLocalFileRepository()
      ..putFile('/local/.hidden.txt', 1);
    files.fs['/local']!.addAll([
      const LocalFileEntry(
        path: '/local/.hidden-folder',
        name: '.hidden-folder',
        isDir: true,
        size: 0,
      ),
      const LocalFileEntry(
        path: '/local/system-hidden.txt',
        name: 'system-hidden.txt',
        isDir: false,
        size: 1,
        isHidden: true,
      ),
    ]);
    final controller = LocalFileController(files: files);
    await controller.navigate('/local');
    expect(controller.entries, hasLength(5));
    final visible = controller.browserEntries;
    expect(visible, same(controller.browserEntries));
    expect(
      visible.map((e) => e.name),
      unorderedEquals(['downloads', 'upload.txt']),
    );
    expect(() => visible.clear(), throwsUnsupportedError);
    expect(controller.visibleEntries.map((entry) => entry.name), [
      'downloads',
      'upload.txt',
    ]);
    controller.showHidden.value = true;
    expect(controller.visibleEntries, hasLength(5));
    expect(controller.browserEntries, hasLength(5));
    expect(controller.browserEntries, isNot(same(visible)));
    expect(visible, hasLength(2));
    await controller.refreshDirectory();
    expect(controller.showHidden.value, isTrue);
    controller.showHidden.value = false;
    expect(controller.visibleEntries, hasLength(2));
    expect(controller.browserEntries, isNot(same(visible)));
    expect(controller.cwd.value, '/local');
    controller.onClose();
  });

  test('本地重命名和删除刷新列表，重名时保留文件并提示错误', () async {
    final files = InMemoryLocalFileRepository()..putFile('/local/other.txt', 2);
    final controller = LocalFileController(files: files);
    await controller.navigate('/local');
    final original = controller.entries.singleWhere(
      (entry) => entry.name == 'upload.txt',
    );
    expect(await controller.rename(original, 'other.txt'), '目标位置已存在同名文件或目录');
    expect(controller.error.value, isNull);
    expect(files.fs['/local']!.where((entry) => !entry.isDir), hasLength(2));
    await controller.rename(original, 'renamed.txt');
    expect(controller.error.value, isNull);
    final renamed = controller.entries.singleWhere(
      (entry) => entry.name == 'renamed.txt',
    );
    await controller.remove(renamed);
    expect(controller.entries.map((entry) => entry.name), [
      'downloads',
      'other.txt',
    ]);
    controller.onClose();
  });

  test('批量删除继续处理其他文件，失败项保留且刷新后显示错误', () async {
    final files = _RemovingFiles()
      ..putFile('/local/a.txt', 1)
      ..putFile('/local/b.txt', 1)
      ..putFile('/local/c.txt', 1)
      ..failures.add('/local/b.txt');
    final controller = LocalFileController(files: files);
    await controller.navigate('/local');
    final selected = controller.entries
        .where((entry) => ['a.txt', 'b.txt', 'c.txt'].contains(entry.name))
        .toList();
    final revision = controller.navigationRevision;
    final error = await controller.removeMany(selected);
    expect(files.attempts, ['/local/a.txt', '/local/b.txt', '/local/c.txt']);
    expect(controller.entries.map((entry) => entry.name), contains('b.txt'));
    expect(
      controller.entries.map((entry) => entry.name),
      isNot(contains('a.txt')),
    );
    expect(
      controller.entries.map((entry) => entry.name),
      isNot(contains('c.txt')),
    );
    expect(controller.navigationRevision, revision + 1);
    expect(error, '部分文件删除失败，请重试');
    expect(controller.error.value, isNull);
    controller.onClose();
  });

  test('批量删除期间切换目录后，不再启动剩余删除', () async {
    final files = _RemovingFiles()
      ..putFile('/local/a.txt', 1)
      ..putFile('/local/b.txt', 1)
      ..gate = Completer<void>();
    final controller = LocalFileController(files: files);
    await controller.navigate('/local');
    final selected = controller.entries
        .where((entry) => ['a.txt', 'b.txt'].contains(entry.name))
        .toList();
    final deleting = controller.removeMany(selected);
    expect(files.attempts, ['/local/a.txt']);
    await controller.navigate('/local/downloads');
    files.gate!.complete();
    await deleting;
    expect(files.attempts, ['/local/a.txt']);
    expect(controller.cwd.value, '/local/downloads');
    expect(controller.error.value, isNull);
    expect(files.fs['/local']!.map((entry) => entry.name), contains('b.txt'));
    controller.onClose();
  });

  test('本地目录优先排列，进入与返回使用仓库路径规则', () async {
    final files = InMemoryLocalFileRepository();
    final controller = LocalFileController(files: files);
    await controller.navigate(files.homeDirectory);
    expect(controller.entries.map((entry) => entry.name), [
      'downloads',
      'upload.txt',
    ]);
    expect(controller.pathOf('upload.txt'), '/local/upload.txt');
    await controller.navigate('/local/downloads');
    expect(controller.entries, isEmpty);
    await controller.up();
    expect(controller.cwd.value, '/local');
    controller.onClose();
  });

  test('读取失败保留当前路径和列表，可刷新恢复', () async {
    final files = InMemoryLocalFileRepository();
    final controller = LocalFileController(files: files);
    await controller.navigate('/local');
    await controller.navigate('/unreadable');
    expect(controller.cwd.value, '/local');
    expect(controller.entries, hasLength(2));
    expect(controller.error.value, '无法读取本地目录，请重试');
    expect(controller.permissionDeniedPath.value, isNull);
    expect(controller.loading.value, isFalse);
    await controller.refreshDirectory();
    expect(controller.error.value, isNull);
    controller.onClose();
  });

  test('权限不足记录待授权目录，保留当前列表，重新读取后清除提示', () async {
    final files = InMemoryLocalFileRepository()
      ..deniedDirectories.add('/local/downloads');
    final controller = LocalFileController(files: files);
    await controller.navigate('/local');
    await controller.navigate('/local/downloads');
    expect(controller.cwd.value, '/local');
    expect(controller.entries, hasLength(2));
    expect(controller.permissionDeniedPath.value, '/local/downloads');
    expect(controller.error.value, '需要授权才能访问此文件夹');
    expect(controller.loading.value, isFalse);
    files.deniedDirectories.clear();
    await controller.navigate('/local/downloads');
    expect(controller.cwd.value, '/local/downloads');
    expect(controller.error.value, isNull);
    expect(controller.permissionDeniedPath.value, isNull);
    controller.onClose();
  });

  test('新导航完成后，旧目录的权限错误不能覆盖当前状态', () async {
    final files = _DelayedFiles();
    final controller = LocalFileController(files: files);
    final first = controller.navigate('/denied');
    final second = controller.navigate('/allowed');
    files.pending['/allowed']!.complete([]);
    await second;
    files.pending['/denied']!.completeError(
      const LocalDirectoryAccessDenied('/denied'),
    );
    await first;
    expect(controller.cwd.value, '/allowed');
    expect(controller.error.value, isNull);
    expect(controller.permissionDeniedPath.value, isNull);
    controller.onClose();
  });

  test('快速跳转时忽略旧目录的迟到结果', () async {
    final files = _DelayedFiles();
    final controller = LocalFileController(files: files);
    final first = controller.navigate('/first');
    final second = controller.navigate('/second');
    files.pending['/second']!.complete([]);
    await second;
    files.pending['/first']!.complete([]);
    await first;
    expect(controller.cwd.value, '/second');
    expect(controller.loading.value, isFalse);
    controller.onClose();
  });

  test('标签关闭后不接收读取结果', () async {
    final files = _DelayedFiles();
    final controller = LocalFileController(files: files);
    final request = controller.navigate('/pending');
    controller.onClose();
    files.pending['/pending']!.complete([]);
    await request;
    expect(controller.cwd.value, isEmpty);
    expect(controller.entries, isEmpty);
  });
}
