import '../../domain/ai/agent_skill.dart';

const _string = {'type': 'string'};
const _flag = {'type': 'boolean'};
const _wait = {'type': 'integer', 'minimum': 0, 'maximum': 5000};

/// Tool inputs shared by the Agent and MCP. Exposure, descriptions and
/// authorization stay with each caller.
enum SshTool {
  skill('read_skill', ['id']),
  status('get_server_status'),
  profile('inspect_server_profile', []),
  processes('get_processes', []),
  ports('get_network_ports', []),
  docker('get_docker_resources', []),
  listDir('list_remote_dir', ['path']),
  readFile('read_remote_file', ['path']),
  exec('exec_ssh_command', ['command', 'purpose']),
  edit('edit_remote_file', ['path', 'purpose']),
  terminal('read_terminal_output'),
  propose('propose_ssh_command', ['command', 'purpose']),
  rollback('rollback_remote_file', ['path', 'current_sha256']),
  send('send_terminal_command', ['command']);

  const SshTool(this.id, [this._required]);
  final String id;
  final List<String>? _required;

  Map<String, Object> schema({bool mcp = false}) {
    final required = mcp && this == exec ? const ['command'] : _required;
    final fields = switch (this) {
      skill => {
        'id': Map<String, Object>.unmodifiable({
          ..._string,
          'enum': List<String>.unmodifiable(
            AgentSkill.builtIn.map((s) => s.id),
          ),
        }),
      },
      status || profile || ports => const <String, Object>{},
      processes => const {
        'sort': {
          'type': 'string',
          'enum': ['cpu', 'memory'],
        },
        'limit': {'type': 'integer', 'minimum': 1, 'maximum': 100},
      },
      docker => const {
        'kind': {
          'type': 'string',
          'enum': ['container', 'image', 'network', 'volume', 'compose'],
        },
        'resource_id': _string,
      },
      listDir => {
        'path': mcp
            ? const {
                ..._string,
                'description': 'Absolute POSIX directory path.',
              }
            : _string,
      },
      readFile => {
        'path': mcp
            ? const {..._string, 'description': 'Absolute POSIX file path.'}
            : _string,
        'start_line': const {'type': 'integer', 'minimum': 1},
        'max_lines': const {'type': 'integer', 'minimum': 1, 'maximum': 500},
        'use_sudo': _flag,
      },
      exec => {
        'command': _string,
        'purpose': _string,
        'impact': _string,
        'timeout_secs': const {'type': 'integer', 'minimum': 1, 'maximum': 600},
      },
      edit => {
        'path': _string,
        'purpose': _string,
        'edits': const {
          'type': 'array',
          'minItems': 1,
          'maxItems': 32,
          'items': {
            'type': 'object',
            'properties': {'oldText': _string, 'newText': _string},
            'required': ['oldText', 'newText'],
            'additionalProperties': false,
          },
        },
        'content': _string,
        if (mcp)
          'expected_sha256': const {
            ..._string,
            'description': 'Optional SHA-256 from read_remote_file to enforce optimistic locking across calls.',
          },
        'create_if_missing': _flag,
        'create_parent_dirs': _flag,
        'use_sudo': _flag,
        'validation_command': _string,
      },
      terminal => {
        'lines': const {'type': 'integer', 'minimum': 1, 'maximum': 200},
        if (!mcp) 'wait_ms': _wait,
      },
      rollback => const {
        'path': _string,
        'current_sha256': _string,
        'backup_path': _string,
        'backup_sha256': _string,
        'use_sudo': _flag,
      },
      propose || send => {
        'command': _string,
        'purpose': _string,
        if (this == send && !mcp) 'wait_ms': _wait,
        if (this == send && mcp)
          'timeout_secs': const {
            'type': 'integer',
            'minimum': 1,
            'maximum': 600,
          },
      },
    };
    return Map<String, Object>.unmodifiable({
      'type': 'object',
      'properties': Map<String, Object>.unmodifiable({
        if (this != skill)
          'session_id': mcp
              ? const {
                  ..._string,
                  'description': 'Target SSH session ID from list_sessions or connect_host. Optional when exactly one ready SSH session is open.',
                }
              : _string,
        if (mcp && (this == exec || this == send || this == terminal))
          'host_id': const {
            ..._string,
            'description': 'Exact saved SSH host ID from list_hosts instead of session_id. Reuses or connects that trusted host automatically.',
          },
        ...fields,
      }),
      if (required != null && (!mcp || required.isNotEmpty))
        'required': required,
      'additionalProperties': false,
    });
  }
}
