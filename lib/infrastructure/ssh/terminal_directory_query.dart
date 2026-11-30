import '../../domain/ssh/agent_ops.dart';

const _marker = 'PAGA_TERMINAL_CWD\x00';
final _invalidPathCharacter = RegExp(r'[\x00-\x1f\x7f-\x9f\ufffd]');

/// Read the login shell's directory through a separate, bounded SSH command.
Future<String?> queryTerminalDirectory(SshExecSource source) async {
  final command = "exec sh -c '${_script.replaceAll("'", r"'\''")}'";
  final output = StringBuffer();
  await for (final event in source.startExec(command, timeoutSecs: 2).events) {
    switch (event.kind) {
      case SshExecEventKind.stdout:
        if (output.length + event.data.length > 8192) return null;
        output.write(event.data);
      case SshExecEventKind.stderr:
        break;
      case SshExecEventKind.exit:
        if (event.exitCode != 0 || event.truncated) return null;
        final value = output.toString();
        if (!value.startsWith(_marker) || !value.endsWith('\n')) return null;
        final path = value.substring(_marker.length, value.length - 1);
        return path.startsWith('/') && !_invalidPathCharacter.hasMatch(path)
            ? path
            : null;
    }
  }
  return null;
}

// OpenSSH starts this command and the interactive shell as children of the
// same connection process. Only accept a single sibling with a controlling TTY.
// The leading exec replaces the server's non-interactive login shell.
const _script = r'''
os=$(uname -s)
case "$os" in Linux|Darwin) ;; *) exit 1 ;; esac

parent=$(LC_ALL=C ps -p "$$" -o ppid= | awk '$1 > 1 {print $1}')
case "$parent" in ''|*[!0-9]*) exit 1 ;; esac
user=$(id -u) || exit 1
pid=$(LC_ALL=C ps -A -o pid= -o ppid= -o uid= -o tty= | awk -v parent="$parent" -v user="$user" '
  NF == 4 && $2 == parent && $3 == user && $4 !~ /^(\?+|-)$/ {print $1}
')
case "$pid" in ''|*[!0-9]*) exit 1 ;; esac

printf 'PAGA_TERMINAL_CWD\000'
case "$os" in
  Linux) readlink "/proc/$pid/cwd" ;;
  Darwin) LC_ALL=en_US.UTF-8 lsof -a -nP -p "$pid" -d cwd -Fn | awk '/^n\// {print substr($0, 2)}' ;;
esac
''';
