import '../config_text_decoder.dart';
import '../ssh_tool_import.dart';
import '../zip_archive_reader.dart';
import 'parser_helpers.dart';

SshToolImportPreview parseXshellImport(
  List<ImportedConfigFile> files, {
  required String localUsername,
}) {
  final expanded = <ImportedConfigFile>[];
  var encryptedFiles = false;

  for (final file in files) {
    if (isZipBytes(file.bytes)) {
      final zip = readZipArchive(
        file.bytes,
        entryFilter: (path) => path.toLowerCase().endsWith('.xsh'),
      );
      if (zip.encryptedEntryCount > 0) encryptedFiles = true;
      expanded.addAll(zip.files);
    } else {
      expanded.add(file);
    }
  }

  final entries = <ImportedServiceEntry>[];
  var skippedNonSsh = 0;
  var hasEncryptedCreds = false;

  for (final file in expanded) {
    enforceEntryCap(entries.length);
    final text = decodeConfigText(file.bytes);
    final sections = parseIniSections(text);
    final conn = _findSection(sections, 'CONNECTION');
    final auth = _findSection(sections, 'CONNECTION:AUTHENTICATION');
    final info = _findSection(sections, 'SessionInfo');
    if (conn == null && auth == null) continue;

    final protocol = (conn?.valueOf('Protocol') ?? '').trim().toLowerCase();
    if (protocol.isNotEmpty &&
        !const {'ssh', 'ssh1', 'ssh2', 'sftp'}.contains(protocol)) {
      skippedNonSsh++;
      continue;
    }

    final rawHost = (conn?.valueOf('Host') ?? '').trim();
    final spec = parseHostSpec(rawHost);
    final host = spec?.host ?? rawHost;
    final portText = (conn?.valueOf('Port') ?? '').trim();
    final port = portText.isNotEmpty
        ? (int.tryParse(portText) ?? -1)
        : (spec?.port ?? 22);
    final rawUser = (auth?.valueOf('UserName') ?? '').trim();
    final username = rawUser.isNotEmpty
        ? rawUser
        : (spec?.user ?? localUsername);
    final userKey = (auth?.valueOf('UserKey') ?? '').trim();
    final password = (auth?.valueOf('Password') ?? '').trim();
    final description =
        (info?.valueOf('Description') ?? conn?.valueOf('Description') ?? '')
            .trim();

    if (password.isNotEmpty) {
      hasEncryptedCreds = true;
    }

    final name = sanitizeDisplayName(
      fileStem(file.fileName),
      host.isEmpty ? 'Xshell' : host,
    );
    final endpoint = ImportedEndpoint.tryCreate(
      alias: name,
      hostname: host,
      username: username,
      port: port,
      identityFiles: looksLikeFilePath(userKey)
          ? [normalizeKeyFilePath(userKey)]
          : const [],
    );

    entries.add(
      ImportedServiceEntry(
        name: name,
        source: SshImportSource.xshell,
        endpoint: endpoint,
        folderPath: folderSegmentsFromRelativePath(file.relativePath),
        note: description,
        hasEncryptedCredential: password.isNotEmpty,
        issue: endpoint == null ? ImportedServiceIssue.invalidEndpoint : null,
      ),
    );
  }

  return SshToolImportPreview(
    detectedSource: SshImportSource.xshell,
    entries: List.unmodifiable(entries),
    skippedNonSshCount: skippedNonSsh,
    hasEncryptedCredentials: hasEncryptedCreds,
    hasEncryptedFiles: encryptedFiles && entries.isEmpty,
  );
}

IniSection? _findSection(List<IniSection> sections, String target) {
  final lower = target.toLowerCase();
  for (final section in sections) {
    if (section.name.toLowerCase() == lower) return section;
  }
  return null;
}
