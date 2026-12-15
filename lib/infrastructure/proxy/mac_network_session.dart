import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../../domain/proxy/system_proxy.dart';

/// The elevated macOS helper owns the system proxy snapshot. The adapter
/// keeps its existing, independent control socket and shutdown protocol.
class MacNetworkSession {
  MacNetworkSession(this._launch, this._token);

  final Future<Process> Function(List<String>) _launch;
  final String _token;
  Socket? _socket;
  StreamIterator<String>? _lines;
  bool _sent = false;
  bool _started = false;
  Future<void>? _applying;

  /// Return the upstream for route planning without changing macOS preferences.
  Future<String> prepare(Map<String, Object> ports) async {
    final dir = await Directory.systemTemp.createTemp('ps-net-');
    final address = InternetAddress(
      '${dir.path}/control',
      type: InternetAddressType.unix,
    );
    ServerSocket? listener;
    try {
      listener = await ServerSocket.bind(address, 0);
      final process = await _launch(['mac-network', address.address, _token]);
      process.stdout.drain<void>().ignore();
      process.stderr.drain<void>().ignore();
      // Ownership transfers to this session until restore or handshake failure.
      // ignore: close_sinks
      final connected = await Future.any<Socket?>([
        listener.first,
        process.exitCode.then<Socket?>((_) => null),
      ]).timeout(const Duration(seconds: 75), onTimeout: () => null);
      if (connected == null) return 'proxy_permission';
      _socket = connected;
      connected.done.ignore();
      _lines = StreamIterator(
        connected
            .cast<List<int>>()
            .transform(utf8.decoder)
            .transform(const LineSplitter()),
      );
      if (await _read() != _token) return 'proxy_permission';
      connected.writeln(jsonEncode(ports));
      _sent = true;
      return await _read();
    } on Exception {
      // In particular a timed-out moveNext is still pending. Do not consume
      // its delayed reply as a restore acknowledgement. EOF triggers rollback.
      await _close();
      return 'proxy_failed';
    } finally {
      await listener?.close();
      await dir.delete(recursive: true);
      if (!_sent) await _close();
    }
  }

  Future<String> _read() async {
    final lines = _lines;
    if (lines == null ||
        !await lines.moveNext().timeout(const Duration(seconds: 10))) {
      throw const SystemProxyException('自动设置系统代理失败，请检查系统设置或取消自动设置');
    }
    return lines.current;
  }

  Future<void> startAdapter(List<String> args) async {
    final socket = _socket;
    if (socket == null || !_sent || _started) {
      throw const SystemProxyException('无法启动虚拟网卡');
    }
    _started = true;
    socket.writeln('tun ${jsonEncode(args)}');
    await socket.flush();
  }

  /// Only publish the local listener after the adapter's route and DNS checks.
  Future<void> applyProxy() => _applying ??= _applyProxy();

  Future<void> _applyProxy() async {
    final socket = _socket;
    if (!_started || socket == null) {
      throw const SystemProxyException('自动设置系统代理失败，请检查系统设置或取消自动设置');
    }
    final String status;
    try {
      socket.writeln('apply');
      status = await _read();
    } on Object {
      // A late reply must not be treated as a restore acknowledgement.
      await _close();
      throw const SystemProxyException('自动设置系统代理失败，请检查系统设置或取消自动设置');
    }
    if (status != 'applied') {
      throw SystemProxyException(switch (status) {
        'proxy_changed' => '原系统代理在启动期间发生变化，请重试启动虚拟网卡',
        'proxy_inactive' => '系统代理未生效，请检查其他代理软件是否开启了系统代理守卫',
        _ => '自动设置系统代理失败，请检查系统设置或取消自动设置',
      });
    }
  }

  /// On an unexpected disconnect the GUI must check the actual network
  /// settings before closing its local proxy listener.
  Future<bool> restore() async {
    if (!_sent) return true;
    // A listener failure may trigger cleanup while configd is still publishing.
    await _applying?.catchError((Object _) {});
    final socket = _socket;
    if (socket == null) return false;
    final String response;
    try {
      socket.writeln('restore');
      response = await _read();
    } on Object {
      // An already closed socket can also throw StateError on write.
      await _close();
      return false;
    }
    if (response != 'restored') {
      throw const SystemProxyException('恢复系统代理失败，请重试停止代理');
    }
    _sent = false;
    await _close();
    return true;
  }

  Future<void> _close() async {
    _socket?.destroy();
    _socket = null;
    await _lines?.cancel();
    _lines = null;
  }
}
