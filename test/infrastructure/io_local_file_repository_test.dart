import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pagashell/domain/repositories/local_file_repository.dart';
import 'package:pagashell/infrastructure/files/io_local_file_repository.dart';

void main() {
  const files = IoLocalFileRepository();
  late Directory directory;

  setUp(() {
    directory = Directory.systemTemp.createTempSync('pagashell-local-files-');
  });
  tearDown(() => directory.deleteSync(recursive: true));

  test('Windows 裸盘符指向磁盘根目录并列出本机可用盘符', () async {
    expect(
      IoLocalFileRepository.normalizeLocalPath('d:', windows: true),
      'D:\\',
    );
    expect(
      IoLocalFileRepository.normalizeLocalPath(r'd:folder', windows: true),
      r'd:folder',
    );
    expect(
      IoLocalFileRepository.normalizeLocalPath('d:', windows: false),
      'd:',
    );
    final roots = await files.listRoots();
    if (Platform.isWindows) {
      final tempRoot = RegExp(r'^[a-zA-Z]:[\\/]').stringMatch(directory.path);
      if (tempRoot != null) expect(roots, contains(tempRoot.toUpperCase()));
      expect(roots, everyElement(matches(RegExp(r'^[A-Z]:\\$'))));
    } else {
      expect(roots, ['/']);
    }
  });

  test('真实本地目录支持文件夹、大小及含特殊字符的文件名', () async {
    final subdirectory = files.pathOf(directory.path, '子目录');
    Directory(subdirectory).createSync();
    const name = '100% + # 中文.txt';
    final path = files.pathOf(directory.path, name);
    File(path).writeAsStringSync('hello');
    final entries = await files.listDirectory(directory.path);
    final file = entries.singleWhere((entry) => !entry.isDir);
    expect(file.name, name);
    expect(file.path, path);
    expect(file.size, 5);
    expect(entries.singleWhere((entry) => entry.isDir).path, subdirectory);
    expect(files.parentOf(subdirectory), directory.path);
  });

  test('下载前检查最新目标类型，父目录不存在不能当作空目录', () async {
    final path = files.pathOf(directory.path, '100% + # 中文.txt');
    expect(await files.targetIsDir(path), isNull);
    File(path).createSync();
    expect(await files.targetIsDir(path), isFalse);
    File(path).deleteSync();
    Directory(path).createSync();
    expect(await files.targetIsDir(path), isTrue);
    Directory(path).deleteSync();
    await expectLater(
      files.targetIsDir(files.pathOf(path, 'child')),
      throwsA(isA<FileSystemException>()),
    );
  });

  test('下载前识别本地链接指向的类型并拒绝悬空链接', () async {
    final path = files.pathOf(directory.path, 'target');
    final link = Link(files.pathOf(directory.path, 'link'))..createSync(path);
    await expectLater(
      files.targetIsDir(link.path),
      throwsA(isA<FileSystemException>()),
    );
    File(path).createSync();
    expect(await files.targetIsDir(link.path), isFalse);
    File(path).deleteSync();
    Directory(path).createSync();
    expect(await files.targetIsDir(link.path), isTrue);
  }, skip: Platform.isWindows);

  test('下载文件名不能改变目标目录', () {
    for (final name in ['', '.', '..', '../escape', 'child/file', 'a\x00b']) {
      expect(() => files.pathOf(directory.path, name), throwsArgumentError);
    }
  });

  test('交互新建文件夹拒绝同名文件、目录和符号链接', () async {
    final folder = files.pathOf(directory.path, '新文件夹');
    await files.createDirectory(folder, rejectExisting: true);
    expect(await files.listDirectory(folder), isEmpty);

    final keep = File(files.pathOf(folder, 'keep.txt'))
      ..writeAsStringSync('keep');
    final file = File(files.pathOf(directory.path, 'existing.txt'))
      ..writeAsStringSync('existing');
    final targets = [file.path, folder];
    if (!Platform.isWindows) {
      final link = Link(files.pathOf(directory.path, 'link'))
        ..createSync(folder);
      targets.add(link.path);
    }
    for (final target in targets) {
      await expectLater(
        files.createDirectory(target, rejectExisting: true),
        throwsA(isA<LocalFileTargetExists>()),
      );
    }
    expect(await file.readAsString(), 'existing');
    expect(await keep.readAsString(), 'keep');
  });

  test('读取拖入文件元数据可区分目录，保留特殊名称并拒绝不存在的源', () async {
    final file = File(files.pathOf(directory.path, '100% + 中文.txt'))
      ..writeAsStringSync('abc');
    final entry = await files.entryAt(file.path);
    expect(entry.path, file.path);
    expect(entry.name, '100% + 中文.txt');
    expect(entry.isDir, isFalse);
    expect(entry.size, 3);
    expect((await files.entryAt(directory.path)).isDir, isTrue);
    await expectLater(
      files.entryAt(files.pathOf(directory.path, 'missing')),
      throwsA(isA<FileSystemException>()),
    );
  });

  test('本地重命名文件和目录保留内容，拒绝覆盖和目录穿越', () async {
    final original = File(files.pathOf(directory.path, 'original.txt'))
      ..writeAsStringSync('original');
    final existing = File(files.pathOf(directory.path, 'existing.txt'))
      ..writeAsStringSync('existing');
    await expectLater(
      files.rename(original.path, 'existing.txt', isDir: false),
      throwsA(isA<LocalFileTargetExists>()),
    );
    expect(original.readAsStringSync(), 'original');
    expect(existing.readAsStringSync(), 'existing');
    await expectLater(
      files.rename(original.path, '../escape', isDir: false),
      throwsArgumentError,
    );
    await files.rename(original.path, 'renamed.txt', isDir: false);
    expect(original.existsSync(), isFalse);
    expect(
      File(files.pathOf(directory.path, 'renamed.txt')).readAsStringSync(),
      'original',
    );
    final folder = Directory(files.pathOf(directory.path, 'folder'))
      ..createSync();
    File(files.pathOf(folder.path, 'nested.txt')).writeAsStringSync('nested');
    await files.rename(folder.path, 'renamed-folder', isDir: true);
    expect(folder.existsSync(), isFalse);
    expect(
      File(
        files.pathOf(
          files.pathOf(directory.path, 'renamed-folder'),
          'nested.txt',
        ),
      ).readAsStringSync(),
      'nested',
    );
  });

  test('删除本地文件和目录仅影响指定目标', () async {
    final file = File(files.pathOf(directory.path, 'delete.txt'))
      ..writeAsStringSync('delete');
    final keep = File(files.pathOf(directory.path, 'keep.txt'))
      ..writeAsStringSync('keep');
    final folder = Directory(files.pathOf(directory.path, 'folder'))
      ..createSync();
    File(files.pathOf(folder.path, 'nested.txt')).writeAsStringSync('nested');
    await files.remove(file.path, isDir: false);
    await files.remove(folder.path, isDir: true);
    expect(file.existsSync(), isFalse);
    expect(folder.existsSync(), isFalse);
    expect(keep.readAsStringSync(), 'keep');
  });

  test('点开头的本地文件和目录标记为隐藏，但仓库仍返回用于冲突检测', () async {
    File(files.pathOf(directory.path, '.hidden.txt'))
        .writeAsStringSync('hidden');
    Directory(files.pathOf(directory.path, '.hidden-folder')).createSync();
    File(files.pathOf(directory.path, 'visible.txt'))
        .writeAsStringSync('visible');
    final entries = await files.listDirectory(directory.path);
    expect(
      entries
          .where((entry) => entry.isHidden)
          .map((entry) => entry.name)
          .toSet(),
      {'.hidden.txt', '.hidden-folder'},
    );
    expect(
      entries.singleWhere((entry) => entry.name == 'visible.txt').isHidden,
      isFalse,
    );
  });

  test('目录传输可创建层级和空目录，重复创建保留内容，拒绝同名文件', () async {
    final root = files.pathOf(directory.path, 'received');
    await files.createDirectory(root);
    final empty = files.pathOf(root, 'empty');
    await files.createDirectory(empty);
    final path = files.pathOf(root, 'keep.txt');
    File(path).writeAsStringSync('keep');
    await files.createDirectory(root);
    expect(Directory(empty).existsSync(), isTrue);
    expect(File(path).readAsStringSync(), 'keep');
    await expectLater(
      files.createDirectory(path),
      throwsA(isA<FileSystemException>()),
    );
    expect(File(path).readAsStringSync(), 'keep');
  });

  test('目录列表保留符号链接标记，递归上传可避免跟随循环链接', () async {
    final link = Link(files.pathOf(directory.path, 'loop'));
    link.createSync(directory.path);
    final entry = (await files.listDirectory(directory.path)).single;
    expect(entry.isSymbolicLink, isTrue);
    expect((await files.entryAt(link.path)).isSymbolicLink, isTrue);
  }, skip: Platform.isWindows);

  test('Windows 隐藏属性标记为隐藏', () async {
    final file = File(files.pathOf(directory.path, 'hidden.txt'))
      ..writeAsStringSync('hidden');
    final result = await Process.run('attrib', ['+H', file.path]);
    expect(result.exitCode, 0);
    try {
      final entries = await files.listDirectory(directory.path);
      expect(entries.single.isHidden, isTrue);
    } finally {
      await Process.run('attrib', ['-H', file.path]);
    }
  }, skip: !Platform.isWindows);

  test('本地文件条目返回文件系统的更新时间', () async {
    final file = File(files.pathOf(directory.path, 'modified.txt'))
      ..writeAsStringSync('hello')
      ..setLastModifiedSync(DateTime(2025, 1, 2, 3, 4, 5));
    final entries = await files.listDirectory(directory.path);
    expect(entries.single.modified, file.statSync().modified);
    expect(entries.single.modified, isNotNull);
  });

  test('默认用户目录兼容 Windows 与 Linux 的环境路径', () {
    expect(
      IoLocalFileRepository.resolveHomeDirectory({
        'USERPROFILE': r'C:\Users\test',
        'HOME': '/different',
      }, windows: true),
      r'C:\Users\test',
    );
    expect(
      IoLocalFileRepository.resolveHomeDirectory({
        'HOMEDRIVE': 'D:',
        'HOMEPATH': r'\Users\test',
      }, windows: true),
      r'D:\Users\test',
    );
    expect(
      IoLocalFileRepository.resolveHomeDirectory({
        'HOME': '/home/test',
      }, windows: false),
      '/home/test',
    );
  });

  test('注入真实用户目录覆盖 macOS 沙盒 HOME', () {
    const nativeFiles = IoLocalFileRepository(userHomeDirectory: '/Users/test');
    expect(nativeFiles.homeDirectory, '/Users/test');
  });

  test('不存在的目录保留普通文件系统错误', () async {
    await expectLater(
      files.listDirectory(files.pathOf(directory.path, 'missing')),
      throwsA(isA<FileSystemException>()),
    );
  });

  test('macOS 权限拒绝转为可授权的目录错误', () async {
    final restricted = Directory(files.pathOf(directory.path, 'restricted'))
      ..createSync();
    final denied = await Process.run('chmod', ['000', restricted.path]);
    expect(denied.exitCode, 0);
    try {
      final needsAccess = throwsA(
        isA<LocalDirectoryAccessDenied>().having(
          (error) => error.path,
          'path',
          restricted.path,
        ),
      );
      await expectLater(files.listDirectory(restricted.path), needsAccess);
      await expectLater(
        files.targetIsDir(files.pathOf(restricted.path, 'new.txt')),
        needsAccess,
      );
    } finally {
      await Process.run('chmod', ['700', restricted.path]);
    }
  }, skip: !Platform.isMacOS);

  test('Windows 文件名校验拦截非法字符、尾部句点空格及 DOS 保留名', () {
    for (final invalid in [
      '',
      '.',
      '..',
      'a\\b',
      'a:b',
      'a*b',
      'a?b',
      'a"b',
      'a<b',
      'a>b',
      'a|b',
      'bad\nname',
      'trailing.',
      'trailing ',
      'CON',
      'prn',
      'aux.txt',
      'nul.tar.gz',
      'COM1',
      'lpt9.log',
    ]) {
      expect(
        IoLocalFileRepository.isValidFileName(invalid, windows: true),
        isFalse,
        reason: 'expected invalid on Windows: $invalid',
      );
    }
    for (final valid in [
      'readme.md',
      '.hidden',
      'consolidate.txt',
      'null.txt',
      '100% + 中文.txt',
    ]) {
      expect(
        IoLocalFileRepository.isValidFileName(valid, windows: true),
        isTrue,
        reason: 'expected valid on Windows: $valid',
      );
    }
  });

  test('Windows 仅大小写变更的重命名允许原地改名', () async {
    final original = File(files.pathOf(directory.path, 'readme.md'))
      ..writeAsStringSync('hello');
    await files.rename(original.path, 'README.md', isDir: false);
    final entries = await files.listDirectory(directory.path);
    expect(entries.single.name, 'README.md');
    expect(
      File(files.pathOf(directory.path, 'README.md')).readAsStringSync(),
      'hello',
    );
  }, skip: !Platform.isWindows);

  test('读取磁盘根目录元数据不会因空路径段抛出异常', () async {
    final root = Directory.current.uri.resolve('/').toFilePath();
    final entry = await files.entryAt(root);
    expect(entry.isDir, isTrue);
    expect(entry.name, isNotEmpty);
  });
}
