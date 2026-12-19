import 'dart:convert';
import 'dart:math';

enum ProjectAccess {
  status('仅状态'),
  view('目录和符号'),
  code('允许代码片段');

  const ProjectAccess(this.label);
  final String label;
}

/// A saved target contains no credentials, live session IDs, grants or source.
class CodeProject {
  const CodeProject({
    required this.id,
    required this.name,
    required this.hostId,
    required this.address,
    required this.selector,
    this.access = ProjectAccess.status,
    this.writable = false,
    this.run = false,
  });

  final String id;
  final String name;
  final String hostId;
  final String address;
  final String selector;
  final ProjectAccess access;
  final bool writable;
  final bool run;

  static String randomId([int bytes = 16]) {
    final random = Random.secure();
    return base64Url
        .encode(List.generate(bytes, (_) => random.nextInt(256)))
        .replaceAll('=', '');
  }

  String get tokenRef => 'sec-pagacode-$id';
  String get clientName => 'pagacode_${id.substring(0, 8)}';
  String get tokenEnvironment =>
      'PAGACODE_${id.substring(0, 12).replaceAll('-', '_').toUpperCase()}_TOKEN';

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

  void validate() {
    if (!RegExp(r'^[a-zA-Z0-9_-]{22}$').hasMatch(id) ||
        !validText(name, 80) ||
        !validText(hostId, 256) ||
        !validText(address, 1024) ||
        !validSelector(selector) ||
        (writable && access != ProjectAccess.code)) {
      throw const FormatException('Invalid PagaCode project');
    }
  }

  Map<String, Object?> toJson() => {
    'id': id,
    'name': name,
    'hostId': hostId,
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
      hostId: data['hostId'] as String,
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

class ProjectException implements Exception {
  const ProjectException(this.code);
  final String code;
  @override
  String toString() => 'PagaCode ($code)';
}
