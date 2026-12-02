import 'forward_port.dart';

/// 端口转发中心内单个已加入 SSH 服务的独立映射配置（归属端口转发中心，独立保存）。
class GlobalPortForwardServiceEntry {
  const GlobalPortForwardServiceEntry({
    required this.hostId,
    this.ports = const [],
  });

  final String hostId;
  final List<ForwardPort> ports;

  GlobalPortForwardServiceEntry copyWith({List<ForwardPort>? ports}) =>
      GlobalPortForwardServiceEntry(
        hostId: hostId,
        ports: ports == null ? this.ports : List.unmodifiable(ports),
      );

  Map<String, Object?> toJson() => {
    'hostId': hostId,
    'ports': [for (final port in ports) port.toJson()],
  };

  factory GlobalPortForwardServiceEntry.fromJson(Map<String, dynamic> json) {
    final id = (json['hostId'] as String?)?.trim() ?? '';
    final rawPorts = json['ports'] as List<dynamic>? ?? const [];
    final ports = <ForwardPort>[];
    for (final item in rawPorts) {
      if (item is Map<String, dynamic>) {
        ports.add(ForwardPort.fromJson(item));
      }
    }
    return GlobalPortForwardServiceEntry(
      hostId: id,
      ports: List.unmodifiable(ports),
    );
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    if (other is! GlobalPortForwardServiceEntry ||
        other.hostId != hostId ||
        other.ports.length != ports.length) {
      return false;
    }
    for (var i = 0; i < ports.length; i++) {
      if (ports[i] != other.ports[i]) return false;
    }
    return true;
  }

  @override
  int get hashCode => Object.hash(hostId, Object.hashAll(ports));
}

/// 全局端口转发中心配置（统一保存已加入中心的 SSH 服务顺序与各自独立的端口映射）。
class GlobalPortForwardConfig {
  const GlobalPortForwardConfig({this.services = const []});

  /// v2 起端口转发中心仅面向左侧「服务」中的 SSH 服务，与网关彻底解耦。
  static const currentSchemaVersion = 2;

  /// 已加入端口转发中心的有序 SSH 服务条目，默认为空。
  final List<GlobalPortForwardServiceEntry> services;

  List<String> get serviceOrder =>
      List.unmodifiable([for (final entry in services) entry.hostId]);

  bool hasService(String hostId) =>
      services.any((entry) => entry.hostId == hostId);

  GlobalPortForwardServiceEntry? entryFor(String hostId) {
    for (final entry in services) {
      if (entry.hostId == hostId) return entry;
    }
    return null;
  }

  List<ForwardPort> portsFor(String hostId) =>
      entryFor(hostId)?.ports ?? const [];

  void validate() {
    for (final entry in services) {
      ForwardPort.validateAll(entry.ports);
    }
  }

  GlobalPortForwardConfig copyWith({
    List<GlobalPortForwardServiceEntry>? services,
  }) => GlobalPortForwardConfig(
    services: services == null
        ? this.services
        : List.unmodifiable(_dedupeEntries(services)),
  );

  Map<String, Object?> toJson() => {
    'schemaVersion': currentSchemaVersion,
    'services': [for (final entry in services) entry.toJson()],
  };

  factory GlobalPortForwardConfig.fromJson(Map<String, dynamic> json) {
    final entries = <GlobalPortForwardServiceEntry>[];
    for (final item in json['services'] as List<dynamic>? ?? const []) {
      if (item is Map<String, dynamic>) {
        final entry = GlobalPortForwardServiceEntry.fromJson(item);
        if (entry.hostId.isNotEmpty) entries.add(entry);
      }
    }
    final config = GlobalPortForwardConfig(
      services: List.unmodifiable(_dedupeEntries(entries)),
    );
    config.validate();
    return config;
  }

  static List<GlobalPortForwardServiceEntry> _dedupeEntries(
    Iterable<GlobalPortForwardServiceEntry> raw,
  ) {
    final seen = <String>{};
    final out = <GlobalPortForwardServiceEntry>[];
    for (final entry in raw) {
      final id = entry.hostId.trim();
      if (id.isEmpty || !seen.add(id)) continue;
      out.add(
        GlobalPortForwardServiceEntry(
          hostId: id,
          ports: List.unmodifiable(entry.ports),
        ),
      );
    }
    return out;
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    if (other is! GlobalPortForwardConfig ||
        other.services.length != services.length) {
      return false;
    }
    for (var i = 0; i < services.length; i++) {
      if (services[i] != other.services[i]) return false;
    }
    return true;
  }

  @override
  int get hashCode => Object.hashAll(services);
}
