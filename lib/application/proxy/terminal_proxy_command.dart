/// Copy as one command for a terminal input or one assignment per line.
String? terminalProxyCommand({
  required bool windows,
  int? httpPort,
  int? socksPort,
  bool multiline = false,
}) {
  final variables = {
    if (httpPort != null && httpPort >= 1 && httpPort <= 65535)
      for (final scheme in ['http', 'https'])
        '${scheme}_proxy': 'http://127.0.0.1:$httpPort',
    if (socksPort != null && socksPort >= 1 && socksPort <= 65535)
      'all_proxy': 'socks5h://127.0.0.1:$socksPort',
  };
  if (variables.isEmpty) return null;
  final assignments = variables.entries.map(
    (item) => windows
        ? '\$env:${item.key.toUpperCase()}="${item.value}"'
        : '${item.key}=${item.value}',
  );
  if (windows) return assignments.join(multiline ? '\n' : '; ');
  return 'export ${assignments.join(multiline ? '\nexport ' : ' ')}';
}
