import '../../domain/projects/code_project.dart';
import 'project_tools.dart';

/// Validate the v1 reply before handing it to a widget, model or MCP caller.
/// In particular, a metadata-only grant must never forward extra source fields.
abstract final class ProjectResponse {
  static final _hex = RegExp(r'^[a-f0-9]{64}$');
  static final _id = RegExp(r'^[a-f0-9]{32}$');
  static final _name = RegExp(r'^[A-Za-z0-9_-]{1,64}$');
  static const _states = {
    'queued',
    'running',
    'succeeded',
    'failed',
    'cancelled',
    'timed_out',
    'interrupted',
    'policy_changed',
  };

  static void _require(bool ok) {
    if (!ok) throw const FormatException('Invalid PagaCode response');
  }

  static void _only(ProjectJson map, String keys) {
    final allowed = keys.split(' ').toSet();
    _require(map.keys.every(allowed.contains));
  }

  static List<dynamic> _list(Object? value, int max) {
    _require(value is List<dynamic> && value.length <= max);
    return value as List<dynamic>;
  }

  static bool _number(Object? value, [int min = 0]) =>
      value is int && value >= min;
  static bool _matches(Object? value, RegExp pattern) =>
      value is String && pattern.hasMatch(value);
  static bool _path(Object? value) =>
      value is String &&
      CodeProject.validText(value, 2048) &&
      !value.contains(RegExp(r'[\\:]')) &&
      !value.split('/').any(const {'', '.', '..'}.contains);

  static void _cache(ProjectJson data) {
    _only(
      data,
      'index watching files indexed dirty skipped incomplete revision graph',
    );
    if (data['graph'] != null) {
      final graph = data['graph'] as ProjectJson;
      _only(graph, 'languages symbols references truncated_files');
      final languages = graph['languages'] as ProjectJson;
      _require(
        _number(graph['symbols']) &&
            _number(graph['references']) &&
            _number(graph['truncated_files']) &&
            languages.length <= 64 &&
            languages.entries.every(
              (e) => _matches(e.key, _name) && _number(e.value),
            ),
      );
    }
    _require(
      _number(data['files']) &&
          _number(data['skipped']) &&
          data['watching'] is bool &&
          data['indexed'] is bool &&
          data['dirty'] is bool &&
          data['incomplete'] is bool &&
          _matches(data['revision'], _id) &&
          const {'memory', 'sqlite', 'fts'}.contains(data['index']),
    );
  }

  static void _graph(
    ProjectJson result,
    ProjectJson args,
    ProjectCapabilities caps,
  ) {
    _require(caps.view && caps.graph);
    if (result['unchanged'] == true) {
      _search(result, args, caps);
      return;
    }
    _only(
      result,
      'revision resolution roots nodes edges truncated incomplete result_sha256',
    );
    final nodes = _list(result['nodes'], 88);
    final edges = _list(result['edges'], 80);
    bool validId(Object? value) =>
        value is int && value >= 0 && value < nodes.length;
    _require(
      _matches(result['revision'], _id) &&
          result['incomplete'] is bool &&
          _list(result['roots'], 8).every(validId),
    );
    if (result['incomplete'] == true && !result.containsKey('resolution')) {
      _only(result, 'revision roots nodes edges incomplete');
      _require(nodes.isEmpty && edges.isEmpty);
      return;
    }
    _require(
      _matches(result['result_sha256'], _hex) &&
          result['resolution'] == 'syntax' &&
          result['truncated'] is bool,
    );
    for (final node in nodes.cast<ProjectJson>()) {
      _only(node, 'path name kind line end_line lang');
      _require(
        _path(node['path']) &&
            _matches(node['lang'], _name) &&
            _matches(node['kind'], _name) &&
            node['name'] is String &&
            CodeProject.validText(node['name'] as String, 2048) &&
            _number(node['line'], 1) &&
            _number(node['end_line'], node['line'] as int),
      );
    }
    for (final edge in edges.cast<ProjectJson>()) {
      _only(edge, 'from to kind line ambiguous');
      _require(
        validId(edge['from']) &&
            validId(edge['to']) &&
            _number(edge['line'], 1) &&
            (!edge.containsKey('ambiguous') || edge['ambiguous'] is bool) &&
            const {
              'calls',
              'contains',
              'inherits',
              'uses',
              'imports',
            }.contains(edge['kind']),
      );
    }
  }

  static void _task(
    ProjectJson item,
    ProjectCapabilities caps, {
    bool details = false,
  }) {
    _only(
      item,
      'task_id name state started finished exit_code'
      '${details ? " tests errors warnings truncated cancel_requested" : ""}'
      '${details && caps.code ? " diagnostics" : ""}',
    );
    _require(
      _matches(item['task_id'], _id) &&
          caps.tasks.contains(item['name']) &&
          _states.contains(item['state']) &&
          _number(item['started']) &&
          (item['finished'] == null || _number(item['finished'])) &&
          (item['exit_code'] == null || item['exit_code'] is int),
    );
    if (item.containsKey('cancel_requested')) {
      _require(item['cancel_requested'] is bool);
    }
    if (item.containsKey('errors')) {
      _require(
        _number(item['errors']) &&
            _number(item['warnings']) &&
            item['truncated'] is bool,
      );
    }
    if (item['tests'] != null) {
      final totals = item['tests'] as ProjectJson;
      _only(totals, 'passed failed skipped');
      _require(
        _number(totals['passed']) &&
            _number(totals['failed']) &&
            _number(totals['skipped']),
      );
    }
    if (item.containsKey('diagnostics')) {
      for (final row in _list(item['diagnostics'], 24).cast<ProjectJson>()) {
        _only(row, 'path line column severity message');
        _require(
          _path(row['path']) &&
              _number(row['line']) &&
              (row['column'] == null || _number(row['column'])) &&
              const {'error', 'warning'}.contains(row['severity']) &&
              (row['message'] == null || row['message'] is String),
        );
      }
    }
  }

  static void _search(
    ProjectJson result,
    ProjectJson args,
    ProjectCapabilities caps,
  ) {
    if (result['unchanged'] == true) {
      _only(result, 'unchanged revision result_sha256');
      _require(
        _matches(result['result_sha256'], _hex) &&
            result['result_sha256'] == args['if_result_sha256'] &&
            _matches(result['revision'], _id),
      );
      return;
    }
    _only(
      result,
      'revision rows skipped incomplete next_path next_offset result_sha256',
    );
    _require(
      _matches(result['revision'], _id) &&
          _number(result['skipped']) &&
          result['incomplete'] is bool &&
          _matches(result['result_sha256'], _hex) &&
          (result['next_offset'] == null || _number(result['next_offset'])) &&
          (result['next_path'] == null || _path(result['next_path'])),
    );
    for (final row in _list(result['rows'], 150).cast<ProjectJson>()) {
      _require(_path(row['path']));
      switch (args['kind']) {
        case 'file':
          _only(row, 'path bytes');
          _require(_number(row['bytes']));
        case 'symbol':
          _only(row, 'path name kind line end_line');
          _require(
            row['name'] is String &&
                _matches(row['kind'], _name) &&
                _number(row['line'], 1) &&
                _number(row['end_line'], 1),
          );
        default:
          _only(row, 'path line column text');
          _require(
            caps.code &&
                row['text'] is String &&
                _number(row['line'], 1) &&
                _number(row['column'], 1),
          );
      }
    }
  }

  static void validate(
    String op,
    ProjectJson args,
    ProjectJson result,
    CodeProject target,
    ProjectCapabilities? grant,
  ) {
    if (op == 'hello' || op == 'status') {
      _only(
        result,
        'protocol version os arch project access writable git index tasks languages cache graph',
      );
      final caps = ProjectCapabilities(target, result);
      _require(
        _matches(result['arch'], _name) &&
            result['git'] is bool &&
            (!result.containsKey('graph') || result['graph'] is bool) &&
            (!caps.graph || caps.view) &&
            (caps.code || caps.languages.isEmpty) &&
            (caps.view ||
                (!caps.git &&
                    caps.index == 'memory' &&
                    result['cache'] == null)),
      );
      if (grant != null) {
        _require(
          caps.remoteId == grant.remoteId &&
              caps.os == grant.os &&
              caps.arch == grant.arch &&
              caps.version == grant.version &&
              caps.git == grant.git &&
              caps.graph == grant.graph &&
              caps.index == grant.index &&
              caps.tasks.join(',') == grant.tasks.join(',') &&
              caps.languages.join(',') == grant.languages.join(','),
        );
      }
      if (result['cache'] != null) _cache(result['cache'] as ProjectJson);
      return;
    }
    final caps = grant!;
    switch (op) {
      case 'refresh':
        _cache(result);
      case 'search':
        _search(result, args, caps);
      case 'graph':
        _graph(result, args, caps);
      case 'read':
        _only(result, 'files');
        final files = args['files'] as List<dynamic>;
        final rows = _list(result['files'], 12);
        _require(files.length == rows.length);
        for (final (i, row) in rows.cast<ProjectJson>().indexed) {
          final request = files[i] as ProjectJson;
          _only(
            row,
            'path sha256 encoding start_line content unchanged next_start_line next_column',
          );
          _require(
            _path(row['path']) &&
                row['path'] == request['path'] &&
                _matches(row['sha256'], _hex) &&
                row['encoding'] == (request['encoding'] ?? 'utf-8'),
          );
          if (row['unchanged'] == true) {
            _require(
              row['sha256'] == request['if_sha256'] &&
                  !row.containsKey('content'),
            );
          } else {
            _require(
              row['content'] is String &&
                  _number(row['start_line'], 1) &&
                  (row['next_start_line'] == null ||
                      _number(row['next_start_line'], 1)) &&
                  (row['next_column'] == null ||
                      _number(row['next_column'], 1)),
            );
          }
        }
      case 'describe':
        _only(result, 'applied diff files');
        final files = _list(result['files'], 12);
        _require(
          result['applied'] is bool &&
              result['diff'] is String &&
              files.isNotEmpty &&
              files.every(_path),
        );
      case 'preview':
        _only(result, 'changed change_id diff files');
        if (result['changed'] == false) {
          _require(result.length == 1);
          return;
        }
        _require(
          result['changed'] == true &&
              _matches(result['change_id'], _id) &&
              result['diff'] is String,
        );
        for (final row in _list(result['files'], 12).cast<ProjectJson>()) {
          _only(row, 'path original_sha256 sha256');
          _require(
            _path(row['path']) &&
                _matches(row['sha256'], _hex) &&
                (row['original_sha256'] == null ||
                    _matches(row['original_sha256'], _hex)),
          );
        }
      case 'apply' || 'rollback':
        _only(result, 'change_id files count rolled_back failed_path error');
        final files = _list(result['files'], 12);
        _require(
          files.every(_path) &&
              files.length == result['count'] &&
              result['change_id'] == args['change_id'] &&
              result['rolled_back'] == (op == 'rollback') &&
              (result['error'] == null ||
                  (_path(result['failed_path']) &&
                      _matches(result['error'], _name))),
        );
      case 'git_status':
        _only(result, 'files omitted');
        _require(_number(result['omitted']));
        for (final row in _list(result['files'], 150).cast<ProjectJson>()) {
          _only(row, 'path xy');
          _require(
            _path(row['path']) &&
                _matches(row['xy'], RegExp(r'^[ MADRCUT?!]{2}$')),
          );
        }
      case 'git_diff':
        _only(result, 'path staged diff truncated');
        _require(
          result['path'] == args['path'] &&
              result['diff'] is String &&
              result['staged'] == (args['staged'] ?? false) &&
              result['truncated'] is bool,
        );
      case 'task_list':
        _only(result, 'tasks');
        for (final item in _list(result['tasks'], 52).cast<ProjectJson>()) {
          _task(item, caps);
        }
      case 'task_start' || 'task_status' || 'task_cancel':
        _task(result, caps, details: op != 'task_start');
        _require(
          op == 'task_start'
              ? result['name'] == args['name']
              : result['task_id'] == args['task_id'],
        );
      case 'lsp':
        if (args['method'] == 'hover') {
          _only(result, 'text truncated');
          _require(result['text'] is String && result['truncated'] is bool);
          return;
        }
        _only(result, 'rows omitted');
        _require(_number(result['omitted']));
        for (final row in _list(result['rows'], 80).cast<ProjectJson>()) {
          _only(row, 'line column path severity message');
          _require(
            _number(row['line'], 1) &&
                _number(row['column'], 1) &&
                (args['method'] == 'diagnostic'
                    ? row['message'] is String &&
                          (row['severity'] == null ||
                              _number(row['severity'])) &&
                          row['path'] == null
                    : _path(row['path']) &&
                          row['message'] == null &&
                          row['severity'] == null),
          );
        }
      default:
        throw const FormatException();
    }
  }
}
