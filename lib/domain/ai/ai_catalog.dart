import '../mcp/mcp_server_transport.dart';

part 'generated/ai_catalog.g.dart';

enum ProjectRequirement { view, code, writable, git, graph, languages, tasks }

const desktopInstructions = _desktopInstructions;

/// Immutable wire contract. Connection ownership, approval, cancellation and
/// live permission checks belong to the caller's execution context.
class const ToolSpec({
  required final String id,
  required final String description,
  required final McpToolAnnotations annotations,
  required final bool writes,
  final bool image = false,
  required final Map<String, Object> parameters,
  final String? label,
  final String? agentDescription,
  final String? readOnlyDescription,
  final Map<String, Object>? mcpParameters,
  final List<ProjectRequirement> requires = const [],
}) {
  Map<String, Object> schema({required bool mcp}) =>
      mcp ? mcpParameters ?? parameters : parameters;

  bool acceptsField(String key, Object? value, {bool mcp = false}) {
    final fields = schema(mcp: mcp)['properties']! as Map<String, Object>;
    final field = fields[key];
    return field is Map<String, Object> && _accepts(value, field);
  }

  bool acceptsFields(Map<String, dynamic> arguments, {required bool mcp}) =>
      _accepts(arguments, schema(mcp: mcp));

  // Some providers do not accept oneOf in declarations. Use the full
  // contract at execution time for both Agent and MCP.
  bool acceptsCombination(Map<String, dynamic> arguments) {
    final branches = schema(mcp: true)['oneOf'] as List<Map<String, Object>>?;
    if (branches == null) return true;
    bool present(Map<String, Object> branch) =>
        (branch['required']! as List<String>).every(arguments.containsKey);
    return branches.where((branch) {
          final not = branch['not'] as Map<String, Object>?;
          final excluded = not?['anyOf'] as List<Map<String, Object>>?;
          return present(branch) && !(excluded?.any(present) ?? false);
        }).length ==
        1;
  }

  static bool _accepts(Object? value, Map<String, Object> spec) {
    bool within(int n, String min, String max) =>
        n >= (spec[min] as int? ?? 0) && n <= (spec[max] as int? ?? 0x7fffffff);
    switch (spec['type']) {
      case 'object':
        if (value is! Map<String, dynamic>) return false;
        final fields = spec['properties']! as Map<String, Object>;
        final required = spec['required'] as List<String>? ?? const [];
        return required.every(value.containsKey) &&
            value.entries.every((entry) {
              final field = fields[entry.key];
              return field is Map<String, Object> &&
                  _accepts(entry.value, field);
            });
      case 'array':
        return value is List &&
            within(value.length, 'minItems', 'maxItems') &&
            value.every(
              (Object? item) =>
                  _accepts(item, spec['items']! as Map<String, Object>),
            );
      case 'integer':
        return value is int && within(value, 'minimum', 'maximum');
      case 'boolean':
        return value is bool;
      case 'string':
        return value is String &&
            within(value.length, 'minLength', 'maxLength') &&
            ((spec['enum'] as List<String>?)?.contains(value) ?? true);
      default:
        return false;
    }
  }

  McpToolDefinition definition({
    bool readOnly = false,
    Map<String, Object>? inputSchema,
  }) {
    // exec_ssh_command is still available in read-only mode. Its actual
    // command must pass the local classifier on every invocation.
    final restricted = readOnly && readOnlyDescription != null;
    return McpToolDefinition(
      name: id,
      description: restricted ? readOnlyDescription! : description,
      inputSchema: inputSchema ?? schema(mcp: true),
      annotations: restricted ? _remoteReadHints : annotations,
    );
  }
}

mixin CatalogTool {
  ToolSpec get spec;
  String get id => spec.id;
  String get label => spec.label ?? id;
  String get description => spec.description;
  bool get writes => spec.writes;
  bool allowedInMcp({required bool readOnly}) => !readOnly || !writes;

  Map<String, Object> get declaration => {
    'name': id,
    'description': spec.agentDescription ?? description,
    'parameters': spec.parameters,
  };
}

String mcpInstructions({required bool remoteCode, required bool desktop}) => [
  _mcpInstructions,
  if (remoteCode) _remoteCodeInstructions,
  if (desktop) _desktopInstructions,
].join(' ');

/// Projects have their own isolated route and a per-connection grant.
List<McpToolDefinition> operationDefinitions({
  required bool readOnly,
  required bool remoteCode,
  required bool desktop,
}) => List.unmodifiable([
  for (final tool in <CatalogTool>[
    ...OpsTool.forMcp,
    if (desktop) ...DesktopTool.values,
    if (remoteCode) ...RemoteCodeTool.values,
  ])
    if (tool.allowedInMcp(readOnly: readOnly))
      tool.spec.definition(readOnly: readOnly),
]);
