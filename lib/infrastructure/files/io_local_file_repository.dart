import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';

import 'package:path/path.dart' as p;
import 'package:win32/win32.dart' as win32;

import '../../domain/entities/file_entry.dart';
import '../../domain/entities/local_file_entry.dart';
import '../../domain/entities/small_text_file.dart';
import '../../domain/repositories/local_file_repository.dart';

class IoLocalFileRepository
    implements
        LocalFileRepository,
        TransferTargetSource,
        LocalFileMover,
        LocalDriveProvider,
        SmallTextFileAccess {
  const IoLocalFileRepository({this.userHomeDirectory});

  final String? userHomeDirectory;

  @override
  String get homeDirectory =>
      userHomeDirectory ??
      resolveHomeDirectory(Platform.environment, windows: Platform.isWindows) ??
      Directory.current.path;

  static String? resolveHomeDirectory(
    Map<String, String> environment, {
    required bool windows,
  }) {
    final home = environment[windows ? 'USERPROFILE' : 'HOME'];
    if (home != null && home.isNotEmpty) {
      return home;
    }
    if (windows) {
      final drive = environment['HOMEDRIVE'];
      final path = environment['HOMEPATH'];
      if (drive != null && path != null && path.isNotEmpty) {
        return '$drive$path';
      }
    }
    return null;
  }

  @override
  String parentOf(String path) =>
      Directory(normalizeDirectory(path)).parent.path;

  static final _bareWindowsDrive = RegExp(r'^[a-zA-Z]:$');

  static String normalizeLocalPath(String path, {required bool windows}) =>
      windows && _bareWindowsDrive.hasMatch(path)
      ? '${path.toUpperCase()}\\'
      : path;

  @override
  String normalizeDirectory(String path) =>
      normalizeLocalPath(path, windows: Platform.isWindows);

  @override
  Future<List<String>> listRoots() async {
    if (!Platform.isWindows) return const ['/'];
    final mask = win32.GetLogicalDrives().value;
    return [
      for (var i = 0; i < 26; i++)
        if ((mask & (1 << i)) != 0) '${String.fromCharCode(65 + i)}:\\',
    ];
  }

  static final _windowsIllegalChars = RegExp(r'[<>:"/\\|?*]');
  static final _windowsReservedDeviceNames = RegExp(
    r'^(con|prn|aux|nul|com[1-9]|lpt[1-9])(\.|$)',
    caseSensitive: false,
  );

  static bool isValidFileName(String name, {required bool windows}) {
    if (name.isEmpty ||
        name == '.' ||
        name == '..' ||
        name.contains('\x00') ||
        name.contains('/')) {
      return false;
    }
    if (!windows) return true;
    if (_windowsIllegalChars.hasMatch(name)) return false;
    for (final unit in name.codeUnits) {
      if (unit < 0x20) return false;
    }
    if (name.endsWith(' ') || name.endsWith('.')) return false;
    if (_windowsReservedDeviceNames.hasMatch(name)) return false;
    return true;
  }

  @override
  String pathOf(String directory, String name) {
    if (!isValidFileName(name, windows: Platform.isWindows)) {
      throw ArgumentError.value(name, 'name');
    }
    return Directory(normalizeDirectory(directory)).uri
        .resolveUri(Uri(pathSegments: [name]))
        .toFilePath();
  }

  @override
  Future<LocalFileEntry> entryAt(String path) async {
    path = normalizeDirectory(path);
    final stat = await FileStat.stat(path);
    if (stat.type != FileSystemEntityType.file &&
        stat.type != FileSystemEntityType.directory) {
      throw FileSystemException('Unsupported or inaccessible file', path);
    }
    final name = File(path).uri.pathSegments
        .lastWhere((part) => part.isNotEmpty, orElse: () => path);
    return LocalFileEntry(
      path: path,
      name: name,
      isDir: stat.type == FileSystemEntityType.directory,
      size: stat.size,
      modified: stat.modified,
      isSymbolicLink:
          FileSystemEntity.typeSync(path, followLinks: false) ==
          FileSystemEntityType.link,
    );
  }

  @override
  Future<bool?> targetIsDir(String path) async {
    final type = (await FileStat.stat(path)).type;
    if (type == FileSystemEntityType.directory) return true;
    if (type == FileSystemEntityType.file) return false;
    // FileStat also reports notFound for access errors. Verify the OS error
    // off the UI thread, and never write through a dangling link.
    return Isolate.run(() {
      final file = File(path);
      try {
        file.lastModifiedSync();
      } on PathNotFoundException {
        if (file.parent.existsSync() &&
            FileSystemEntity.typeSync(path, followLinks: false) ==
                FileSystemEntityType.notFound) {
          return null;
        }
        rethrow;
      } on FileSystemException catch (e) {
        _checkDirectoryAccess(file.parent.path, e);
        rethrow;
      }
      throw FileSystemException('Unsupported or inaccessible file', path);
    });
  }

  static void _checkDirectoryAccess(String path, FileSystemException e) {
    if (Platform.isMacOS &&
        (e.osError?.errorCode == 1 || e.osError?.errorCode == 13)) {
      throw LocalDirectoryAccessDenied(path);
    }
    if (Platform.isWindows && e.osError?.errorCode == 5) {
      throw LocalDirectoryPermissionDenied(path);
    }
  }

  @override
  Future<List<LocalFileEntry>> listDirectory(String path) => Isolate.run(
    () => _listDirectory(normalizeLocalPath(path, windows: Platform.isWindows)),
  );

  static List<LocalFileEntry> _listDirectory(String path) {
    final entries = <LocalFileEntry>[];
    try {
      if (Platform.isWindows) {
        return _listWindowsDirectory(path);
      }
      for (final entity in Directory(path).listSync(followLinks: false)) {
        final stat = entity.statSync();
        if (stat.type != FileSystemEntityType.directory &&
            stat.type != FileSystemEntityType.file) {
          continue;
        }
        final name = entity.uri.pathSegments.lastWhere(
          (part) => part.isNotEmpty,
        );
        entries.add(
          LocalFileEntry(
            path: entity.path,
            name: name,
            isDir: stat.type == FileSystemEntityType.directory,
            size: stat.size,
            modified: stat.modified,
            isSymbolicLink: entity is Link,
            isHidden: name.startsWith('.'),
          ),
        );
      }
    } on FileSystemException catch (e) {
      _checkDirectoryAccess(path, e);
      rethrow;
    }
    return entries;
  }

  static List<LocalFileEntry> _listWindowsDirectory(String path) {
    final entries = <LocalFileEntry>[];
    final nativePath = p.windows.join(path, '*').toPcwstr();
    final data = Struct.create<win32.WIN32_FIND_DATA>().toNative();
    try {
      var opened = win32.FindFirstFileEx(
        nativePath,
        win32.FindExInfoBasic,
        data,
        win32.FindExSearchNameMatch,
        win32.FIND_FIRST_EX_LARGE_FETCH,
      );
      if (opened.value == win32.INVALID_HANDLE_VALUE &&
          (opened.error == win32.ERROR_INVALID_PARAMETER ||
              opened.error == win32.ERROR_NOT_SUPPORTED)) {
        opened = win32.FindFirstFileEx(
          nativePath,
          win32.FindExInfoBasic,
          data,
          win32.FindExSearchNameMatch,
          const win32.FIND_FIRST_EX_FLAGS(0),
        );
      }
      final handle = opened.value;
      if (handle == win32.INVALID_HANDLE_VALUE) {
        if (opened.error == win32.ERROR_FILE_NOT_FOUND &&
            Directory(path).existsSync()) {
          return entries;
        }
        throw _windowsDirectoryError(path, opened.error);
      }
      try {
        while (true) {
          final item = data.ref;
          final name = item.cFileName;
          if (name != '.' && name != '..' && name.isNotEmpty) {
            final entry = _windowsDirectoryEntry(
              p.windows.join(path, name),
              name,
              item,
            );
            if (entry != null) entries.add(entry);
          }
          final next = win32.FindNextFile(handle, data);
          if (!next.value) {
            if (next.error == win32.ERROR_NO_MORE_FILES) return entries;
            throw _windowsDirectoryError(path, next.error);
          }
        }
      } finally {
        win32.FindClose(handle);
      }
    } finally {
      win32.free(data);
      win32.free(nativePath);
    }
  }

  static FileSystemException _windowsDirectoryError(
    String path,
    win32.WIN32_ERROR error,
  ) => FileSystemException(
    'Could not enumerate directory',
    path,
    OSError('Windows directory enumeration failed', error),
  );

  static LocalFileEntry? _windowsDirectoryEntry(
    String path,
    String name,
    win32.WIN32_FIND_DATA data,
  ) {
    final flags = data.dwFileAttributes;
    final hidden =
        name.startsWith('.') || (flags & win32.FILE_ATTRIBUTE_HIDDEN) != 0;
    if ((flags & win32.FILE_ATTRIBUTE_REPARSE_POINT) != 0) {
      final stat = FileStat.statSync(path);
      if (stat.type != FileSystemEntityType.file &&
          stat.type != FileSystemEntityType.directory) {
        return null;
      }
      return LocalFileEntry(
        path: path,
        name: name,
        isDir: stat.type == FileSystemEntityType.directory,
        size: stat.size,
        modified: stat.modified,
        isSymbolicLink:
            FileSystemEntity.typeSync(path, followLinks: false) ==
            FileSystemEntityType.link,
        isHidden: hidden,
      );
    }
    final timestamp = data.ftLastWriteTime;
    final ticks = (timestamp.dwHighDateTime << 32) | timestamp.dwLowDateTime;
    return LocalFileEntry(
      path: path,
      name: name,
      isDir: (flags & win32.FILE_ATTRIBUTE_DIRECTORY) != 0,
      size: (data.nFileSizeHigh << 32) | data.nFileSizeLow,
      modified: DateTime.fromMicrosecondsSinceEpoch(
        (ticks - 116444736000000000) ~/ 10,
      ),
      isHidden: hidden,
    );
  }

  @override
  Future<void> createDirectory(
    String path, {
    bool rejectExisting = false,
  }) async {
    if (rejectExisting &&
        FileSystemEntity.typeSync(path, followLinks: false) !=
            FileSystemEntityType.notFound) {
      throw const LocalFileTargetExists();
    }
    try {
      await Directory(path).create();
    } on FileSystemException catch (e) {
      if (rejectExisting && e is PathExistsException) {
        throw const LocalFileTargetExists();
      }
      _checkDirectoryAccess(path, e);
      rethrow;
    }
  }

  @override
  Future<void> rename(
    String path,
    String newName, {
    required bool isDir,
  }) async => moveTo(path, pathOf(parentOf(path), newName), isDir: isDir);

  @override
  Future<void> moveTo(String path, String target, {required bool isDir}) async {
    if (target == path) return;
    final caseOnlyRename =
        Platform.isWindows && path.toLowerCase() == target.toLowerCase();
    if (!caseOnlyRename &&
        FileSystemEntity.typeSync(target, followLinks: false) !=
            FileSystemEntityType.notFound) {
      throw const LocalFileTargetExists();
    }
    if (FileSystemEntity.typeSync(path, followLinks: false) ==
        FileSystemEntityType.link) {
      await Link(path).rename(target);
    } else if (isDir) {
      await Directory(path).rename(target);
    } else {
      await File(path).rename(target);
    }
  }

  Future<FileStat> _textStat(String path) async {
    if (FileSystemEntity.typeSync(path, followLinks: false) !=
        FileSystemEntityType.file) {
      throw const SmallTextFileException('只可编辑普通文件');
    }
    final stat = await FileStat.stat(path);
    if (stat.type != FileSystemEntityType.file) {
      throw const SmallTextFileException('只可编辑普通文件');
    }
    if (stat.size > smallTextFileByteLimit) {
      throw const SmallTextFileException('文本文件不能超过 2 MiB');
    }
    return stat;
  }

  @override
  Future<SmallTextFile> readSmallText(String path) async {
    final before = await _textStat(path);
    final file = await File(path).open();
    try {
      final bytes = await file.read(smallTextFileByteLimit + 1);
      if (bytes.length > smallTextFileByteLimit) {
        throw const SmallTextFileException('文本文件不能超过 2 MiB');
      }
      final after = await _textStat(path);
      if (after.size != bytes.length || after.modified != before.modified) {
        throw const SmallTextFileException('文件已被修改，请重新打开');
      }
      final hasBom =
          bytes.length >= 3 &&
          bytes[0] == 0xef &&
          bytes[1] == 0xbb &&
          bytes[2] == 0xbf;
      final text = '${hasBom ? '\uFEFF' : ''}${utf8.decode(bytes)}';
      validateSmallText(text);
      return SmallTextFile(text, after.modified);
    } on FormatException {
      throw const SmallTextFileException('仅支持 UTF-8 文本文件');
    } finally {
      await file.close();
    }
  }

  @override
  Future<void> saveSmallText(
    String path,
    SmallTextFile original,
    String text,
  ) async {
    validateSmallText(text);
    final current = await readSmallText(path);
    if (current.modified != original.modified ||
        current.text != original.text) {
      throw const SmallTextFileException('文件已被修改，请重新打开');
    }
    await File(path).writeAsBytes(utf8.encode(text), flush: true);
  }

  @override
  Future<void> remove(String path, {required bool isDir}) async {
    if (FileSystemEntity.typeSync(path, followLinks: false) ==
        FileSystemEntityType.link) {
      await Link(path).delete();
    } else if (isDir) {
      await Directory(path).delete(recursive: true);
    } else {
      await File(path).delete();
    }
  }
}
