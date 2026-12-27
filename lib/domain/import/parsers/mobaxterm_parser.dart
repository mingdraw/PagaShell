import '../../gateways/gateway_chain.dart';
import '../config_text_decoder.dart';
import '../ssh_tool_import.dart';
import 'import_batch.dart';

SshToolImportPreview parseMobaxtermImport(
  List<ImportedConfigFile> files, {
  required String localUsername,
}) {
  final bookmarkSection = RegExp(r'^Bookmarks(?:_\d+)?$', caseSensitive: false);
  final batch = ImportBatch(SshImportSource.mobaxterm, localUsername);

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
        final fields = parts[2].split('%');
        final type = fields.first.trim();
        if (batch.skipProtocol(type, const {'0', '7'})) continue;

        // 8..15 是 SSH 会话的位置字段。SFTP 在用户名后的布局不同。
        final ssh = type == '0';
        batch.add(
          batch.target(
            _field(fields, 1),
            name: sanitizeDisplayName(key, 'MobaXterm'),
            port: importPort(_field(fields, 2)),
            username: _user(_field(fields, 3)),
            identityFiles: ssh ? importKeyFiles(_field(fields, 14)) : const [],
          ),
          folderPath: folderPath,
          jumps: ssh ? () => _jumps(batch, fields) : null,
        );
      }
    }
  }
  return batch.preview();
}

String _field(List<String> values, int index) =>
    index < values.length ? values[index].trim() : '';

String? _user(String value) => value == '<default>' ? null : value;

List<ImportedEndpoint>? _jumps(ImportBatch batch, List<String> fields) {
  final raw = _field(fields, 8);
  if (raw.isEmpty) return const [];
  final hosts = raw.split('__PIPE__');
  if (hosts.length > maxGatewayChainLength) return null;
  final ports = _field(fields, 9).split('__PIPE__');
  final users = _field(fields, 10).split('__PIPE__');
  final keys = _field(fields, 15).split('__PIPE__');
  final hops = <ImportedEndpoint>[];
  for (final (i, host) in hosts.indexed) {
    final hop = batch
        .target(
          host.trim(),
          port: importPort(_field(ports, i)),
          username: _user(_field(users, i)),
          identityFiles: importKeyFiles(_field(keys, i)),
        )
        .endpoint;
    if (hop == null) return null;
    hops.add(hop);
  }
  return hops;
}
