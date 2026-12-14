import 'dart:io';

import 'package:path/path.dart' as p;

import '../../domain/terminal/terminal_history.dart';
import 'shell_history.dart';

/// Loads the local login shell's saved history without starting another shell.
Future<TerminalHistorySnapshot> readLocalTerminalHistory({
  Map<String, String>? environment,
  bool? isWindows,
  bool? isMacOS,
}) async {
  final env = environment ?? Platform.environment;
  final windows = isWindows ?? Platform.isWindows;
  final macOS = isMacOS ?? Platform.isMacOS;
  final home = env['HOME'];
  final (shellName, format, filePath) = _historyFile(
    env,
    home,
    isWindows: windows,
    isMacOS: macOS,
  );
  if (format == null) {
    return TerminalHistorySnapshot(
      entries: const [],
      shell: shellName,
      supported: false,
    );
  }
  if (filePath == null || !p.isAbsolute(filePath)) {
    return TerminalHistorySnapshot(
      entries: const [],
      shell: shellName,
      supported: true,
    );
  }
  final file = File(filePath);
  // The home directory can be on a network volume.
  // ignore: avoid_slow_async_io
  final stat = await file.stat();
  if (stat.type != FileSystemEntityType.file || stat.size == 0) {
    return TerminalHistorySnapshot(
      entries: const [],
      shell: shellName,
      supported: true,
    );
  }
  final handle = await file.open();
  try {
    final length = await handle.length();
    final tailLength = length.clamp(0, shellHistoryMaxBytes + 1);
    await handle.setPosition(length - tailLength);
    final entries = parseShellHistoryEntries(
      await handle.read(tailLength),
      format,
    );
    return TerminalHistorySnapshot(
      entries: entries,
      shell: shellName,
      supported: true,
    );
  } finally {
    await handle.close();
  }
}

(String?, ShellHistoryFormat?, String?) _historyFile(
  Map<String, String> environment,
  String? home, {
  required bool isWindows,
  required bool isMacOS,
}) {
  if (isWindows) {
    final appData = environment['APPDATA'];
    return (
      'powershell',
      ShellHistoryFormat.powerShell,
      appData == null || appData.isEmpty
          ? null
          : p.join(
              appData,
              'Microsoft',
              'Windows',
              'PowerShell',
              'PSReadLine',
              'ConsoleHost_history.txt',
            ),
    );
  }
  if (home == null || !p.isAbsolute(home)) return (null, null, null);
  final shell = p.basename(environment['SHELL'] ?? (isMacOS ? 'zsh' : 'bash'));
  if (shell.isEmpty) return (null, null, null);
  if (shell == 'fish') {
    final name = environment['fish_history'] ?? 'fish';
    if (!RegExp(r'^[A-Za-z0-9_-]+$').hasMatch(name)) {
      return ('fish', null, null);
    }
    final xdgData = environment['XDG_DATA_HOME'];
    final data = xdgData != null && p.isAbsolute(xdgData)
        ? xdgData
        : p.join(home, '.local', 'share');
    return (
      'fish',
      ShellHistoryFormat.fish,
      p.join(data, 'fish', '${name}_history'),
    );
  }
  final format = switch (shell) {
    'bash' => ShellHistoryFormat.bash,
    'zsh' => ShellHistoryFormat.zsh,
    'ash' => ShellHistoryFormat.ash,
    _ => null,
  };
  if (format == null) return (shell, null, null);
  final histFile = environment['HISTFILE'];
  if (histFile != null && histFile.isNotEmpty && p.isAbsolute(histFile)) {
    return (shell, format, histFile);
  }
  if (shell == 'zsh') {
    final zdotdir = environment['ZDOTDIR'];
    final baseDir =
        zdotdir != null && zdotdir.isNotEmpty && p.isAbsolute(zdotdir)
        ? zdotdir
        : home;
    return (shell, format, p.join(baseDir, '.zsh_history'));
  }
  return (shell, format, p.join(home, '.${shell}_history'));
}
