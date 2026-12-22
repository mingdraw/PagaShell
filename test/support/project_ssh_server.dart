import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pagashell/domain/entities/host.dart';
import 'package:pagashell/domain/projects/code_project.dart';

/// A single loopback SSH connection with a fresh key and a test-only password.
Future<({Host host, String secret, String fingerprint})> startProjectSshServer(
  String binary,
  Map<String, String> env,
) async {
  final secret = CodeProject.randomId(32);
  final process = await Process.start(
    'cargo',
    [
      'test',
      '--manifest-path',
      'rust/Cargo.toml',
      '--locked',
      'flutter_project_ssh_fixture',
      '--',
      '--ignored',
      '--nocapture',
    ],
    environment: {
      ...env,
      'PAGACODE_BIN': File(binary).absolute.path,
      'PAGASHELL_PROJECT_FIXTURE_SECRET': secret,
    },
  );
  final errors = utf8.decoder.bind(process.stderr).join();
  final ready = Completer<RegExpMatch>();
  final marker = RegExp(r'PROJECT_FIXTURE (\d+) (SHA256:\S+)');
  final lines = utf8.decoder
      .bind(process.stdout)
      .transform(const LineSplitter());
  final output = lines.forEach((line) {
    final match = marker.firstMatch(line);
    if (match != null && !ready.isCompleted) ready.complete(match);
  });
  unawaited(
    output.then((_) async {
      if (!ready.isCompleted) ready.completeError(StateError(await errors));
    }),
  );
  addTearDown(() async {
    final code = await process.exitCode.timeout(
      const Duration(seconds: 5),
      onTimeout: () {
        process.kill();
        return -1;
      },
    );
    expect(code, 0, reason: await errors);
  });
  final match = await ready.future.timeout(const Duration(minutes: 2));
  return (
    secret: secret,
    fingerprint: match[2]!,
    host: Host(
      id: 'loopback',
      name: 'Fixture',
      hostname: InternetAddress.loopbackIPv4.address,
      port: int.parse(match[1]!),
      username: 'fixture',
    ),
  );
}
