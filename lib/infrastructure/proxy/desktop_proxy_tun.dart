import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:path/path.dart' as path;

import '../../domain/entities/proxy_config.dart';
import '../../domain/proxy/proxy_tun.dart';
import '../../domain/proxy/system_proxy.dart';
import 'desktop_tun_plan.dart';

/// The GUI stays unprivileged. Only the helper that owns the TUN
/// adapter and DNS policies is elevated, after the HTTP CONNECT listener starts.
class DesktopProxyTun implements ProxyTun {
  const DesktopProxyTun();

  static ProxyTun? forCurrentPlatform() =>
      Platform.isWindows || Platform.isMacOS || Platform.isLinux
      ? const DesktopProxyTun()
      : null;

  static String get _helperName =>
      Platform.isWindows ? 'pagashell-tun-helper.exe' : 'pagashell-tun-helper';

  String get _bundledHelper {
    final executableDir = path.dirname(Platform.resolvedExecutable);
    return Platform.isMacOS
        ? path.join(path.dirname(executableDir), 'Helpers', _helperName)
        : path.join(executableDir, 'virtual_adapter', _helperName);
  }

  Future<({ProxyTunInstallation state, String? executable})>
  _installation() async {
    if (!File(_bundledHelper).existsSync() ||
        (Platform.isWindows &&
            !File(path.join(path.dirname(_bundledHelper), 'wintun.dll'))
                .existsSync())) {
      return (state: ProxyTunInstallation.unavailable, executable: null);
    }
    try {
      final result = await Process.run(_bundledHelper, const [
        'installation-status',
      ]).timeout(const Duration(seconds: 5));
      final data = result.exitCode == 0
          ? jsonDecode(result.stdout as String)
          : null;
      if (data is Map<String, dynamic>) {
        final state = ProxyTunInstallation.values.byName(
          data['state'] as String,
        );
        final executable = data['path'] as String?;
        if (state != ProxyTunInstallation.installed ||
            (executable != null &&
                path.isAbsolute(executable) &&
                path.basename(executable) == _helperName)) {
          return (state: state, executable: executable);
        }
      }
    } on Object {
      // A missing or incompatible component cannot be started as administrator.
    }
    return (state: ProxyTunInstallation.unavailable, executable: null);
  }

  @override
  Future<ProxyTunInstallation> inspectInstallation() async =>
      (await _installation()).state;

  @override
  Future<void> install() =>
      _changeInstallation('install', ProxyTunInstallation.installed);

  @override
  Future<void> uninstall() =>
      _changeInstallation('uninstall', ProxyTunInstallation.notInstalled);

  static const int _windowsElevationCancelledExitCode = 1223;
  static const int _windowsElevationFailedExitCode = 1224;

  @visibleForTesting
  static String get windowsElevateScript => _elevate;

  @visibleForTesting
  static String installationFailureMessage(
    String action, {
    required int? exitCode,
    String stderr = '',
    bool? isWindows,
    bool? isMacOS,
    bool? isLinux,
  }) {
    final windows = isWindows ?? Platform.isWindows;
    final macOS = isMacOS ?? Platform.isMacOS;
    final linux = isLinux ?? Platform.isLinux;
    final isInstall = action == 'install';
    final authorizationIncomplete = switch (exitCode) {
      null => true,
      _windowsElevationCancelledExitCode ||
      _windowsElevationFailedExitCode when windows => true,
      126 || 127 when linux => true,
      final code when macOS && code != 0 =>
        stderr.contains('(-128)') ||
            stderr.toLowerCase().contains('user canceled'),
      _ => false,
    };
    if (authorizationIncomplete) {
      return isInstall ? '虚拟网卡安装未完成，请确认管理员授权后重试' : '虚拟网卡卸载未完成，请确认管理员授权后重试';
    }
    return isInstall ? '虚拟网卡安装失败，请检查系统权限或安全软件后重试' : '虚拟网卡卸载失败，请检查是否有程序占用后重试';
  }

  Future<void> _changeInstallation(
    String action,
    ProxyTunInstallation expected,
  ) async {
    if (await inspectInstallation() == ProxyTunInstallation.unavailable) {
      throw const SystemProxyException('当前构建缺少虚拟网卡组件');
    }
    int? exitCode;
    var stderrText = '';
    try {
      final process = await _launch(_bundledHelper, [
        action,
      ], waitForExit: true);
      final stdoutDone = process.stdout.drain<void>();
      final stderrFuture = const Utf8Decoder(allowMalformed: true)
          .bind(process.stderr)
          .join();
      exitCode = await process.exitCode;
      await stdoutDone;
      stderrText = await stderrFuture;
      if (exitCode == 0 && await inspectInstallation() == expected) {
        return;
      }
    } on Object {
      // Platform prompts can be canceled or fail to run.
    }
    throw SystemProxyException(
      installationFailureMessage(
        action,
        exitCode: exitCode,
        stderr: stderrText,
      ),
    );
  }

  @override
  Future<ProxyTunLease> prepare(ProxyConfig config) async {
    final plan = DesktopTunPlan.fromConfig(
      config,
      exactDns: Platform.isWindows,
    );
    return _prepareLease(plan);
  }

  @override
  Future<ProxyTunLease> prepareGlobal(TunRoutingSpec spec) async {
    final plan = DesktopTunPlan.fromSpec(spec, exactDns: Platform.isWindows);
    return _prepareLease(plan);
  }

  Future<ProxyTunLease> _prepareLease(DesktopTunPlan plan) async {
    final installation = await _installation();
    final helper = installation.executable;
    if (installation.state != ProxyTunInstallation.installed ||
        helper == null) {
      throw SystemProxyException(switch (installation.state) {
        ProxyTunInstallation.unavailable => '当前构建缺少虚拟网卡组件',
        ProxyTunInstallation.updateRequired => '请先更新虚拟网卡组件',
        _ => '请先安装虚拟网卡组件',
      });
    }
    return DesktopTunLease(
      plan: plan,
      launch: (args) => _launch(helper, args),
      exactDns: Platform.isWindows,
    );
  }

  static Future<Process> _launch(
    String helper,
    List<String> args, {
    bool waitForExit = false,
  }) async {
    final Process process;
    if (Platform.isWindows) {
      final root = Platform.environment['SystemRoot'];
      if (root == null || root.isEmpty) {
        throw const SystemProxyException('无法启动虚拟网卡');
      }
      process = await Process.start(
        path.join(
          root,
          'System32',
          'WindowsPowerShell',
          'v1.0',
          'powershell.exe',
        ),
        [
          '-NoLogo',
          '-NoProfile',
          '-NonInteractive',
          '-EncodedCommand',
          _encodePowerShell(_elevate),
        ],
      );
      process.stdin.write(
        base64Encode(
          utf8.encode(
            jsonEncode({
              'helper': helper,
              'args': args,
              'waitForExit': waitForExit,
            }),
          ),
        ),
      );
    } else if (Platform.isMacOS) {
      process = await Process.start('/usr/bin/osascript', [
        '-e',
        _appleScript,
        helper,
        ...args,
      ]);
    } else {
      process = await Process.start('/usr/bin/pkexec', [helper, ...args]);
    }
    process.stdin.close().ignore();
    return process;
  }

  static String _encodePowerShell(String source) {
    final bytes = ByteData(source.codeUnits.length * 2);
    for (var i = 0; i < source.codeUnits.length; i++) {
      bytes.setUint16(i * 2, source.codeUnitAt(i), Endian.little);
    }
    return base64Encode(bytes.buffer.asUint8List());
  }

  static const _elevate = r'''
try {
  $request = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String([Console]::In.ReadToEnd())) | ConvertFrom-Json
  if ($request.waitForExit) {
    $child = Start-Process -FilePath $request.helper -ArgumentList $request.args -Verb RunAs -WindowStyle Hidden -PassThru -Wait -ErrorAction Stop
    exit $child.ExitCode
  }
  Start-Process -FilePath $request.helper -ArgumentList $request.args -Verb RunAs -WindowStyle Hidden -ErrorAction Stop
} catch {
  $ex = $_.Exception
  while ($null -ne $ex) {
    if ($ex -is [System.ComponentModel.Win32Exception] -and $ex.NativeErrorCode -eq 1223) {
      exit 1223
    }
    $ex = $ex.InnerException
  }
  exit 1224
}
''';

  static const _appleScript = '''
on run argv
    set commandText to quoted form of item 1 of argv
    repeat with i from 2 to count of argv
        set commandText to commandText & " " & quoted form of item i of argv
    end repeat
    do shell script commandText with administrator privileges
end run
''';
}

/// One network lease, potentially served by more than one helper process.
class DesktopTunLease implements ProxyTunLease {
  DesktopTunLease({
    required this._plan,
    required this.launch,
    this.exactDns = false,
  });

  DesktopTunPlan _plan;
  final bool exactDns;
  Map<String, List<String>> _pinned = const {};
  final Future<Process> Function(List<String>) launch;
  final _id = _token();
  final _done = Completer<void>();
  _TunHelperAttempt? _attempt;
  Completer<bool>? _stopResult;
  Completer<String>? _reconfigureResult;
  Future<void>? _restoring;
  Future<void> _reconfigureQueue = Future<void>.value();
  bool _requested = false;
  bool _stopping = false;
  bool _activationSent = false;
  bool _ready = false;
  bool _cleaned = false;

  DesktopTunPlan get plan => _plan;

  @override
  Future<void> get done => _done.future;

  @override
  Future<void> enable({required Future<void> cancelled}) async {
    if (_requested || _stopping) {
      throw const SystemProxyException('无法启动虚拟网卡');
    }
    _requested = true;
    final attempt = _attempt = _TunHelperAttempt(recovery: false);
    unawaited(_open(attempt));
    final result = await Future.any([
      attempt.result.future,
      cancelled.then((_) => 'cancelled'),
    ]).timeout(const Duration(seconds: 75), onTimeout: () => 'timeout');
    if (result != 'ready') throw SystemProxyException(_message(result));
  }

  @override
  Future<Map<String, List<String>>> prepareControlHosts(
    Iterable<String> raw,
  ) async => _pinned = await _resolveControlHosts(_plan, raw);

  Future<Map<String, List<String>>> _resolveControlHosts(
    DesktopTunPlan targetPlan,
    Iterable<String> raw,
  ) async {
    final hosts = raw
        .map(normalizeTunControlHostname)
        .where((host) => host.isNotEmpty)
        .toSet();
    if (hosts.any(targetPlan.captures)) {
      throw SystemProxyException(_message('loop'));
    }
    final ips = await Future.wait(hosts.map(_resolve));
    if (ips.any((addresses) => addresses.isEmpty) ||
        ips.expand((addresses) => addresses).toSet().length > 256) {
      throw SystemProxyException(_message('control'));
    }
    if (ips.expand((addresses) => addresses).any(targetPlan.captures)) {
      throw SystemProxyException(_message('loop'));
    }
    return Map<String, List<String>>.unmodifiable({
      for (final (index, host) in hosts.indexed)
        host: List<String>.unmodifiable(ips[index]),
    });
  }

  @override
  Future<Map<String, List<String>>> reconfigure(
    TunRoutingSpec spec, {
    required Iterable<String> controlHosts,
  }) {
    final completer = Completer<Map<String, List<String>>>();
    final run = _reconfigureQueue.then((_) async {
      try {
        final result = await _reconfigureLocked(
          spec,
          controlHosts: controlHosts,
        );
        completer.complete(result);
      } on Object catch (error, stackTrace) {
        completer.completeError(error, stackTrace);
      }
    });
    _reconfigureQueue = run.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    return completer.future;
  }

  Future<Map<String, List<String>>> _reconfigureLocked(
    TunRoutingSpec spec, {
    required Iterable<String> controlHosts,
  }) async {
    if (!_ready || _stopping || _cleaned) {
      throw const SystemProxyException('虚拟网卡未运行');
    }
    final nextPlan = DesktopTunPlan.fromSpec(spec, exactDns: exactDns);
    if (nextPlan.port != _plan.port) {
      throw const SystemProxyException('虚拟网卡运行中无法变更代理端口');
    }
    final nextPinned = await _resolveControlHosts(nextPlan, controlHosts);
    final attempt = _attempt;
    final appToken = attempt?.appToken;
    if (attempt == null ||
        attempt.socket == null ||
        appToken == null ||
        !attempt.authenticated ||
        _stopping) {
      throw const SystemProxyException('虚拟网卡未运行');
    }
    final pending = _reconfigureResult = Completer<String>();
    attempt.socket!.writeln(
      'reconfigure ${jsonEncode(_payload(appToken, nextPlan, nextPinned, restore: false))}',
    );
    final status = await pending.future.timeout(
      const Duration(seconds: 50),
      onTimeout: () => 'reconfigure-failed:timeout',
    );
    if (identical(_reconfigureResult, pending)) {
      _reconfigureResult = null;
    }
    if (status != 'reconfigured') {
      final code = status.startsWith('reconfigure-failed:')
          ? status.substring('reconfigure-failed:'.length)
          : status;
      throw SystemProxyException(_message(code));
    }
    _plan = nextPlan;
    _pinned = nextPinned;
    return nextPinned;
  }

  Map<String, Object?> _payload(
    String appToken,
    DesktopTunPlan targetPlan,
    Map<String, List<String>> pinned, {
    required bool restore,
  }) => {
    'token': appToken,
    'id': _id,
    'restore': restore,
    'global': targetPlan.global,
    'routes': targetPlan.routes,
    'exact': targetPlan.exact,
    'suffix': targetPlan.suffix,
    'port': targetPlan.port,
    'controlIps': pinned.values.expand((ips) => ips).toSet().toList(),
    'controlHosts': pinned.keys.toList(),
  };

  bool _acceptsHandshake(_TunHelperAttempt attempt) =>
      identical(_attempt, attempt) && (!_stopping || attempt.recovery);

  Future<void> _open(_TunHelperAttempt attempt) async {
    if (!_acceptsHandshake(attempt)) return;
    try {
      final listener = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      if (!_acceptsHandshake(attempt)) {
        await listener.close();
        return;
      }
      attempt.server = listener;
      final workerToken = _token();
      final appToken = _token();
      attempt.appToken = appToken;
      listener.listen(
        (socket) => _connect(attempt, socket, workerToken, appToken),
        onError: (Object _) => attempt.complete('failed'),
      );
      final process = await launch(['${listener.port}', workerToken, appToken]);
      process.stdout.drain<void>().ignore();
      process.stderr.drain<void>().ignore();
      if (!identical(_attempt, attempt)) {
        if (!attempt.authenticated) process.kill();
        return;
      }
      attempt.bootstrap = process;
      unawaited(
        process.exitCode.then((code) {
          attempt.bootstrap = null;
          if (code != 0 && !attempt.authenticated) {
            attempt.complete('permission');
          }
        }),
      );
    } on Object {
      attempt.complete('failed');
    }
  }

  void _connect(
    _TunHelperAttempt attempt,
    Socket socket,
    String workerToken,
    String appToken,
  ) {
    if (!_acceptsHandshake(attempt) || attempt.socket != null) {
      socket.destroy();
      return;
    }
    attempt.socket = socket;
    void disconnected() {
      if (!identical(_attempt, attempt) || !identical(attempt.socket, socket)) {
        return;
      }
      attempt.socket = null;
      socket.destroy();
      if (!attempt.authenticated) return;
      attempt.complete('failed');
      _completeReconfigure('reconfigure-failed:failed');
      _completeStop(_cleaned);
      _notifyDone();
    }

    socket
        .cast<List<int>>()
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen(
          (line) {
            if (!identical(_attempt, attempt) ||
                !identical(attempt.socket, socket)) {
              return;
            }
            if (attempt.authenticated) {
              _received(attempt, line);
              return;
            }
            if (!_acceptsHandshake(attempt) || line != workerToken) {
              disconnected();
              return;
            }
            attempt.authenticated = true;
            if (!attempt.recovery) _activationSent = true;
            attempt.server?.close().ignore();
            attempt.server = null;
            socket.writeln(
              jsonEncode(
                _payload(appToken, _plan, _pinned, restore: attempt.recovery),
              ),
            );
          },
          onError: (Object _) => disconnected(),
          onDone: disconnected,
          cancelOnError: true,
        );
    unawaited(
      socket.done.then<void>(
        (_) {},
        onError: (Object _) {
          disconnected();
        },
      ),
    );
  }

  void _received(_TunHelperAttempt attempt, String line) {
    if (attempt.recovery) {
      attempt.complete(line);
      return;
    }
    if (line == 'reconfigured' || line.startsWith('reconfigure-failed:')) {
      _completeReconfigure(line);
      return;
    }
    switch (line) {
      case 'ready':
        _ready = true;
        attempt.complete('ready');
      case 'rejected':
        // The helper has rejected the request before touching the network.
        _cleaned = true;
        attempt.complete('failed');
        _completeReconfigure('reconfigure-failed:failed');
        _completeStop(true);
      case 'stopped':
        _cleaned = true;
        attempt.complete('failed');
        _completeReconfigure('reconfigure-failed:failed');
        _completeStop(true);
        _notifyDone();
      case 'restore-failed':
        attempt.complete('failed');
        _completeReconfigure('reconfigure-failed:failed');
        _completeStop(false);
        _notifyDone();
      case 'driver' || 'conflict' || 'dns' || 'failed':
        attempt.complete(line);
    }
  }

  void _notifyDone() {
    if (_ready && !_stopping && !_done.isCompleted) _done.complete();
  }

  void _completeReconfigure(String status) {
    if (_reconfigureResult case final result? when !result.isCompleted) {
      result.complete(status);
    }
  }

  void _completeStop(bool restored) {
    if (_stopResult case final result? when !result.isCompleted) {
      result.complete(restored);
    }
  }

  @override
  Future<void> restore() async {
    if (_restoring case final pending?) return pending;
    final restoring = _restore();
    _restoring = restoring;
    try {
      await restoring;
    } finally {
      _restoring = null;
    }
  }

  Future<void> _restore() async {
    _stopping = true;
    _completeReconfigure('reconfigure-failed:cancelled');
    final attempt = _attempt;
    attempt?.complete('cancelled');
    final socket = attempt?.socket;
    if (!_cleaned && _activationSent && attempt != null && socket != null) {
      final stopped = _stopResult = Completer<bool>();
      socket.writeln('stop');
      final restored = await stopped.future.timeout(
        const Duration(seconds: 15),
        onTimeout: () {
          attempt.socket = null;
          socket.destroy();
          return false;
        },
      );
      _stopResult = null;
      if (!restored && attempt.socket != null) {
        throw const SystemProxyException(_restoreError);
      }
    }
    await _closeAttempt();
    if (_activationSent && !_cleaned) {
      final recovery = _attempt = _TunHelperAttempt(recovery: true);
      unawaited(_open(recovery));
      final result = await recovery.result.future.timeout(
        const Duration(seconds: 42),
        onTimeout: () => 'timeout',
      );
      await _closeAttempt();
      if (result != 'stopped') throw const SystemProxyException(_restoreError);
      _cleaned = true;
    }
    if (!_done.isCompleted) _done.complete();
  }

  Future<void> _closeAttempt() async {
    final attempt = _attempt;
    _attempt = null;
    if (attempt == null) return;
    if (!attempt.authenticated) attempt.bootstrap?.kill();
    attempt.socket?.destroy();
    await attempt.server?.close();
  }

  static Future<List<String>> _resolve(String host) async {
    if (InternetAddress.tryParse(host) case final address?) {
      return [address.address];
    }
    try {
      return [
        for (final address in await InternetAddress.lookup(
          host,
        ).timeout(const Duration(seconds: 2)))
          address.address,
      ];
    } on Object {
      return [];
    }
  }

  static String _token() {
    final random = Random.secure();
    return List.generate(
      24,
      (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
  }

  static const _restoreError = '恢复虚拟网卡路由或 DNS 失败，请重试停止代理';
  static String _message(String code) => switch (code) {
    'driver' => '无法加载虚拟网卡驱动，请检查安装包',
    'control' => '无法确定网关或上游代理的原网络出口，虚拟网卡未启用',
    'conflict' => '虚拟网卡与现有路由或 DNS 策略冲突，请检查 VPN 或其他虚拟网卡',
    'dns' => '虚拟网卡的分域 DNS 验证失败，已尝试恢复原网络设置',
    'loop' => '虚拟网卡规则覆盖了网关或上游代理地址，请缩小范围',
    'permission' => '虚拟网卡需要管理员授权，授权后请重试',
    'cancelled' => '连接已取消',
    'timeout' => '等待虚拟网卡就绪超时',
    _ => '无法启动虚拟网卡',
  };
}

class _TunHelperAttempt {
  _TunHelperAttempt({required this.recovery});

  final bool recovery;
  final result = Completer<String>();
  ServerSocket? server;
  Socket? socket;
  Process? bootstrap;
  String? appToken;
  bool authenticated = false;

  void complete(String status) {
    if (!result.isCompleted) result.complete(status);
  }
}
