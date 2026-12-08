import 'dart:convert';
import 'dart:io';

final _parameter = RegExp(r'@[A-Za-z][A-Za-z0-9_]*');
final _jsonString = RegExp(r'"(?:[^"\\]|\\.)*"([ \t\r\n]*:)?');

void main(List<String> args) {
  final directory = Directory.fromUri(
    Platform.script.resolve('../assets/locales/'),
  );
  final List<File> files;
  if (args.isNotEmpty) {
    files = args.map(File.new).toList();
  } else if (directory.existsSync()) {
    files =
        directory
            .listSync()
            .whereType<File>()
            .where((file) => file.path.endsWith('.json'))
            .toList()
          ..sort((a, b) => a.path.compareTo(b.path));
  } else {
    files = const [];
  }

  if (files.isEmpty) {
    stderr.writeln('No translation files found in ${directory.path}');
    exitCode = 1;
    return;
  }
  for (final file in files) {
    final name = file.uri.pathSegments.last;
    try {
      final count = _check(file.readAsStringSync());
      stdout.writeln('$name: $count translations checked');
    } on FormatException catch (error) {
      stderr.writeln('$name: $error');
      exitCode = 1;
    } on FileSystemException catch (error) {
      stderr.writeln('$name: ${error.message}');
      exitCode = 1;
    }
  }
}

int _check(String source) {
  final Object? decoded = jsonDecode(source);
  if (decoded is! Map<String, Object?> || decoded.isEmpty) {
    throw const FormatException('Expected a nonempty JSON object');
  }
  _checkUniqueKeys(source);
  for (final MapEntry(:key, :value) in decoded.entries) {
    if (key.trim().isEmpty || value is! String || value.trim().isEmpty) {
      throw FormatException(
        'Expected a nonempty string translation for "$key"',
      );
    }
    final expected = _parametersIn(key);
    final actual = _parametersIn(value);
    if (expected.length != actual.length || !expected.containsAll(actual)) {
      throw FormatException(
        'Parameters for "$key": expected ${expected.toList()..sort()}, '
        'got ${actual.toList()..sort()}',
      );
    }
  }
  return decoded.length;
}

void _checkUniqueKeys(String source) {
  // The input is already valid JSON. Only a string followed by a colon is a key.
  final keys = <String>{};
  for (final match in _jsonString.allMatches(source)) {
    final separator = match.group(1);
    if (separator == null) continue;
    final token = source.substring(match.start, match.end - separator.length);
    final key = jsonDecode(token) as String;
    if (!keys.add(key)) {
      throw FormatException('Duplicate translation key: "$key"');
    }
  }
}

Set<String> _parametersIn(String value) =>
    _parameter.allMatches(value).map((match) => match.group(0)!).toSet();
