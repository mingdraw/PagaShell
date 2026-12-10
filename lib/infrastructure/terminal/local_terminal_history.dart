import 'dart:io';

import 'package:path/path.dart' as p;

import 'shell_history.dart';

/// Loads the local login shell's saved history without starting another shell.
Future<List<String>> readLocalTerminalHistory() async {
  final environment = Platform.environment;
  final home = environment['HOME'];
  final (format, filePath) = _historyFile(environment, home);
  if (format == null || filePath == null || !p.isAbsolute(filePath)) {
    return const [];
  }
  final file = File(filePath);
  // The home directory can be on a network volume.
  // ignore: avoid_slow_async_io
  final stat = await file.stat();
  if (stat.type != FileSystemEntityType.file || stat.size == 0) {
    return const [];
  }
  final handle = await file.open();
  try {
    final length = await handle.length();
    final tailLength = length.clamp(0, shellHistoryMaxBytes + 1);
    await handle.setPosition(length - tailLength);
    return parseShellHistory(await handle.read(tailLength), format);
  } finally {
    await handle.close();
  }
}

(ShellHistoryFormat?, String?) _historyFile(
  Map<String, String> environment,
  String? home,
) {
  if (Platform.isWindows) {
    final appData = environment['APPDATA'];
    return (
      ShellHistoryFormat.powerShell,
      appData == null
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
  if (home == null || !p.isAbsolute(home)) return (null, null);
  final shell = p.basename(
    environment['SHELL'] ?? (Platform.isMacOS ? 'zsh' : 'bash'),
  );
  if (shell == 'fish') {
    final name = environment['fish_history'] ?? 'fish';
    if (!RegExp(r'^[A-Za-z0-9_-]+$').hasMatch(name)) return (null, null);
    final xdgData = environment['XDG_DATA_HOME'];
    final data = xdgData != null && p.isAbsolute(xdgData)
        ? xdgData
        : p.join(home, '.local', 'share');
    return (ShellHistoryFormat.fish, p.join(data, 'fish', '${name}_history'));
  }
  final format = switch (shell) {
    'bash' => ShellHistoryFormat.bash,
    'zsh' => ShellHistoryFormat.zsh,
    _ => null,
  };
  return (format, environment['HISTFILE'] ?? p.join(home, '.${shell}_history'));
}
