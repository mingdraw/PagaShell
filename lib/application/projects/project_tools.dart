import '../../domain/ai/ai_catalog.dart';
import '../../domain/mcp/mcp_server_transport.dart';
import '../../domain/projects/code_project.dart';

export '../../domain/ai/ai_catalog.dart' show ProjectTool;

typedef ProjectJson = Map<String, dynamic>;

extension ProjectToolContract on ProjectTool {
  String get toolName => id;
  String get op => id.substring('project_'.length);
  bool get review => writes;

  // Narrow the immutable template for this connection only.
  Map<String, Object> schema(ProjectCapabilities grant) {
    final base = spec.parameters;
    final fields = base['properties']! as Map<String, Object>;
    final String name;
    final List<String> values;
    if (this == ProjectTool.search && !grant.code) {
      name = 'kind';
      final kind = fields[name]! as Map<String, Object>;
      values = (kind['enum']! as List<String>)
          .where((v) => v != 'text')
          .toList();
    } else if (this == ProjectTool.taskStart && !grant.pending) {
      name = 'name';
      values = grant.tasks;
    } else {
      return base;
    }
    return {
      ...base,
      'properties': <String, Object>{
        ...fields,
        name: {...fields[name]! as Map<String, Object>, 'enum': values},
      },
    };
  }

  McpToolDefinition definition(ProjectCapabilities grant) =>
      spec.definition(inputSchema: schema(grant));
}

class ProjectCapabilities {
  // MCP discovery must remain local. Only the saved ceiling is known until
  // the first call. The hello reply always narrows it before any operation.
  ProjectCapabilities.pending(CodeProject target)
    : pending = true,
      code = target.access == ProjectAccess.code,
      view = target.access != ProjectAccess.status,
      writable = target.writable,
      git = target.access != ProjectAccess.status,
      graph = target.access != ProjectAccess.status,
      run = target.run,
      os = '',
      arch = '',
      version = '',
      remoteId = '',
      index = '',
      tasks = const [],
      languages = const [];

  ProjectCapabilities(CodeProject target, ProjectJson response)
    : pending = false,
      code = target.access == ProjectAccess.code,
      run = target.run,
      graph = response['graph'] == true,
      view = target.access != ProjectAccess.status,
      writable = target.writable,
      git = response['git'] == true,
      os = response['os'] as String,
      arch = response['arch'] as String,
      version = response['version'] as String,
      remoteId = response['project'] as String,
      index = response['index'] as String,
      tasks = _names(response['tasks']),
      languages = _names(response['languages']) {
    if (response['protocol'] != 1 ||
        response['access'] != target.access.name ||
        response['writable'] != target.writable ||
        !_id.hasMatch(remoteId) ||
        (_id.hasMatch(target.selector) && target.selector != remoteId) ||
        !_id.hasMatch(os) ||
        !RegExp(r'^[0-9A-Za-z._+-]{1,48}$').hasMatch(version) ||
        !const ['memory', 'sqlite', 'fts'].contains(index) ||
        (!target.run && (tasks.isNotEmpty || languages.isNotEmpty))) {
      throw const ProjectException('protocol_mismatch');
    }
  }
  ProjectCapabilities._({
    required this.os,
    required this.arch,
    required this.version,
    required this.index,
    required this.remoteId,
    required this.tasks,
    required this.languages,
    required this.code,
    required this.view,
    required this.writable,
    required this.git,
    required this.run,
    required this.graph,
    required this.pending,
  });

  factory ProjectCapabilities.fromDaemonJson(
    CodeProject target,
    Map<String, dynamic> data,
  ) {
    if (data['pending'] == true) {
      return ProjectCapabilities.pending(target);
    }
    return ProjectCapabilities._(
      pending: false,
      os: data['os'] as String? ?? '',
      arch: data['arch'] as String? ?? '',
      version: data['version'] as String? ?? '',
      remoteId: data['remoteId'] as String? ?? '',
      index: data['index'] as String? ?? '',
      tasks: List.unmodifiable(
        (data['tasks'] as List<dynamic>? ?? const []).whereType<String>(),
      ),
      languages: List.unmodifiable(
        (data['languages'] as List<dynamic>? ?? const []).whereType<String>(),
      ),
      code: data['code'] == true && target.access == ProjectAccess.code,
      view: data['view'] == true && target.access != ProjectAccess.status,
      writable: data['writable'] == true && target.writable,
      git: data['git'] == true && target.access != ProjectAccess.status,
      run: data['run'] == true && target.run,
      graph: data['graph'] == true && target.access != ProjectAccess.status,
    );
  }

  static final _id = RegExp(r'^[a-zA-Z0-9_-]{1,64}$');
  static List<String> _names(Object? value) {
    final names = List<String>.from(value as List<dynamic>);
    if (names.length > 32 || names.any((n) => !_id.hasMatch(n))) {
      throw const ProjectException('protocol_mismatch');
    }
    return List.unmodifiable(names);
  }

  final String os;
  final String arch;
  final String version;
  final String index;
  final String remoteId;
  final List<String> tasks;
  final List<String> languages;
  final bool code;
  final bool view;
  final bool writable;
  final bool git;
  final bool run;
  final bool graph;
  final bool pending;

  bool _granted(ProjectRequirement requirement) => switch (requirement) {
    ProjectRequirement.view => view,
    ProjectRequirement.code => code,
    ProjectRequirement.writable => writable,
    ProjectRequirement.git => git,
    ProjectRequirement.graph => graph,
    ProjectRequirement.languages => languages.isNotEmpty || (pending && run),
    ProjectRequirement.tasks => tasks.isNotEmpty || (pending && run),
  };

  late final List<ProjectTool> tools = List.unmodifiable(
    ProjectTool.ordered.where((tool) => tool.spec.requires.every(_granted)),
  );
  late final List<McpToolDefinition> definitions = List.unmodifiable(
    tools.map((t) => t.definition(this)),
  );
}
