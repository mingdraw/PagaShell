part of 'command_classifier.dart';

/// 命令卡片的风险标签。自动执行只看只读规则，不依据文案反推权限。
AgentCommandRisk classifyAgentCommand(
  String command, {
  List<String> arguments = const [],
}) {
  final base = classifyShellCommand(command);
  if (base == AgentCommandRisk.highRisk || arguments.any(_highRisk.hasMatch)) {
    return AgentCommandRisk.highRisk;
  }
  if (arguments.isEmpty &&
      (base == AgentCommandRisk.readOnly || _localDiagnosticOnly(command))) {
    return AgentCommandRisk.readOnly;
  }
  return _manualReviewRisk(command) ?? AgentCommandRisk.unverified;
}

// 只用来拦截明确的写入、提权和敏感读取。即使无法解析也必须交给模型，
// 不能根据这里没有命中风险推导命令只读。带引号的搜索条件作为一个词处理。
final _reviewTokens = RegExp(
  r'''(?:[^\s'"\\;&|()<>\x60]|\\.|'[^']*'|"(?:[^"\\]|\\.)*")+|>&[0-9-]+|&?>>?|[;&|()\r\n\x60]''',
);
final _shellQuotes = RegExp(r'''['"\\]''');
final _sensitivePath = RegExp(
  r'(?:^|[/=\s])(?:\.ssh|\.gnupg|\.aws|\.env(?:\.[^/]*)?|shadow-?|gshadow-?|'
  r'id_(?:rsa|ed25519|ecdsa|dsa)|credentials(?:\.json)?|secrets?|'
  r'[^/\s]*\.(?:pem|key|p12|pfx|jks|kdbx))(?:/|\s|$)|'
  r'/proc/+(?:[0-9]+|self|thread-self)/+(?:environ|mem)(?:\s|$)',
  caseSensitive: false,
);

AgentCommandRisk? _manualReviewRisk(String command) {
  if (command.length > 8000 || command.trim().isEmpty) {
    return AgentCommandRisk.unverified;
  }
  final words = <String>[];
  var output = false;
  var protected = false;
  bool finishStage() {
    if (words.isEmpty) return false;
    final name = words.first.split('/').last;
    if (const {'sudo', 'su', 'doas', 'pkexec'}.contains(name)) {
      protected = true;
    }
    final change = _changesState(words);
    words.clear();
    return change;
  }

  for (final match in _reviewTokens.allMatches(command)) {
    final raw = match[0]!;
    if (raw.length == 1 && ';&|()\r\n\x60'.contains(raw)) {
      if (finishStage()) return AgentCommandRisk.mutating;
      output = false;
      continue;
    }
    if (raw.startsWith('>&')) continue; // 2>&1 等文件描述符合并
    if (raw.startsWith('>') || raw.startsWith('&>')) {
      output = true;
      continue;
    }
    final word = raw.replaceAll(_shellQuotes, '');
    if (_sensitivePath.hasMatch(word)) protected = true;
    if (output) {
      if (word != '/dev/null') return AgentCommandRisk.mutating;
      output = false;
    } else {
      words.add(word);
    }
  }
  if (finishStage()) return AgentCommandRisk.mutating;
  return protected ? AgentCommandRisk.unverified : null;
}

bool _changesState(List<String> words) {
  if (words.first.split('/').last == 'sudo') {
    words = words.skip(1).skipWhile((word) => word.startsWith('-')).toList();
    if (words.isEmpty) return false;
  }
  final args = words.skip(1);
  return switch (words.first.split('/').last) {
    'touch' ||
    'mv' ||
    'cp' ||
    'mkdir' ||
    'rmdir' ||
    'chmod' ||
    'chown' ||
    'ln' ||
    'truncate' => true,
    'kill' => args.firstOrNull != '-0',
    'tee' => args.any((arg) => !arg.startsWith('-') && arg != '/dev/null'),
    // find -name "-delete" 搜索文件名，只有作为动作的 -delete 才是删除。
    'find' =>
      _optionsWithValues(words.sublist(1), const {
        '-name',
        '-iname',
        '-path',
        '-ipath',
        '-wholename',
        '-iwholename',
        '-lname',
        '-ilname',
        '-regex',
        '-iregex',
        '-printf',
      }).any(
        (option) => const {
          '-delete',
          '-fprint',
          '-fprint0',
          '-fprintf',
          '-fls',
        }.contains(option.$1),
      ),
    'sort' => args.any(
      (arg) =>
          arg.startsWith('-o') ||
          arg == '--output' ||
          arg.startsWith('--output='),
    ),
    'date' => args.any(
      (arg) => arg == '-s' || arg == '--set' || arg.startsWith('--set='),
    ),
    'hostname' => args.length == 1 && !args.first.startsWith('-'),
    'ss' => args.any(
      (arg) => arg == '--kill' || arg.startsWith('-') && arg.contains('K'),
    ),
    'sed' => args.any(
      (arg) => arg.startsWith('-i') || arg.startsWith('--in-place'),
    ),
    'systemctl' => const {
      'start',
      'stop',
      'restart',
      'reload',
      'reload-or-restart',
      'enable',
      'disable',
      'mask',
      'unmask',
      'daemon-reload',
      'reset-failed',
      'edit',
    }.contains(args.where((arg) => !arg.startsWith('-')).firstOrNull),
    'journalctl' => args.any(
      (arg) =>
          arg.startsWith('--vacuum-') ||
          const {
            '--rotate',
            '--flush',
            '--sync',
            '--relinquish-var',
          }.contains(arg),
    ),
    'docker' =>
      const {
        'start',
        'stop',
        'restart',
        'run',
        'create',
        'pull',
        'push',
        'build',
        'prune',
        'rmi',
        'kill',
        'update',
        'pause',
        'unpause',
      }.contains(
        args
            .skipWhile(
              const {
                'system',
                'container',
                'image',
                'network',
                'volume',
              }.contains,
            )
            .firstOrNull,
      ),
    'sysctl' => args.any((arg) => arg == '-w' || arg.contains('=')),
    _ => false,
  };
}

enum AgentDiagnosticCheck { readOnly, reviewWithModel, requireApproval }

/// 内置 Agent 的独立后台通道专用。除明确风险外，本地未识别的完整命令
/// 一律复核。外部 MCP 和交互终端自动输入仍使用 classifyShellCommand。
AgentDiagnosticCheck assessAgentDiagnostic(
  String command, {
  List<String> arguments = const [],
}) {
  if (_highRisk.hasMatch(command) ||
      arguments.any(
        (arg) => _highRisk.hasMatch(arg) || _sensitivePath.hasMatch(arg),
      )) {
    return AgentDiagnosticCheck.requireApproval;
  }
  // Bash 的位置参数可能改变脚本行为，不能只凭脚本文本在本地放行。
  if (arguments.isEmpty && _localDiagnosticOnly(command)) {
    return AgentDiagnosticCheck.readOnly;
  }
  if (_manualReviewRisk(command) != null) {
    return AgentDiagnosticCheck.requireApproval;
  }
  return AgentDiagnosticCheck.reviewWithModel;
}

bool _localDiagnosticOnly(String command) {
  if (command.length > 2048 || command.contains('(') || command.contains(')')) {
    return false;
  }
  final checks = command.split('&&');
  if (checks.length > 4) return false;
  for (final check in checks) {
    final pipeline = _literalPipeline(check);
    if (pipeline == null) return false;
    for (final (stage, words) in pipeline.indexed) {
      // 不把原有后台命令中对提权、数据库或配置校验的特例扩展到新入口。
      if (words.length > 24 ||
          _isValidator(words) ||
          const {'sudo', 'mysql', 'psql', 'redis-cli'}.contains(words.first)) {
        return false;
      }
      if (stage > 0 &&
          !const {
            'head',
            'tail',
            'grep',
            'rg',
            'wc',
            'sort',
            'uniq',
          }.contains(words.first)) {
        return false;
      }
      if (_isReadOnly(words, stage > 0)) continue;
      final args = words.sublist(1);
      if (!_systemDiagnostic(words.first, args, piped: stage > 0)) return false;
    }
  }
  return true;
}
