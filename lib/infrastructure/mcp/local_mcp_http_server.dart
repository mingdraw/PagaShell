import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import '../../domain/mcp/mcp_models.dart';
import '../../domain/mcp/mcp_server_transport.dart';

/// 基于 `dart:io` 的纯本地 MCP Streamable HTTP 服务端实现。
///
/// 仅绑定 `127.0.0.1` 回环地址，强制校验 `Host`/`Origin` 防 DNS Rebinding，
/// 并使用常量时间比较校验 `Authorization: Bearer <token>`。
class LocalMcpServerFactory implements McpServerFactory {
  HttpServer? _server;
  final _routes = <_LocalMcpServerHandle>{};
  Future<void> _pending = Future<void>.value();

  Future<T> _serialize<T>(Future<T> Function() action) {
    final result = _pending.then((_) => action());
    _pending = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }

  Future<HttpServer> _bind(int port) async {
    try {
      return await HttpServer.bind(
        InternetAddress.loopbackIPv4,
        port,
        shared: false,
      );
    } on SocketException {
      throw const McpServerException('MCP 服务端口已被占用或无权监听，请更换端口后重试');
    } on Object {
      throw const McpServerException('无法启动本地 MCP 服务，请检查端口设置后重试');
    }
  }

  void _listen(HttpServer server) {
    _server = server;
    server.listen(
      (request) => unawaited(_handleRequest(server, request)),
      onError: (Object _, StackTrace _) {},
    );
  }

  void _checkToken(String token, [_LocalMcpServerHandle? current]) {
    if (token.isEmpty ||
        _routes.any((r) => !r._closed && r != current && r._token == token)) {
      throw const McpServerException('MCP 令牌无效或重复，请重置令牌');
    }
  }

  @override
  Future<McpServerHandle> start({
    required int port,
    required String token,
    required McpServerDelegate delegate,
  }) => _serialize(() async {
    _checkToken(token);
    if (_server == null) {
      _listen(await _bind(port));
    } else if (port != _server!.port) {
      throw const McpServerException('MCP 端口已变更，请重试');
    }
    final route = _LocalMcpServerHandle(this, token, delegate);
    _routes.add(route);
    return route;
  });

  @override
  Future<void> changePort(int port, Future<void> Function() save) => _serialize(
    () async {
      final previous = _server;
      if (previous == null || previous.port == port) return save();
      final next = await _bind(port);
      try {
        await save();
      } on Object {
        await next.close(force: true);
        rethrow;
      }
      _listen(next);
      await Future.wait([for (final route in _routes) route._clearSessions()]);
      await previous.close(force: true);
    },
  );

  Future<void> _remove(_LocalMcpServerHandle route) => _serialize(() async {
    _routes.remove(route);
    if (_routes.isEmpty) {
      final server = _server;
      _server = null;
      await server?.close(force: true);
    }
  });
}

class _McpSession implements McpToolSession {
  _McpSession({required this.id, required this.protocolVersion})
    : lastActiveAt = DateTime.now();

  final String id;
  final String protocolVersion;
  DateTime lastActiveAt;
  final Set<_SseListener> sseListeners = {};
  final _onClose = <void Function()>{};
  bool _active = true;

  @override
  bool get active => _active;

  @override
  void Function() onClose(void Function() listener) {
    if (!_active) {
      listener();
      return () {};
    }
    _onClose.add(listener);
    return () => _onClose.remove(listener);
  }

  void end() {
    _active = false;
    for (final listener in _onClose.toList()) {
      listener();
    }
    _onClose.clear();
  }
}

class _SseListener {
  _SseListener(this.response, this.keepalive);

  static const _closeTimeout = Duration(seconds: 2);

  final HttpResponse response;
  final Timer keepalive;
  bool closed = false;
  Future<void> _pending = Future<void>.value();
  Future<void>? _closing;

  Future<bool> send(List<int> bytes) {
    if (closed) return Future<bool>.value(false);
    final task = _pending.then((_) async {
      if (closed) return false;
      try {
        response.add(bytes);
        await response.flush();
        return true;
      } on Object {
        return false;
      }
    });
    _pending = task.then<void>((_) {});
    return task;
  }

  Future<void> close() {
    if (_closing case final pending?) return pending;
    closed = true;
    keepalive.cancel();
    final task = _doClose();
    _closing = task;
    return task;
  }

  Future<void> _doClose() async {
    try {
      await _pending.timeout(_closeTimeout);
    } on Object {
      // 忽略超时的挂起刷新。
    }
    try {
      await response.close().timeout(_closeTimeout);
    } on Object {
      // 忽略已断开的连接关闭错误。
    }
  }
}

class _LocalMcpServerHandle implements McpServerHandle {
  _LocalMcpServerHandle(this._owner, this._token, this._delegate);

  static const _sessionIdleTtl = Duration(hours: 24);

  final LocalMcpServerFactory _owner;
  final McpServerDelegate _delegate;
  String _token;
  bool _closed = false;
  Future<void>? _closing;
  int _generation = 0;
  int _inFlightCalls = 0;
  final Map<String, _McpSession> _sessions = {};
  final _sessionCountController = StreamController<int>.broadcast();

  @override
  int get port => _owner._server!.port;

  @override
  int get activeSessionCount => _sessions.length;

  @override
  Stream<int> get activeSessionCountStream => _sessionCountController.stream;

  @override
  void updateToken(String token) {
    if (_closed || token == _token) return;
    _owner._checkToken(token, this);
    _token = token;
    _generation++;
    _delegate.invalidatePendingCodeRequests();
    for (final session in _sessions.values) {
      for (final listener in session.sseListeners.toList()) {
        unawaited(listener.close());
      }
    }
  }

  @override
  void notifyToolsListChanged() {
    if (_closed) return;
    final payload =
        'event: message\ndata: ${jsonEncode({'jsonrpc': '2.0', 'method': 'notifications/tools/list_changed'})}\n\n';
    final bytes = utf8.encode(payload);
    for (final session in _sessions.values.toList()) {
      for (final listener in session.sseListeners.toList()) {
        if (listener.closed) continue;
        unawaited(
          listener.send(bytes).then((ok) {
            if (!ok && !listener.closed) {
              session.sseListeners.remove(listener);
              unawaited(listener.close());
            }
          }),
        );
      }
    }
  }

  @override
  Future<void> close() {
    if (_closing case final pending?) return pending;
    _closed = true;
    final task = _doClose();
    _closing = task;
    return task;
  }

  Future<void> _doClose() async {
    await _clearSessions();
    await _owner._remove(this);
    await _sessionCountController.close();
  }

  Future<void> _clearSessions() async {
    _generation++;
    _delegate.invalidatePendingCodeRequests();
    final listeners = <_SseListener>[
      for (final session in _sessions.values) ...session.sseListeners,
    ];
    for (final session in _sessions.values) {
      session.end();
    }
    _sessions.clear();
    _emitSessionCount();
    await Future.wait(listeners.map((listener) => listener.close()));
  }

  void _emitSessionCount() {
    if (!_sessionCountController.isClosed) {
      _sessionCountController.add(_sessions.length);
    }
  }

  void _evictExpiredSessions() {
    final now = DateTime.now();
    final expired = _sessions.values
        .where(
          (session) =>
              session.sseListeners.isEmpty &&
              now.difference(session.lastActiveAt) > _sessionIdleTtl,
        )
        .map((session) => session.id)
        .toList();
    if (expired.isEmpty) return;
    for (final id in expired) {
      _sessions.remove(id)?.end();
    }
    _emitSessionCount();
  }
}

extension _McpRouter on LocalMcpServerFactory {
  Future<void> _handleRequest(HttpServer server, HttpRequest request) async {
    final response = request.response;
    response.headers.set('Cache-Control', 'no-store');
    response.headers.set('X-Content-Type-Options', 'nosniff');

    try {
      final path = request.uri.path;
      if (path != McpServerConfig.mcpPath &&
          path != '${McpServerConfig.mcpPath}/') {
        await _sendJson(response, HttpStatus.notFound, {
          'error': 'Not Found',
        }, closeConnection: true);
        return;
      }

      if (!identical(server, _server) ||
          !_isAllowedHost(
            request.headers.value(HttpHeaders.hostHeader),
            server.port,
          ) ||
          !_isAllowedOrigin(request.headers.value('origin'))) {
        await _sendJson(response, HttpStatus.forbidden, {
          'jsonrpc': '2.0',
          'error': {
            'code': -32003,
            'message': 'Forbidden: non-loopback Host or Origin header.',
          },
          'id': null,
        }, closeConnection: true);
        return;
      }

      final route = _authorize(
        request.headers.value(HttpHeaders.authorizationHeader),
      );
      if (route == null) {
        response.headers.set(
          HttpHeaders.wwwAuthenticateHeader,
          'Bearer realm="PagaShell MCP"',
        );
        await _sendJson(response, HttpStatus.unauthorized, {
          'jsonrpc': '2.0',
          'error': {
            'code': -32001,
            'message': 'Unauthorized: valid Bearer token required.',
          },
          'id': null,
        }, closeConnection: true);
        return;
      }

      route._evictExpiredSessions();

      switch (request.method.toUpperCase()) {
        case 'POST':
          await route._handlePost(request);
        case 'GET':
          await route._handleGetSse(request);
        case 'DELETE':
          await route._handleDelete(request);
        default:
          response.headers.set(HttpHeaders.allowHeader, 'POST, GET, DELETE');
          await _sendJson(response, HttpStatus.methodNotAllowed, {
            'error': 'Method Not Allowed',
          }, closeConnection: true);
      }
    } on Object {
      try {
        await _sendJson(response, HttpStatus.internalServerError, {
          'jsonrpc': '2.0',
          'error': {'code': -32603, 'message': 'Internal server error.'},
          'id': null,
        }, closeConnection: true);
      } on Object {
        // 响应头已发送或客户端已断开。
      }
    }
  }

  bool _isAllowedHost(String? hostHeader, int port) {
    if (hostHeader == null || hostHeader.trim().isEmpty) return true;
    final normalized = hostHeader.trim().toLowerCase();
    return normalized == '127.0.0.1' ||
        normalized == 'localhost' ||
        normalized == '127.0.0.1:$port' ||
        normalized == 'localhost:$port';
  }

  bool _isAllowedOrigin(String? originHeader) {
    if (originHeader == null || originHeader.trim().isEmpty) return true;
    final uri = Uri.tryParse(originHeader.trim());
    if (uri == null || !uri.hasAuthority) return false;
    final scheme = uri.scheme.toLowerCase();
    final host = uri.host.toLowerCase();
    return (scheme == 'http' || scheme == 'https') &&
        (host == '127.0.0.1' || host == 'localhost');
  }

  _LocalMcpServerHandle? _authorize(String? authHeader) {
    if (authHeader == null) return null;
    final parts = authHeader.trim().split(RegExp(r'\s+'));
    if (parts.length != 2 || parts[0].toLowerCase() != 'bearer') return null;
    _LocalMcpServerHandle? match;
    for (final route in _routes) {
      if (_constantTimeEquals(parts[1], route._token) && !route._closed) {
        match = route;
      }
    }
    return match;
  }

  static bool _constantTimeEquals(String a, String b) {
    final aBytes = utf8.encode(a);
    final bBytes = utf8.encode(b);
    final maxLen = aBytes.length > bBytes.length
        ? aBytes.length
        : bBytes.length;
    var diff = aBytes.length ^ bBytes.length;
    for (var i = 0; i < maxLen; i++) {
      final left = i < aBytes.length ? aBytes[i] : 0;
      final right = i < bBytes.length ? bBytes[i] : 0;
      diff |= left ^ right;
    }
    return diff == 0 && bBytes.isNotEmpty;
  }
}

extension _McpRequests on _LocalMcpServerHandle {
  static const supportedProtocolVersions = [
    '2025-06-18',
    '2025-03-26',
    '2024-11-05',
  ];
  static const _maxBodyBytes = 4 * 1024 * 1024;
  static const _maxOverflowDrainBytes = 256 * 1024;
  static const _maxSessions = 32;
  static const _maxConcurrentCalls = 8;
  static const _sseKeepaliveInterval = Duration(seconds: 25);

  Future<void> _handlePost(HttpRequest request) async {
    final response = request.response;
    final generation = _generation;
    Future<void> revoked() => _sendJson(response, HttpStatus.unauthorized, {
      'error': 'MCP authorization changed.',
    }, closeConnection: true);
    final bytes = await _readBodyBounded(request);
    if (_closed || generation != _generation) return revoked();
    if (bytes == null) {
      await _sendJson(response, HttpStatus.requestEntityTooLarge, {
        'jsonrpc': '2.0',
        'error': {'code': -32600, 'message': 'Request body exceeds 4 MiB.'},
        'id': null,
      }, closeConnection: true);
      return;
    }

    Object? decoded;
    try {
      decoded = jsonDecode(utf8.decode(bytes));
    } on Object {
      await _sendJson(response, HttpStatus.badRequest, {
        'jsonrpc': '2.0',
        'error': {'code': -32700, 'message': 'Parse error: invalid JSON.'},
        'id': null,
      });
      return;
    }

    final sessionIdHeader = request.headers.value('mcp-session-id')?.trim();
    final isBatch = decoded is List<dynamic>;
    final messages = isBatch
        ? decoded
        : decoded is Map<String, dynamic>
        ? <dynamic>[decoded]
        : null;
    if (messages == null || messages.isEmpty) {
      await _sendJson(response, HttpStatus.badRequest, {
        'jsonrpc': '2.0',
        'error': {'code': -32600, 'message': 'Invalid Request.'},
        'id': null,
      });
      return;
    }

    _McpSession? activeSession;
    if (sessionIdHeader != null && sessionIdHeader.isNotEmpty) {
      activeSession = _sessions[sessionIdHeader];
      if (activeSession == null) {
        await _sendJson(response, HttpStatus.notFound, {
          'jsonrpc': '2.0',
          'error': {
            'code': -32000,
            'message': 'Unknown or expired MCP session. Re-initialize.',
          },
          'id': null,
        });
        return;
      }
      activeSession.lastActiveAt = DateTime.now();
    }

    String? createdSessionId;
    final responses = <Map<String, Object?>>[];
    for (final raw in messages) {
      if (raw is! Map<String, dynamic>) {
        responses.add(_rpcError(null, -32600, 'Invalid Request.'));
        continue;
      }
      final outcome = await _dispatchJsonRpc(raw, activeSession);
      if (_closed || generation != _generation) return revoked();
      if (activeSession?.active == false) {
        return _sendJson(response, HttpStatus.notFound, {
          'error': 'Unknown or expired MCP session.',
        }, closeConnection: true);
      }
      if (outcome.createdSessionId != null) {
        createdSessionId = outcome.createdSessionId;
        activeSession ??= _sessions[createdSessionId];
      }
      if (outcome.payload != null) {
        responses.add(outcome.payload!);
      }
    }

    final effectiveSessionId = createdSessionId ?? activeSession?.id;
    if (effectiveSessionId != null) {
      response.headers.set('MCP-Session-Id', effectiveSessionId);
    }

    if (responses.isEmpty) {
      response.statusCode = HttpStatus.accepted;
      await response.close();
      return;
    }

    await _sendJson(
      response,
      HttpStatus.ok,
      isBatch ? responses : responses.single,
    );
  }

  Future<void> _handleGetSse(HttpRequest request) async {
    final response = request.response;
    final accept = request.headers.value(HttpHeaders.acceptHeader) ?? '';
    if (!accept.toLowerCase().contains('text/event-stream')) {
      response.headers.set(HttpHeaders.allowHeader, 'POST, GET, DELETE');
      await _sendJson(response, HttpStatus.methodNotAllowed, {
        'error': 'Accept: text/event-stream required for GET /mcp.',
      });
      return;
    }
    final sessionId = request.headers.value('mcp-session-id')?.trim();
    if (sessionId == null || sessionId.isEmpty) {
      await _sendJson(response, HttpStatus.badRequest, {
        'error': 'Missing MCP-Session-Id header.',
      });
      return;
    }
    final session = _sessions[sessionId];
    if (session == null) {
      await _sendJson(response, HttpStatus.notFound, {
        'error': 'Unknown or expired MCP session.',
      });
      return;
    }
    session.lastActiveAt = DateTime.now();
    response.statusCode = HttpStatus.ok;
    response.bufferOutput = false;
    response.headers.set(
      HttpHeaders.contentTypeHeader,
      'text/event-stream; charset=utf-8',
    );
    response.headers.set(HttpHeaders.cacheControlHeader, 'no-cache');
    response.headers.set(HttpHeaders.connectionHeader, 'keep-alive');
    response.headers.set('MCP-Session-Id', session.id);

    late final _SseListener listener;
    final keepalive = Timer.periodic(_sseKeepaliveInterval, (_) {
      if (listener.closed || _closed) return;
      unawaited(
        listener.send(utf8.encode(': keepalive\n\n')).then((ok) {
          if (!ok && !listener.closed) {
            session.sseListeners.remove(listener);
            unawaited(listener.close());
          }
        }),
      );
    });
    listener = _SseListener(response, keepalive);
    session.sseListeners.add(listener);

    try {
      final ok = await listener.send(utf8.encode(': connected\n\n'));
      if (ok) {
        await response.done;
      }
    } on Object {
      // 客户端断开 SSE 流。
    } finally {
      session.sseListeners.remove(listener);
      await listener.close();
    }
  }

  Future<void> _handleDelete(HttpRequest request) async {
    final response = request.response;
    final sessionId = request.headers.value('mcp-session-id')?.trim();
    if (sessionId == null || sessionId.isEmpty) {
      await _sendJson(response, HttpStatus.badRequest, {
        'error': 'Missing MCP-Session-Id header.',
      });
      return;
    }
    final removed = _sessions.remove(sessionId);
    if (removed == null) {
      await _sendJson(response, HttpStatus.notFound, {
        'error': 'Unknown or expired MCP session.',
      });
      return;
    }
    removed.end();
    for (final listener in removed.sseListeners.toList()) {
      await listener.close();
    }
    removed.sseListeners.clear();
    _emitSessionCount();
    response.statusCode = HttpStatus.noContent;
    await response.close();
  }

  Future<({Map<String, Object?>? payload, String? createdSessionId})>
  _dispatchJsonRpc(
    Map<String, dynamic> message,
    _McpSession? activeSession,
  ) async {
    final hasId = message.containsKey('id');
    final id = message['id'];
    final method = message['method'];
    final jsonrpc = message['jsonrpc'];
    if (jsonrpc != '2.0' || method is! String || method.isEmpty) {
      return (
        payload: hasId
            ? _rpcError(id, -32600, 'Invalid JSON-RPC request.')
            : null,
        createdSessionId: null,
      );
    }

    final rawParams = message['params'];
    if (rawParams != null && rawParams is! Map<String, dynamic>) {
      return (
        payload: hasId
            ? _rpcError(id, -32602, 'Invalid params: expected object.')
            : null,
        createdSessionId: null,
      );
    }
    final params = (rawParams as Map<String, dynamic>?) ?? const {};

    // Notifications（无 id）不返回 JSON-RPC 响应体。
    if (!hasId) {
      return (payload: null, createdSessionId: null);
    }

    switch (method) {
      case 'initialize':
        final requested = params['protocolVersion'];
        final negotiated =
            requested is String && supportedProtocolVersions.contains(requested)
            ? requested
            : supportedProtocolVersions.first;
        final session = _createSession(negotiated);
        return (
          createdSessionId: session.id,
          payload: _rpcResult(id, {
            'protocolVersion': negotiated,
            'capabilities': {
              'tools': {'listChanged': true},
              'resources': <String, Object>{},
              'prompts': <String, Object>{},
            },
            'serverInfo': {
              'name': _delegate.serverName,
              'version': _delegate.serverVersion,
            },
            'instructions': _delegate.instructions,
          }),
        );

      case 'ping':
        return (
          payload: _rpcResult(id, <String, Object>{}),
          createdSessionId: null,
        );

      case 'tools/list':
        return (
          payload: _rpcResult(id, {
            'tools': _delegate
                .listTools()
                .map((tool) => tool.toJson())
                .toList(),
          }),
          createdSessionId: null,
        );

      case 'tools/call':
        final name = params['name'];
        final rawArgs = params['arguments'];
        if (name is! String ||
            name.trim().isEmpty ||
            (rawArgs != null && rawArgs is! Map<String, dynamic>)) {
          return (
            payload: _rpcError(
              id,
              -32602,
              'Invalid params: tool name and object arguments required.',
            ),
            createdSessionId: null,
          );
        }
        if (_inFlightCalls >= _maxConcurrentCalls) {
          return (
            payload: _rpcError(
              id,
              -32000,
              'Server busy: too many concurrent MCP tool calls.',
            ),
            createdSessionId: null,
          );
        }
        _inFlightCalls++;
        try {
          final result = await _delegate.callTool(
            name.trim(),
            (rawArgs as Map<String, dynamic>?) ?? const {},
            clientSession: activeSession,
          );
          return (
            payload: _rpcResult(id, {
              'content': [
                {'type': 'text', 'text': result.text},
              ],
              'structuredContent': ?result.structuredContent,
              if (result.isError) 'isError': true,
            }),
            createdSessionId: null,
          );
        } finally {
          _inFlightCalls--;
        }

      case 'resources/list':
        return (
          payload: _rpcResult(id, {
            'resources': _delegate
                .listResources()
                .map((resource) => resource.toJson())
                .toList(),
          }),
          createdSessionId: null,
        );

      case 'resources/read':
        final uri = params['uri'];
        if (uri is! String || uri.trim().isEmpty) {
          return (
            payload: _rpcError(id, -32602, 'Invalid params: uri is required.'),
            createdSessionId: null,
          );
        }
        final content = await _delegate.readResource(uri.trim());
        if (content == null) {
          return (
            payload: _rpcError(id, -32002, 'Resource not found: $uri'),
            createdSessionId: null,
          );
        }
        return (
          payload: _rpcResult(id, {
            'contents': [content.toJson()],
          }),
          createdSessionId: null,
        );

      case 'prompts/list':
        return (
          payload: _rpcResult(id, {
            'prompts': _delegate
                .listPrompts()
                .map((prompt) => prompt.toJson())
                .toList(),
          }),
          createdSessionId: null,
        );

      case 'prompts/get':
        final name = params['name'];
        final rawArgs = params['arguments'];
        if (name is! String ||
            name.trim().isEmpty ||
            (rawArgs != null && rawArgs is! Map<String, dynamic>)) {
          return (
            payload: _rpcError(
              id,
              -32602,
              'Invalid params: prompt name required.',
            ),
            createdSessionId: null,
          );
        }
        final stringArgs = <String, String>{};
        if (rawArgs is Map<String, dynamic>) {
          for (final entry in rawArgs.entries) {
            if (entry.value != null) {
              stringArgs[entry.key] = '${entry.value}';
            }
          }
        }
        final prompt = await _delegate.getPrompt(name.trim(), stringArgs);
        if (prompt == null) {
          return (
            payload: _rpcError(id, -32602, 'Unknown prompt: $name'),
            createdSessionId: null,
          );
        }
        return (
          payload: _rpcResult(id, prompt.toJson()),
          createdSessionId: null,
        );

      default:
        return (
          payload: _rpcError(id, -32601, 'Method not found: $method'),
          createdSessionId: null,
        );
    }
  }

  _McpSession _createSession(String protocolVersion) {
    if (_sessions.length >= _maxSessions) {
      final oldest = _sessions.values.reduce(
        (a, b) => a.lastActiveAt.isBefore(b.lastActiveAt) ? a : b,
      );
      _sessions.remove(oldest.id)?.end();
      for (final listener in oldest.sseListeners.toList()) {
        unawaited(listener.close());
      }
    }
    final id = base64UrlEncode(
      List<int>.generate(24, (_) => Random.secure().nextInt(256)),
    ).replaceAll('=', '');
    final session = _McpSession(id: id, protocolVersion: protocolVersion);
    _sessions[id] = session;
    _emitSessionCount();
    return session;
  }

  Future<List<int>?> _readBodyBounded(HttpRequest request) async {
    final builder = BytesBuilder(copy: false);
    var overflowed = false;
    var drainedAfterOverflow = 0;
    await for (final chunk in request) {
      if (overflowed) {
        drainedAfterOverflow += chunk.length;
        if (drainedAfterOverflow > _maxOverflowDrainBytes) {
          return null;
        }
        continue;
      }
      if (builder.length + chunk.length > _maxBodyBytes) {
        overflowed = true;
        drainedAfterOverflow = (builder.length + chunk.length) - _maxBodyBytes;
        builder.clear();
        if (drainedAfterOverflow > _maxOverflowDrainBytes) {
          return null;
        }
        continue;
      }
      builder.add(chunk);
    }
    return overflowed ? null : builder.takeBytes();
  }

  Map<String, Object?> _rpcResult(Object? id, Object? result) => {
    'jsonrpc': '2.0',
    'id': id,
    'result': result,
  };

  Map<String, Object?> _rpcError(Object? id, int code, String message) => {
    'jsonrpc': '2.0',
    'id': id,
    'error': {'code': code, 'message': message},
  };
}

Future<void> _sendJson(
  HttpResponse response,
  int statusCode,
  Object body, {
  bool closeConnection = false,
}) async {
  if (closeConnection) {
    response.persistentConnection = false;
  }
  response.statusCode = statusCode;
  response.headers.set(
    HttpHeaders.contentTypeHeader,
    'application/json; charset=utf-8',
  );
  response.add(utf8.encode(jsonEncode(body)));
  await response.close();
}
