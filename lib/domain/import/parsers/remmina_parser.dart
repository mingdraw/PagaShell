import '../config_text_decoder.dart';
import '../ssh_tool_import.dart';
import 'import_batch.dart';
import 'parser_helpers.dart';

SshToolImportPreview parseRemminaImport(
  List<ImportedConfigFile> files, {
  required String localUsername,
}) {
  final batch = ImportBatch(SshImportSource.remmina, localUsername);

  for (final file in files) {
    final sections = parseIniSections(decodeConfigText(file.bytes));
    final remmina = sections
        .where((s) => s.name.toLowerCase() == 'remmina')
        .firstOrNull;
    if (remmina == null) continue;

    if (batch.skipProtocol(remmina['protocol'], const {'ssh', 'sftp'})) {
      continue;
    }

    final group = remmina['group'] ?? '';
    final name = remmina['name'] ?? '';
    final tunnel = remmina['ssh_tunnel_server'] ?? '';
    batch.add(
      batch.target(
        remmina['server'] ?? '',
        name: name.isEmpty ? fileStem(file.fileName) : name,
        username: remmina['username'] ?? remmina['ssh_username'],
        port: importPort(remmina['port']),
        identityFiles: importKeyFiles(
          remmina['ssh_privatekey'],
          normalize: false,
        ),
      ),
      folderPath: group.isNotEmpty
          ? normalizeFolderSegments([group])
          : folderSegmentsFromRelativePath(file.relativePath),
      note: remmina['notes_text'] ?? '',
      encrypted:
          (remmina['password'] ?? remmina['ssh_password'] ?? '').isNotEmpty,
      jumps: remmina['ssh_tunnel_enabled'] == '1' && tunnel.isNotEmpty
          ? () {
              final hop = batch
                  .target(
                    tunnel,
                    username: remmina['ssh_tunnel_username'],
                    identityFiles: importKeyFiles(
                      remmina['ssh_tunnel_privatekey'],
                      normalize: false,
                    ),
                  )
                  .endpoint;
              return hop == null ? null : [hop];
            }
          : null,
    );
  }
  return batch.preview();
}
