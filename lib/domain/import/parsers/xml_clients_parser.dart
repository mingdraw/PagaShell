import 'dart:convert';

import 'package:xml/xml.dart';

import '../config_text_decoder.dart';
import '../ssh_tool_import.dart';
import 'import_batch.dart';

SshToolImportPreview parseFileZillaImport(
  List<ImportedConfigFile> files, {
  required String localUsername,
}) {
  final batch = ImportBatch(SshImportSource.fileZilla, localUsername);

  for (final file in files) {
    final doc = XmlDocument.parse(decodeConfigText(file.bytes));
    final root = doc.rootElement;
    final serversNodes = root.findElements('Servers').toList();
    final containers = serversNodes.isNotEmpty ? serversNodes : [root];

    void walk(XmlElement parent, List<String> folderPath) {
      for (final child in parent.childElements) {
        final tag = child.name.local;
        if (tag == 'Folder') {
          final folderNameText = child.children
              .whereType<XmlText>()
              .map((node) => node.value.trim())
              .where((text) => text.isNotEmpty)
              .join(' ');
          final nextPath = folderNameText.isEmpty
              ? folderPath
              : [...folderPath, sanitizeDisplayName(folderNameText, 'Folder')];
          walk(child, nextPath);
        } else if (tag == 'Server') {
          final protocol = _childText(child, 'Protocol')?.trim();
          if (batch.skipProtocol(protocol, const {'1', 'sftp'})) continue;
          batch.checkCapacity();

          String? plaintextPassword;
          var encrypted = false;
          final passElem = child.findElements('Pass').firstOrNull;
          if (passElem != null) {
            final passText = passElem.innerText;
            final encoding = (passElem.getAttribute('encoding') ?? '')
                .toLowerCase();
            if (encoding == 'base64') {
              try {
                final decoded = utf8.decode(base64Decode(passText.trim()));
                if (decoded.isNotEmpty) plaintextPassword = decoded;
              } on FormatException {
                encrypted = true;
              }
            } else if (encoding == 'crypt') {
              if (passText.trim().isNotEmpty) encrypted = true;
            } else if (passText.isNotEmpty) {
              plaintextPassword = passText;
            }
          }

          batch.add(
            batch.target(
              _childText(child, 'Host')?.trim() ?? '',
              name: _childText(child, 'Name'),
              username: _childText(child, 'User')?.trim(),
              port: importPort(_childText(child, 'Port')),
              identityFiles: importKeyFiles(
                _childText(child, 'Keyfile')?.trim(),
              ),
            ),
            folderPath: List.unmodifiable(folderPath),
            note: _childText(child, 'Comments')?.trim() ?? '',
            plaintextPassword: plaintextPassword,
            encrypted: encrypted,
          );
        }
      }
    }

    for (final container in containers) {
      walk(container, const []);
    }
  }

  return batch.preview();
}

SshToolImportPreview parseMRemoteNgImport(
  List<ImportedConfigFile> files, {
  required String localUsername,
}) {
  final batch = ImportBatch(SshImportSource.mRemoteNg, localUsername);

  for (final file in files) {
    final doc = XmlDocument.parse(decodeConfigText(file.bytes));
    final root = doc.rootElement;

    void walk(XmlElement element, List<String> folderPath) {
      for (final node in element.childElements.where(
        (child) => child.name.local == 'Node',
      )) {
        final nodeType = (node.getAttribute('Type') ?? '').trim().toLowerCase();
        final nodeName = (node.getAttribute('Name') ?? '').trim();
        if (nodeType == 'container') {
          final nextPath = nodeName.isEmpty
              ? folderPath
              : [...folderPath, sanitizeDisplayName(nodeName, 'Folder')];
          walk(node, nextPath);
          continue;
        }
        final protocol = node.getAttribute('Protocol')?.trim();
        if (batch.skipProtocol(protocol, const {'ssh', 'ssh1', 'ssh2'})) {
          continue;
        }
        batch.add(
          batch.target(
            node.getAttribute('Hostname')?.trim() ?? '',
            name: nodeName,
            username: node.getAttribute('Username')?.trim(),
            port: importPort(node.getAttribute('Port')),
          ),
          folderPath: List.unmodifiable(folderPath),
          note: node.getAttribute('Descr')?.trim() ?? '',
          encrypted: (node.getAttribute('Password') ?? '').trim().isNotEmpty,
        );
      }
    }

    walk(root, const []);
  }

  return batch.preview();
}

SshToolImportPreview parseSuperPuttyImport(
  List<ImportedConfigFile> files, {
  required String localUsername,
}) {
  final batch = ImportBatch(SshImportSource.superPutty, localUsername);

  for (final file in files) {
    final doc = XmlDocument.parse(decodeConfigText(file.bytes));
    for (final session in doc.rootElement.findAllElements('SessionData')) {
      final proto = session.getAttribute('Proto')?.trim();
      if (batch.skipProtocol(proto, const {'', 'ssh', 'ssh1', 'ssh2'})) {
        continue;
      }
      final sessionId = (session.getAttribute('SessionId') ?? '').trim();
      final sessionName = (session.getAttribute('SessionName') ?? '').trim();

      var folderPath = const <String>[];
      var fallbackName = sessionName;
      if (sessionId.contains('/')) {
        final parts = normalizeFolderSegments([sessionId]);
        if (parts.length > 1) {
          folderPath = parts.sublist(0, parts.length - 1);
        }
        if (fallbackName.isEmpty && parts.isNotEmpty) {
          fallbackName = parts.last;
        }
      } else if (fallbackName.isEmpty) {
        fallbackName = sessionId;
      }

      batch.add(
        batch.target(
          session.getAttribute('Host')?.trim() ?? '',
          name: fallbackName,
          username: session.getAttribute('Username')?.trim(),
          port: importPort(session.getAttribute('Port')),
        ),
        folderPath: folderPath,
      );
    }
  }
  return batch.preview();
}

String? _childText(XmlElement parent, String tag) =>
    parent.findElements(tag).firstOrNull?.innerText;
