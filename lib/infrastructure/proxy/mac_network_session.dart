import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../../domain/proxy/system_proxy.dart';

/// One connection owns the in-memory proxy snapshot. The adapter has its
/// own connection, so either feature can be stopped or restarted independently.
class MacNetworkSession {
  MacNetworkSession(this._connect);

  final Future<Socket> Function() _connect;
  Socket? _socket;
  StreamIterator<String>? _lines;
  bool _sent = false;
  Future<void>? _applying;

  /// Return the upstream for route planning without changing macOS preferences.
  Future<String> prepare(
    Map<String, Object> ports, {
    required bool withTun,
  }) async {
    // The session owns the socket until restore or a failed handshake.
    // ignore: close_sinks
    final connected = await _connect();
    try {
      _socket = connected;
      connected.done.ignore();
      _lines = StreamIterator(
        connected
            .cast<List<int>>()
            .transform(utf8.decoder)
            .transform(const LineSplitter()),
      );
      connected.writeln(
        jsonEncode({
          'proxy': {...ports, 'withTun': withTun},
        }),
      );
      final response = await _read();
      _sent = response.startsWith('{');
      return response;
    } on Object {
      throw const SystemProxyException('无法连接网络助手，请检查系统后台项目权限或重新安装网络助手');
    } finally {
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

  /// Combined startup defers publication until the adapter is ready.
  Future<void> applyProxy() => _applying ??= _applyProxy();

  Future<void> _applyProxy() async {
    final socket = _socket;
    if (!_sent || socket == null) {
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
        'proxy_changed' => '原系统代理在启动期间发生变化，请重试启动代理',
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
