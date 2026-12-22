import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pagashell/domain/mcp/mcp_models.dart';

/// Drives an installed runner exactly as an external MCP client would.
class StdioProbe {
  StdioProbe._(this.process)
    : _lines = StreamIterator(
        utf8.decoder.bind(process.stdout).transform(const LineSplitter()),
      ),
      _errors = utf8.decoder.bind(process.stderr).join();

  final Process process;
  final StreamIterator<String> _lines;
  final Future<String> _errors;
  final notifications = <String>[];
  int _id = 0;
  bool _closed = false;

  static Future<StdioProbe> start(McpCommand command) async => StdioProbe._(
    await Process.start(
      command.executable,
      command.arguments,
      includeParentEnvironment: false,
      environment: {
        'PAGASHELL_DAEMON_DIR': ?Platform.environment['PAGASHELL_DAEMON_DIR'],
      },
    ),
  );

  Future<Map<String, dynamic>> initialize() async {
    final response = await call('initialize', {
      'protocolVersion': '2025-06-18',
      'clientInfo': {'name': 'pagashell-test', 'version': '1'},
      'capabilities': <String, dynamic>{},
    });
    expect(response['protocolVersion'], '2025-06-18');
    await send('notifications/initialized', const {});
    return response;
  }

  Future<void> send(
    String method,
    Map<String, dynamic> params, {
    String? id,
  }) async {
    process.stdin.writeln(
      jsonEncode({
        'jsonrpc': '2.0',
        'id': ?id,
        'method': method,
        'params': params,
      }),
    );
    await process.stdin.flush();
  }

  Future<Map<String, dynamic>> call(
    String method, [
    Map<String, dynamic> params = const {},
    List<int>? times,
  ]) async {
    final raw = utf8.encode(
      '${jsonEncode({'jsonrpc': '2.0', 'id': ++_id, 'method': method, 'params': params})}\n',
    );
    final timer = Stopwatch()..start();
    process.stdin.add(raw);
    await process.stdin.flush();
    while (await _lines.moveNext().timeout(const Duration(seconds: 10))) {
      final elapsed = timer.elapsedMicroseconds;
      final packet = jsonDecode(_lines.current) as Map<String, dynamic>;
      expect(packet['jsonrpc'], '2.0');
      if (!packet.containsKey('id')) {
        notifications.add(packet['method'] as String);
        continue;
      }
      times?.add(elapsed);
      expect(packet['id'], _id);
      expect(packet['error'], isNull);
      return packet['result'] as Map<String, dynamic>;
    }
    fail('MCP closed during $method. ${await _errors}');
  }

  Future<Set<String>> tools() async {
    final tools = (await call('tools/list'))['tools'] as List<dynamic>;
    return tools
        .cast<Map<String, dynamic>>()
        .map((t) => t['name'] as String)
        .toSet();
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    try {
      await process.stdin.close();
      final status = await process.exitCode.timeout(
        const Duration(seconds: 3),
        onTimeout: () {
          process.kill();
          return -1;
        },
      );
      expect(status, 0, reason: await _errors);
    } finally {
      await _lines.cancel();
    }
  }
}
