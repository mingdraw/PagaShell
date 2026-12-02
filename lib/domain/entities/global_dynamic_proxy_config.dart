import '../proxy/system_proxy.dart';
import 'host.dart';
import 'proxy_config.dart';

/// 动态代理中心内单个已加入网关的独立配置（归属全局动态代理中心，不随网关实体保存）。
class GlobalProxyGatewayEntry {
  const GlobalProxyGatewayEntry({
    required this.gatewayId,
    this.enabled = true,
    this.rules = const [],
  });

  final String gatewayId;
  final bool enabled;
  final List<ProxyRule> rules;

  GlobalProxyGatewayEntry copyWith({bool? enabled, List<ProxyRule>? rules}) =>
      GlobalProxyGatewayEntry(
        gatewayId: gatewayId,
        enabled: enabled ?? this.enabled,
        rules: rules == null ? this.rules : List.unmodifiable(rules),
      );

  Map<String, Object?> toJson() => {
    'gatewayId': gatewayId,
    'enabled': enabled,
    'rules': [for (final rule in rules) rule.toJson()],
  };

  factory GlobalProxyGatewayEntry.fromJson(Map<String, dynamic> json) {
    final id = (json['gatewayId'] as String?)?.trim() ?? '';
    final rawRules = json['rules'] as List<dynamic>? ?? const [];
    final rules = <ProxyRule>[];
    for (final item in rawRules) {
      if (item is Map<String, dynamic>) {
        final rule = ProxyRule.fromJson(item);
        if (rule.value.isNotEmpty) rules.add(rule);
      }
    }
    return GlobalProxyGatewayEntry(
      gatewayId: id,
      enabled: json['enabled'] as bool? ?? true,
      rules: List.unmodifiable(rules),
    );
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    if (other is! GlobalProxyGatewayEntry ||
        other.gatewayId != gatewayId ||
        other.enabled != enabled ||
        other.rules.length != rules.length) {
      return false;
    }
    for (var i = 0; i < rules.length; i++) {
      if (rules[i].type != other.rules[i].type ||
          rules[i].value != other.rules[i].value) {
        return false;
      }
    }
    return true;
  }

  @override
  int get hashCode => Object.hash(
    gatewayId,
    enabled,
    Object.hashAll([for (final r in rules) Object.hash(r.type, r.value)]),
  );
}

/// 全局动态代理配置（全应用唯一入口，统一保存监听端口、接管偏好以及已加入代理中心的网关与规则）。
class GlobalDynamicProxyConfig {
  const GlobalDynamicProxyConfig({
    this.mode = ProxyMode.rule,
    this.globalGatewayId,
    this.httpEnabled = true,
    this.httpPort = 18080,
    this.socks5Enabled = false,
    this.socks5Port = 1080,
    this.autoSystemProxy = false,
    this.chainSystemProxy = true,
    this.tunEnabled = false,
    this.gateways = const [],
    this.legacyGatewayOrder = const [],
    this.legacyEnabledGatewayIds = const [],
    this.needsLegacyRuleMigration = false,
  });

  final ProxyMode mode;
  final String? globalGatewayId;
  final bool httpEnabled;
  final int httpPort;
  final bool socks5Enabled;
  final int socks5Port;
  final bool autoSystemProxy;
  final bool chainSystemProxy;
  final bool tunEnabled;

  /// 已加入动态代理中心的有序网关条目（从上到下按优先级匹配）。默认为空。
  final List<GlobalProxyGatewayEntry> gateways;

  /// 仅用于从早期中间版 JSON 一次性升级迁移；新格式写入时不再持久化。
  final List<String> legacyGatewayOrder;
  final List<String> legacyEnabledGatewayIds;
  final bool needsLegacyRuleMigration;

  bool get usesTun => tunEnabled;

  List<String> get gatewayOrder =>
      List.unmodifiable([for (final entry in gateways) entry.gatewayId]);

  List<String> get enabledGatewayIds => List.unmodifiable([
    for (final entry in gateways)
      if (entry.enabled) entry.gatewayId,
  ]);

  bool hasGateway(String gatewayId) =>
      gateways.any((entry) => entry.gatewayId == gatewayId);

  GlobalProxyGatewayEntry? entryFor(String gatewayId) {
    for (final entry in gateways) {
      if (entry.gatewayId == gatewayId) return entry;
    }
    return null;
  }

  List<ProxyRule> rulesFor(String gatewayId) =>
      entryFor(gatewayId)?.rules ?? const [];

  void validate({bool forStart = false}) {
    for (final port in [httpPort, socks5Port]) {
      if (port < 1 || port > 65535) {
        throw StateError('请填写有效的端口（1-65535）');
      }
    }
    if (forStart && !httpEnabled && !socks5Enabled) {
      throw StateError('请至少启用一种代理协议');
    }
    if (forStart && usesTun && !httpEnabled) {
      throw StateError('虚拟网卡模式需要启用 HTTP(S)');
    }
    if (forStart &&
        mode == ProxyMode.global &&
        (globalGatewayId == null || globalGatewayId!.trim().isEmpty)) {
      throw StateError('全局模式请选择出口网关');
    }
  }

  /// 转换为监听与系统代理层所需的 [ProxyConfig] 视图，复用现有系统代理后端。
  ProxyConfig toListenerProxyConfig({List<ProxyRule> rules = const []}) =>
      ProxyConfig(
        mode: mode,
        httpEnabled: httpEnabled,
        httpPort: httpPort,
        httpsEnabled: httpEnabled,
        httpsPort: httpPort,
        socks5Enabled: socks5Enabled,
        socks5Port: socks5Port,
        autoSystemProxy: autoSystemProxy,
        chainSystemProxy: chainSystemProxy,
        tunEnabled: tunEnabled,
        rules: rules,
      );

  /// 生成跨 FFI 传给 Rust 多网关代理引擎的配置 JSON（不含任何敏感凭据）。
  Map<String, Object?> toMultiEngineJson({
    required List<({String id, List<ProxyRule> rules})> gateways,
    UpstreamProxyConfig? upstream,
    bool tunActive = false,
    Map<String, List<String>> tunControlAddresses = const {},
    List<String> tunLocalAddresses = const [],
  }) => {
    'mode': mode.name,
    if (globalGatewayId != null && globalGatewayId!.isNotEmpty)
      'globalGatewayId': globalGatewayId,
    'httpEnabled': httpEnabled,
    'httpPort': httpPort,
    'httpsEnabled': httpEnabled,
    'httpsPort': httpPort,
    'socks5Enabled': socks5Enabled,
    'socks5Port': socks5Port,
    'gateways': [
      for (final gateway in gateways)
        {
          'id': gateway.id,
          'rules': [for (final rule in gateway.rules) rule.toJson()],
        },
    ],
    if (upstream != null && upstream.hasEndpoint)
      'upstream': upstream.toEngineJson(),
    if (tunActive) 'tunActive': true,
    if (tunActive && tunControlAddresses.isNotEmpty)
      'tunControlAddresses': tunControlAddresses,
    if (tunActive && tunLocalAddresses.isNotEmpty)
      'tunLocalAddresses': tunLocalAddresses,
  };

  GlobalDynamicProxyConfig copyWith({
    ProxyMode? mode,
    String? globalGatewayId,
    bool clearGlobalGatewayId = false,
    bool? httpEnabled,
    int? httpPort,
    bool? socks5Enabled,
    int? socks5Port,
    bool? autoSystemProxy,
    bool? chainSystemProxy,
    bool? tunEnabled,
    List<GlobalProxyGatewayEntry>? gateways,
    bool? needsLegacyRuleMigration,
  }) => GlobalDynamicProxyConfig(
    mode: mode ?? this.mode,
    globalGatewayId: clearGlobalGatewayId
        ? null
        : (globalGatewayId ?? this.globalGatewayId),
    httpEnabled: httpEnabled ?? this.httpEnabled,
    httpPort: httpPort ?? this.httpPort,
    socks5Enabled: socks5Enabled ?? this.socks5Enabled,
    socks5Port: socks5Port ?? this.socks5Port,
    autoSystemProxy: autoSystemProxy ?? this.autoSystemProxy,
    chainSystemProxy: chainSystemProxy ?? this.chainSystemProxy,
    tunEnabled: tunEnabled ?? this.tunEnabled,
    gateways: gateways == null
        ? this.gateways
        : List.unmodifiable(_dedupeEntries(gateways)),
    needsLegacyRuleMigration:
        needsLegacyRuleMigration ?? this.needsLegacyRuleMigration,
  );

  Map<String, Object?> toJson() => {
    'schemaVersion': 3,
    'mode': mode.name,
    if (globalGatewayId != null && globalGatewayId!.isNotEmpty)
      'globalGatewayId': globalGatewayId,
    'httpEnabled': httpEnabled,
    'httpPort': httpPort,
    'socks5Enabled': socks5Enabled,
    'socks5Port': socks5Port,
    'autoSystemProxy': autoSystemProxy,
    'chainSystemProxy': chainSystemProxy,
    'tunEnabled': tunEnabled,
    'gateways': [for (final entry in gateways) entry.toJson()],
  };

  factory GlobalDynamicProxyConfig.fromJson(Map<String, dynamic> json) {
    final rawMode = json['mode'] as String? ?? 'rule';
    final mode = rawMode == 'direct'
        ? ProxyMode.rule
        : ProxyMode.values.firstWhere(
            (m) => m.name == rawMode,
            orElse: () => ProxyMode.rule,
          );
    final rawGlobal = (json['globalGatewayId'] as String?)?.trim();
    final schemaVersion = json['schemaVersion'] as int? ?? 1;
    final hasNewGatewaysKey = json.containsKey('gateways');
    final entries = <GlobalProxyGatewayEntry>[];
    if (hasNewGatewaysKey) {
      for (final item in json['gateways'] as List<dynamic>? ?? const []) {
        if (item is Map<String, dynamic>) {
          final entry = GlobalProxyGatewayEntry.fromJson(item);
          if (entry.gatewayId.isNotEmpty) entries.add(entry);
        }
      }
    }
    final legacyOrder = hasNewGatewaysKey
        ? const <String>[]
        : _dedupeIds(
            (json['gatewayOrder'] as List<dynamic>? ?? []).whereType(),
          );
    final legacyEnabled = hasNewGatewaysKey
        ? const <String>[]
        : _dedupeIds(
            (json['enabledGatewayIds'] as List<dynamic>? ?? []).whereType(),
          );
    final dedupedEntries = _dedupeEntries(entries);
    // schemaVersion < 3 且 gateways 为空时（含中间版及曾受 RxList.assignAll 瞬态清空影响的 v2），
    // 重新按旧网关配置恢复迁移并升级为 schemaVersion 3；此后用户主动清空不再回填。
    final needsMigration =
        !hasNewGatewaysKey || (schemaVersion < 3 && dedupedEntries.isEmpty);
    final config = GlobalDynamicProxyConfig(
      mode: mode,
      globalGatewayId: rawGlobal == null || rawGlobal.isEmpty
          ? null
          : rawGlobal,
      httpEnabled: json['httpEnabled'] as bool? ?? true,
      httpPort: _clampPort(json['httpPort'], fallback: 18080),
      socks5Enabled: json['socks5Enabled'] as bool? ?? false,
      socks5Port: _clampPort(json['socks5Port'], fallback: 1080),
      autoSystemProxy: json['autoSystemProxy'] as bool? ?? false,
      chainSystemProxy: json['chainSystemProxy'] as bool? ?? true,
      tunEnabled: json['tunEnabled'] as bool? ?? false,
      gateways: List.unmodifiable(dedupedEntries),
      legacyGatewayOrder: List.unmodifiable(legacyOrder),
      legacyEnabledGatewayIds: List.unmodifiable(legacyEnabled),
      needsLegacyRuleMigration: needsMigration,
    );
    config.validate();
    return config;
  }

  static const _defaultLegacyProxyConfig = ProxyConfig();

  /// 判断旧版网关是否包含非默认的动态代理配置（规则、规则模式、系统代理/虚拟网卡或自定义监听设置）。
  ///
  /// 旧版新建网关默认持有 `ProxyConfig()`（`mode = global`、空规则、默认端口且未开启系统代理/虚拟网卡），
  /// 因此仅当偏离默认值时才视为旧版已配置动态代理，避免将未配置过代理的普通网关自动迁入中心。
  static bool hasLegacyProxyConfig(Host host) {
    final cfg = host.proxyConfig;
    return cfg.rules.isNotEmpty ||
        cfg.mode != _defaultLegacyProxyConfig.mode ||
        !cfg.sameListenerSettings(_defaultLegacyProxyConfig);
  }

  /// 首次从旧版每网关独立配置平滑迁移：
  /// 仅迁入实际配置过规则或代理选项的旧网关（连同其规则一并收敛到动态代理中心）；
  /// 未配置过代理的普通网关不自动加入，保持默认清爽。
  static GlobalDynamicProxyConfig migrateFromGateways(Iterable<Host> gateways) {
    final configured = [
      for (final host in gateways)
        if (hasLegacyProxyConfig(host)) host,
    ];
    if (configured.isEmpty) return const GlobalDynamicProxyConfig();

    Host? donor;
    for (final host in configured) {
      if (host.proxyConfig.autoSystemProxy || host.proxyConfig.tunEnabled) {
        donor = host;
        break;
      }
    }
    donor ??= configured.cast<Host?>().firstWhere(
      (host) => host!.proxyConfig.rules.isNotEmpty,
      orElse: () => null,
    );
    donor ??= configured.first;

    final source = donor.proxyConfig;
    final httpEnabled = source.httpEnabled || source.httpsEnabled;
    final httpPort = !source.httpEnabled && source.httpsEnabled
        ? source.httpsPort
        : source.httpPort;
    final entries = <GlobalProxyGatewayEntry>[
      for (final host in configured)
        GlobalProxyGatewayEntry(
          gatewayId: host.id,
          enabled: true,
          rules: List.unmodifiable(host.proxyConfig.rules),
        ),
    ];
    final useGlobal =
        source.mode == ProxyMode.global &&
        configured.every((host) => host.proxyConfig.rules.isEmpty);
    return GlobalDynamicProxyConfig(
      mode: useGlobal ? ProxyMode.global : ProxyMode.rule,
      globalGatewayId: donor.id,
      httpEnabled: httpEnabled,
      httpPort: httpPort,
      socks5Enabled: source.socks5Enabled,
      socks5Port: source.socks5Port,
      autoSystemProxy: source.autoSystemProxy,
      chainSystemProxy: source.chainSystemProxy,
      tunEnabled: source.tunEnabled,
      gateways: List.unmodifiable(_dedupeEntries(entries)),
    );
  }

  /// 从中间版配置（仅含 gatewayOrder / enabledGatewayIds、规则仍在 Host.proxyConfig）升级到新结构。
  GlobalDynamicProxyConfig upgradeLegacySchema(Iterable<Host> savedGateways) {
    if (!needsLegacyRuleMigration) return this;
    final hostsById = {for (final host in savedGateways) host.id: host};
    final enabledSet = legacyEnabledGatewayIds.toSet();
    final orderedIds = <String>[
      ...legacyGatewayOrder,
      for (final host in savedGateways)
        if (!legacyGatewayOrder.contains(host.id)) host.id,
    ];
    final entries = <GlobalProxyGatewayEntry>[];
    for (final id in orderedIds) {
      final host = hostsById[id];
      if (host == null) continue;
      final shouldInclude =
          enabledSet.contains(id) ||
          hasLegacyProxyConfig(host) ||
          (mode == ProxyMode.global && globalGatewayId == id);
      if (!shouldInclude) continue;
      entries.add(
        GlobalProxyGatewayEntry(
          gatewayId: id,
          enabled: enabledSet.contains(id) || enabledSet.isEmpty,
          rules: List.unmodifiable(host.proxyConfig.rules),
        ),
      );
    }
    final validGlobal =
        globalGatewayId != null &&
            entries.any((entry) => entry.gatewayId == globalGatewayId)
        ? globalGatewayId
        : (entries.isEmpty ? null : entries.first.gatewayId);
    return copyWith(
      gateways: entries,
      globalGatewayId: validGlobal,
      clearGlobalGatewayId: validGlobal == null,
      needsLegacyRuleMigration: false,
    );
  }

  static int _clampPort(Object? raw, {required int fallback}) {
    if (raw is int && raw >= 1 && raw <= 65535) return raw;
    return fallback;
  }

  static List<String> _dedupeIds(Iterable<String> raw) {
    final seen = <String>{};
    final out = <String>[];
    for (final value in raw) {
      final id = value.trim();
      if (id.isNotEmpty && seen.add(id)) out.add(id);
    }
    return out;
  }

  static List<GlobalProxyGatewayEntry> _dedupeEntries(
    Iterable<GlobalProxyGatewayEntry> raw,
  ) {
    final seen = <String>{};
    final out = <GlobalProxyGatewayEntry>[];
    for (final entry in raw) {
      final id = entry.gatewayId.trim();
      if (id.isEmpty || !seen.add(id)) continue;
      out.add(
        GlobalProxyGatewayEntry(
          gatewayId: id,
          enabled: entry.enabled,
          rules: List.unmodifiable(entry.rules),
        ),
      );
    }
    return out;
  }
}
