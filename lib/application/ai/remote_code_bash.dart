part of 'remote_code_tools.dart';

const _buildLogLimit = 256 * 1024;

class _BuildLog {
  _BuildLog(this.cwd, this.result);
  final String cwd;
  final SshExecCollectedResult result;

  int get length => result.stdout.length + result.stderr.length;

  // The cursor addresses stdout followed by stderr. Never rerun a command to
  // retrieve diagnostics, even if the cache entry is gone.
  CodeJson page(String id, int offset, int budget, {required bool cached}) {
    final out = result.stdout, err = result.stderr;
    if (offset > length) throw const RemoteCodeFailure('invalid_offset');
    String slice(String text, int start, int size) {
      if (start >= text.length || size <= 0) return '';
      if (text.codeUnitAt(start) & 0xfc00 == 0xdc00) {
        throw const RemoteCodeFailure('invalid_offset');
      }
      return prefixSafe(
        text.substring(start, min(text.length, start + size + 1)),
        size,
      );
    }

    // Keep the JSON envelope (especially the cursor) intact even if most of
    // the output needs escaping in the Agent's 24k-character context.
    var stdout = '', stderr = '';
    do {
      stdout = slice(out, offset, budget);
      stderr = offset + stdout.length < out.length
          ? ''
          : slice(err, max(0, offset - out.length), budget - stdout.length);
      budget = budget * 3 ~/ 4;
    } while (jsonEncode(stdout).length + jsonEncode(stderr).length > 18000);
    final next = offset + stdout.length + stderr.length;
    return {
      ...result.toJson(),
      'cwd': cwd,
      'stdout': stdout,
      'stderr': stderr,
      if (cached) 'cached': true,
      if (cached || next < length) 'output_id': id,
      if (next < length) 'next_offset': next,
      if (next < out.length && err.isNotEmpty) 'stderr_offset': out.length,
      'truncated': result.terminal.truncated || next < length,
      if (result.terminal.truncated) 'capture_limit_reached': true,
      if (result.terminal.timedOut || result.terminal.cancelled)
        'note': 'Execution interrupted. Verify remote state before retrying.',
    };
  }
}

extension _CodeBash on RemoteCodeTools {
  Future<CodeJson> _bash(
    _Args args,
    Session target,
    bool Function() live,
    ReviewCodeBash? review,
    bool mcp,
  ) async {
    final budget = args['max_output_chars'] as int? ?? 8000;
    final output = args['output_id'] as String?;
    if (output != null) {
      if (args.keys.any(
        (k) => !const {
          'session_id',
          'output_id',
          'offset',
          'max_output_chars',
          'purpose',
        }.contains(k),
      )) {
        throw const RemoteCodeFailure('separate_command_and_output');
      }
      final log = _lookup(target, 'log:$mcp:$output')?.data as _BuildLog?;
      if (log == null) throw const RemoteCodeFailure('output_expired');
      return log.page(
        output,
        args['offset'] as int? ?? 0,
        budget,
        cached: true,
      );
    }
    if (args['command'] == null ||
        args['cwd'] == null ||
        args.containsKey('offset')) {
      throw const RemoteCodeFailure('supply_cwd_and_command_or_output_id');
    }
    final cwd = _path(args['cwd'], directory: true);
    final script = args['command'] as String;
    final argv = (args['args'] as List?)?.cast<String>() ?? const <String>[];
    final timeout = args['timeout_secs'] as int? ?? 120;
    if (!isValidAgentCommand(script) ||
        argv.any((arg) => arg.trim().isNotEmpty && !isValidAgentCommand(arg))) {
      throw const RemoteCodeFailure('invalid_command_or_credentials');
    }
    final command = [
      'cd',
      quotePosixPath(cwd),
      '&& exec /bin/bash --noprofile --norc -c',
      quotePosixPath(script),
      'pagashell',
      ...argv.map(quotePosixPath),
    ].join(' ');
    if (!isValidAgentCommand(command) || exceedsUtf8Limit(command, 32000)) {
      throw const RemoteCodeFailure('invalid_or_oversize_command');
    }
    final source = target.engineSession;
    if (source is! SshExecSource) throw const RemoteCodeFailure('unsupported');
    SshExecHandle? active;
    final SshExecCollectedResult completed;
    invalidate();
    try {
      if (!live()) throw const RemoteCodeFailure('disabled_or_disconnected');
      completed = review == null
          ? await collectSshExec(
              source as SshExecSource,
              command,
              timeout,
              outputLimit: _buildLogLimit,
              onStarted: (handle) {
                _active[handle] = (target, mcp);
                active = handle;
              },
            )
          // 复核实际传给 bash -c 的脚本和位置参数，避免从包装命令反解。
          : await review(
              command,
              script,
              argv,
              args['purpose'] as String,
              timeout,
              live,
            );
    } finally {
      _active.remove(active);
      invalidate();
    }
    if (!live()) {
      throw const RemoteCodeFailure('interrupted_verify_remote_state');
    }
    final log = _BuildLog(cwd, completed);
    final random = Random.secure();
    final id = base64Url.encode(List.generate(18, (_) => random.nextInt(256)));
    final page = log.page(id, 0, budget, cached: false);
    if (page.containsKey('next_offset')) {
      _store(target, 'log:$mcp:$id', log, log.length * 2 + 1024, _revision);
    }
    return page;
  }
}
