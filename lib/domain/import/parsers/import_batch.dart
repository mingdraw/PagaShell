import '../../gateways/gateway_chain.dart';
import '../config_text_decoder.dart';
import '../ssh_tool_import.dart';
import 'parser_helpers.dart';

Iterable<Map<String, Object?>> jsonObjects(Object? value) =>
    (asJsonList(value) ?? const <Object?>[]).map(asJsonMap).nonNulls;

/// 支持顶层数组、容器中的数组和单条连接对象。按来源规定的字段优先级取值。
Iterable<Map<String, Object?>> jsonConnections(
  Object? raw,
  List<String> keys, {
  List<String>? singleHostFields,
}) {
  final root = asJsonMap(raw);
  if (root == null) return jsonObjects(raw);
  final items = asJsonList(keys.map((key) => root[key]).nonNulls.firstOrNull);
  if (items != null) return jsonObjects(items);
  if (singleHostFields != null &&
      readJsonString(root, singleHostFields) == null) {
    return const [];
  }
  return [root];
}

/// 保留可解析的路径，遇到未知父级或环时停止。根标记由各来源自行处理。
List<String> importGroupPath(
  String? id,
  ({String name, String? parentId})? Function(String id) lookup,
) {
  final path = <String>[];
  final visited = <String>{};
  while (id != null && visited.add(id)) {
    final group = lookup(id);
    if (group == null) break;
    path.add(group.name);
    id = group.parentId;
  }
  return List.unmodifiable(path.reversed);
}

/// 显式填错的端口必须判为无效，只有缺省端口才从地址或默认值补齐。
int? importPort(String? raw) {
  final text = raw?.trim() ?? '';
  return text.isEmpty ? null : int.tryParse(text) ?? -1;
}

List<String> importKeyFiles(String? path, {bool normalize = true}) =>
    path != null && looksLikeFilePath(path)
    ? [normalize ? normalizeKeyFilePath(path) : path]
    : const [];

/// 解析跳板列表时任一项失败都拒绝整条链，避免降级为直连或只使用部分跳板。
List<ImportedEndpoint>? importJumpHosts(
  String raw,
  String localUsername, {
  int used = 0,
}) {
  final parts = raw.split(',');
  if (parts.length + used > maxGatewayChainLength) return null;
  final hops = <ImportedEndpoint>[];
  for (final part in parts) {
    final spec = parseHostSpec(part);
    if (spec == null) return null;
    final hop = ImportedEndpoint.tryCreate(
      alias: spec.host,
      hostname: spec.host,
      username: spec.user ?? localUsername,
      port: spec.port ?? 22,
    );
    if (hop == null) return null;
    hops.add(hop);
  }
  return hops;
}

typedef ImportTarget = ({String name, ImportedEndpoint? endpoint});

/// 各来源自行处理格式、协议筛选和凭据解码。一个批次共用地址优先级和预览统计。
class ImportBatch(final SshImportSource source, final String localUsername) {
  final _entries = <ImportedServiceEntry>[];
  int skippedNonSsh = 0;
  bool _encrypted = false;

  void checkCapacity() => enforceEntryCap(_entries.length);

  /// 空串表示允许缺省协议。各来源仍按自身规则读取字段和处理空白。
  bool skipProtocol(
    String? raw, [
    Set<String> allowed = const {'', 'ssh', 'sftp'},
  ]) {
    if (allowed.contains(raw?.toLowerCase() ?? '')) return false;
    skippedNonSsh++;
    return true;
  }

  ImportTarget target(
    String address, {
    String? name,
    String? username,
    int? port,
    List<String> identityFiles = const [],
    String? privateKey,
    String? passphrase,
    String? fallback,
  }) {
    final spec = parseHostSpec(address);
    final host = spec?.host ?? address;
    final label = sanitizeDisplayName(
      name ?? host,
      host.isEmpty ? fallback ?? source.label : host,
    );
    final inline = privateKey != null && looksLikeInlinePrivateKey(privateKey);
    return (
      name: label,
      endpoint: ImportedEndpoint.tryCreate(
        alias: label,
        hostname: host,
        username: username == null || username.isEmpty
            ? spec?.user ?? localUsername
            : username,
        port: port ?? spec?.port ?? 22,
        identityFiles: privateKey == null || inline
            ? identityFiles
            : [...identityFiles, ...importKeyFiles(privateKey)],
        inlinePrivateKey: inline ? privateKey : null,
        inlinePassphrase: passphrase,
      ),
    );
  }

  void add(
    ImportTarget target, {
    List<String> folderPath = const [],
    String note = '',
    List<String> tags = const [],
    String? plaintextPassword,
    bool encrypted = false,
    List<ImportedEndpoint>? Function()? jumps,
  }) {
    checkCapacity();
    final endpoint = target.endpoint;
    final hops = endpoint == null ? null : jumps?.call();
    _encrypted |= encrypted;
    _entries.add(
      ImportedServiceEntry(
        name: target.name,
        source: source,
        endpoint: endpoint,
        jumps: hops,
        folderPath: folderPath,
        note: note,
        tags: tags,
        plaintextPassword: plaintextPassword,
        hasEncryptedCredential: encrypted,
        issue: endpoint == null
            ? ImportedServiceIssue.invalidEndpoint
            : jumps != null && hops == null
            ? ImportedServiceIssue.unsupportedProxy
            : null,
      ),
    );
  }

  SshToolImportPreview preview({bool encryptedFiles = false}) =>
      SshToolImportPreview(
        detectedSource: source,
        entries: List.unmodifiable(_entries),
        skippedNonSshCount: skippedNonSsh,
        hasEncryptedCredentials: _encrypted,
        hasEncryptedFiles: encryptedFiles && _entries.isEmpty,
      );
}
