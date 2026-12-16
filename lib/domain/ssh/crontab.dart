import '../cron/cron_schedule.dart';

abstract interface class CrontabSource {
  Future<CrontabSnapshot> readCrontab();

  /// Compare the exact version read by the editor before installing changes.
  Future<CrontabSnapshot> writeCrontab({
    required String expected,
    required String content,
  });
}

class CronJob {
  CronJob._({
    required this.lineNumber,
    required this.expression,
    required this.command,
    required this.timeZone,
    required this._start,
    required this._end,
    required this._prefix,
    required this._separator,
  });

  final int lineNumber;
  final String expression;
  final String command;
  final String? timeZone;
  final int _start, _end;
  final String _prefix, _separator;
  late final CronSchedule? schedule = CronSchedule.tryParse(expression);

  static String? commandError(String value) {
    if (value.trim().isEmpty) return '请输入要执行的命令';
    if (value.contains(RegExp(r'[\x00-\x08\x0a-\x1f\x7f]'))) {
      return '命令必须写在一行内，不能包含换行或控制字符';
    }
    return null;
  }

  static bool sendsInput(String command) {
    var escaped = false;
    for (final char in command.codeUnits) {
      if (char == 37 && !escaped) return true;
      escaped = char == 92 && !escaped;
    }
    return false;
  }
}

/// Keep the source intact. Each edit targets one physical line, including
/// when there are duplicate entries or intervening environment assignments.
class CrontabSnapshot {
  CrontabSnapshot({
    required this.content,
    required this.login,
    required this.serverTime,
    required this.zone,
  }) {
    final parsed = <CronJob>[];
    var offset = 0;
    var lineNumber = 0;
    String? zoneOverride;
    var other = 0;
    while (offset < content.length) {
      final start = offset;
      lineNumber++;
      final newline = content.indexOf('\n', start);
      offset = newline < 0 ? content.length : newline + 1;
      final line = content.substring(start, newline < 0 ? offset : newline);
      final trimmed = line.trimLeft();
      if (trimmed.isEmpty || trimmed.startsWith('#')) continue;
      final env = _variable.firstMatch(trimmed);
      if (env != null) {
        if (env[1] == 'CRON_TZ') {
          final value = trimmed
              .substring(env.end)
              .trim()
              .replaceAll(RegExp('^["\']|["\']\$'), '');
          zoneOverride = value.isEmpty ? null : value;
        }
        continue;
      }
      final match = _entry.firstMatch(line);
      if (match == null) {
        other++;
        continue;
      }
      parsed.add(
        CronJob._(
          lineNumber: lineNumber,
          expression: match[2]!,
          command: match[4]!,
          timeZone: zoneOverride,
          start: start,
          end: offset,
          prefix: match[1]!,
          separator: match[3]!,
        ),
      );
    }
    jobs = List.unmodifiable(parsed);
    appendTimeZone = zoneOverride;
    unparsedLines = other;
  }

  static final _variable = RegExp(r'^([A-Za-z_][A-Za-z_0-9]*)[ \t]*=[ \t]*');
  static final _entry = RegExp(
    r'^([ \t]*)(@[a-zA-Z]+|[0-9*~][^ \t\r]*(?:[ \t]+[^ \t\r]+){4})'
    r'([ \t]+)([^ \t\r][^\r]*)\r?$',
  );
  final String content;
  final String login;
  final DateTime serverTime;
  final String zone;
  late final String? appendTimeZone;
  late final List<CronJob> jobs;
  late final int unparsedLines;

  String upsert({
    CronJob? original,
    required String expression,
    required String command,
  }) {
    final error = CronJob.commandError(command);
    if (error != null) throw FormatException(error);
    final time = CronSchedule.parse(expression).expression;
    final action = command.replaceFirst(RegExp(r'^[ \t]+'), '');
    if (original == null) {
      return '${_terminated(content)}$time $action\n';
    }
    if (!jobs.contains(original)) throw StateError('定时任务不属于当前列表');
    final raw = original.schedule?.expression == time
        ? original.expression
        : time;
    final end = content.startsWith('\r\n', original._end - 2) ? '\r\n' : '\n';
    return _terminated(
      content.replaceRange(
        original._start,
        original._end,
        '${original._prefix}$raw${original._separator}$action$end',
      ),
    );
  }

  String remove(CronJob original) {
    if (!jobs.contains(original)) throw StateError('定时任务不属于当前列表');
    return _terminated(
      content.replaceRange(original._start, original._end, ''),
    );
  }

  static String _terminated(String text) =>
      text.isEmpty || text.endsWith('\n') ? text : '$text\n';
}
