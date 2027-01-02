import 'dart:convert';
import 'dart:io' show InternetAddress;

import '../entities/host.dart';
import '../vault/secret_store.dart';
import 'code_project.dart';

enum CodeNodeMode { direct, pageReverse, pageForward }

/// Only endpoint metadata. Neither the PagaCode nor the Page token belongs here.
class const CodeNode({
  required final String id,
  required final String name,
  required final CodeNodeMode mode,
  final String hostname = '',
  final int port = 9443,
  final String? gatewayId,
}) {
  bool get viaPage => mode != CodeNodeMode.direct;
  bool get reverse => mode == CodeNodeMode.pageReverse;
  String get secretRef => codeNodeTokenSecretRef(id);

  static bool validHostname(String host) =>
      CodeProject.validText(host, 253) &&
      !RegExp(r'[\s/\\@\[\]#?]').hasMatch(host) &&
      (!host.contains(':') || InternetAddress.tryParse(host) != null);

  static bool validToken(String value) =>
      value.isNotEmpty &&
      utf8.encode(value).length <= 4096 &&
      !RegExp(r'[\s\x00-\x1f\x7f-\x9f]').hasMatch(value);

  bool acceptsGateway(Host? gateway) => gateway == null
      ? !viaPage && gatewayId == null
      : gateway.id == gatewayId &&
            (viaPage
                ? gateway.gatewayType == GatewayType.page
                : gateway.gatewayType == GatewayType.ssh &&
                      gateway.supportsSshChannels);

  void validate() {
    final gateway = gatewayId;
    if (!CodeProject.validId(id) ||
        !CodeProject.validText(name, 80) ||
        (gateway == null
            ? viaPage
            : (!CodeProject.validText(gateway, 256) ||
                  gateway.contains(RegExp(r'[/@:]')))) ||
        (reverse
            ? hostname.isNotEmpty || port != 9443
            : !validHostname(hostname) || port < 1 || port > 65535)) {
      throw const FormatException('Invalid PagaCode node');
    }
  }

  /// Mirrors the Rust verifier. Never treat the outer Page certificate as the
  /// node identity or collapse two forwarded loopback targets onto localhost.
  ({String hostname, int port}) knownHostEndpoint([Host? gateway]) {
    validate();
    if (!acceptsGateway(gateway)) {
      throw ProjectException(
        viaPage ? 'page_gateway_unavailable' : 'ssh_gateway_unavailable',
      );
    }
    final host = hostname.toLowerCase();
    final scoped = host.replaceAll(':', '-');
    if (gateway == null) return (hostname: host, port: port);
    final client = gateway.pageClientId;
    return switch (mode) {
      CodeNodeMode.pageReverse => (
        hostname:
            '$client@${gateway.hostname.toLowerCase().replaceAll(':', '-')}',
        port: gateway.port,
      ),
      CodeNodeMode.pageForward => (hostname: '$client/$scoped', port: port),
      CodeNodeMode.direct => (
        hostname: const {'127.0.0.1', 'localhost', '::1'}.contains(host)
            ? 'ssh-${gateway.id}/$scoped'
            : host,
        port: port,
      ),
    };
  }

  String get targetAddress =>
      hostname.contains(':') ? '[$hostname]:$port' : '$hostname:$port';

  String address([Host? gateway]) {
    final id = gateway?.pageClientId;
    final hop = viaPage && id != null && id.isNotEmpty
        ? id
        : gateway?.name ?? gatewayId;
    return [name, ?hop, if (!reverse) targetAddress].join(' · ');
  }

  Map<String, Object?> toJson() => {
    'id': id,
    'name': name,
    'mode': mode.name,
    'hostname': hostname,
    'port': port,
    'gatewayId': ?gatewayId,
  };

  Map<String, Object?> toDaemonJson() => {...toJson(), 'secretRef': secretRef};

  factory CodeNode.fromJson(Map<String, dynamic> data) {
    if (data.keys.any(
      (key) => !const {
        'id',
        'name',
        'mode',
        'hostname',
        'port',
        'gatewayId',
      }.contains(key),
    )) {
      throw const FormatException('Invalid PagaCode node fields');
    }
    return CodeNode(
      id: data['id'] as String,
      name: data['name'] as String,
      mode: CodeNodeMode.values.byName(data['mode'] as String),
      hostname: data['hostname'] as String? ?? '',
      port: data['port'] as int? ?? 9443,
      gatewayId: data['gatewayId'] as String?,
    )..validate();
  }
}

abstract interface class CodeNodeRepository {
  Future<List<CodeNode>> read();
  Future<void> save(List<CodeNode> nodes);
}
