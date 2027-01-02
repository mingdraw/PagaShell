import 'dart:convert';
import 'dart:math';

enum ProjectAccess {
  status('仅状态'),
  view('目录和符号'),
  code('允许代码片段');

  const ProjectAccess(this.label);
  final String label;
}

enum CodeProjectBackend { node, ssh }

/// A saved target contains no credentials, live session IDs, grants or source.
class CodeProject {
  const CodeProject({
    required this.id,
    required this.name,
    CodeProjectBackend? backend,
    this.hostId = '',
    this.nodeId = '',
    required this.address,
    required this.selector,
    this.access = ProjectAccess.status,
    this.writable = false,
    this.run = false,
  }) : backend =
           backend ??
           (hostId == '' ? CodeProjectBackend.node : CodeProjectBackend.ssh);

  final String id;
  final String name;
  final CodeProjectBackend backend;
  final String hostId;
  final String nodeId;
  final String address;
  final String selector;
  final ProjectAccess access;
  final bool writable;
  final bool run;

  bool get usesNode => backend == CodeProjectBackend.node;

  CodeProject withAddress(String next) => CodeProject(
    id: id,
    name: name,
    backend: backend,
    hostId: hostId,
    nodeId: nodeId,
    address: next,
    selector: selector,
    access: access,
    writable: writable,
    run: run,
  );

  static String randomId([int bytes = 16]) {
    final random = Random.secure();
    return base64Url
        .encode(List.generate(bytes, (_) => random.nextInt(256)))
        .replaceAll('=', '');
  }

  String get clientName => 'pagacode_${id.substring(0, 8)}';

  static final _unsafe = RegExp(
    r'[\x00-\x1f\x7f]|://|(?:password|secret|api[_-]?key|token|authorization)\s*[:=]|PRIVATE KEY',
    caseSensitive: false,
  );

  static bool validText(String value, int max) =>
      value.trim().isNotEmpty &&
      value.length <= max &&
      !_unsafe.hasMatch(value);

  static bool validSelector(String value) =>
      validText(value, 2048) &&
      (RegExp(r'^[a-zA-Z0-9_-]{1,64}$').hasMatch(value) ||
          (RegExp(r'^(?:/|[A-Za-z]:[\\/]|\\\\)').hasMatch(value) &&
              !value.split(RegExp(r'[\\/]')).contains('..')));

  static bool validId(String id) => RegExp(r'^[a-zA-Z0-9_-]{22}$').hasMatch(id);

  void validate() {
    final bindingValid = usesNode
        ? hostId.isEmpty && validId(nodeId)
        : nodeId.isEmpty && validText(hostId, 256);
    if (!validId(id) ||
        !validText(name, 80) ||
        !bindingValid ||
        !validText(address, 1024) ||
        !validSelector(selector) ||
        (writable && access != ProjectAccess.code)) {
      throw const FormatException('Invalid PagaCode project');
    }
  }

  Map<String, Object?> toJson() => {
    'id': id,
    'name': name,
    'backend': backend.name,
    if (usesNode) 'nodeId': nodeId else 'hostId': hostId,
    'address': address,
    'selector': selector,
    'access': access.name,
    'writable': writable,
    'run': run,
  };

  factory CodeProject.fromJson(Map<String, dynamic> data) {
    final value = CodeProject(
      id: data['id'] as String,
      name: data['name'] as String,
      backend: CodeProjectBackend.values.byName(
        data['backend'] as String? ?? 'ssh',
      ),
      hostId: data['hostId'] as String? ?? '',
      nodeId: data['nodeId'] as String? ?? '',
      address: data['address'] as String,
      selector: data['selector'] as String,
      access: ProjectAccess.values.byName(data['access'] as String),
      writable: data['writable'] as bool,
      run: data['run'] as bool,
    );
    value.validate();
    return value;
  }
}

abstract interface class CodeProjectRepository {
  Future<List<CodeProject>> read();
  Future<void> save(List<CodeProject> projects);
}

/// Optional SSH engine capability. A channel is used for exactly one project.
abstract interface class PagaCodeSource {
  Future<PagaCodeChannel> openPagaCode();
}

abstract interface class PagaCodeChannel {
  Future<String> exchange(String frame);
  Future<void> close();
}

class const ProjectException(final String code) implements Exception {
  @override
  String toString() => 'PagaCode ($code)';
}
