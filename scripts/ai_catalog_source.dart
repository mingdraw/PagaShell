import 'dart:convert';
import 'dart:io';

import 'package:yaml/yaml.dart';

typedef CatalogJson = Map<String, dynamic>;

enum ToolGroup {
  ops('OpsTool'),
  remoteCode('RemoteCodeTool'),
  desktop('DesktopTool'),
  project('ProjectTool');

  const ToolGroup(this.typeName);
  final String typeName;
}

// Hints are for MCP clients. Runtime authorization never trusts client hints.
Map<String, bool> _hints(
  bool read,
  bool destructive,
  bool idempotent,
  bool open,
) => {
  'readOnlyHint': read,
  'destructiveHint': destructive,
  'idempotentHint': idempotent,
  'openWorldHint': open,
};

final accessHints = {
  'localRead': _hints(true, false, true, false),
  'remoteRead': _hints(true, false, true, true),
  'connect': _hints(false, false, true, true),
  'release': _hints(false, false, true, true),
  'command': _hints(false, true, false, true),
  'write': _hints(false, true, false, true),
  'preview': _hints(false, false, false, false),
  'refresh': _hints(false, false, true, false),
};

class CatalogToolSource {
  CatalogToolSource(
    this.id,
    this.group,
    this.data,
    this.agentDescription,
    this.agentSchema,
    this.mcpSchema,
  );
  final String id;
  final ToolGroup group;
  final CatalogJson data;
  final String agentDescription;
  final CatalogJson? agentSchema;
  final CatalogJson? mcpSchema;
  String get member => data['member'] as String;
  String get access => data['access'] as String;
  bool get writes => access == 'write';
  List<String> get requires =>
      (data['requires'] as List<dynamic>? ?? const []).cast<String>();
}

void _check(bool condition, String message) {
  if (!condition) throw FormatException(message);
}

CatalogJson _map(Object? value, String path) {
  if (value is! CatalogJson) throw FormatException('$path must be a mapping');
  return value;
}

CatalogJson _parse(File file, [String? yaml]) => _map(
  jsonDecode(
    jsonEncode(loadYaml(yaml ?? file.readAsStringSync(), sourceUrl: file.uri)),
  ),
  file.path,
);

String _text(Object? value, String path) {
  if (value is! String || value.trim().isEmpty) {
    throw FormatException('Missing $path');
  }
  return value;
}

void _keys(CatalogJson data, Set<String> allowed, String path) {
  for (final key in data.keys) {
    _check(allowed.contains(key), 'Unknown key $path.$key');
  }
}

List<String> _strings(Object? value, String path) {
  if (value is! List<dynamic> ||
      value.any((v) => v is! String || v.isEmpty) ||
      value.toSet().length != value.length) {
    throw FormatException('Expected unique strings in $path');
  }
  return value.cast<String>();
}

final _id = RegExp(r'^[a-z][a-z0-9_]*$');
final _member = RegExp(r'^[a-z][a-zA-Z0-9]*$');

class CatalogSource {
  CatalogSource(Directory root) {
    File file(String name) => File.fromUri(root.uri.resolve(name));
    _readSkills(Directory.fromUri(root.uri.resolve('skills/')));
    _parameters = _parse(file('parameters.yaml'));
    final prompts = _parse(file('instructions.yaml'));
    const keys = {'mcp', 'remoteCode', 'desktop', 'sessionHint'};
    _keys(prompts, keys, 'instructions');
    instructions = {
      for (final key in keys)
        key: _instruction(prompts[key], 'instructions.$key'),
    };
    final files =
        Directory.fromUri(root.uri.resolve('tools/'))
            .listSync()
            .whereType<File>()
            .where((f) => f.path.endsWith('.yaml'))
            .toList()
          ..sort((a, b) => a.path.compareTo(b.path));
    for (final input in files) {
      final name = input.uri.pathSegments.last;
      final kind = switch (name) {
        'remote_code.yaml' => ToolGroup.remoteCode,
        'desktop.yaml' => ToolGroup.desktop,
        'project.yaml' => ToolGroup.project,
        _ => ToolGroup.ops,
      };
      for (final entry in _parse(input).entries) {
        _addTool(entry.key, kind, _map(entry.value, entry.key));
      }
    }
    for (final kind in ToolGroup.values) {
      _check(group(kind).isNotEmpty, 'Missing ${kind.name} tools');
    }
    final readSkill = _tools['read_skill'];
    _check(
      readSkill?.agentSchema != null &&
          readSkill?.mcpSchema != null &&
          _skillsEnum,
      'Missing read_skill.id enum',
    );
    ordered(ToolGroup.ops, 'agent');
    ordered(ToolGroup.ops, 'mcp');
    ordered(ToolGroup.project, 'order');
  }

  final skills = <List<String>>[];
  final _tools = <String, CatalogToolSource>{};
  late final Map<String, String> instructions;
  late final CatalogJson _parameters;
  bool _skillsEnum = false;

  // A short, always-needed safety section can be shared by both callers
  // while the rest of the playbook stays available on demand.
  String _instruction(Object? value, String path) {
    if (value is! CatalogJson) return _text(value, path);
    _keys(value, {'skill', 'section'}, path);
    final id = _text(value['skill'], '$path.skill');
    final section = _text(value['section'], '$path.section');
    final skill = skills.where((s) => s.first == id).firstOrNull;
    final sections = skill?.last
        .split(RegExp(r'^## ', multiLine: true))
        .skip(1)
        .where((part) => part.startsWith('$section\n'))
        .toList();
    if (sections == null || sections.length != 1) {
      throw FormatException('Missing or ambiguous skill section $id/$section');
    }
    return _text(sections.single.substring(section.length).trim(), path);
  }

  List<CatalogToolSource> group(ToolGroup kind) =>
      _tools.values.where((t) => t.group == kind).toList();

  List<CatalogToolSource> ordered(ToolGroup kind, String key) {
    final available = group(kind)
        .where((t) => t.data.containsKey(key))
        .toList();
    final orders = <int>{};
    for (final tool in available) {
      final rank = tool.data[key];
      _check(
        rank is int && rank > 0 && orders.add(rank),
        'Invalid or duplicate $key order for ${tool.id}',
      );
    }
    return available
      ..sort((a, b) => (a.data[key] as int).compareTo(b.data[key] as int));
  }

  void _readSkills(Directory directory) {
    final ordered = <int, List<String>>{};
    final ids = <String>{};
    for (final dir in directory.listSync().whereType<Directory>()) {
      final file = File.fromUri(dir.uri.resolve('SKILL.md'));
      final text = file.readAsStringSync().replaceAll('\r\n', '\n');
      final end = text.indexOf('\n---\n');
      _check(
        text.startsWith('---\n') && end > 4,
        'Invalid front matter in ${file.path}',
      );
      final meta = _parse(file, text.substring(4, end));
      _keys(meta, {'id', 'name', 'description', 'order'}, file.path);
      final id = _text(meta['id'], 'skill id');
      final order = meta['order'];
      _check(
        _id.hasMatch(id) &&
            ids.add(id) &&
            dir.uri.pathSegments.where((s) => s.isNotEmpty).last == id,
        'Duplicate or invalid skill id $id in ${file.path}',
      );
      _check(
        order is int && order > 0 && !ordered.containsKey(order),
        'Invalid or duplicate skill order for $id',
      );
      final body = text.substring(end + 5).replaceFirst(RegExp(r'^\n'), '');
      ordered[order as int] = [
        id,
        _text(meta['name'], '$id.name'),
        _text(meta['description'], '$id.description'),
        _text(body, '$id body'),
      ];
    }
    _check(ordered.isNotEmpty, 'Empty skills directory');
    for (final rank in ordered.keys.toList()..sort()) {
      skills.add(ordered[rank]!);
    }
  }

  void _addTool(String id, ToolGroup kind, CatalogJson data) {
    _keys(data, {
      'member',
      'description',
      'label',
      'access',
      'properties',
      'required',
      if (kind == ToolGroup.ops) ...{
        'agent',
        'mcp',
        'agentDescription',
        'sessionHint',
        'readOnlyDescription',
      },
      if (kind == ToolGroup.ops || kind == ToolGroup.remoteCode) ...{
        'oneOf',
        'agentRequired',
      },
      if (kind == ToolGroup.project) ...{'order', 'requires'},
      if (kind == ToolGroup.desktop) ...{
        'image',
        'agentRequired',
        'agentDescription',
      },
    }, id);
    _check(
      _id.hasMatch(id) && !_tools.containsKey(id),
      'Duplicate or invalid tool id $id',
    );
    final member = _text(data['member'], '$id.member');
    _check(
      _member.hasMatch(member) && group(kind).every((t) => t.member != member),
      'Duplicate or invalid member $member in $id',
    );
    final access = _text(data['access'], '$id.access');
    final valid = switch (kind) {
      ToolGroup.ops => const {
        'localRead',
        'remoteRead',
        'connect',
        'command',
        'write',
      },
      ToolGroup.desktop => const {'remoteRead', 'write', 'release'},
      ToolGroup.remoteCode => const {'remoteRead', 'write'},
      ToolGroup.project => const {'localRead', 'write', 'preview', 'refresh'},
    };
    _check(valid.contains(access), 'Invalid access for $id');
    // Only this operation independently classifies the command in read-only
    // mode. An alias or a new write tool must not inherit that exemption.
    _check(
      (access == 'command') == (id == 'exec_ssh_command'),
      'Invalid command policy for $id',
    );
    _check(
      (kind == ToolGroup.project) == id.startsWith('project_') &&
          (kind == ToolGroup.desktop) == id.startsWith('desktop_'),
      'Invalid route for $id',
    );
    for (final key in ['sessionHint', 'image']) {
      _check(!data.containsKey(key) || data[key] is bool, 'Invalid $id.$key');
    }
    if (kind == ToolGroup.project) {
      final grants = _strings(data['requires'], '$id.requires');
      const allowed = {
        'view',
        'code',
        'writable',
        'git',
        'graph',
        'languages',
        'tasks',
      };
      _check(
        id.startsWith('project_') &&
            data['order'] is int &&
            (id == 'project_status' || grants.isNotEmpty) &&
            grants.every(allowed.contains),
        'Invalid project requirements for $id',
      );
    } else if (kind == ToolGroup.desktop) {
      final required = _strings(data['required'], id);
      if (data.containsKey('agentRequired')) {
        final fields = _strings(data['agentRequired'], id);
        final extra = fields.where((key) => !required.contains(key));
        _check(
          required.every(fields.contains) &&
              extra.every(
                (key) =>
                    key == 'finding' || access == 'write' && key == 'observe',
              ),
          'Desktop annotations must preserve execution fields in $id',
        );
      }
      final image = data['image'] == true;
      final input = const {
        'desktop_mouse',
        'desktop_keyboard',
        'desktop_type',
      }.contains(id);
      _check(
        required.contains('session_id') &&
            (access == 'release') == (id == 'desktop_release') &&
            (access == 'write') == input &&
            (input || (access == 'remoteRead' && id != 'desktop_status')) ==
                image &&
            image == required.contains('purpose'),
        'Invalid desktop policy for $id',
      );
      _check(
        access != 'write' || required.contains('frame_id'),
        'Missing input frame in $id',
      );
    }
    if (kind == ToolGroup.desktop ||
        kind == ToolGroup.remoteCode ||
        data.containsKey('label')) {
      _text(data['label'], '$id.label');
    }
    if (access == 'command') {
      _text(data['readOnlyDescription'], '$id.readOnlyDescription');
    }
    _check(
      (access == 'command') == data.containsKey('readOnlyDescription'),
      'Invalid read-only override for $id',
    );
    final agent = kind != ToolGroup.ops || data.containsKey('agent');
    final mcp = kind != ToolGroup.ops || data.containsKey('mcp');
    _check(agent || mcp, 'No enabled caller for $id');
    final common = _text(data['description'], '$id.description');
    final desc = _text(
      data['agentDescription'] ?? common,
      '$id.agentDescription',
    );
    CatalogJson schema(String side) => _schema(
      {
        'type': 'object',
        'properties': data['properties'],
        'required': ?(side == 'agent'
            ? data['agentRequired'] ?? data['required']
            : data['required']),
        if (side == 'mcp' && data.containsKey('oneOf')) 'oneOf': data['oneOf'],
      },
      side,
      id,
    )!;
    _tools[id] = CatalogToolSource(
      id,
      kind,
      data,
      data['sessionHint'] == true
          ? '$desc ${instructions['sessionHint']}'
          : desc,
      agent ? schema('agent') : null,
      mcp ? schema('mcp') : null,
    );
  }

  // Expand named fields before emitting either language. Only support the
  // schema subset understood by both validators and the provider adapters.
  CatalogJson? _schema(
    Object? value,
    String side,
    String path, [
    Set<String> refs = const {},
  ]) {
    if (value is String) {
      _check(
        _parameters.containsKey(value) && !refs.contains(value),
        'Unknown or cyclic parameter $value in $path',
      );
      return _schema(_parameters[value], side, path, {...refs, value});
    }
    final data = _map(value, path);
    final type = data['type'];
    _keys(data, {
      'type',
      'description',
      'mcpDescription',
      'only',
      if (type == 'object') ...{'properties', 'required', 'oneOf'},
      if (type == 'array') ...{'items', 'minItems', 'maxItems'},
      if (type == 'integer') ...{'minimum', 'maximum'},
      if (type == 'string') ...{'enum', 'minLength', 'maxLength'},
    }, path);
    _check(
      const {'object', 'string', 'boolean', 'integer', 'array'}.contains(type),
      'Invalid type in $path',
    );
    if (data.containsKey('only')) {
      _check(
        const {'agent', 'mcp'}.contains(data['only']),
        'Invalid caller in $path',
      );
      if (side != data['only']) return null;
    }
    final result = {...data}
      ..remove('only')
      ..remove('mcpDescription');
    if (side == 'mcp' && data.containsKey('mcpDescription')) {
      result['description'] = data['mcpDescription'];
    }
    if (result.containsKey('description')) {
      _text(result['description'], '$path.description');
    }
    for (final (min, max) in [
      ('minimum', 'maximum'),
      ('minItems', 'maxItems'),
      ('minLength', 'maxLength'),
    ]) {
      final lo = data[min], hi = data[max];
      _check(
        (!data.containsKey(min) || lo is int) &&
            (!data.containsKey(max) || hi is int) &&
            (lo is! int || hi is! int || lo <= hi),
        'Invalid bounds in $path',
      );
    }
    if (type == 'object') {
      final fields = <String, Object>{};
      for (final e in _map(data['properties'], path).entries) {
        final prop = _schema(e.value, side, '$path.${e.key}', refs);
        if (prop != null) fields[e.key] = prop;
      }
      result['properties'] = fields;
      result['additionalProperties'] = false;
      void requiredKeys(Object? list) {
        _check(
          _strings(list, '$path.required').every(fields.containsKey),
          'Unknown required field in $path ($side)',
        );
      }

      if (data.containsKey('required')) requiredKeys(data['required']);
      if (data.containsKey('oneOf')) {
        final choices = data['oneOf'];
        _check(
          choices is List<dynamic> && choices.length >= 2,
          'Invalid oneOf in $path',
        );
        for (final entry in choices as List<dynamic>) {
          final branch = _map(entry, path);
          _keys(branch, {'required', 'not'}, path);
          requiredKeys(branch['required']);
          if (branch.containsKey('not')) {
            final not = _map(branch['not'], path);
            _keys(not, {'anyOf'}, path);
            for (final alternative in not['anyOf'] as List<dynamic>) {
              final forbidden = _map(alternative, path);
              _keys(forbidden, {'required'}, path);
              requiredKeys(forbidden['required']);
            }
          }
        }
      }
    } else if (type == 'array') {
      result['items'] =
          _schema(data['items'], side, '$path[]', refs) ??
          (throw FormatException('Missing items in $path'));
    } else if (data.containsKey('enum')) {
      if (path == 'read_skill.id' && data['enum'] == 'skills') {
        _skillsEnum = true;
        result['enum'] = [for (final skill in skills) skill.first];
      }
      _check(_strings(result['enum'], path).isNotEmpty, 'Empty enum in $path');
    }
    return result;
  }
}
