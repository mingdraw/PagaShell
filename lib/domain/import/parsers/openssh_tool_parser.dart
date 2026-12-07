import '../config_text_decoder.dart';
import '../ssh_config_parser.dart';
import '../ssh_tool_import.dart';

SshToolImportPreview parseOpenSshToolImport(
  List<ImportedConfigFile> files, {
  required String localUsername,
}) {
  final parser = SshConfigParser(localUsername: localUsername);
  final entries = <ImportedServiceEntry>[];
  var hasUnsupportedSections = false;

  for (final file in files) {
    final preview = parser.parse(decodeConfigText(file.bytes));
    if (preview.hasUnsupportedSections) {
      hasUnsupportedSections = true;
    }
    for (final entry in preview.entries) {
      entries.add(
        ImportedServiceEntry(
          name: entry.alias,
          source: SshImportSource.openSsh,
          endpoint: _mapEndpoint(entry.endpoint),
          jumps: [for (final hop in entry.jumps) _mapEndpoint(hop)!],
          issue: switch (entry.issue) {
            SshConfigIssue.invalidEndpoint =>
              ImportedServiceIssue.invalidEndpoint,
            SshConfigIssue.unsupportedProxy =>
              ImportedServiceIssue.unsupportedProxy,
            null => null,
          },
        ),
      );
    }
  }

  return SshToolImportPreview(
    detectedSource: SshImportSource.openSsh,
    entries: List.unmodifiable(entries),
    hasIgnoredOpenSshSections: hasUnsupportedSections,
  );
}

ImportedEndpoint? _mapEndpoint(SshConfigEndpoint? endpoint) {
  if (endpoint == null) return null;
  return ImportedEndpoint(
    alias: endpoint.alias,
    hostname: endpoint.hostname,
    username: endpoint.username,
    port: endpoint.port,
    identityFiles: endpoint.identityFiles,
  );
}
