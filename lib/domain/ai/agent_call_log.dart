import 'dart:convert';

enum CallOutcome { success, failed, cancelled, denied }

typedef CallSample = ({
  DateTime timestamp,
  int durationMs,
  CallOutcome outcome,
});

abstract interface class AgentCallLog {
  Future<List<CallSample>> read();
  Future<void> append(CallSample sample, AgentCallTrace trace);
}

/// One model call may include a failed streaming attempt and a buffered retry.
/// Collect only the wire bodies. Headers, URL credentials and query strings
/// must never be part of the log.
class AgentCallTrace({
  required final String model,
  required final String protocol,
  required final String _apiKey,
  final String kind = 'chat',
}) {
  final _attempts = <Map<String, Object?>>[];
  StringBuffer? _partial;
  String? _error;
  bool _finished = false;
  bool _private = false;

  /// Keep timing and status only for desktop conversations. Neither images
  /// nor arbitrary keystrokes can be safely scrubbed as free-form text.
  void omitContent() {
    _private = true;
    _attempts.clear();
    _partial = null;
  }

  void request(Uri endpoint, Map<String, Object> body, {bool stream = false}) {
    if (_finished || _private) return;
    _attempts.add({
      'endpoint': Uri(
        scheme: endpoint.scheme,
        host: endpoint.host,
        port: endpoint.hasPort ? endpoint.port : null,
        path: endpoint.path,
      ).toString(),
      'stream': stream,
      'request': body,
    });
  }

  void response(int? status, Object? body) {
    if (_finished || _attempts.isEmpty) return;
    _attempts.last['statusCode'] = status;
    _attempts.last['response'] = body;
    if (body != null) _partial = null;
  }

  void delta(String text, bool reasoning) {
    if (!_finished && !_private && !reasoning) {
      (_partial ??= StringBuffer()).write(text);
    }
  }

  void streamError(Map<String, dynamic> event) {
    if (_finished || _attempts.isEmpty) return;
    _attempts.last['streamError'] = event;
  }

  void finish({String? error}) {
    if (_finished) return;
    _finished = true;
    _error = error;
    if (_partial != null && _attempts.isNotEmpty) {
      _attempts.last['partialText'] = _partial.toString();
    }
    _partial = null;
  }

  // A provider may echo the API key in an otherwise unlabelled string. Strip
  // it before crossing the native bridge, including keys containing JSON escapes.
  String encode(CallSample sample) {
    // A local gateway may accept a single character as its key. Match short
    // keys as words so field names such as "password" remain recognizable.
    final Pattern pattern = _apiKey.length < 6
        ? RegExp('(?<![a-zA-Z0-9_])${RegExp.escape(_apiKey)}(?![a-zA-Z0-9_])')
        : _apiKey;
    String redact(String value) =>
        _apiKey.isEmpty ? value : value.replaceAll(pattern, '[redacted]');
    Object? clean(Object? value) => switch (value) {
      String() => redact(value),
      List() => [for (final item in value) clean(item)],
      Map() => {
        for (final entry in value.entries)
          if (redact(entry.key as String) != entry.key)
            '[redacted]': '[redacted]'
          else
            entry.key as String: clean(entry.value),
      },
      _ => value,
    };
    return jsonEncode({
      'audit': {
        'timestampMs': sample.timestamp.millisecondsSinceEpoch,
        'durationMs': sample.durationMs,
        'status': sample.outcome.name,
      },
      'details': {
        'kind': kind,
        'model': redact(model),
        'protocol': protocol,
        if (_private) 'contentOmitted': true,
        'attempts': clean(_attempts),
        if (_error case final error?) 'error': redact(error),
      },
    });
  }
}
