part of 'command_classifier.dart';

/// 只匹配独立后台通道中的巡检。每个参数都要被对应命令的规则消费。
bool _systemDiagnostic(String name, List<String> args, {required bool piped}) =>
    switch (name) {
      'systemctl' => _unitListing(args),
      'journalctl' => _boundedJournal(args),
      'ps' => _processListing(args),
      'docker' => _dockerListing(args),
      'ss' => args.every(_socketFlags.hasMatch),
      'lsblk' => _blockDevices(args),
      'df' => _filesystemUsage(args),
      'head' || 'tail' =>
        piped && args.length == 1 && _compactLines.hasMatch(args.single),
      _ => false,
    };

final _socketFlags = RegExp(r'^-[H46alntupsx]+$');
final _compactLines = RegExp(r'^(?:-n|--lines=)[0-9]{1,4}$');
final _blockFlags = RegExp(r'^-[abdnlpfJ]+$');
final _diskFlags = RegExp(r'^-[hHkilPTa]+$');
final _fsType = RegExp(r'^[a-zA-Z0-9_][a-zA-Z0-9_.-]{0,31}$');

bool _filesystemUsage(List<String> args) {
  const filters = {'-x', '--exclude-type', '-t', '--type'};
  return _optionsWithValues(args, filters).every(
    (option) => filters.contains(option.$1)
        ? _fsType.hasMatch(option.$2)
        : _diskFlags.hasMatch(option.$1),
  );
}

bool _blockDevices(List<String> args) {
  const columns = {
    'NAME',
    'KNAME',
    'PKNAME',
    'TYPE',
    'SIZE',
    'LABEL',
    'UUID',
    'FSTYPE',
    'MOUNTPOINT',
    'MOUNTPOINTS',
    'ROTA',
    'RO',
    'RM',
    'MODEL',
    'MAJ:MIN',
  };
  for (final (arg, value) in _optionsWithValues(args, const {
    '-o',
    '--output',
  })) {
    if (arg == '-o' || arg == '--output') {
      if (!value.toUpperCase().split(',').every(columns.contains)) return false;
    } else if (!_blockFlags.hasMatch(arg)) {
      return false;
    }
  }
  return true;
}

/// 将 -p 123、-p123、--pid 123、--pid=123 等写法归一化。
/// 只有明确要求参数的选项才能取走下一个词，未识别的选项原样交给调用方拒绝。
Iterable<(String, String)> _optionsWithValues(
  List<String> args,
  Set<String> takesValue,
) sync* {
  for (var i = 0; i < args.length; i++) {
    final arg = args[i];
    if (takesValue.contains(arg)) {
      yield (arg, ++i < args.length ? args[i] : '');
    } else if (arg.startsWith('--')) {
      final equal = arg.indexOf('=');
      if (equal > 2 && takesValue.contains(arg.substring(0, equal))) {
        yield (arg.substring(0, equal), arg.substring(equal + 1));
      } else {
        yield (arg, '');
      }
    } else if (arg.length > 2 && takesValue.contains(arg.substring(0, 2))) {
      yield (arg.substring(0, 2), arg.substring(2));
    } else {
      yield (arg, '');
    }
  }
}

bool _unitListing(List<String> args) {
  const types = {
    'service',
    'socket',
    'timer',
    'mount',
    'automount',
    'device',
    'path',
    'slice',
    'scope',
    'swap',
    'target',
  };
  const states = {
    'failed',
    'active',
    'inactive',
    'activating',
    'deactivating',
    'reloading',
    'running',
    'dead',
    'exited',
    'waiting',
    'loaded',
    'not-found',
    'masked',
    'enabled',
    'disabled',
    'static',
  };
  // systemctl 没有显式子命令时默认列出单元。第一个位置参数必须是查询
  // 动词，不能把混在 --failed 等过滤条件后的 restart 等操作当成单元名。
  var listed = false;
  for (final (arg, value) in _optionsWithValues(args, const {
    '-t',
    '--type',
    '--state',
  })) {
    switch (arg) {
      case '-t' || '--type':
        if (!value.split(',').every(types.contains)) return false;
      case '--state':
        if (!value.split(',').every(states.contains)) return false;
      case '--failed' ||
          '-a' ||
          '--all' ||
          '--no-legend' ||
          '--no-pager' ||
          '--plain' ||
          '-l' ||
          '--full' ||
          '--user' ||
          '--system':
        continue;
      case 'list-units' || 'list-unit-files':
        listed = true;
      default:
        if (!listed || !_units.hasMatch(arg)) return false;
    }
  }
  return true;
}

final _journalSince = RegExp(
  r'^(?:[1-9][0-9]? (?:min|minute|hour)s? ago|today|yesterday)$',
);
final _journalPriority = RegExp(
  r'^(?:[0-7]|emerg|alert|crit|err|warning|notice|info|debug)$',
);
final _bootOffset = RegExp(r'^[+-]?[0-9]{1,3}$');

bool _boundedJournal(List<String> args) {
  var scoped = false, bounded = false;
  const options = {
    '-u',
    '--unit',
    '-n',
    '--lines',
    '-p',
    '--priority',
    '--since',
  };
  var afterBoot = false;
  for (final (arg, value) in _optionsWithValues(args, options)) {
    final offset = afterBoot && _bootOffset.hasMatch(arg);
    afterBoot = arg == '-b' || arg == '--boot';
    if (offset ||
        afterBoot ||
        arg.startsWith('--boot=') && _bootOffset.hasMatch(arg.substring(7))) {
      continue;
    }
    switch (arg) {
      case '--no-pager' ||
          '--no-hostname' ||
          '-r' ||
          '--reverse' ||
          '-q' ||
          '--quiet':
        continue;
      case '-k' || '--dmesg':
        scoped = true;
      case '-u' || '--unit':
        if (!_units.hasMatch(value)) return false;
        scoped = true;
      case '-p' || '--priority':
        final levels = value.split('..');
        if (levels.length > 2 || !levels.every(_journalPriority.hasMatch)) {
          return false;
        }
        scoped = true;
      case '--since':
        if (!_journalSince.hasMatch(value)) return false;
      case '-n' || '--lines':
        if (!_linesCountArg.hasMatch(value) || int.parse(value) > 500) {
          return false;
        }
        bounded = true;
      default:
        return false;
    }
  }
  return scoped && bounded;
}

const _processColumns = {
  'pid',
  'ppid',
  'pgid',
  'user',
  'uid',
  'group',
  'gid',
  'comm',
  'stat',
  'state',
  'etime',
  'etimes',
  'lstart',
  'start',
  'pcpu',
  'pmem',
  '%cpu',
  '%mem',
  'rss',
  'vsz',
  'time',
  'nlwp',
  'ni',
  'nice',
  'pri',
  'tty',
  'psr',
};
final _pidList = RegExp(r'^[1-9][0-9]{0,9}(?:(?:, *| +)[1-9][0-9]{0,9})*$');

bool _processListing(List<String> args) {
  var hasColumns = false;
  const options = {'-o', '-eo', '-Ao', '--format', '-p', '--pid', '--sort'};
  for (final (arg, value) in _optionsWithValues(args, options)) {
    switch (arg) {
      case '-p' || '--pid':
        if (!_pidList.hasMatch(value)) return false;
      case '-o' || '-eo' || '-Ao' || '--format':
        // 允许 pid= 隐藏列头，但不接受 args、cmd、command 或环境变量列。
        for (final field in value.split(',')) {
          final column = field.endsWith('=')
              ? field.substring(0, field.length - 1)
              : field;
          if (!_processColumns.contains(column)) return false;
        }
        hasColumns = true;
      case '--sort':
        for (final key in value.split(',')) {
          final column = key.startsWith('-') || key.startsWith('+')
              ? key.substring(1)
              : key;
          if (!_processColumns.contains(column)) return false;
        }
      case '-e' || '-A' || '-w' || '-ww' || '--no-headers' || '--no-heading':
        continue;
      default:
        return false;
    }
  }
  return hasColumns;
}

bool _dockerListing(List<String> args) {
  const listOptions = {'-a', '-q', '-aq', '-qa', '--all', '--quiet'};
  return switch (args) {
    ['system', 'df'] || ['system', 'df', '-v' || '--verbose'] => true,
    ['ps' || 'images', ...final flags] ||
    [
      'container' || 'image' || 'network' || 'volume',
      'ls',
      ...final flags,
    ] => flags.every(listOptions.contains),
    _ => false,
  };
}
