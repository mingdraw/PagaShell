import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:get/get.dart';

import '../../domain/ai/agent_diff.dart';
import '../../domain/ssh/agent_ops.dart';
import '../session/session.dart';
import '../session/session_controller.dart';
import 'remote_code_schema.dart';
import 'ssh_ops_tools.dart';

part 'remote_code_files.dart';
part 'remote_code_query.dart';
part 'remote_code_bash.dart';

typedef CodeJson = Map<String, Object?>;
typedef _Args = Map<String, dynamic>;

/// The Agent inserts the normal review cards. The MCP executor enables writes
/// only while its access mode permits them.
typedef ReviewCodeWrite = Future<RemoteWriteResult> Function(
  RemoteCodeChange change,
  Future<RemoteWriteResult> Function() commit,
);
typedef ReviewCodeBash = Future<SshExecCollectedResult> Function(
  String command,
  String script,
  List<String> arguments,
  String purpose,
  int timeout,
  bool Function() allowed,
);

class const RemoteCodeFailure(final String code) implements Exception;

class _CacheItem(
  final Session session,
  final Object data,
  final int cost,
  final Duration at,
);

/// Bounded, connection-scoped memory. No workspace mirror or disk cache.
class RemoteCodeTools(final RxBool enabled, final SessionController _sessions)
    extends GetxController {
  final _elapsed = Stopwatch()..start();
  static const _capacity = 12 * 1024 * 1024;
  static const _fresh = Duration(seconds: 5);
  static const _lifetime = Duration(minutes: 2);
  Timer? _expiry;
  final _cache = <(String, String), _CacheItem>{};
  final _active = <SshExecHandle, (Session, bool)>{};
  final _workers = <Worker>[];
  int _cost = 0, _revision = 0, _generation = 0;

  @override
  void onInit() {
    super.onInit();
    _workers.add(ever(enabled, (_) => _reset()));
    _workers.add(
      ever(_sessions.sessions, (_) {
        _purge((item) => !_connected(item.session));
        _cancelWhere((target, _) => !_connected(target));
      }),
    );
  }

  bool _connected(Session target) =>
      isReadySshSession(_sessions.boundSession(target));

  void _cancelWhere(bool Function(Session, bool) where) {
    for (final handle in _active.keys.toList()) {
      final entry = _active[handle];
      if (entry != null && where(entry.$1, entry.$2)) {
        _cancel(handle);
      }
    }
  }

  void _cancel(SshExecHandle handle) {
    if (_active.remove(handle) != null) {
      unawaited(handle.cancel().catchError((Object _) {}));
    }
  }

  void revokeMcp() {
    _clear();
    _cancelWhere((_, mcp) => mcp);
  }

  void _reset() {
    _generation++;
    _clear();
    _cancelWhere((_, _) => true);
  }

  @override
  void onClose() {
    for (final worker in _workers) {
      worker.dispose();
    }
    _reset();
    super.onClose();
  }

  void _purge(bool Function(_CacheItem) remove) {
    _cache.removeWhere((_, item) {
      if (!remove(item)) return false;
      _cost -= item.cost;
      return true;
    });
    if (_cache.isEmpty) {
      _expiry?.cancel();
      _expiry = null;
    }
  }

  void _clear() {
    _expiry?.cancel();
    _expiry = null;
    _cache.clear();
    _cost = 0;
    _revision++;
  }

  void _expireIdleEntries() {
    _expiry = null;
    final now = _elapsed.elapsed;
    _purge((entry) => now - entry.at >= _lifetime);
    if (_cache.isNotEmpty) {
      final next = _cache.values
          .map((entry) => entry.at)
          .reduce((a, b) => a < b ? a : b);
      _expiry = Timer(next + _lifetime - now, _expireIdleEntries);
    }
  }

  // Different sessions can point to the same working tree. Invalidate all
  // snapshots on writes, but keep completed build logs for independent paging.
  void invalidate() {
    _purge((entry) => entry.data is! _BuildLog);
    _revision++;
  }

  _CacheItem? _lookup(Session target, String key) {
    final id = (target.id, key);
    final entry = _cache.remove(id);
    if (entry == null) return null;
    if (!_connected(entry.session) ||
        _elapsed.elapsed - entry.at >= _lifetime) {
      _cost -= entry.cost;
      return null;
    }
    _cache[id] = entry;
    return entry;
  }

  void _store(Session target, String key, Object value, int cost, int version) {
    if (version != _revision ||
        !enabled.value ||
        !_connected(target) ||
        cost > _capacity) {
      return;
    }
    final id = (target.id, key);
    _cost -= _cache.remove(id)?.cost ?? 0;
    while (_cache.isNotEmpty &&
        (_cost + cost > _capacity || _cache.length >= 96)) {
      _cost -= _cache.remove(_cache.keys.first)!.cost;
    }
    _cache[id] = _CacheItem(target, value, cost, _elapsed.elapsed);
    _cost += cost;
    _expiry ??= Timer(_lifetime, _expireIdleEntries);
  }

  Future<CodeJson> run(
    RemoteCodeTool tool,
    Map<String, dynamic> arguments,
    Session target, {
    required bool mcp,
    required bool Function() authorized,
    ReviewCodeWrite? reviewWrite,
    ReviewCodeBash? reviewBash,
    void Function(void Function()? cancel)? onCancel,
  }) async {
    final generation = _generation;
    bool live() =>
        enabled.value &&
        !isClosed &&
        generation == _generation &&
        authorized() &&
        _connected(target);
    void check() {
      if (!live()) throw const RemoteCodeFailure('disabled_or_disconnected');
    }

    CodeJson result(CodeJson data) => {'session_id': target.id, ...data};
    try {
      check();
      if (!tool.spec.acceptsFields(arguments, mcp: mcp) ||
          arguments.containsKey('session_id') &&
              arguments['session_id'] != target.id ||
          arguments['purpose'] is String &&
              (arguments['purpose'] as String).trim().isEmpty) {
        throw const RemoteCodeFailure('invalid_arguments');
      }
      if (!mcp &&
          ((tool == RemoteCodeTool.replace && reviewWrite == null) ||
              (tool == RemoteCodeTool.bash && reviewBash == null))) {
        throw const RemoteCodeFailure('approval_required');
      }
      if (!tool.spec.acceptsCombination(arguments)) {
        throw RemoteCodeFailure(switch (tool) {
          RemoteCodeTool.read => 'supply_path_or_files',
          RemoteCodeTool.bash when arguments.containsKey('output_id') =>
            'separate_command_and_output',
          RemoteCodeTool.bash => 'supply_cwd_and_command_or_output_id',
          _ => 'invalid_arguments',
        });
      }
      final data = await switch (tool) {
        RemoteCodeTool.read => _read(arguments, target, check),
        RemoteCodeTool.search || RemoteCodeTool.find => _query(
          tool,
          arguments,
          target,
          check,
          onCancel,
          mcp,
        ),
        RemoteCodeTool.replace => _replace(
          arguments,
          target,
          check,
          reviewWrite,
        ),
        RemoteCodeTool.bash => _bash(arguments, target, live, reviewBash, mcp),
      };
      if (!tool.writes) check();
      return result(data);
    } on RemoteCodeFailure catch (error) {
      return result({'error': error.code});
    } on RemoteFileOpsException catch (error) {
      return result({'error': error.error.name});
    } on TimeoutException {
      return result({'error': tool.writes ? 'outcome_unknown' : 'timeout'});
    } on Object {
      return result({'error': 'operation_failed'});
    }
  }
}

final _protectedPath = RegExp(
  r'^(?:/proc|/dev|/sys)(?:/|$)|(?:^|/)(?:\.git|\.svn|\.hg|\.git-credentials|\.ssh|\.gnupg|\.aws|\.kube|\.docker|shadow-?|gshadow-?|master\.passwd|\.my\.cnf|\.?pgpass|\.netrc|\.npmrc|\.pypirc|credentials|secrets?|login\.keychain-db|\.env(?:\.[^/]*)?|(?:id_rsa|id_ed25519|ssh_host_)[^/]*|[^/]*\.(?:key|pem|p12|pfx|kdbx|jks))(?:/|$)|\.pagashell\.',
  caseSensitive: false,
);

String _path(Object? raw, {bool directory = false}) {
  if (raw is! String ||
      !isValidAgentPath(raw, directory: directory) ||
      _protectedPath.hasMatch(raw) ||
      containsSensitiveOutput(raw)) {
    throw const RemoteCodeFailure('invalid_or_protected_path');
  }
  return raw;
}
