import '../config_text_decoder.dart';
import '../ssh_tool_import.dart';
import 'import_batch.dart';

SshToolImportPreview parseWinScpImport(
  List<ImportedConfigFile> files, {
  required String localUsername,
}) {
  final batch = ImportBatch(SshImportSource.winScp, localUsername);

  for (final file in files) {
    final sections = parseIniSections(decodeConfigText(file.bytes));
    for (final section in sections) {
      final decodedSection = safeUrlDecode(
        section.name.replaceAll(RegExp('%2f', caseSensitive: false), '/'),
      );
      if (!decodedSection.toLowerCase().startsWith('sessions\\') &&
          !decodedSection.toLowerCase().startsWith('sessions/')) {
        continue;
      }
      final suffix = decodedSection.substring('sessions'.length + 1);
      final segments = normalizeFolderSegments(
        suffix.split(RegExp(r'[/\\]+')).map(safeUrlDecode),
      );
      if (segments.isEmpty) continue;
      final sessionName = segments.last;
      if (sessionName.toLowerCase() == 'default settings') continue;

      if (batch.skipProtocol(section['FSProtocol'], const {
        '',
        '0',
        '5',
        '6',
      })) {
        continue;
      }

      String decoded(String key) => safeUrlDecode(section[key] ?? '');
      final tunnel = decoded('TunnelHostName');
      batch.add(
        batch.target(
          decoded('HostName'),
          name: sessionName,
          username: decoded('UserName'),
          port: importPort(section['PortNumber']),
          identityFiles: importKeyFiles(decoded('PublicKeyFile')),
        ),
        folderPath: segments.length > 1
            ? segments.sublist(0, segments.length - 1)
            : const [],
        note: decoded('Note'),
        encrypted:
            (section['Password'] ?? '').isNotEmpty ||
            (section['TunnelPassword'] ?? '').isNotEmpty,
        jumps: section['Tunnel'] == '1' && tunnel.isNotEmpty
            ? () {
                final hop = batch
                    .target(
                      tunnel,
                      username: decoded('TunnelUserName'),
                      port: importPort(section['TunnelPortNumber']),
                      identityFiles: importKeyFiles(
                        decoded('TunnelPublicKeyFile'),
                      ),
                    )
                    .endpoint;
                return hop == null ? null : [hop];
              }
            : null,
      );
    }
  }
  return batch.preview();
}
