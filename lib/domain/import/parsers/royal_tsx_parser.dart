import 'dart:convert';

import 'package:xml/xml.dart';

import '../config_text_decoder.dart';
import '../ssh_tool_import.dart';
import '../zip_archive_reader.dart';
import 'import_batch.dart';
import 'parser_helpers.dart';

SshToolImportPreview parseRoyalTsxImport(
  List<ImportedConfigFile> files, {
  required String localUsername,
}) {
  final batch = ImportBatch(SshImportSource.royalTsx, localUsername);
  var hasEncryptedFiles = false;

  for (final file in files) {
    final expanded = <ImportedConfigFile>[];
    if (isZipBytes(file.bytes)) {
      final zip = readZipArchive(
        file.bytes,
        entryFilter: (path) {
          final lower = path.toLowerCase();
          return lower.endsWith('.rtsx') ||
              lower.endsWith('.xml') ||
              lower.endsWith('.rjson') ||
              lower.endsWith('.json');
        },
      );
      if (zip.encryptedEntryCount > 0) hasEncryptedFiles = true;
      expanded.addAll(zip.files);
    } else {
      expanded.add(file);
    }

    for (final inner in expanded) {
      final text = decodeConfigText(inner.bytes).trim();
      if (text.isEmpty) continue;
      if (text.startsWith('{') || text.startsWith('[')) {
        _parseRoyalJson(text, batch);
      } else if (text.startsWith('<')) {
        hasEncryptedFiles |= _parseRoyalXml(text, batch);
      }
    }
  }
  return batch.preview(encryptedFiles: hasEncryptedFiles);
}

typedef _RoyalFolderInfo = ({
  String name,
  String? parentId,
  Map<String, String> props,
});
typedef _RoyalCredentialInfo = ({
  String? username,
  String? keyFile,
  String? keyContent,
  bool hasPassword,
});

String _normId(String? value) => (value ?? '').trim().toLowerCase();

/// 加密标记在整个批次没有可预览条目时生效。
bool _parseRoyalXml(String text, ImportBatch batch) {
  final root = XmlDocument.parse(text).rootElement;
  if (root.findAllElements('EncryptedData').isNotEmpty) return true;
  final rootProps = _extractXmlProps(root);
  final encrypted = rootProps['isencrypted']?.toLowerCase() == 'true';
  if (encrypted &&
      root.findAllElements('RoyalSSHConnection').isEmpty &&
      root.findAllElements('RoyalTerminalConnection').isEmpty &&
      root.findAllElements('RoyalObject').isEmpty) {
    return true;
  }

  final documentIds = <String>{};
  final trashIds = <String>{};
  final folders = <String, _RoyalFolderInfo>{};
  final credentialsById = <String, _RoyalCredentialInfo>{};
  final credentialsByName = <String, _RoyalCredentialInfo>{};
  final connections = <({Map<String, String> props, List<String> treePath})>[];
  var docHasPasswordHash = false;

  void walk(XmlElement element, List<String> currentPath, bool inTrash) {
    final tag = element.name.local;
    final props = _extractXmlProps(element);
    final rawType = _resolveRoyalXmlType(element, props);

    if (rawType == 'RoyalDocument') {
      final docId = _normId(props['id']);
      if (docId.isNotEmpty) documentIds.add(docId);
      if ((props['passwordhash'] ?? '').trim().isNotEmpty) {
        docHasPasswordHash = true;
      }
      _walkRoyalChildren(element, currentPath, inTrash, walk);
      return;
    }

    if (rawType == 'RoyalTrash') {
      final trashId = _normId(props['id']);
      if (trashId.isNotEmpty) trashIds.add(trashId);
      _walkRoyalChildren(element, currentPath, true, walk);
      return;
    }

    if (rawType == 'RoyalFolder') {
      final id = _normId(props['id']);
      final name = sanitizeDisplayName(props['name'] ?? 'Folder', 'Folder');
      final parentId = _normId(props['parentid']);
      final nextPath = [...currentPath, name];
      if (id.isNotEmpty) {
        folders[id] = (
          name: name,
          parentId: parentId.isEmpty ? null : parentId,
          props: props,
        );
      }
      _walkRoyalChildren(element, nextPath, inTrash, walk);
      return;
    }

    if (rawType == 'RoyalCredential') {
      final id = _normId(props['id']);
      final name = (props['name'] ?? '').trim();
      final username = props['username'] ?? props['credentialusername'];
      final keyFile =
          props['keyfilepath'] ??
          props['privatekeypath'] ??
          props['credentialkeyfile'] ??
          props['keyfile'];
      final keyContent =
          props['credentialkeycontent'] ?? props['keyfilecontent'];
      final hasPassword =
          (props['password'] ?? props['credentialpassword'] ?? '')
              .trim()
              .isNotEmpty;
      final info = (
        username: username,
        keyFile: keyFile,
        keyContent: keyContent,
        hasPassword: hasPassword,
      );
      if (id.isNotEmpty) credentialsById[id] = info;
      if (name.isNotEmpty) {
        credentialsByName[name.toLowerCase()] = info;
      }
      _walkRoyalChildren(element, currentPath, inTrash, walk);
      return;
    }

    if (inTrash) return;

    if (rawType == 'RoyalSSHConnection' ||
        rawType == 'RoyalTerminalConnection') {
      final isTemplate =
          (props['isconnectiontemplate'] ?? '').toLowerCase() == 'true';
      if (!isTemplate) {
        final isTelnet =
            (props['istelnetconnection'] ?? '').toLowerCase() == 'true';
        final isSerial =
            (props['isserialportconnection'] ?? '').toLowerCase() == 'true';
        final connType = (props['connectiontype'] ?? '').trim().toLowerCase();
        final termType = (props['terminalconnectiontype'] ?? '')
            .trim()
            .toLowerCase();
        final nonSshByType =
            isTelnet ||
            isSerial ||
            (connType.isNotEmpty && !connType.contains('ssh')) ||
            (rawType == 'RoyalTerminalConnection' &&
                termType.isNotEmpty &&
                termType != 'ssh' &&
                termType != '0');
        if (nonSshByType) {
          batch.skippedNonSsh++;
        } else {
          connections.add((props: props, treePath: currentPath));
        }
      }
      return;
    }

    const otherProtocols = {
      'RoyalRDSConnection',
      'RoyalRemoteDesktopConnection',
      'RoyalVNCConnection',
      'RoyalWebConnection',
    };
    if (otherProtocols.contains(tag) || otherProtocols.contains(rawType)) {
      if (props['isconnectiontemplate']?.toLowerCase() != 'true') {
        batch.skippedNonSsh++;
      }
      return;
    }

    _walkRoyalChildren(element, currentPath, inTrash, walk);
  }

  walk(root, const [], false);

  // 一次向上遍历用于排除回收站、解析目录和查找继承凭据。最近的父目录排在前面。
  List<_RoyalFolderInfo>? parentsOf(Map<String, String> props) {
    final parents = <_RoyalFolderInfo>[];
    final visited = <String>{};
    var parentId = _normId(props['parentid']);
    while (parentId.isNotEmpty && visited.add(parentId)) {
      if (trashIds.contains(parentId)) return null;
      final folder = folders[parentId];
      if (folder == null) break;
      parents.add(folder);
      parentId = folder.parentId ?? '';
    }
    return parents;
  }

  bool providesCredentials(_RoyalFolderInfo folder) {
    final props = folder.props;
    if (props['credentialfromparent']?.toLowerCase() == 'true') return false;
    return const [
      'credentialid',
      'credentialname',
      'credentialusername',
      'credentialkeyfile',
    ].any((key) => props[key]?.isNotEmpty == true);
  }

  for (final (props: props, treePath: treePath) in connections) {
    final parents = parentsOf(props);
    if (parents == null) continue;
    batch.checkCapacity();
    final fromParent =
        props['credentialfromparent']?.toLowerCase() == 'true' ||
        props['credentialmode']?.trim() == '0';
    final effectiveProps = fromParent
        ? parents.where(providesCredentials).firstOrNull?.props ?? props
        : props;
    final top = parents.lastOrNull;
    if (top != null &&
        top.name.toLowerCase() == 'connections' &&
        (top.parentId == null || documentIds.contains(top.parentId))) {
      parents.removeLast();
    }

    final credId = _normId(effectiveProps['credentialid']);
    final credName = (effectiveProps['credentialname'] ?? '').trim();
    final linkedCred =
        credentialsById[credId] ?? credentialsByName[credName.toLowerCase()];

    final inlineUser =
        (effectiveProps['credentialusername'] ??
                effectiveProps['username'] ??
                '')
            .trim();
    final username = inlineUser.isNotEmpty
        ? inlineUser
        : linkedCred?.username?.trim();

    final keyPath =
        (effectiveProps['keyfilepath'] ??
                effectiveProps['privatekeypath'] ??
                effectiveProps['credentialkeyfilepath'] ??
                effectiveProps['credentialkeyfile'] ??
                effectiveProps['keyfile'] ??
                linkedCred?.keyFile ??
                '')
            .trim();
    final rawKeyContent =
        (effectiveProps['credentialkeycontent'] ??
                effectiveProps['keyfilecontent'] ??
                linkedCred?.keyContent ??
                '')
            .trim();
    final inlineKey = looksLikeInlinePrivateKey(rawKeyContent)
        ? rawKeyContent
        : null;
    final hasEncryptedKeyContent =
        rawKeyContent.isNotEmpty && inlineKey == null;
    final hasPassword =
        (effectiveProps['credentialpassword'] ??
                effectiveProps['password'] ??
                '')
            .trim()
            .isNotEmpty ||
        (linkedCred?.hasPassword ?? false) ||
        hasEncryptedKeyContent;
    batch.add(
      batch.target(
        (props['uri'] ?? props['computername'] ?? props['host'] ?? '').trim(),
        name: props['name'],
        fallback: 'Royal TSX',
        username: username,
        port: importPort(props['port']),
        identityFiles: importKeyFiles(keyPath, normalize: false),
        privateKey: inlineKey,
      ),
      folderPath: List.unmodifiable(
        treePath.isNotEmpty ? treePath : parents.reversed.map((f) => f.name),
      ),
      note: (props['description'] ?? '').trim(),
      encrypted: hasPassword,
    );
  }
  return encrypted || docHasPasswordHash;
}

void _walkRoyalChildren(
  XmlElement element,
  List<String> currentPath,
  bool inTrash,
  void Function(XmlElement, List<String>, bool) visitor,
) {
  for (final child in element.childElements) {
    final name = child.name.local;
    if (name == 'Properties' || name == 'Property') continue;
    if (name == 'Objects') {
      for (final nested in child.childElements) {
        visitor(nested, currentPath, inTrash);
      }
    } else {
      visitor(child, currentPath, inTrash);
    }
  }
}

String _resolveRoyalXmlType(XmlElement element, Map<String, String> props) {
  final tag = element.name.local;
  if (tag != 'RoyalObject') return tag;
  final attr =
      element.getAttribute('xsi:type') ??
      element.getAttribute('type') ??
      props['type'] ??
      '';
  return attr.trim();
}

Map<String, String> _extractXmlProps(XmlElement element) {
  final props = <String, String>{};
  for (final child in element.childElements) {
    final local = child.name.local;
    if (local == 'Objects') continue;
    if (local == 'Properties') {
      for (final prop in child.findElements('Property')) {
        final key = prop.getAttribute('Name') ?? prop.getAttribute('name');
        if (key != null && key.isNotEmpty) {
          props[key.toLowerCase()] = prop.innerText.trim();
        }
      }
      continue;
    }
    if (child.childElements.isEmpty) {
      props[local.toLowerCase()] = child.innerText.trim();
    }
  }
  return props;
}

void _parseRoyalJson(String text, ImportBatch batch) {
  final Object? decoded = jsonDecode(text);

  void walkObjects(Object? objects, List<String> currentPath) {
    for (final obj in jsonObjects(objects)) {
      final props = asJsonMap(obj['Properties']) ?? const <String, Object?>{};
      final type = (readJsonString(obj, const ['Type']) ?? '').toLowerCase();

      if (type == 'folder' || type == 'royalfolder') {
        final folderName = sanitizeDisplayName(
          readJsonString(obj, const ['Name']) ?? 'Folder',
          'Folder',
        );
        walkObjects(obj['Objects'], [...currentPath, folderName]);
        continue;
      }

      if (type == 'terminalconnection' ||
          type == 'royalterminalconnection' ||
          type == 'sshconnection' ||
          type == 'royalsshconnection') {
        final termType =
            (readJsonString(obj, const ['TerminalConnectionType']) ??
                    readJsonString(props, const ['TerminalConnectionType']) ??
                    '')
                .toLowerCase();
        if (type.contains('terminal') &&
            termType.isNotEmpty &&
            termType != 'ssh' &&
            termType != '0') {
          batch.skippedNonSsh++;
          continue;
        }
        batch.checkCapacity();
        String? value(List<String> keys) =>
            readJsonString(obj, keys) ?? readJsonString(props, keys);
        final host = value(const ['ComputerName', 'URI', 'Host']) ?? '';
        final name = sanitizeDisplayName(
          readJsonString(obj, const ['Name']) ?? host,
          host.isEmpty ? 'Royal TSX' : host,
        );
        final port =
            readJsonPort(obj, const ['Port']) ??
            readJsonPort(props, const ['Port']) ??
            22;
        final user =
            value(const ['Username', 'CredentialUsername']) ??
            batch.localUsername;
        final keyPath = value(const ['KeyFilePath', 'PrivateKeyPath']);
        final note = value(const ['Description']) ?? '';
        final password =
            readJsonRawString(obj, const ['Password', 'CredentialPassword']) ??
            readJsonRawString(props, const ['Password', 'CredentialPassword']);
        final hasPassword = password != null && password.trim().isNotEmpty;
        // JSON 的主机名是独立字段，不能像 XML 的 URI 那样提取用户或端口。
        final endpoint = ImportedEndpoint.tryCreate(
          alias: name,
          hostname: host,
          username: user,
          port: port,
          identityFiles: importKeyFiles(keyPath, normalize: false),
        );
        batch.add(
          (name: name, endpoint: endpoint),
          folderPath: List.unmodifiable(currentPath),
          note: note,
          encrypted: hasPassword,
        );
        continue;
      }

      if (type.contains('connection')) batch.skippedNonSsh++;
      walkObjects(obj['Objects'], currentPath);
    }
  }

  walkObjects(
    decoded is List<Object?> ? decoded : asJsonMap(decoded)?['Objects'],
    const [],
  );
}
