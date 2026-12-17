/// The Agent and MCP validate against the same input contract, including calls
/// from clients that skip discovery or send extra arguments.
enum RemoteCodeTool {
  read(
    'read_remote_code',
    '读取远端代码',
    'Read one SSH file (path) or batched files/ranges (files). Top-level range and encoding '
        'are defaults for files. Line and UTF-16 column numbers start at 1. '
        'Use if_sha256 to omit unchanged text. Follow next_start_line and next_column for long lines. '
        'UTF-8 by default, up to 2 MiB per file. No sudo.',
  ),
  search(
    'search_remote_code',
    '搜索远端代码',
    'Search SSH project files by literal text or regex, with optional context. '
        'Paths are relative to root. Offset counts results, not files scanned. '
        'Use mode files or count for compact answers. Requires remote Python 3.7+.',
  ),
  find(
    'find_remote_files',
    '查找远端文件',
    'Find files under an absolute SSH project root by globs. Returns relative paths '
        'and sizes in stable traversal order. Requires remote Python 3.7+.',
  ),
  replace(
    'replace_remote_code',
    '批量替换远端代码',
    'Preview or apply exact edits in up to 12 SSH files. dry_run defaults to true. '
        'Provide edits per file or shared edits, or content for an entire file. '
        'Pass original_sha256 from preview as expected_sha256 to guard against changes '
        'since preview (required to overwrite an entire file). Each write checks the hash '
        'and backs up the original. Stops on failure, reports earlier writes. No sudo.',
    writes: true,
  ),
  bash(
    'run_remote_bash',
    '执行远端 Bash',
    'Compile, test or run code in an absolute SSH cwd with Bash. command is the script; '
        r'pass data as args referenced by "$1", "$2" etc. No PTY. Returns exit code, separate '
        'stdout/stderr, timeout and cancellation. Never put credentials in inputs. '
        'For more output send output_id and offset=next_offset without cwd, command or args. '
        'Use stderr_offset to jump to diagnostics. The log is cached briefly, '
        'do not rerun a command if the log expires.',
    writes: true,
  );

  const RemoteCodeTool(
    this.id,
    this.label,
    this.description, {
    this.writes = false,
  });
  final String id, label, description;
  final bool writes;

  static RemoteCodeTool? named(String name) {
    for (final tool in values) {
      if (tool.id == name) return tool;
    }
    return null;
  }

  static const _bool = {'type': 'boolean'};
  static const _path = {
    'type': 'string',
    'maxLength': 1500,
    'description': 'Absolute POSIX path on the selected SSH server.',
  };
  static const _encoding = {
    'type': 'string',
    'enum': ['utf-8', 'gb18030', 'big5', 'windows-1252'],
  };
  static const _hash = {
    'type': 'string',
    'minLength': 64,
    'maxLength': 64,
    'description': 'SHA-256 of the original bytes, lowercase hex.',
  };
  static const _refresh = {
    'type': 'boolean',
    'description': 'Bypass the short-lived local result cache.',
  };
  static const _range = {
    'path': _path,
    'encoding': _encoding,
    'start_line': {'type': 'integer', 'minimum': 1},
    'start_column': {'type': 'integer', 'minimum': 1},
    'max_lines': {'type': 'integer', 'minimum': 1, 'maximum': 500},
    'if_sha256': _hash,
  };
  static const _query = {
    'root': _path,
    'globs': {
      'type': 'array',
      'maxItems': 32,
      'description': 'Basename or relative globs, e.g. **/*.dart, !test/**. ** spans directories.',
      'items': {'type': 'string', 'minLength': 1, 'maxLength': 256},
    },
    'include_generated': _bool,
    'offset': {'type': 'integer', 'minimum': 0},
    'limit': {'type': 'integer', 'minimum': 1, 'maximum': 250},
    'refresh': _refresh,
  };
  static const _edits = {
    'type': 'array',
    'minItems': 1,
    'maxItems': 32,
    'items': {
      'type': 'object',
      'properties': {
        'oldText': {'type': 'string', 'minLength': 1},
        'newText': {'type': 'string'},
        'replace_all': {
          'type': 'boolean',
          'description': 'Default false requires a unique match.',
        },
        'expected_count': {'type': 'integer', 'minimum': 1, 'maximum': 10000},
      },
      'required': ['oldText', 'newText'],
      'additionalProperties': false,
    },
  };

  Map<String, Object> schema({bool mcp = false}) {
    final fields = switch (this) {
      read => const {
        ..._range,
        'files': {
          'type': 'array',
          'minItems': 1,
          'maxItems': 12,
          'items': {
            'type': 'object',
            'properties': _range,
            'required': ['path'],
            'additionalProperties': false,
          },
        },
        'refresh': _refresh,
      },
      find => _query,
      search => const {
        ..._query,
        'pattern': {'type': 'string', 'minLength': 1, 'maxLength': 1024},
        'regex': _bool,
        'ignore_case': _bool,
        'context': {'type': 'integer', 'minimum': 0, 'maximum': 5},
        'mode': {
          'type': 'string',
          'enum': ['content', 'files', 'count'],
        },
        'encoding': _encoding,
      },
      replace => const {
        'dry_run': {
          'type': 'boolean',
          'description': 'Default true. Explicit false applies the changes.',
        },
        'edits': _edits,
        'files': {
          'type': 'array',
          'minItems': 1,
          'maxItems': 12,
          'items': {
            'type': 'object',
            'properties': {
              'path': _path,
              'expected_sha256': _hash,
              'encoding': _encoding,
              'edits': _edits,
              'content': {'type': 'string'},
              'create_if_missing': _bool,
              'create_parent_dirs': _bool,
            },
            'required': ['path'],
            'additionalProperties': false,
          },
        },
      },
      bash => const {
        'output_id': {'type': 'string', 'minLength': 1, 'maxLength': 64},
        'offset': {'type': 'integer', 'minimum': 0},
        'cwd': _path,
        'command': {'type': 'string', 'minLength': 1, 'maxLength': 8000},
        'args': {
          'type': 'array',
          'maxItems': 64,
          'items': {'type': 'string', 'maxLength': 2000},
        },
        'timeout_secs': {'type': 'integer', 'minimum': 1, 'maximum': 600},
        'max_output_chars': {
          'type': 'integer',
          'minimum': 256,
          'maximum': 16000,
        },
      },
    };
    final required = [
      if (this == find || this == search) 'root',
      if (this == search) 'pattern',
      if (this == replace) 'files',
      if (writes && !mcp) 'purpose',
    ];
    return {
      'type': 'object',
      'properties': <String, Object>{
        'session_id': {
          'type': 'string',
          'minLength': 1,
          'description': mcp
              ? 'SSH session from list_sessions. Required if several are ready.'
              : 'Referenced SSH session from CURRENT_CONTEXT. Required for multiple references.',
        },
        ...fields,
        if (writes)
          'purpose': const {
            'type': 'string',
            'minLength': 1,
            'maxLength': 2000,
          },
      },
      if (required.isNotEmpty) 'required': required,
      // The built-in providers share a smaller JSON schema subset.
      if (mcp && this == read)
        'oneOf': const [
          {
            'required': ['path'],
          },
          {
            'required': ['files'],
          },
        ],
      if (mcp && this == bash)
        'oneOf': const [
          {
            'required': ['cwd', 'command'],
            'not': {
              'anyOf': [
                {
                  'required': ['output_id'],
                },
                {
                  'required': ['offset'],
                },
              ],
            },
          },
          {
            'required': ['output_id'],
            'not': {
              'anyOf': [
                {
                  'required': ['cwd'],
                },
                {
                  'required': ['command'],
                },
                {
                  'required': ['args'],
                },
                {
                  'required': ['timeout_secs'],
                },
              ],
            },
          },
        ],
      'additionalProperties': false,
    };
  }

  bool accepts(Map<String, dynamic> arguments, {required bool mcp}) =>
      _accepts(arguments, schema(mcp: mcp));

  static bool _accepts(Object? value, Map<String, Object> spec) {
    bool within(int n, String min, String max) =>
        n >= (spec[min] as int? ?? 0) && n <= (spec[max] as int? ?? 0x7fffffff);
    switch (spec['type']) {
      case 'object':
        if (value is! Map<String, dynamic>) return false;
        final fields = spec['properties']! as Map<String, Object>;
        final required = spec['required'] as List<String>? ?? const [];
        return required.every(value.containsKey) &&
            value.entries.every(
              (entry) =>
                  fields.containsKey(entry.key) &&
                  _accepts(
                    entry.value,
                    fields[entry.key]! as Map<String, Object>,
                  ),
            );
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
}
