part of 'remote_code_tools.dart';

class _QueryWindow {
  _QueryWindow(this.start, this.rows, this.more, this.skipped, this.incomplete);
  final int start, skipped;
  final List<CodeJson> rows;
  final bool more, incomplete;

  bool covers(int offset) =>
      offset >= start &&
      (offset < start + rows.length || !more && offset == start + rows.length);

  CodeJson page(String root, int offset, int limit, {required bool cached}) {
    final page = <CodeJson>[];
    var remaining = 14000;
    for (final row in rows.skip(offset - start).take(limit)) {
      remaining -= jsonEncode(row).length + 1;
      if (remaining < 0 && page.isNotEmpty) break;
      page.add(row);
    }
    final next = offset + page.length;
    return {
      'root': root,
      'offset': offset,
      'rows': page,
      if (cached) 'cached': true,
      if (more || next < start + rows.length) 'next_offset': next,
      if (skipped > 0) 'skipped': skipped,
      if (incomplete) 'incomplete': 'scan_limit_narrow_root_or_globs',
    };
  }
}

extension _RemoteQueries on RemoteCodeTools {
  Future<CodeJson> _query(
    RemoteCodeTool tool,
    _Args args,
    Session target,
    void Function() check,
    void Function(void Function()? cancel)? onCancel,
    bool mcp,
  ) async {
    final root = _path(args['root'], directory: true);
    final search = tool == RemoteCodeTool.search;
    final offset = args['offset'] as int? ?? 0;
    final limit = args['limit'] as int? ?? (search ? 40 : 100);
    final pattern = args['pattern'] as String?;
    final globs = (args['globs'] as List?)?.cast<String>() ?? const <String>[];
    if (pattern != null &&
            (containsSensitiveOutput(pattern) ||
                pattern.contains('\x00') ||
                pattern.contains('\n')) ||
        globs.any(
          (glob) =>
              glob == '!' ||
              hasSshControlCharacters(glob) ||
              containsSensitiveOutput(glob),
        )) {
      throw const RemoteCodeFailure('invalid_query');
    }
    final query = <String, Object?>{
      'op': search ? 'search' : 'find',
      'root': root,
      'globs': globs,
      'include_generated': args['include_generated'] == true,
      if (search) ...{
        'pattern': pattern,
        'mode': args['mode'] ?? 'content',
        'encoding': args['encoding'] ?? 'utf-8',
        'context': args['context'] ?? 0,
        'regex': args['regex'] == true,
        'ignore_case': args['ignore_case'] == true,
      },
    };
    final key = sha256.convert(utf8.encode(jsonEncode(query))).toString();
    final version = _revision;
    final hit = _lookup(target, key);
    if (args['refresh'] != true &&
        hit != null &&
        _elapsed.elapsed - hit.at < const Duration(seconds: 30)) {
      final previous = hit.data as _QueryWindow;
      if (previous.covers(offset)) {
        return previous.page(root, offset, limit, cached: true);
      }
    }
    if (hit != null) _cost -= _cache.remove((target.id, key))!.cost;
    final source = target.engineSession;
    if (source is! RemoteCodeQuerySource) {
      throw const RemoteCodeFailure('unsupported');
    }
    final encoded = jsonEncode({...query, 'offset': offset});
    if (exceedsUtf8Limit(encoded, 32768)) {
      throw const RemoteCodeFailure('query_too_large');
    }
    check();
    final handle = (source as RemoteCodeQuerySource).startCodeQuery(encoded);
    _active[handle] = (target, mcp);
    void cancel() => _cancel(handle);
    onCancel?.call(cancel);
    final buffer = StringBuffer();
    SshExecEvent? done;
    try {
      await for (final event in handle.events.timeout(
        const Duration(seconds: 30),
      )) {
        if (event.kind == SshExecEventKind.exit) {
          done = event;
          break;
        }
        if (event.kind != SshExecEventKind.stdout) continue;
        if (buffer.length + event.data.length > 320 * 1024) {
          throw const RemoteCodeFailure('query_output_too_large');
        }
        buffer.write(event.data);
      }
    } finally {
      if (done == null) cancel();
      _active.remove(handle);
      onCancel?.call(null);
    }
    check();
    if (done?.timedOut == true) throw const RemoteCodeFailure('query_timeout');
    if (done?.cancelled == true) throw const RemoteCodeFailure('cancelled');
    if (done?.exitCode == 127) {
      throw const RemoteCodeFailure('remote_python3_required');
    }
    if (done?.exitCode != 0 || done!.truncated) {
      throw const RemoteCodeFailure('remote_query_failed');
    }
    final payload = jsonDecode(buffer.toString()) as _Args;
    if (payload['error'] case final String error) {
      throw RemoteCodeFailure(switch (error) {
        'invalid_regex' ||
        'invalid_or_protected_root' ||
        'directory_unavailable' ||
        'query_timeout' ||
        'invalid_encoding' => error,
        _ => 'remote_query_failed',
      });
    }
    final raw = payload['rows'] as List;
    if (raw.length > 1000 || raw.isEmpty && payload['more'] == true) {
      throw const RemoteCodeFailure('invalid_response');
    }
    // Treat remote stdout as untrusted. Preserve only the documented fields,
    // scrub the decoded strings and never forward interpreter diagnostics.
    final rows = <CodeJson>[];
    for (final row in raw.cast<_Args>()) {
      final relative = row['path'] as String;
      _path(root == '/' ? '/$relative' : '$root/$relative');
      final text = row['text'] as String?;
      final result = <String, Object?>{
        'path': relative,
        for (final field in const ['size', 'line', 'column', 'lines'])
          if (row[field] is int) field: row[field],
        if (text != null) 'text': prefixSafe(cleanSshOutputText(text), 1200),
        if (row['clipped'] == true) 'clipped': true,
        if (row['context'] case final List<dynamic> context)
          'context': [
            for (final pair in context.take(10))
              if (pair case [final int n, final String value])
                [n, prefixSafe(cleanSshOutputText(value), 480)],
          ],
      };
      if (jsonEncode(result).length > 14000) {
        throw const RemoteCodeFailure('invalid_response');
      }
      rows.add(result);
    }
    final window = _QueryWindow(
      offset,
      rows,
      payload['more'] == true,
      payload['skipped'] as int? ?? 0,
      payload['incomplete'] != null,
    );
    _store(target, key, window, buffer.length * 3 + rows.length * 512, version);
    return window.page(root, offset, limit, cached: false);
  }
}
