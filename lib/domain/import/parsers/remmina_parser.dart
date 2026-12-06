import '../config_text_decoder.dart';
import '../ssh_tool_import.dart';
import 'parser_helpers.dart';

SshToolImportPreview parseRemminaImport(
  List<ImportedConfigFile> files, {
  required String localUsername,
}) {
  final entries = <ImportedServiceEntry>[];
  var skippedNonSsh = 0;
  var hasEncryptedCreds = false;

  for (final file in files) {
    final sections = parseIniSections(decodeConfigText(file.bytes));
    final remmina = sections
        .where((s) => s.name.toLowerCase() == 'remmina')
        .firstOrNull;
    if (remmina == null) continue;

    final protocol = (remmina.valueOf('protocol') ?? '').trim().toLowerCase();
    if (protocol != 'ssh' && protocol != 'sftp') {
      skippedNonSsh++;
      continue;
    }

    enforceEntryCap(entries.length);
    final rawServer = (remmina.valueOf('server') ?? '').trim();
    final spec = parseHostSpec(rawServer);
    final host = spec?.host ?? rawServer;
    final portText = (remmina.valueOf('port') ?? '').trim();
    final port = portText.isNotEmpty
        ? (int.tryParse(portText) ?? -1)
        : (spec?.port ?? 22);
    final rawUser =
        (remmina.valueOf('username') ?? remmina.valueOf('ssh_username') ?? '')
            .trim();
    final user = rawUser.isNotEmpty ? rawUser : (spec?.user ?? localUsername);
    final name = sanitizeDisplayName(
      (remmina.valueOf('name') ?? '').trim().isNotEmpty
          ? remmina.valueOf('name')!
          : fileStem(file.fileName),
      host.isEmpty ? 'Remmina' : host,
    );
    final group = (remmina.valueOf('group') ?? '').trim();
    final folderPath = group.isNotEmpty
        ? normalizeFolderSegments([group])
        : folderSegmentsFromRelativePath(file.relativePath);
    final keyPath = (remmina.valueOf('ssh_privatekey') ?? '').trim();
    final note = (remmina.valueOf('notes_text') ?? '').trim();
    final password =
        (remmina.valueOf('password') ?? remmina.valueOf('ssh_password') ?? '')
            .trim();
    if (password.isNotEmpty) hasEncryptedCreds = true;

    final endpoint = ImportedEndpoint.tryCreate(
      alias: name,
      hostname: host,
      username: user,
      port: port,
      identityFiles: keyPath.isNotEmpty && looksLikeFilePath(keyPath)
          ? [keyPath]
          : const [],
    );

    ImportedEndpoint? jump;
    ImportedServiceIssue? issue = endpoint == null
        ? ImportedServiceIssue.invalidEndpoint
        : null;
    final tunnelEnabled =
        (remmina.valueOf('ssh_tunnel_enabled') ?? '').trim() == '1';
    final tunnelServer = (remmina.valueOf('ssh_tunnel_server') ?? '').trim();
    if (issue == null && tunnelEnabled && tunnelServer.isNotEmpty) {
      final gwSpec = parseHostSpec(tunnelServer);
      final gwHost = gwSpec?.host ?? tunnelServer;
      final gwUser = (remmina.valueOf('ssh_tunnel_username') ?? '').trim();
      final gwKey = (remmina.valueOf('ssh_tunnel_privatekey') ?? '').trim();
      jump = ImportedEndpoint.tryCreate(
        alias: gwHost,
        hostname: gwHost,
        username: gwUser.isNotEmpty ? gwUser : (gwSpec?.user ?? localUsername),
        port: gwSpec?.port ?? 22,
        identityFiles: gwKey.isNotEmpty && looksLikeFilePath(gwKey)
            ? [gwKey]
            : const [],
      );
      if (jump == null) {
        issue = ImportedServiceIssue.unsupportedProxy;
      }
    }

    entries.add(
      ImportedServiceEntry(
        name: name,
        source: SshImportSource.remmina,
        endpoint: endpoint,
        jump: jump,
        folderPath: folderPath,
        note: note,
        hasEncryptedCredential: password.isNotEmpty,
        issue: issue,
      ),
    );
  }

  return SshToolImportPreview(
    detectedSource: SshImportSource.remmina,
    entries: List.unmodifiable(entries),
    skippedNonSshCount: skippedNonSsh,
    hasEncryptedCredentials: hasEncryptedCreds,
  );
}
