import 'dart:io';

import 'package:flutter/services.dart';
import 'package:path/path.dart' as path;
import 'package:path_provider/path_provider.dart';

import '../files/io_local_file_repository.dart';

/// Continue using existing sandbox data after the GitHub macOS build becomes
/// unsandboxed for Authorization Services. Never copy an open SQLite database.
abstract final class ApplicationDirectories {
  static const _bundle = 'io.github.zhongxuming.pagashell';
  static String? _seededHomeDirectory;
  static Directory? _seededDocumentsDirectory;
  static Directory? _seededSupportDirectory;

  static void seedStartupDirectories({
    String? userHomeDirectory,
    Directory? documentsDirectory,
    Directory? supportDirectory,
  }) {
    if (userHomeDirectory != null) _seededHomeDirectory = userHomeDirectory;
    if (documentsDirectory != null) {
      _seededDocumentsDirectory = documentsDirectory;
    }
    if (supportDirectory != null) {
      _seededSupportDirectory = supportDirectory;
    }
  }

  static Future<String> recordings({String? userHomeDirectory}) async =>
      path.join(await _home(userHomeDirectory), 'PagaShell', 'Recordings');

  static Future<Directory> database() async {
    final documents =
        _seededDocumentsDirectory ?? await getApplicationDocumentsDirectory();
    if (Platform.isWindows) {
      final support =
          _seededSupportDirectory ?? await getApplicationSupportDirectory();
      return preferExisting(documents, support, 'pagashell.sqlite');
    }
    if (!Platform.isMacOS) return documents;
    final home = await _home();
    final legacy = Directory(
      path.join(home, 'Library', 'Containers', _bundle, 'Data', 'Documents'),
    );
    return preferExisting(legacy, documents, 'pagashell.sqlite');
  }

  static Future<Directory> vault() async {
    final current =
        _seededSupportDirectory ?? await getApplicationSupportDirectory();
    if (!Platform.isMacOS) return current;
    final home = await _home();
    final legacy = Directory(
      path.join(
        home,
        'Library',
        'Containers',
        _bundle,
        'Data',
        'Library',
        'Application Support',
        _bundle,
      ),
    );
    return preferExisting(legacy, current, 'credentials.vault');
  }

  static Future<String> _home([String? userHomeDirectory]) async {
    final home =
        userHomeDirectory ??
        _seededHomeDirectory ??
        (Platform.isMacOS
            ? await const MethodChannel('pagashell/files')
                  .invokeMethod<String>('getUserHomeDirectory')
            : IoLocalFileRepository.resolveHomeDirectory(
                Platform.environment,
                windows: Platform.isWindows,
              ));
    if (home == null || !path.isAbsolute(home)) {
      throw const FileSystemException('User home directory unavailable');
    }
    return home;
  }

  static Future<Directory> preferExisting(
    Directory legacy,
    Directory current,
    String filename,
  ) async =>
      File(path.join(legacy.path, filename)).existsSync() ? legacy : current;
}
