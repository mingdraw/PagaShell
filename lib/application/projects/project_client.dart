import 'dart:async';
import 'dart:convert';

import 'package:get/get.dart';

import '../../domain/mcp/mcp_server_transport.dart';
import '../../domain/projects/code_project.dart';
import 'project_response.dart';
import 'project_tools.dart';

enum ProjectCaller { desktop, agent, mcp }

class ProjectReview {
  ProjectReview(this.target, this.tool, this.caller, this.summary, {this.diff});
  final CodeProject target;
  final ProjectTool tool;
  final ProjectCaller caller;
  final String summary;
  final String? diff;
  final _cancelled = Completer<bool>();
  final _expired = false.obs;
  bool get expired => _expired.value;

  void _expire() {
    if (_cancelled.isCompleted) return;
    _expired.value = true;
    _cancelled.complete(false);
  }
}

typedef ReviewProjectAction = Future<bool> Function(ProjectReview review);

/// One instance per explicit SSH binding. Never reuse approvals, cached data or
/// queued work with a replacement terminal, even if its tab ID is unchanged.
class ProjectClient {
  ProjectClient._(
    this.target,
    this._channel,
    this._bound,
    this._review,
    this._lost,
  );
  final CodeProject target;
  final PagaCodeChannel _channel;
  final bool Function() _bound;
  final ReviewProjectAction _review;
  final void Function() _lost;
  late final ProjectCapabilities capabilities;
  final _cache = <String, ({String body, String hash})>{};
  int _seq = 0;
  int _pending = 0;
  final _closed = false.obs;
  ProjectReview? _activeReview;
  Future<void> _tail = Future.value();

  static Future<ProjectClient> connect({
    required CodeProject target,
    required PagaCodeSource source,
    required bool Function() bound,
    required ReviewProjectAction review,
    required void Function() lost,
  }) async {
    target.validate();
    if (!bound()) throw const ProjectException('disconnected');
    final PagaCodeChannel channel;
    try {
      channel = await source.openPagaCode();
    } on Object {
      throw const ProjectException('helper_unavailable');
    }
    final client = ProjectClient._(target, channel, bound, review, lost);
    try {
      final hello = await client._request('hello', {
        'protocol': 1,
        'project': target.selector,
        'access': target.access.name,
        'writable': target.writable,
        'run': target.run,
      });
      client.capabilities = ProjectCapabilities(target, hello);
      return client;
    } on ProjectException {
      await client.close();
      rethrow;
    } on Object {
      await client.close();
      throw const ProjectException('protocol_mismatch');
    }
  }

  bool get connected => !_closed.value && _bound();
  void _check([bool Function()? authorized]) {
    if (!connected || authorized?.call() == false) {
      throw const ProjectException('disconnected');
    }
  }

  static final _safeError = RegExp(r'^[a-z_0-9]{1,48}$');
  Future<ProjectJson> _request(String op, ProjectJson args) async {
    _check();
    final id = ++_seq;
    final frame = jsonEncode({'id': id, 'op': op, 'args': args});
    if (utf8.encode(frame).length > 512 * 1024) {
      throw const ProjectException('frame_too_large');
    }
    try {
      final raw = await _channel.exchange(frame);
      _check();
      final object = jsonDecode(raw) as ProjectJson;
      if (object.length != 2 || object['id'] != id) {
        throw const FormatException();
      }
      if (object['error'] case final String code) {
        if (!_safeError.hasMatch(code)) throw const FormatException();
        if (const {
          'policy_changed',
          'project_config_missing',
          'root_changed',
          'config_unavailable',
          'unsafe_config',
          'invalid_config',
        }.contains(code)) {
          _lost();
          await close();
        }
        throw ProjectException(code);
      }
      final result = object['result'] as ProjectJson;
      ProjectResponse.validate(
        op,
        args,
        result,
        target,
        op == 'hello' ? null : capabilities,
      );
      return result;
    } on ProjectException catch (e) {
      if (e.code == 'protocol_mismatch') {
        if (!_closed.value) _lost();
        await close();
      }
      rethrow;
    } on Object {
      if (!_closed.value) _lost();
      await close();
      throw ProjectException(
        op == 'hello' ? 'helper_unavailable' : 'connection_lost',
      );
    }
  }

  Future<ProjectJson> call(
    String name,
    ProjectJson arguments, {
    required ProjectCaller caller,
    bool Function()? authorized,
    McpToolSession? clientSession,
  }) async {
    _check(authorized);
    final tool = capabilities.tools
        .where((t) => t.toolName == name)
        .firstOrNull;
    if (tool == null) throw const ProjectException('access_denied');
    if (_pending >= 8) throw const ProjectException('project_busy');
    // Snapshot arguments before crossing an asynchronous approval boundary.
    final body = jsonEncode(arguments);
    if (utf8.encode(body).length > 512 * 1024) {
      throw const ProjectException('frame_too_large');
    }
    final args = jsonDecode(body) as ProjectJson;
    final old = _tail;
    final done = Completer<void>();
    _tail = done.future;
    _pending++;
    try {
      await old;
      _check(authorized);
      if (tool == ProjectTool.search &&
          !capabilities.code &&
          !const {'file', 'symbol'}.contains(args['kind'])) {
        throw const ProjectException('access_denied');
      }
      if (tool.review) {
        final review = await _describe(tool, args, caller);
        _check(authorized);
        _activeReview = review;
        final unsubscribe = clientSession?.onClose(review._expire);
        try {
          final approved =
              await Future.any([_review(review), review._cancelled.future])
                  .timeout(
                    const Duration(minutes: 2),
                    onTimeout: () {
                      review._expire();
                      return false;
                    },
                  );
          if (!approved || review.expired) {
            throw const ProjectException('approval_denied');
          }
        } finally {
          unsubscribe?.call();
          _activeReview = null;
        }
        _check(authorized);
      }
      if (tool == ProjectTool.read) return await _read(args, authorized);
      if (tool.review || tool == ProjectTool.refresh) _cache.clear();
      final result = await _request(tool.op, args);
      _check(authorized);
      return result;
    } finally {
      _pending--;
      done.complete();
    }
  }

  Future<ProjectReview> _describe(
    ProjectTool tool,
    ProjectJson args,
    ProjectCaller caller,
  ) async {
    switch (tool) {
      case ProjectTool.apply:
      case ProjectTool.rollback:
        final preview = await _request('describe', args);
        if (preview['applied'] != (tool == ProjectTool.rollback) ||
            preview['diff'] is! String) {
          throw const ProjectException('change_expired');
        }
        return ProjectReview(
          target,
          tool,
          caller,
          (preview['files'] as List<dynamic>).join('\n'),
          diff: preview['diff'] as String,
        );
      case ProjectTool.taskStart:
        if (args.length != 1 || !capabilities.tasks.contains(args['name'])) {
          throw const ProjectException('unknown_preset');
        }
        return ProjectReview(target, tool, caller, args['name'] as String);
      case ProjectTool.taskCancel:
        final status = await _request('task_status', args);
        if (!capabilities.tasks.contains(status['name'])) {
          throw const ProjectException('unknown_preset');
        }
        return ProjectReview(
          target,
          tool,
          caller,
          '${status["name"]} · ${args["task_id"]}',
        );
      case ProjectTool.lsp:
        if (!const {
              'diagnostic',
              'hover',
              'definition',
              'references',
            }.contains(args['method']) ||
            args['path'] is! String ||
            !CodeProject.validText(args['path'] as String, 2048)) {
          throw const ProjectException('invalid_arguments');
        }
        return ProjectReview(
          target,
          tool,
          caller,
          '${args["method"]} · ${args["path"]}',
        );
      default:
        throw const ProjectException('access_denied');
    }
  }

  // Only exact range queries can reuse a slice. A fresh remote SHA-256 check
  // is mandatory, including on a warm hit. Caller-supplied hashes pass through.
  Future<ProjectJson> _read(
    ProjectJson args,
    bool Function()? authorized,
  ) async {
    final files = args['files'];
    if (files is! List<dynamic> || files.isEmpty || files.length > 12) {
      throw const ProjectException('invalid_batch');
    }
    final keys = <String>[];
    final cached = <String?>[];
    for (final file in files) {
      if (file is! ProjectJson) throw const ProjectException('invalid_batch');
      // The server divides its byte budget by the number of ranges in a batch.
      final key = jsonEncode([files.length, file]);
      keys.add(key);
      final entry = file.containsKey('if_sha256') ? null : _cache.remove(key);
      cached.add(entry?.body);
      if (entry != null) file['if_sha256'] = entry.hash;
    }
    final result = await _request('read', args);
    _check(authorized);
    final rows = result['files'];
    if (rows is! List<dynamic> || rows.length != files.length) {
      throw const ProjectException('invalid_response');
    }
    for (var i = 0; i < rows.length; i++) {
      final row = rows[i];
      if (row is! ProjectJson ||
          row['path'] != (files[i] as ProjectJson)['path']) {
        throw const ProjectException('invalid_response');
      }
      if (row['unchanged'] == true && cached[i] != null) {
        final old = jsonDecode(cached[i]!) as ProjectJson;
        if (old['sha256'] != row['sha256']) {
          throw const ProjectException('invalid_response');
        }
        rows[i] = old;
      }
      final item = rows[i] as ProjectJson;
      if (item['content'] is String &&
          item['sha256'] is String &&
          keys[i].length <= 4096) {
        final body = jsonEncode(item);
        if (body.length <= 20000) {
          _cache[keys[i]] = (body: body, hash: item['sha256'] as String);
          if (_cache.length > 12) _cache.remove(_cache.keys.first);
        }
      }
    }
    return result;
  }

  void cancelApproval(ProjectCaller caller) {
    final review = _activeReview;
    if (review != null && review.caller == caller) review._expire();
  }

  Future<void> close() async {
    if (_closed.value) return;
    _closed.value = true;
    _activeReview?._expire();
    _cache.clear();
    try {
      await _channel.close();
    } on Object {
      /* The SSH session may already have closed. */
    }
  }
}
