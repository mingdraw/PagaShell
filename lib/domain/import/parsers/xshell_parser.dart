import '../config_text_decoder.dart';
import '../ssh_tool_import.dart';
import '../zip_archive_reader.dart';
import 'import_batch.dart';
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

  final batch = ImportBatch(SshImportSource.xshell, localUsername);

  for (final file in expanded) {
    batch.checkCapacity();
    final text = decodeConfigText(file.bytes);
    final sections = parseIniSections(text);
    final conn = _findSection(sections, 'CONNECTION');
    final auth = _findSection(sections, 'CONNECTION:AUTHENTICATION');
    final info = _findSection(sections, 'SessionInfo');
    if (conn == null && auth == null) continue;

    final protocol = conn?.valueOf('Protocol')?.trim();
    if (batch.skipProtocol(protocol, const {
      '',
      'ssh',
      'ssh1',
      'ssh2',
      'sftp',
    })) {
      continue;
    }

    batch.add(
      batch.target(
        conn?['Host'] ?? '',
        name: fileStem(file.fileName),
        username: auth?['UserName'],
        port: importPort(conn?['Port']),
        identityFiles: importKeyFiles(auth?['UserKey']),
      ),
      folderPath: folderSegmentsFromRelativePath(file.relativePath),
      note: info?['Description'] ?? conn?['Description'] ?? '',
      encrypted: (auth?['Password'] ?? '').isNotEmpty,
    );
  }
  return batch.preview(encryptedFiles: encryptedFiles);
}

IniSection? _findSection(List<IniSection> sections, String target) {
  final lower = target.toLowerCase();
  for (final section in sections) {
    if (section.name.toLowerCase() == lower) return section;
  }
  return null;
}
