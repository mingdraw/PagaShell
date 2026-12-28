/// Commands are only recognized at the start of a single-line draft. Keep
/// absolute paths, pasted scripts and literal slashes in regular messages.
enum AgentSlashCommand {
  model('切换模型', ['模型']),
  reasoning('切换思考模式', [
    'effort',
    'think',
    'thinking',
    '思考',
    '思考模式',
    '思考强度',
    '思考強度',
  ]),
  compact('压缩上下文', ['压缩', '壓縮']);

  const AgentSlashCommand(this.label, this.aliases);
  final String label;
  final List<String> aliases;

  static final _separator = RegExp(r'[ \t]');

  static ({AgentSlashCommand command, String argument})? parse(String text) {
    if (!text.startsWith('/') || text.contains('\n') || text.contains('\r')) {
      return null;
    }
    final space = text.indexOf(_separator);
    final end = space < 0 ? text.length : space;
    final name = text.substring(1, end).toLowerCase();
    for (final command in values) {
      if (name == command.name || command.aliases.contains(name)) {
        return (command: command, argument: text.substring(end).trim());
      }
    }
    return null;
  }

  static List<AgentSlashCommand> suggestions(String text) {
    if (!text.startsWith('/') || text.length > 16) return const [];
    final prefix = text.substring(1).toLowerCase();
    return [
      for (final command in values)
        if (command.name.startsWith(prefix) ||
            command.aliases.any((alias) => alias.startsWith(prefix)))
          command,
    ];
  }
}
