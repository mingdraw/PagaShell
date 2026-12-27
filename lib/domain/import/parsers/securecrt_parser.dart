import 'dart:convert';

import 'package:xml/xml.dart';

import '../config_text_decoder.dart';
import '../ssh_tool_import.dart';
import 'import_batch.dart';
import 'parser_helpers.dart';

SshToolImportPreview parseSecureCrtImport(
  List<ImportedConfigFile> files, {
  required String localUsername,
}) {
  final batch = ImportBatch(SshImportSource.secureCrt, localUsername);

  for (final file in files) {
    final lowerName = file.fileName.toLowerCase();
    if (lowerName == 'default.ini' || lowerName == '__folderdata__.ini') {
      continue;
    }
    final text = decodeConfigText(file.bytes);
    if (text.trimLeft().startsWith('<')) {
      _parseSecureCrtXml(text, batch);
    } else {
      _addSession(
        batch,
        _parseSecureCrtIni(text),
        fileStem(file.fileName),
        folderSegmentsFromRelativePath(file.relativePath),
        fromIni: true,
      );
    }
  }
  return batch.preview();
}

void _addSession(
  ImportBatch batch,
  Map<String, String> props,
  String name,
  List<String> folderPath, {
  bool fromIni = false,
}) {
  final rawHost = (props['hostname'] ?? '').trim();
  // XML 文件夹可以有协议，但不能被当作无效主机。INI 中显式指定协议的会话仍需预览。
  if (fromIni) {
    if (!props.containsKey('hostname') && !props.containsKey('protocol name')) {
      return;
    }
  } else if (rawHost.isEmpty) {
    return;
  }
  final protocol = props['protocol name']?.trim();
  if (batch.skipProtocol(protocol, const {'', 'ssh', 'ssh1', 'ssh2'})) return;
  final port = parseHexOrDecimalInt(
    props['[ssh2] port'] ?? props['[ssh1] port'] ?? props['port'],
    hexByDefault: fromIni,
  );
  final keyFile =
      (props['identity filename v2'] ??
              props['identity filename'] ??
              props['[ssh2] identity filename v2'] ??
              props['[ssh2] identity filename'] ??
              '')
          .trim();
  batch.add(
    batch.target(
      rawHost,
      name: name,
      username: props['username']?.trim(),
      port: port,
      identityFiles: importKeyFiles(keyFile),
    ),
    folderPath: fromIni ? folderPath : List.unmodifiable(folderPath),
    note: props['description']?.trim() ?? '',
    encrypted: (props['password v2'] ?? props['password'] ?? '')
        .trim()
        .isNotEmpty,
  );
}

void _parseSecureCrtXml(String text, ImportBatch batch) {
  final root = XmlDocument.parse(text).rootElement;

  void walkKey(XmlElement keyElement, List<String> folderPath) {
    final keyName = keyElement.getAttribute('name') ?? '';
    final props = <String, String>{};
    final childKeys = <XmlElement>[];
    for (final child in keyElement.childElements) {
      final tag = child.name.local.toLowerCase();
      if (tag == 'key') {
        childKeys.add(child);
      } else if (tag == 'string' || tag == 'dword' || tag == 'expanded') {
        final propName = child.getAttribute('name');
        if (propName != null && propName.isNotEmpty) {
          props[propName.toLowerCase()] = child.innerText.trim();
        }
      }
    }
    _addSession(batch, props, keyName, folderPath);
    final nextPath = keyName.isEmpty || keyName.toLowerCase() == 'sessions'
        ? folderPath
        : [...folderPath, sanitizeDisplayName(keyName, keyName)];
    for (final nested in childKeys) {
      walkKey(nested, nextPath);
    }
  }

  final sessionContainers = root
      .findAllElements('key')
      .where((e) => (e.getAttribute('name') ?? '').toLowerCase() == 'sessions')
      .toList();
  if (sessionContainers.isNotEmpty) {
    for (final container in sessionContainers) {
      for (final child in container.childElements.where(
        (e) => e.name.local.toLowerCase() == 'key',
      )) {
        walkKey(child, const []);
      }
    }
  } else {
    for (final session in root.findAllElements('session')) {
      final sessionName = session.getAttribute('name') ?? '';
      final props = <String, String>{};
      for (final child in session.childElements) {
        final propName = child.getAttribute('name') ?? child.name.local;
        props[propName.toLowerCase()] = child.innerText.trim();
      }
      _addSession(batch, props, sessionName, const []);
    }
  }
}

final RegExp _crtIniLine = RegExp(r'^([SDZB]):"([^"]+)"=(.*)$');

Map<String, String> _parseSecureCrtIni(String text) {
  final props = <String, String>{};
  for (final rawLine in const LineSplitter().convert(text)) {
    final line = rawLine.replaceFirst(RegExp(r'^\uFEFF'), '').trim();
    final match = _crtIniLine.firstMatch(line);
    if (match == null) continue;
    final kind = match[1]!;
    final key = match[2]!.toLowerCase();
    var value = match[3]!.trim();
    if (kind == 'S' && value.startsWith('"') && value.endsWith('"')) {
      value = value.substring(1, value.length - 1);
    }
    props[key] = value;
  }
  return props;
}
