import 'dart:convert';
import 'dart:isolate';

/// Place large, image-bearing JSON messages in a worker isolate. Keep the
/// closure outside request methods so it cannot capture a session or client.
Future<String> encodeDesktopPayload(Map<String, Object?> payload) =>
    Isolate.run(() => jsonEncode(payload));
