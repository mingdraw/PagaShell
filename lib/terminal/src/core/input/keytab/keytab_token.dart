import 'dart:math' show min;

enum KeytabTokenType {
  keyDefine,
  keyboard,
  keyName,
  mode,
  modeStatus,
  colon,
  input,
  shortcut,
}

class KeytabToken(final KeytabTokenType type, final String value) {
  @override
  String toString() => '$type<$value>';
}

class LineReader(final String line) {
  var _pos = 0;

  bool get done => _pos >= line.length;

  String? take([int count = 1]) {
    final result = peek(count);
    _pos += count;
    return result;
  }

  String? peek([int count = 1]) {
    if (done) return null;
    return line.substring(_pos, min(_pos + count, line.length));
  }

  void skipWhitespace() {
    while (peek() == ' ' || peek() == '\t') {
      _pos += 1;
    }
  }

  static final _nonWord = RegExp(r'\W');

  String readString() => readUntil(_nonWord);

  String readUntil(Pattern pattern, {bool inclusive = false}) {
    if (done) return '';
    final start = _pos;
    while (!done && !line[_pos].contains(pattern)) {
      _pos++;
    }
    if (!done && inclusive) _pos++;
    return line.substring(start, _pos);
  }
}

class TokenizeError {}

Iterable<KeytabToken> tokenize(String source) sync* {
  final comment = RegExp('#.*');
  for (final raw in source.split('\n')) {
    final line = raw.trim().replaceFirst(comment, '');
    if (!line.startsWith('key ') && !line.startsWith('keyboard ')) continue;
    final reader = LineReader(line.trim());
    final keyword = reader.readString();
    reader.skipWhitespace();
    if (keyword == 'keyboard') {
      yield KeytabToken(.keyboard, keyword);
      yield _readInput(reader);
      continue;
    }

    yield KeytabToken(.keyDefine, keyword);
    yield KeytabToken(.keyName, reader.readString());
    reader.skipWhitespace();
    while (reader.peek() == '+' || reader.peek() == '-') {
      yield KeytabToken(.modeStatus, reader.take()!);
      yield KeytabToken(.mode, reader.readString());
      reader.skipWhitespace();
    }
    if (reader.take() != ':') throw TokenizeError();
    yield KeytabToken(.colon, ':');
    reader.skipWhitespace();
    yield reader.peek() == '"'
        ? _readInput(reader)
        : KeytabToken(.shortcut, reader.readString());
  }
}

KeytabToken _readInput(LineReader reader) {
  if (reader.take() != '"') throw TokenizeError();
  final value = reader.readUntil('"');
  reader.take();
  return KeytabToken(.input, value);
}
