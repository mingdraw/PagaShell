import 'dart:async';
import 'dart:convert';

import 'package:get/get.dart';

import '../../domain/daemon/daemon_client.dart';
import '../../domain/mcp/mcp_server_transport.dart';
import '../../domain/projects/code_project.dart';
import 'project_connector.dart';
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

  void expire() => _expire();
}

typedef ReviewProjectAction = Future<bool> Function(ProjectReview review);

/// A project grant outlives terminal tabs. No SSH connection is made during
/// discovery. A failed initial dial may be retried by a new request.
class ProjectClient {
  ProjectClient({
    required this.target,
    required ProjectConnector this._connector,
    required this._bound,
    required this._review,
    required this._lost,
  }) : _daemon = null,
       _caps = ProjectCapabilities.pending(target).obs;

  ProjectClient.daemon({
    required this.target,
    required DaemonClient this._daemon,
    required this._bound,
    ProjectCapabilities? initialCapabilities,
  }) : _connector = null,
       _review = _denyDaemonReview,
       _lost = _noop,
       _caps = (initialCapabilities ?? ProjectCapabilities.pending(target)).obs;

  static Future<bool> _denyDaemonReview(ProjectReview _) async => false;
  static void _noop() {}

  final CodeProject target;
  final ProjectConnector? _connector;
  final DaemonClient? _daemon;
  PagaCodeChannel? _channel;
  Future<void>? _opening;
  final _cancelled = Completer<void>();
  final bool Function() _bound;
  final ReviewProjectAction _review;
  final void Function() _lost;
  final Rx<ProjectCapabilities> _caps;
  ProjectCapabilities get capabilities => _caps.value;
  final _cache = <String, ({String body, String hash})>{};
  int _seq = 0;
  int _pending = 0;
  int _connectionGeneration = 0;
  final _closed = false.obs;
  ProjectReview? _activeReview;
  final _reviewingCaller = Rxn<ProjectCaller>();
  ProjectCaller? get reviewingCaller => _reviewingCaller.value;
  Future<void> _tail = Future.value();

  void updateDaemonCapabilities(ProjectCapabilities caps) {
    if (_daemon == null || _closed.value) return;
    _caps.value = caps;
  }

  void markDaemonDisconnected() {
    if (_daemon == null || _closed.value) return;
    _closed.value = true;
    if (!_cancelled.isCompleted) _cancelled.complete();
  }

  Future<void> ensureConnected({ProjectTrust? trust}) async {
    _check();
    if (connected) return;
    if (_daemon case final daemon?) {
      await (_opening ??= _openDaemon(
        daemon,
        allowTrustPrompt: trust != null,
      ).whenComplete(() => _opening = null));
      _check();
      return;
    }
    await (_opening ??= _open(trust).whenComplete(() => _opening = null));
    _check();
  }

  Future<void> _openDaemon(
    DaemonClient daemon, {
    required bool allowTrustPrompt,
  }) async {
    target.validate();
    try {
      final snap = await daemon.request('projects.connect', {
        'projectId': target.id,
        'allowTrustPrompt': allowTrustPrompt,
      });
      _check();
      final clientsList = snap['clients'];
      if (clientsList is List<dynamic>) {
        for (final raw in clientsList) {
          if (raw is Map<String, dynamic> && raw['projectId'] == target.id) {
            final capsRaw = raw['capabilities'];
            if (capsRaw is Map<String, dynamic>) {
              _caps.value = ProjectCapabilities.fromDaemonJson(target, capsRaw);
            }
            break;
          }
        }
      }
    } on DaemonException catch (e) {
      throw ProjectException(e.code);
    } on ProjectException {
      rethrow;
    } on Object {
      if (target.usesNode) {
        throw const ProjectException('pagacode_connect_failed');
      }
      throw const ProjectException('helper_unavailable');
    }
  }

  Future<void> _open(ProjectTrust? trust) async {
    target.validate();
    final channel = await _connector!.open(
      target,
      cancelled: _cancelled.future,
      trust: trust,
    );
    if (!active) {
      await channel.close();
      throw const ProjectException('disconnected');
    }
    _channel = channel;
    try {
      final hello = await _request('hello', {
        'protocol': 1,
        'project': target.selector,
        'access': target.access.name,
        'writable': target.writable,
        'run': target.run,
      });
      _check();
      _caps.value = ProjectCapabilities(target, hello);
    } on ProjectException {
      await _closeChannel();
      rethrow;
    } on Object {
      await _closeChannel();
      throw const ProjectException('protocol_mismatch');
    }
  }

  bool get active => !_closed.value && _bound();
  bool get connected => active && !capabilities.pending;
  void _check([bool Function()? authorized]) {
    if (!active || authorized?.call() == false) {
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
      final String raw;
      try {
        raw = await _channel!.exchange(frame);
      } on Object {
        _check();
        if (op == 'hello') throw const ProjectException('helper_unavailable');
        // Keep the MCP response channel alive to report an uncertain outcome.
        // Never replay an operation or run already queued calls on a new SSH link.
        _connectionGeneration++;
        _cache.clear();
        _caps.value = ProjectCapabilities.pending(target);
        await _closeChannel();
        throw const ProjectException('connection_lost');
      }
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
          'absolute_config_required',
          'home_unavailable',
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
      throw const ProjectException('protocol_mismatch');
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
    if (!capabilities.tools.any((t) => t.toolName == name)) {
      throw const ProjectException('access_denied');
    }
    if (_daemon case final daemon?) {
      try {
        final result = await daemon.request('projects.call', {
          'projectId': target.id,
          'tool': name,
          'arguments': arguments,
          'caller': _callerName(caller),
        });
        _check(authorized);
        return result;
      } on DaemonException catch (e) {
        throw ProjectException(e.code);
      }
    }
    if (_pending >= 8) throw const ProjectException('project_busy');
    // Snapshot arguments before crossing an asynchronous approval boundary.
    final body = jsonEncode(arguments);
    if (utf8.encode(body).length > 512 * 1024) {
      throw const ProjectException('frame_too_large');
    }
    final args = jsonDecode(body) as ProjectJson;
    final generation = _connectionGeneration;
    final old = _tail;
    final done = Completer<void>();
    _tail = done.future;
    _pending++;
    try {
      await old;
      _check(authorized);
      if (generation != _connectionGeneration) {
        throw const ProjectException('connection_lost');
      }
      await ensureConnected();
      _check(authorized);
      if (generation != _connectionGeneration) {
        throw const ProjectException('connection_lost');
      }
      final tool = capabilities.tools
          .where((t) => t.toolName == name)
          .firstOrNull;
      if (tool == null) throw const ProjectException('access_denied');
      if (tool == ProjectTool.search &&
          !capabilities.code &&
          !const {'file', 'symbol'}.contains(args['kind'])) {
        throw const ProjectException('access_denied');
      }
      if (tool.review) {
        final review = await _describe(tool, args, caller);
        _check(authorized);
        _activeReview = review;
        _reviewingCaller.value = caller;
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
          _reviewingCaller.value = null;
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
        final method = args['method'];
        final path = args['path'];
        final line = args['line'];
        final column = args['column'];
        if (!const {
              'diagnostic',
              'hover',
              'definition',
              'references',
            }.contains(method) ||
            path is! String ||
            !CodeProject.validText(path, 2048) ||
            (method != 'diagnostic' &&
                (line is! int || line < 1 || column is! int || column < 1))) {
          throw const ProjectException('invalid_arguments');
        }
        return ProjectReview(target, tool, caller, '$method · $path');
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

  static String _callerName(ProjectCaller caller) => switch (caller) {
    ProjectCaller.desktop => 'desktop',
    ProjectCaller.agent => 'agent',
    ProjectCaller.mcp => 'mcp',
  };

  void cancelApproval(ProjectCaller caller) {
    if (_daemon case final daemon?) {
      unawaited(
        daemon
            .request('projects.cancel_approval', {
              'projectId': target.id,
              'caller': _callerName(caller),
            })
            .catchError((Object _) => const <String, dynamic>{}),
      );
      return;
    }
    final review = _activeReview;
    if (review != null && review.caller == caller) review._expire();
  }

  Future<void> close() async {
    if (_closed.value) return;
    _closed.value = true;
    if (!_cancelled.isCompleted) _cancelled.complete();
    _activeReview?._expire();
    _reviewingCaller.value = null;
    _cache.clear();
    if (_daemon == null) await _closeChannel();
  }

  Future<void> _closeChannel() async {
    final channel = _channel;
    _channel = null;
    try {
      await channel?.close();
    } on Object {
      /* The SSH session may already have closed. */
    }
  }
}
