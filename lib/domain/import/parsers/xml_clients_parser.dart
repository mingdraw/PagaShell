import 'dart:convert';

import 'package:xml/xml.dart';

import '../config_text_decoder.dart';
import '../ssh_tool_import.dart';
import 'parser_helpers.dart';

SshToolImportPreview parseFileZillaImport(
  List<ImportedConfigFile> files, {
  required String localUsername,
}) {
  final entries = <ImportedServiceEntry>[];
  var skippedNonSsh = 0;
  var hasEncryptedCreds = false;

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
          final protocol = (_childText(child, 'Protocol') ?? '')
              .trim()
              .toLowerCase();
          if (protocol != '1' && protocol != 'sftp') {
            skippedNonSsh++;
            continue;
          }
          enforceEntryCap(entries.length);
          final rawHost = (_childText(child, 'Host') ?? '').trim();
          final spec = parseHostSpec(rawHost);
          final host = spec?.host ?? rawHost;
          final name = sanitizeDisplayName(
            _childText(child, 'Name') ?? host,
            host.isEmpty ? 'FileZilla' : host,
          );
          final portText = (_childText(child, 'Port') ?? '').trim();
          final port = portText.isNotEmpty
              ? (int.tryParse(portText) ?? -1)
              : (spec?.port ?? 22);
          final rawUser = (_childText(child, 'User') ?? '').trim();
          final user = rawUser.isNotEmpty
              ? rawUser
              : (spec?.user ?? localUsername);
          final keyFile = (_childText(child, 'Keyfile') ?? '').trim();
          final comments = (_childText(child, 'Comments') ?? '').trim();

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
          if (encrypted) hasEncryptedCreds = true;

          final endpoint = ImportedEndpoint.tryCreate(
            alias: name,
            hostname: host,
            username: user,
            port: port,
            identityFiles: keyFile.isNotEmpty && looksLikeFilePath(keyFile)
                ? [normalizeKeyFilePath(keyFile)]
                : const [],
          );
          entries.add(
            ImportedServiceEntry(
              name: name,
              source: SshImportSource.fileZilla,
              endpoint: endpoint,
              folderPath: List.unmodifiable(folderPath),
              note: comments,
              plaintextPassword: plaintextPassword,
              hasEncryptedCredential: encrypted,
              issue: endpoint == null
                  ? ImportedServiceIssue.invalidEndpoint
                  : null,
            ),
          );
        }
      }
    }

    for (final container in containers) {
      walk(container, const []);
    }
  }

  return SshToolImportPreview(
    detectedSource: SshImportSource.fileZilla,
    entries: List.unmodifiable(entries),
    skippedNonSshCount: skippedNonSsh,
    hasEncryptedCredentials: hasEncryptedCreds,
  );
}

SshToolImportPreview parseMRemoteNgImport(
  List<ImportedConfigFile> files, {
  required String localUsername,
}) {
  final entries = <ImportedServiceEntry>[];
  var skippedNonSsh = 0;
  var hasEncryptedCreds = false;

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
        final protocol = (node.getAttribute('Protocol') ?? '')
            .trim()
            .toLowerCase();
        if (!const {'ssh', 'ssh1', 'ssh2'}.contains(protocol)) {
          skippedNonSsh++;
          continue;
        }
        enforceEntryCap(entries.length);
        final rawHost = (node.getAttribute('Hostname') ?? '').trim();
        final spec = parseHostSpec(rawHost);
        final host = spec?.host ?? rawHost;
        final name = sanitizeDisplayName(
          nodeName.isEmpty ? host : nodeName,
          host.isEmpty ? 'mRemoteNG' : host,
        );
        final portText = (node.getAttribute('Port') ?? '').trim();
        final port = portText.isNotEmpty
            ? (int.tryParse(portText) ?? -1)
            : (spec?.port ?? 22);
        final rawUser = (node.getAttribute('Username') ?? '').trim();
        final user = rawUser.isNotEmpty
            ? rawUser
            : (spec?.user ?? localUsername);
        final descr = (node.getAttribute('Descr') ?? '').trim();
        final password = (node.getAttribute('Password') ?? '').trim();
        if (password.isNotEmpty) hasEncryptedCreds = true;

        final endpoint = ImportedEndpoint.tryCreate(
          alias: name,
          hostname: host,
          username: user,
          port: port,
        );
        entries.add(
          ImportedServiceEntry(
            name: name,
            source: SshImportSource.mRemoteNg,
            endpoint: endpoint,
            folderPath: List.unmodifiable(folderPath),
            note: descr,
            hasEncryptedCredential: password.isNotEmpty,
            issue: endpoint == null
                ? ImportedServiceIssue.invalidEndpoint
                : null,
          ),
        );
      }
    }

    walk(root, const []);
  }

  return SshToolImportPreview(
    detectedSource: SshImportSource.mRemoteNg,
    entries: List.unmodifiable(entries),
    skippedNonSshCount: skippedNonSsh,
    hasEncryptedCredentials: hasEncryptedCreds,
  );
}

SshToolImportPreview parseSuperPuttyImport(
  List<ImportedConfigFile> files, {
  required String localUsername,
}) {
  final entries = <ImportedServiceEntry>[];
  var skippedNonSsh = 0;

  for (final file in files) {
    final doc = XmlDocument.parse(decodeConfigText(file.bytes));
    for (final session in doc.rootElement.findAllElements('SessionData')) {
      final proto = (session.getAttribute('Proto') ?? '').trim().toLowerCase();
      if (proto.isNotEmpty && !const {'ssh', 'ssh1', 'ssh2'}.contains(proto)) {
        skippedNonSsh++;
        continue;
      }
      enforceEntryCap(entries.length);
      final sessionId = (session.getAttribute('SessionId') ?? '').trim();
      final sessionName = (session.getAttribute('SessionName') ?? '').trim();
      final rawHost = (session.getAttribute('Host') ?? '').trim();
      final spec = parseHostSpec(rawHost);
      final host = spec?.host ?? rawHost;
      final portText = (session.getAttribute('Port') ?? '').trim();
      final port = portText.isNotEmpty
          ? (int.tryParse(portText) ?? -1)
          : (spec?.port ?? 22);
      final rawUser = (session.getAttribute('Username') ?? '').trim();
      final user = rawUser.isNotEmpty ? rawUser : (spec?.user ?? localUsername);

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

      final name = sanitizeDisplayName(
        fallbackName.isEmpty ? host : fallbackName,
        host.isEmpty ? 'SuperPuTTY' : host,
      );
      final endpoint = ImportedEndpoint.tryCreate(
        alias: name,
        hostname: host,
        username: user,
        port: port,
      );
      entries.add(
        ImportedServiceEntry(
          name: name,
          source: SshImportSource.superPutty,
          endpoint: endpoint,
          folderPath: folderPath,
          issue: endpoint == null ? ImportedServiceIssue.invalidEndpoint : null,
        ),
      );
    }
  }

  return SshToolImportPreview(
    detectedSource: SshImportSource.superPutty,
    entries: List.unmodifiable(entries),
    skippedNonSshCount: skippedNonSsh,
  );
}

String? _childText(XmlElement parent, String tag) =>
    parent.findElements(tag).firstOrNull?.innerText;
