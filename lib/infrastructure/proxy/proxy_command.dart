import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as path;

Future<ProcessResult> runProxyCommand(
  String file,
  List<String> args, {
  required Duration timeout,
}) async {
  final process = await Process.start(file, args, runInShell: false);
  final output = process.stdout
      .transform(const Utf8Decoder(allowMalformed: true))
      .join();
  final errors = process.stderr.drain<void>();
  final code = await process.exitCode.timeout(
    timeout,
    onTimeout: () async {
      process.kill(ProcessSignal.sigkill);
      await process.exitCode;
      return -1;
    },
  );
  final text = await output;
  await errors;
  return ProcessResult(process.pid, code, text, '');
}

Future<String?> findProxyExecutable(String name) async {
  for (final directory in (Platform.environment['PATH'] ?? '').split(':')) {
    if (directory.isEmpty) continue;
    final file = path.join(directory, name);
    if (File(file).existsSync()) return file;
  }
  return null;
}
