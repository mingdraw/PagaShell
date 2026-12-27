const _esc = '\x1b';
final _hexEscape = RegExp(r'\\x([0-9a-fA-F]{2})');

String keytabUnescape(String str) {
  str = str
      .replaceAll(r'\E', _esc)
      .replaceAll(r'\\', '\\')
      .replaceAll(r'\"', '"')
      .replaceAll(r'\t', '\t')
      .replaceAll(r'\r', '\r')
      .replaceAll(r'\n', '\n')
      .replaceAll(r'\b', '\b');

  return str.replaceAllMapped(
    _hexEscape,
    (match) => String.fromCharCode(int.parse(match[1]!, radix: 16)),
  );
}
