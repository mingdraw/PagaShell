import '../../gateways/gateway_chain.dart';
import '../config_text_decoder.dart';
import '../ssh_tool_import.dart';
import 'parser_helpers.dart';

SshToolImportPreview parseMobaxtermImport(
  List<ImportedConfigFile> files, {
  required String localUsername,
}) {
  final bookmarkSection = RegExp(r'^Bookmarks(?:_\d+)?$', caseSensitive: false);
  final entries = <ImportedServiceEntry>[];
  var skippedNonSsh = 0;

  for (final file in files) {
    final sections = parseIniSections(decodeConfigText(file.bytes));
    for (final section in sections) {
      if (!bookmarkSection.hasMatch(section.name)) continue;

      final subRep = section.valueOf('SubRep') ?? '';
      final folderPath = normalizeFolderSegments([subRep]);

      for (final (key, value) in section.entries) {
        final lowerKey = key.toLowerCase();
        if (lowerKey == 'subrep' || lowerKey == 'imgnum') continue;
        if (!value.startsWith('#')) continue;

        final parts = value.split('#');
        if (parts.length < 3) continue;
        final connSpec = parts[2];
        final fields = connSpec.split('%');
        if (fields.isEmpty) continue;

        final sessionType = fields[0].trim();
        if (sessionType != '0' && sessionType != '7') {
          skippedNonSsh++;
          continue;
        }

        enforceEntryCap(entries.length);
        final isSshSession = sessionType == '0';
        final name = sanitizeDisplayName(key, 'MobaXterm');
        final rawHost = fields.length > 1 ? fields[1].trim() : '';
        final spec = parseHostSpec(rawHost);
        final host = spec?.host ?? rawHost;
        final portText = fields.length > 2 ? fields[2].trim() : '';
        final port = portText.isNotEmpty
            ? (int.tryParse(portText) ?? -1)
            : (spec?.port ?? 22);
        final rawUser = fields.length > 3 ? fields[3].trim() : '';
        final username = rawUser.isEmpty || rawUser == '<default>'
            ? (spec?.user ?? localUsername)
            : rawUser;
        // Fields 8..15 belong to SSH sessions (#109#0%); SFTP (#130#7% / #109#7%)
        // uses a different positional layout after username.
        final keyPath = isSshSession && fields.length > 14
            ? fields[14].trim()
            : '';

        final endpoint = ImportedEndpoint.tryCreate(
          alias: name,
          hostname: host,
          username: username,
          port: port,
          identityFiles: keyPath.isNotEmpty && looksLikeFilePath(keyPath)
              ? [normalizeKeyFilePath(keyPath)]
              : const [],
        );

        var jumps = const <ImportedEndpoint>[];
        ImportedServiceIssue? issue = endpoint == null
            ? ImportedServiceIssue.invalidEndpoint
            : null;

        final rawGwHost = isSshSession && fields.length > 8
            ? fields[8].trim()
            : '';
        if (issue == null && rawGwHost.isNotEmpty) {
          final gwHosts = rawGwHost.split('__PIPE__');
          if (gwHosts.length > maxGatewayChainLength) {
            issue = ImportedServiceIssue.unsupportedProxy;
          } else {
            final rawGwPort = fields.length > 9 ? fields[9].trim() : '';
            final gwPorts = rawGwPort.isEmpty
                ? const <String>[]
                : rawGwPort.split('__PIPE__');
            final rawGwUser = fields.length > 10 ? fields[10].trim() : '';
            final gwUsers = rawGwUser.isEmpty
                ? const <String>[]
                : rawGwUser.split('__PIPE__');
            final rawGwKey = fields.length > 15 ? fields[15].trim() : '';
            final gwKeys = rawGwKey.isEmpty
                ? const <String>[]
                : rawGwKey.split('__PIPE__');
            final parsedJumps = <ImportedEndpoint>[];
            for (var i = 0; i < gwHosts.length; i++) {
              final hostItem = gwHosts[i].trim();
              if (hostItem.isEmpty) {
                issue = ImportedServiceIssue.unsupportedProxy;
                break;
              }
              final gwSpec = parseHostSpec(hostItem);
              final gwHost = gwSpec?.host ?? hostItem;
              final portItem = i < gwPorts.length ? gwPorts[i].trim() : '';
              final gwPort = portItem.isNotEmpty
                  ? (int.tryParse(portItem) ?? -1)
                  : (gwSpec?.port ?? 22);
              final userItem = i < gwUsers.length ? gwUsers[i].trim() : '';
              final gwUser = userItem.isEmpty || userItem == '<default>'
                  ? (gwSpec?.user ?? localUsername)
                  : userItem;
              final keyItem = i < gwKeys.length ? gwKeys[i].trim() : '';
              final hop = ImportedEndpoint.tryCreate(
                alias: gwHost,
                hostname: gwHost,
                username: gwUser,
                port: gwPort,
                identityFiles: keyItem.isNotEmpty && looksLikeFilePath(keyItem)
                    ? [normalizeKeyFilePath(keyItem)]
                    : const [],
              );
              if (hop == null) {
                issue = ImportedServiceIssue.unsupportedProxy;
                break;
              }
              parsedJumps.add(hop);
            }
            if (issue == null) {
              jumps = parsedJumps;
            }
          }
        }

        entries.add(
          ImportedServiceEntry(
            name: name,
            source: SshImportSource.mobaxterm,
            endpoint: endpoint,
            jumps: jumps,
            folderPath: folderPath,
            issue: issue,
          ),
        );
      }
    }
  }

  return SshToolImportPreview(
    detectedSource: SshImportSource.mobaxterm,
    entries: List.unmodifiable(entries),
    skippedNonSshCount: skippedNonSsh,
  );
}
