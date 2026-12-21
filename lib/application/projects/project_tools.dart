import '../../domain/mcp/mcp_server_transport.dart';
import '../../domain/projects/code_project.dart';

typedef ProjectJson = Map<String, dynamic>;

enum ProjectTool {
  status(
    'status',
    'Read project capabilities, named tasks, languages and index status.',
  ),
  graph(
    'graph',
    'Find related declarations using a symbol or file path. Edges reference zero-based nodes. Use direction in for callers and out for dependencies. Syntax matches can be ambiguous. Prefer depth 1 and small limits. Reuse result_sha256 as if_result_sha256.',
  ),
  search(
    'search',
    'Use narrow globs and few hits. For the next page pass next_offset as offset and keep revision. If next_path is present, also set start_path to it. Reuse result_sha256 as if_result_sha256 for unchanged queries. Set refresh once after external edits.',
  ),
  read(
    'read',
    'Read 1–12 small file ranges or named symbols. Lines and UTF-16 columns are 1-based. Use next_start_line and next_column for long results. Send if_sha256 for unchanged files.',
  ),
  preview(
    'preview',
    'Preview a patch without writing. Each file takes exact edits (default one match), or content with expected_sha256, or create=true with content. Paths use / relative to the project. Returns diff and change_id.',
  ),
  apply(
    'apply',
    'Request local approval and apply an exact preview, rechecking hashes. Check partial failures. Never retry blindly.',
    review: true,
  ),
  rollback(
    'rollback',
    'Request approval to undo a previously applied change in this live connection, only if files are unchanged.',
    review: true,
  ),
  refresh(
    'refresh',
    'Re-scan the project and rebuild the remote index. Prefer search for incremental updates.',
  ),
  gitStatus(
    'git_status',
    'Show a bounded Git working tree summary with porcelain XY status.',
  ),
  gitDiff(
    'git_diff',
    'Show a single UTF-8 file diff. Default compares the worktree to the index. staged compares the index to HEAD.',
  ),
  lsp(
    'lsp',
    'Ask an approved language server for definition, references, hover or pull diagnostics. Positions are 1-based UTF-16. Requires local approval.',
    review: true,
  ),
  taskStart(
    'task_start',
    'Request local approval for a named remote build/test preset. Returns a task_id that can be polled after reconnect. No shell arguments.',
    review: true,
  ),
  taskList(
    'task_list',
    'List recent remote tasks, including tasks started before reconnect.',
  ),
  taskStatus(
    'task_status',
    'Poll task state, exit code, compiler diagnostics and test totals.',
  ),
  taskCancel(
    'task_cancel',
    'Request local approval to stop a running task.',
    review: true,
  );

  const ProjectTool(this.op, this.description, {this.review = false});
  final String op;
  final String description;
  final bool review;
  String get toolName => 'project_$op';

  static const _text = {'type': 'string'};
  static const _flag = {'type': 'boolean'};
  static const _positive = {'type': 'integer', 'minimum': 1};
  static const _encoding = {
    'type': 'string',
    'enum': ['utf-8', 'gb18030', 'big5', 'windows-1252'],
  };

  static Map<String, Object> _object(
    Map<String, Object> properties, [
    List<String> required = const [],
  ]) => {
    'type': 'object',
    'properties': properties,
    'additionalProperties': false,
    if (required.isNotEmpty) 'required': required,
  };

  static Map<String, Object> _files(Map<String, Object> item) => _object(
    {
      'files': {'type': 'array', 'minItems': 1, 'maxItems': 12, 'items': item},
    },
    ['files'],
  );

  Map<String, Object> schema(ProjectCapabilities grant) => switch (this) {
    status || refresh || gitStatus || taskList => _object({}),
    graph => _object({
      'symbol': _text,
      'path': _text,
      'line': _positive,
      'direction': {
        'type': 'string',
        'enum': ['in', 'out', 'both'],
      },
      'relation': {
        'type': 'string',
        'enum': ['all', 'calls', 'imports', 'inherits', 'contains', 'uses'],
      },
      'depth': {..._positive, 'maximum': 3},
      'limit': {..._positive, 'maximum': 80},
      'if_result_sha256': _text,
    }),
    search => _object(
      {
        'kind': {
          'type': 'string',
          'enum': ['file', 'symbol', if (grant.code) 'text'],
        },
        'query': _text,
        'glob': _text,
        'regex': _flag,
        'ignore_case': _flag,
        'offset': {'type': 'integer', 'minimum': 0},
        'limit': {..._positive, 'maximum': 150},
        'revision': _text,
        'start_path': _text,
        'if_result_sha256': _text,
        'refresh': _flag,
        'encoding': _encoding,
      },
      ['kind'],
    ),
    read => _files(
      _object(
        {
          'path': _text,
          'start_line': _positive,
          'start_column': _positive,
          'max_lines': {..._positive, 'maximum': 500},
          'symbol': _text,
          'if_sha256': _text,
          'encoding': _encoding,
        },
        ['path'],
      ),
    ),
    preview => _files(
      _object(
        {
          'path': _text,
          'encoding': _encoding,
          'expected_sha256': _text,
          'create': _flag,
          'content': _text,
          'edits': {
            'type': 'array',
            'minItems': 1,
            'maxItems': 32,
            'items': _object(
              {
                'old_text': _text,
                'new_text': _text,
                'expected_count': _positive,
              },
              ['old_text', 'new_text'],
            ),
          },
        },
        ['path'],
      ),
    ),
    apply || rollback => _object({'change_id': _text}, ['change_id']),
    gitDiff => _object({'path': _text, 'staged': _flag}, ['path']),
    lsp => _object(
      {
        'path': _text,
        'method': {
          'type': 'string',
          'enum': ['definition', 'references', 'hover', 'diagnostic'],
        },
        'line': _positive,
        'column': _positive,
      },
      ['path', 'method'],
    ),
    taskStart => _object(
      {
        'name': {'type': 'string', if (!grant.pending) 'enum': grant.tasks},
      },
      ['name'],
    ),
    taskStatus || taskCancel => _object({'task_id': _text}, ['task_id']),
  };

  McpToolDefinition definition(ProjectCapabilities grant) => McpToolDefinition(
    name: toolName,
    description: description,
    inputSchema: schema(grant),
    annotations: McpToolAnnotations(
      readOnlyHint: !review && this != preview && this != refresh,
      destructiveHint: review,
      idempotentHint: !review && this != preview,
      openWorldHint: review,
    ),
  );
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

  late final List<ProjectTool> tools = List.unmodifiable([
    ProjectTool.status,
    if (view) ...[ProjectTool.search, ProjectTool.refresh],
    if (view && graph) ProjectTool.graph,
    if (code) ProjectTool.read,
    if (writable) ...[
      ProjectTool.preview,
      ProjectTool.apply,
      ProjectTool.rollback,
    ],
    if (git && view) ProjectTool.gitStatus,
    if (git && code) ProjectTool.gitDiff,
    if (code && (languages.isNotEmpty || (pending && run))) ProjectTool.lsp,
    if (tasks.isNotEmpty || (pending && run)) ...[
      ProjectTool.taskStart,
      ProjectTool.taskList,
      ProjectTool.taskStatus,
      ProjectTool.taskCancel,
    ],
  ]);
  late final List<McpToolDefinition> definitions = List.unmodifiable(
    tools.map((t) => t.definition(this)),
  );
}
