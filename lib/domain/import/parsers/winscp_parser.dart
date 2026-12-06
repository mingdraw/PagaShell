import '../config_text_decoder.dart';
import '../ssh_tool_import.dart';
import 'parser_helpers.dart';

SshToolImportPreview parseWinScpImport(
  List<ImportedConfigFile> files, {
  required String localUsername,
}) {
  final entries = <ImportedServiceEntry>[];
  var skippedNonSsh = 0;
  var hasEncryptedCreds = false;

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

      final fsProtocol = (section.valueOf('FSProtocol') ?? '').trim();
      if (fsProtocol.isNotEmpty &&
          !const {'0', '5', '6'}.contains(fsProtocol)) {
        skippedNonSsh++;
        continue;
      }

      enforceEntryCap(entries.length);
      final folderPath = segments.length > 1
          ? segments.sublist(0, segments.length - 1)
          : const <String>[];
      final rawHost = safeUrlDecode((section.valueOf('HostName') ?? '').trim());
      final spec = parseHostSpec(rawHost);
      final host = spec?.host ?? rawHost;
      final portText = (section.valueOf('PortNumber') ?? '').trim();
      final port = portText.isNotEmpty
          ? (int.tryParse(portText) ?? -1)
          : (spec?.port ?? 22);
      final user = safeUrlDecode((section.valueOf('UserName') ?? '').trim());
      final resolvedUser = user.isNotEmpty
          ? user
          : (spec?.user ?? localUsername);
      final keyFile = safeUrlDecode(
        (section.valueOf('PublicKeyFile') ?? '').trim(),
      );
      final note = safeUrlDecode((section.valueOf('Note') ?? '').trim());
      final password = (section.valueOf('Password') ?? '').trim();
      final tunnelPassword = (section.valueOf('TunnelPassword') ?? '').trim();
      if (password.isNotEmpty || tunnelPassword.isNotEmpty) {
        hasEncryptedCreds = true;
      }

      final name = sanitizeDisplayName(
        sessionName,
        host.isEmpty ? 'WinSCP' : host,
      );
      final endpoint = ImportedEndpoint.tryCreate(
        alias: name,
        hostname: host,
        username: resolvedUser,
        port: port,
        identityFiles: keyFile.isNotEmpty && looksLikeFilePath(keyFile)
            ? [normalizeKeyFilePath(keyFile)]
            : const [],
      );

      ImportedEndpoint? jump;
      ImportedServiceIssue? issue = endpoint == null
          ? ImportedServiceIssue.invalidEndpoint
          : null;

      final tunnelEnabled = (section.valueOf('Tunnel') ?? '').trim() == '1';
      final rawTunnelHost = safeUrlDecode(
        (section.valueOf('TunnelHostName') ?? '').trim(),
      );
      if (issue == null && tunnelEnabled && rawTunnelHost.isNotEmpty) {
        final gwSpec = parseHostSpec(rawTunnelHost);
        final gwHost = gwSpec?.host ?? rawTunnelHost;
        final gwPortText = (section.valueOf('TunnelPortNumber') ?? '').trim();
        final gwPort = gwPortText.isNotEmpty
            ? (int.tryParse(gwPortText) ?? -1)
            : (gwSpec?.port ?? 22);
        final gwUser = safeUrlDecode(
          (section.valueOf('TunnelUserName') ?? '').trim(),
        );
        final gwKey = safeUrlDecode(
          (section.valueOf('TunnelPublicKeyFile') ?? '').trim(),
        );
        jump = ImportedEndpoint.tryCreate(
          alias: gwHost,
          hostname: gwHost,
          username: gwUser.isNotEmpty
              ? gwUser
              : (gwSpec?.user ?? localUsername),
          port: gwPort,
          identityFiles: gwKey.isNotEmpty && looksLikeFilePath(gwKey)
              ? [normalizeKeyFilePath(gwKey)]
              : const [],
        );
        if (jump == null) {
          issue = ImportedServiceIssue.unsupportedProxy;
        }
      }

      entries.add(
        ImportedServiceEntry(
          name: name,
          source: SshImportSource.winScp,
          endpoint: endpoint,
          jump: jump,
          folderPath: folderPath,
          note: note,
          hasEncryptedCredential:
              password.isNotEmpty || tunnelPassword.isNotEmpty,
          issue: issue,
        ),
      );
    }
  }

  return SshToolImportPreview(
    detectedSource: SshImportSource.winScp,
    entries: List.unmodifiable(entries),
    skippedNonSshCount: skippedNonSsh,
    hasEncryptedCredentials: hasEncryptedCreds,
  );
}
