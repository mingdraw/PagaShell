import 'dart:convert';

import '../../domain/ssh/agent_ops.dart';
import '../terminal/shell_history.dart';

const _marker = 'PAGA_TERMINAL_HISTORY\x00';
const _readBytes = shellHistoryMaxBytes + 1;
// Leave space for base64 line wrapping and the status header.
const _maxOutput = _readBytes * 2;
final _whitespace = RegExp(r'\s+');

/// Take a snapshot of the remote user's saved history in a separate SSH
/// channel. Only the command chosen later in the UI is sent to the terminal.
Future<List<String>> queryTerminalHistory(SshExecSource source) async {
  final script = _script.replaceAll('%READ_BYTES%', '$_readBytes');
  final command = "exec sh -c '${script.replaceAll("'", r"'\''")}'";
  final output = StringBuffer();
  await for (final event in source.startExec(command, timeoutSecs: 3).events) {
    switch (event.kind) {
      case SshExecEventKind.stdout:
        if (output.length + event.data.length > _maxOutput) {
          throw const FormatException('Oversized terminal history');
        }
        output.write(event.data);
      case SshExecEventKind.stderr:
        break;
      case SshExecEventKind.exit:
        if (event.exitCode == 0 &&
            !event.truncated &&
            !event.cancelled &&
            !event.timedOut) {
          return _parseOutput(output.toString());
        }
        throw StateError('Could not read terminal history');
    }
  }
  throw StateError('Terminal history read did not complete');
}

List<String> _parseOutput(String output) {
  // Login scripts can print banners before the command starts.
  final marker = output.indexOf(_marker);
  if (marker < 0) {
    throw const FormatException('Missing terminal history header');
  }
  final start = marker + _marker.length;
  final end = output.indexOf('\n', start);
  if (end < 0) {
    throw const FormatException('Incomplete terminal history header');
  }
  final payload = output.substring(end + 1).replaceAll(_whitespace, '');
  if (payload.isEmpty) return const [];
  final format = switch (output.substring(start, end)) {
    'bash' => ShellHistoryFormat.bash,
    'zsh' => ShellHistoryFormat.zsh,
    'fish' => ShellHistoryFormat.fish,
    _ => throw const FormatException('Unexpected terminal history format'),
  };
  try {
    final bytes = base64.decode(payload);
    if (bytes.length > _readBytes) {
      throw const FormatException('Oversized terminal history');
    }
    return parseShellHistory(bytes, format);
  } on FormatException {
    // Keep the received history out of errors reported to the UI.
    throw const FormatException('Invalid terminal history payload');
  }
}

// Encode the bytes on the remote side so the exec channel's UTF-8 decoder
// preserves old zsh history files and a window starting inside a code point.
const _script = r'''
case "$HOME" in /*) ;; *) exit 1 ;; esac
shell=${SHELL##*/}
case "$shell" in
  bash|zsh)
    file=${HISTFILE-"$HOME/.${shell}_history"}
    ;;
  fish)
    name=${fish_history-fish}
    case "$name" in ''|*[!A-Za-z0-9_-]*) name='' ;; esac
    case "$XDG_DATA_HOME" in /*) data="$XDG_DATA_HOME" ;; *) data="$HOME/.local/share" ;; esac
    file=''
    [ -n "$name" ] && file="$data/fish/${name}_history"
    ;;
  *)
    shell=''
    file=''
    ;;
esac
printf 'PAGA_TERMINAL_HISTORY\000%s\n' "$shell"
case "$file" in /*) ;; *) exit 0 ;; esac
[ -f "$file" ] || exit 0
[ -r "$file" ] || exit 1
tail -c %READ_BYTES% < "$file" | base64
''';
