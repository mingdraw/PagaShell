import 'dart:convert';

import 'package:xml/xml.dart';

import '../config_text_decoder.dart';
import '../ssh_tool_import.dart';
import '../zip_archive_reader.dart';
import 'parser_helpers.dart';

SshToolImportPreview parseRoyalTsxImport(
  List<ImportedConfigFile> files, {
  required String localUsername,
}) {
  final entries = <ImportedServiceEntry>[];
  var skippedNonSsh = 0;
  var hasEncryptedCreds = false;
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
        final result = _parseRoyalJson(
          text,
          localUsername: localUsername,
          currentCount: entries.length,
        );
        entries.addAll(result.entries);
        skippedNonSsh += result.skippedNonSsh;
        if (result.hasEncryptedCredentials) hasEncryptedCreds = true;
        if (result.hasEncryptedFiles) hasEncryptedFiles = true;
      } else if (text.startsWith('<')) {
        final result = _parseRoyalXml(
          text,
          localUsername: localUsername,
          currentCount: entries.length,
        );
        entries.addAll(result.entries);
        skippedNonSsh += result.skippedNonSsh;
        if (result.hasEncryptedCredentials) hasEncryptedCreds = true;
        if (result.hasEncryptedFiles) hasEncryptedFiles = true;
      }
    }
  }

  return SshToolImportPreview(
    detectedSource: SshImportSource.royalTsx,
    entries: List.unmodifiable(entries),
    skippedNonSshCount: skippedNonSsh,
    hasEncryptedCredentials: hasEncryptedCreds,
    hasEncryptedFiles: hasEncryptedFiles && entries.isEmpty,
  );
}

class _RoyalParseChunk {
  const _RoyalParseChunk({
    required this.entries,
    required this.skippedNonSsh,
    required this.hasEncryptedCredentials,
    required this.hasEncryptedFiles,
  });

  final List<ImportedServiceEntry> entries;
  final int skippedNonSsh;
  final bool hasEncryptedCredentials;
  final bool hasEncryptedFiles;
}

class _RoyalFolderInfo {
  const _RoyalFolderInfo({
    required this.name,
    required this.parentId,
    required this.props,
  });

  final String name;
  final String? parentId;
  final Map<String, String> props;
}

class _RoyalCredentialInfo {
  const _RoyalCredentialInfo({
    required this.username,
    required this.keyFile,
    required this.keyContent,
    required this.hasPassword,
  });

  final String? username;
  final String? keyFile;
  final String? keyContent;
  final bool hasPassword;
}

String _normId(String? value) => (value ?? '').trim().toLowerCase();

_RoyalParseChunk _parseRoyalXml(
  String text, {
  required String localUsername,
  required int currentCount,
}) {
  final doc = XmlDocument.parse(text);
  final root = doc.rootElement;
  if (root.findAllElements('EncryptedData').isNotEmpty) {
    return const _RoyalParseChunk(
      entries: [],
      skippedNonSsh: 0,
      hasEncryptedCredentials: false,
      hasEncryptedFiles: true,
    );
  }
  final rootProps = _extractXmlProps(root);
  if (rootProps['isencrypted']?.toLowerCase() == 'true' &&
      root.findAllElements('RoyalSSHConnection').isEmpty &&
      root.findAllElements('RoyalTerminalConnection').isEmpty &&
      root.findAllElements('RoyalObject').isEmpty) {
    return const _RoyalParseChunk(
      entries: [],
      skippedNonSsh: 0,
      hasEncryptedCredentials: false,
      hasEncryptedFiles: true,
    );
  }

  final documentIds = <String>{};
  final trashIds = <String>{};
  final folders = <String, _RoyalFolderInfo>{};
  final credentialsById = <String, _RoyalCredentialInfo>{};
  final credentialsByName = <String, _RoyalCredentialInfo>{};
  final connections =
      <({Map<String, String> props, List<String> treePath, String typeName})>[];
  var skippedNonSsh = 0;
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
        folders[id] = _RoyalFolderInfo(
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
      final info = _RoyalCredentialInfo(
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
          skippedNonSsh++;
        } else {
          connections.add((
            props: props,
            treePath: currentPath,
            typeName: rawType,
          ));
        }
      }
      return;
    }

    if (tag == 'RoyalRDSConnection' ||
        tag == 'RoyalRemoteDesktopConnection' ||
        tag == 'RoyalVNCConnection' ||
        tag == 'RoyalWebConnection' ||
        rawType == 'RoyalRDSConnection' ||
        rawType == 'RoyalRemoteDesktopConnection' ||
        rawType == 'RoyalVNCConnection' ||
        rawType == 'RoyalWebConnection') {
      final isTemplate =
          (props['isconnectiontemplate'] ?? '').toLowerCase() == 'true';
      if (!isTemplate) skippedNonSsh++;
      return;
    }

    _walkRoyalChildren(element, currentPath, inTrash, walk);
  }

  walk(root, const [], false);

  bool isInTrashChain(Map<String, String> props) {
    var parentId = _normId(props['parentid']);
    final visited = <String>{};
    while (parentId.isNotEmpty && visited.add(parentId)) {
      if (trashIds.contains(parentId)) return true;
      parentId = folders[parentId]?.parentId ?? '';
    }
    return false;
  }

  List<String> resolveFolderPath(
    Map<String, String> props,
    List<String> treePath,
  ) {
    if (treePath.isNotEmpty) return List.unmodifiable(treePath);
    final chain = <_RoyalFolderInfo>[];
    final visited = <String>{};
    var parentId = _normId(props['parentid']);
    while (parentId.isNotEmpty && visited.add(parentId)) {
      final folder = folders[parentId];
      if (folder == null) break;
      chain.insert(0, folder);
      parentId = folder.parentId ?? '';
    }
    if (chain.isNotEmpty &&
        chain.first.name.toLowerCase() == 'connections' &&
        (chain.first.parentId == null ||
            documentIds.contains(chain.first.parentId))) {
      chain.removeAt(0);
    }
    return List.unmodifiable([for (final folder in chain) folder.name]);
  }

  Map<String, String>? resolveInheritedProps(Map<String, String> props) {
    final fromParent =
        (props['credentialfromparent'] ?? '').toLowerCase() == 'true' ||
        (props['credentialmode'] ?? '').trim() == '0';
    if (!fromParent) return null;
    var parentId = _normId(props['parentid']);
    final visited = <String>{};
    while (parentId.isNotEmpty && visited.add(parentId)) {
      final folder = folders[parentId];
      if (folder == null) break;
      final fProps = folder.props;
      final folderFollowsParent =
          (fProps['credentialfromparent'] ?? '').toLowerCase() == 'true';
      final hasCred =
          (fProps['credentialid'] ?? '').isNotEmpty ||
          (fProps['credentialname'] ?? '').isNotEmpty ||
          (fProps['credentialusername'] ?? '').isNotEmpty ||
          (fProps['credentialkeyfile'] ?? '').isNotEmpty;
      if (!folderFollowsParent && hasCred) return fProps;
      parentId = folder.parentId ?? '';
    }
    return null;
  }

  final entries = <ImportedServiceEntry>[];
  var hasEncryptedCreds = false;

  for (final conn in connections) {
    final props = conn.props;
    if (isInTrashChain(props)) continue;

    enforceEntryCap(currentCount + entries.length);
    final rawUri =
        (props['uri'] ?? props['computername'] ?? props['host'] ?? '').trim();
    final spec = parseHostSpec(rawUri);
    final host = spec?.host ?? rawUri;
    final name = sanitizeDisplayName(
      props['name'] ?? host,
      host.isEmpty ? 'Royal TSX' : host,
    );
    final portText = (props['port'] ?? '').trim();
    final port = portText.isNotEmpty
        ? (int.tryParse(portText) ?? -1)
        : (spec?.port ?? 22);

    final effectiveProps = resolveInheritedProps(props) ?? props;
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
        : (linkedCred?.username?.trim().isNotEmpty == true
              ? linkedCred!.username!.trim()
              : (spec?.user ?? localUsername));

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
    if (hasPassword) hasEncryptedCreds = true;

    final note = (props['description'] ?? '').trim();
    final endpoint = ImportedEndpoint.tryCreate(
      alias: name,
      hostname: host,
      username: username,
      port: port,
      identityFiles: keyPath.isNotEmpty && looksLikeFilePath(keyPath)
          ? [keyPath]
          : const [],
      inlinePrivateKey: inlineKey,
    );

    entries.add(
      ImportedServiceEntry(
        name: name,
        source: SshImportSource.royalTsx,
        endpoint: endpoint,
        folderPath: resolveFolderPath(props, conn.treePath),
        note: note,
        hasEncryptedCredential: hasPassword,
        issue: endpoint == null ? ImportedServiceIssue.invalidEndpoint : null,
      ),
    );
  }

  return _RoyalParseChunk(
    entries: entries,
    skippedNonSsh: skippedNonSsh,
    hasEncryptedCredentials: hasEncryptedCreds,
    hasEncryptedFiles:
        ((rootProps['isencrypted']?.toLowerCase() == 'true') ||
            docHasPasswordHash) &&
        entries.isEmpty,
  );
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
    if (!child.childElements.any((_) => true)) {
      props[local.toLowerCase()] = child.innerText.trim();
    }
  }
  return props;
}

_RoyalParseChunk _parseRoyalJson(
  String text, {
  required String localUsername,
  required int currentCount,
}) {
  final Object? decoded = jsonDecode(text);
  final rootMap = asJsonMap(decoded);
  final entries = <ImportedServiceEntry>[];
  var skippedNonSsh = 0;
  var hasEncryptedCreds = false;

  void walkObjects(List<Object?> objects, List<String> currentPath) {
    for (final item in objects) {
      final obj = asJsonMap(item);
      if (obj == null) continue;
      final props = asJsonMap(obj['Properties']) ?? const <String, Object?>{};
      final type = (readJsonString(obj, const ['Type']) ?? '').toLowerCase();

      if (type == 'folder' || type == 'royalfolder') {
        final folderName = sanitizeDisplayName(
          readJsonString(obj, const ['Name']) ?? 'Folder',
          'Folder',
        );
        final nested = asJsonList(obj['Objects']);
        if (nested != null) {
          walkObjects(nested, [...currentPath, folderName]);
        }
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
          skippedNonSsh++;
          continue;
        }
        enforceEntryCap(currentCount + entries.length);
        final host =
            readJsonString(obj, const ['ComputerName', 'URI', 'Host']) ??
            readJsonString(props, const ['ComputerName', 'URI', 'Host']) ??
            '';
        final name = sanitizeDisplayName(
          readJsonString(obj, const ['Name']) ?? host,
          host.isEmpty ? 'Royal TSX' : host,
        );
        final port =
            readJsonPort(obj, const ['Port']) ??
            readJsonPort(props, const ['Port']) ??
            22;
        final user =
            readJsonString(obj, const ['Username', 'CredentialUsername']) ??
            readJsonString(props, const ['Username', 'CredentialUsername']) ??
            localUsername;
        final keyPath =
            readJsonString(obj, const ['KeyFilePath', 'PrivateKeyPath']) ??
            readJsonString(props, const ['KeyFilePath', 'PrivateKeyPath']);
        final note =
            readJsonString(obj, const ['Description']) ??
            readJsonString(props, const ['Description']) ??
            '';
        final password =
            readJsonRawString(obj, const ['Password', 'CredentialPassword']) ??
            readJsonRawString(props, const ['Password', 'CredentialPassword']);
        final hasPassword = password != null && password.trim().isNotEmpty;
        if (hasPassword) hasEncryptedCreds = true;

        final endpoint = ImportedEndpoint.tryCreate(
          alias: name,
          hostname: host,
          username: user,
          port: port,
          identityFiles: keyPath != null && looksLikeFilePath(keyPath)
              ? [keyPath]
              : const [],
        );
        entries.add(
          ImportedServiceEntry(
            name: name,
            source: SshImportSource.royalTsx,
            endpoint: endpoint,
            folderPath: List.unmodifiable(currentPath),
            note: note,
            hasEncryptedCredential: hasPassword,
            issue: endpoint == null
                ? ImportedServiceIssue.invalidEndpoint
                : null,
          ),
        );
        continue;
      }

      if (type.contains('connection')) {
        skippedNonSsh++;
      }
      final nested = asJsonList(obj['Objects']);
      if (nested != null) {
        walkObjects(nested, currentPath);
      }
    }
  }

  if (rootMap != null) {
    final objects = asJsonList(rootMap['Objects']);
    if (objects != null) {
      walkObjects(objects, const []);
    }
  } else if (decoded is List<Object?>) {
    walkObjects(decoded, const []);
  }

  return _RoyalParseChunk(
    entries: entries,
    skippedNonSsh: skippedNonSsh,
    hasEncryptedCredentials: hasEncryptedCreds,
    hasEncryptedFiles: false,
  );
}
