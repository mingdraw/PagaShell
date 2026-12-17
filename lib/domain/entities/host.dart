import '../ssh/ssh_agent.dart';
import 'named_entry.dart';
import 'proxy_config.dart';
import 'rdp_drive_mapping.dart';

enum GatewayType {
  ssh,
  page;

  String get label => this == page ? 'Page' : 'SSH';
}

enum ServiceType {
  ssh,
  rdp,
  vnc,
  telnet;

  String get label => switch (this) {
    telnet => 'Telnet',
    _ => name.toUpperCase(),
  };

  /// Login happens inside the terminal, without a PagaShell identity or gateway.
  bool get usesTerminalLogin => this == telnet;

  int get defaultPort => switch (this) {
    ssh => 22,
    telnet => 23,
    rdp => 3389,
    vnc => 5900,
  };
  String get defaultUsername => switch (this) {
    ssh => 'root',
    rdp => 'administrator',
    vnc || telnet => '',
  };

  bool validTerminalLogin(String host, String username) {
    if (host.isEmpty || host.contains(RegExp(r'[\x00-\x1f]'))) return false;
    return switch (this) {
      telnet => username.isEmpty && !host.contains(RegExp(r'[\s@/\\]')),
      _ => false,
    };
  }
}

/// Optional mosh-server -p argument, a single UDP port or an inclusive range.
bool validMoshUdpPorts(String ports) {
  if (!RegExp(r'^[1-9][0-9]{0,4}(:[1-9][0-9]{0,4})?$').hasMatch(ports)) {
    return false;
  }
  final parts = ports.split(':');
  final end = int.parse(parts.last);
  return end <= 65535 && int.parse(parts.first) <= end;
}

/// SSH authentication configured directly on a service.
enum SshServiceAuth { privateKey, agent }

/// 一台可连接的远程主机。
///
/// Domain 层实体：纯 Dart、不可变。凭据（密码/私钥）不在此实体上，
/// 可通过 [identityId] 引用 Identity，服务自有密文也存放于 SecretStore。
class Host implements NamedEntry {
  const Host({
    required this.id,
    required this.name,
    required this.hostname,
    this.port = 22,
    this.moshEnabled = false,
    this.moshUdpPorts,
    this.username = 'root',
    this.note = '',
    this.tags = const [],
    this.folderId,
    this.identityId,
    this.sshAuth,
    this.sshAgentFingerprint,
    this.colorValue,
    this.sortOrder = 0,
    this.gatewayId,
    this.gatewayType = GatewayType.ssh,
    this.serviceType = ServiceType.ssh,
    this.rdpDomain = '',
    this.rdpDriveMappings = const [],
    this.pageClientId = '',
    this.pageServerFingerprint = '',
    this.proxyConfig = const ProxyConfig(),
  });

  @override
  final String id;
  @override
  final String name;
  final String hostname;
  final int port;

  /// SSH first authenticates the host and launches mosh-server. The terminal
  /// then uses UDP and releases its SSH connection.
  final bool moshEnabled;

  /// Null lets mosh-server choose a free UDP port. [port] is always SSH for Mosh.
  final String? moshUdpPorts;
  final String username;
  final String note;
  final List<String> tags;

  /// 所属文件夹 id；null 表示根级（未分组）。
  final String? folderId;
  final String? identityId;
  final SshServiceAuth? sshAuth;
  final String? sshAgentFingerprint;

  bool get hasValidServiceAuth {
    if (moshUdpPorts case final ports?) {
      if (!moshEnabled || !validMoshUdpPorts(ports)) return false;
    }
    if (moshEnabled &&
        (!isSsh ||
            gatewayId != null ||
            gatewayType != GatewayType.ssh ||
            port < 1 ||
            port > 65535 ||
            hostname.trim().isEmpty)) {
      return false;
    }
    if (serviceType.usesTerminalLogin) {
      return port >= 1 &&
          port <= 65535 &&
          identityId == null &&
          gatewayId == null &&
          sshAuth == null &&
          sshAgentFingerprint == null &&
          serviceType.validTerminalLogin(hostname, username);
    }
    if (sshAuth == null) return sshAgentFingerprint == null;
    if (!isSsh || gatewayType != GatewayType.ssh || identityId != null) {
      return false;
    }
    final fingerprint = sshAgentFingerprint;
    return fingerprint == null ||
        (sshAuth == SshServiceAuth.agent && isSshAgentFingerprint(fingerprint));
  }

  /// 跳板网关的 ID；null 表示直接连接。
  final String? gatewayId;

  /// 网关传输类型；服务协议独立维护。
  final GatewayType gatewayType;
  final ServiceType serviceType;
  bool get isRdp => serviceType == ServiceType.rdp;
  bool get isVnc => serviceType == ServiceType.vnc;
  bool get isSsh => serviceType == ServiceType.ssh;
  String get connectionLabel => moshEnabled ? 'Mosh' : serviceType.label;
  String get protocolSearchTerms => moshEnabled ? 'ssh mosh' : serviceType.name;
  bool get supportsSshChannels => isSsh && !moshEnabled;

  /// Runtime projection only. The saved service keeps its own UDP settings.
  Host withMoshAllowed(bool allowed) =>
      moshEnabled && !allowed ? copyWith(moshEnabled: false) : this;
  bool get isDesktop => isRdp || isVnc;
  final String rdpDomain;

  /// Local folders shared with only this RDP service.
  final List<RdpDriveMapping> rdpDriveMappings;

  bool hasSameRdpEndpoint(Host other) =>
      isRdp &&
      other.isRdp &&
      hostname == other.hostname &&
      port == other.port &&
      gatewayId == other.gatewayId;

  final String pageClientId;
  final String pageServerFingerprint;

  final ProxyConfig proxyConfig;

  /// 侧边栏色标（ARGB），null 表示未设置。
  final int? colorValue;

  @override
  final int sortOrder;

  /// 形如 `user@host:port` 的展示地址。
  String get address {
    final user = username.isEmpty ? '' : '$username@';
    if (isSsh && port == 22) return '$user$hostname';
    final target = hostname.contains(':') ? '[$hostname]' : hostname;
    return '$user$target:$port';
  }

  /// 用于搜索匹配的归一化文本。
  String get searchText =>
      '$name $hostname $username ${tags.join(' ')}'.toLowerCase();

  static const _unset = Object();

  Host copyWith({
    String? name,
    String? hostname,
    int? port,
    bool? moshEnabled,
    Object? moshUdpPorts = _unset,
    String? username,
    String? note,
    List<String>? tags,
    Object? folderId = _unset,
    Object? identityId = _unset,
    Object? sshAuth = _unset,
    Object? sshAgentFingerprint = _unset,
    Object? gatewayId = _unset,
    GatewayType? gatewayType,
    ServiceType? serviceType,
    String? rdpDomain,
    List<RdpDriveMapping>? rdpDriveMappings,
    String? pageClientId,
    String? pageServerFingerprint,
    int? colorValue,
    bool clearColorValue = false,
    int? sortOrder,
    ProxyConfig? proxyConfig,
  }) {
    return Host(
      id: id,
      name: name ?? this.name,
      hostname: hostname ?? this.hostname,
      port: port ?? this.port,
      moshEnabled: moshEnabled ?? this.moshEnabled,
      moshUdpPorts: identical(moshUdpPorts, _unset)
          ? (moshEnabled == false ? null : this.moshUdpPorts)
          : moshUdpPorts as String?,
      username: username ?? this.username,
      note: note ?? this.note,
      tags: tags ?? this.tags,
      folderId: identical(folderId, _unset)
          ? this.folderId
          : folderId as String?,
      identityId: identical(identityId, _unset)
          ? this.identityId
          : identityId as String?,
      sshAuth: identical(sshAuth, _unset)
          ? this.sshAuth
          : sshAuth as SshServiceAuth?,
      sshAgentFingerprint: identical(sshAgentFingerprint, _unset)
          ? this.sshAgentFingerprint
          : sshAgentFingerprint as String?,
      gatewayId: identical(gatewayId, _unset)
          ? this.gatewayId
          : gatewayId as String?,
      gatewayType: gatewayType ?? this.gatewayType,
      serviceType: serviceType ?? this.serviceType,
      rdpDomain: rdpDomain ?? this.rdpDomain,
      rdpDriveMappings: rdpDriveMappings ?? this.rdpDriveMappings,
      pageClientId: pageClientId ?? this.pageClientId,
      pageServerFingerprint:
          pageServerFingerprint ?? this.pageServerFingerprint,
      colorValue: clearColorValue ? null : (colorValue ?? this.colorValue),
      sortOrder: sortOrder ?? this.sortOrder,
      proxyConfig: proxyConfig ?? this.proxyConfig,
    );
  }

  @override
  bool operator ==(Object other) => other is Host && other.id == id;

  @override
  int get hashCode => id.hashCode;

  @override
  String toString() => 'Host($id, $name, $address)';
}
