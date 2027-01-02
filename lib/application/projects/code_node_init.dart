import 'dart:convert';

import '../../domain/projects/code_node.dart';

typedef PageEndpoint = ({String hostname, int port, String clientId});

/// Temporary form input. The certificate line is intentionally ignored:
/// trust is established independently from the live TLS handshake.
class const CodeNodeInit._({
  required final String hostname,
  required final int port,
  required final PageEndpoint? relay,
  required final String token,
}) {
  static CodeNodeInit? parse(String text) {
    if (text.length > 16384) return null;
    final fields = <String, String>{};
    for (final line in const LineSplitter().convert(text)) {
      final split = line.indexOf(':');
      if (split < 0) continue;
      final name = line.substring(0, split).trim();
      if (!const {'Listen', 'Relay', 'Access Token'}.contains(name)) continue;
      if (fields.containsKey(name)) return null;
      fields[name] = line.substring(split + 1).trim();
    }
    final token = fields['Access Token']?.split(RegExp(r'\s+')).first ?? '';
    if (!RegExp(r'^pc_[a-fA-F0-9]{64}$').hasMatch(token)) return null;
    String host = '';
    int port = 9443;
    PageEndpoint? relay;
    if (fields['Listen'] case final listen?) {
      final address = _address(listen);
      if (address == null) return null;
      port = address.port;
      if (!const {'0.0.0.0', '::'}.contains(address.hostname)) {
        host = address.hostname;
      }
    }
    if (fields['Relay'] case final raw?) {
      final match = RegExp(r'^(\S+)\s+\(client_id:\s*([a-zA-Z0-9_-]{1,64})\)$')
          .firstMatch(raw);
      if (match == null) return null;
      final address = _address(match[1]!);
      if (address == null) return null;
      relay = (
        hostname: address.hostname,
        port: address.port,
        clientId: match[2]!,
      );
    }
    if (relay == null && !fields.containsKey('Listen')) return null;
    return CodeNodeInit._(
      hostname: host,
      port: port,
      relay: relay,
      token: token,
    );
  }

  static ({String hostname, int port})? _address(String address) {
    final match = RegExp(r'^(?:\[([^\]]+)\]|([^:]+)):(\d{1,5})$')
        .firstMatch(address);
    if (match == null) return null;
    final host = match[1] ?? match[2]!;
    final port = int.parse(match[3]!);
    if (!CodeNode.validHostname(host) || port < 1 || port > 65535) return null;
    return (hostname: host, port: port);
  }
}
