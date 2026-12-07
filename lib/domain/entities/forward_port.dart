/// SSH 端口转发方向：本地转发（`-L`）或远程转发（`-R`）。
enum ForwardPortDirection {
  local,
  remote;

  bool get isLocal => this == local;
  bool get isRemote => this == remote;

  String get wireName => isRemote ? 'remote' : 'local';

  static ForwardPortDirection fromWire(String? raw) =>
      raw?.trim().toLowerCase() == 'remote' ? remote : local;
}

/// 通过 SSH 服务配置单条 TCP 端口转发规则（本地转发 `-L` 或远程转发 `-R`）。
class ForwardPort {
  const ForwardPort({
    this.direction = ForwardPortDirection.local,
    required this.listenPort,
    this.bindHost = loopbackBindHost,
    this.targetHost = '127.0.0.1',
    required this.targetPort,
    this.enabled = true,
    this.note = '',
  });

  /// 本地转发（`-L`）：本机监听 [localPort] 并经 SSH 转发至远端 [targetHost]:[targetPort]。
  const ForwardPort.local({
    required int localPort,
    String bindHost = loopbackBindHost,
    String targetHost = '127.0.0.1',
    required int targetPort,
    bool enabled = true,
    String note = '',
  }) : this(
         direction: ForwardPortDirection.local,
         listenPort: localPort,
         bindHost: bindHost,
         targetHost: targetHost,
         targetPort: targetPort,
         enabled: enabled,
         note: note,
       );

  /// 远程转发（`-R`）：远端 SSH 服务监听 [remotePort] 并经隧道转发至本机侧 [targetHost]:[targetPort]。
  const ForwardPort.remote({
    required int remotePort,
    String bindHost = loopbackBindHost,
    String targetHost = '127.0.0.1',
    required int targetPort,
    bool enabled = true,
    String note = '',
  }) : this(
         direction: ForwardPortDirection.remote,
         listenPort: remotePort,
         bindHost: bindHost,
         targetHost: targetHost,
         targetPort: targetPort,
         enabled: enabled,
         note: note,
       );

  static const loopbackBindHost = '127.0.0.1';
  static const anyBindHost = '0.0.0.0';
  static const allowedBindHosts = [loopbackBindHost, anyBindHost];

  final ForwardPortDirection direction;
  final int listenPort;
  final String bindHost;
  final String targetHost;
  final int targetPort;
  final bool enabled;
  final String note;

  bool get isLocal => direction.isLocal;
  bool get isRemote => direction.isRemote;
  bool get isWildcardBind => bindHost == anyBindHost;

  ForwardPort copyWith({
    ForwardPortDirection? direction,
    int? listenPort,
    String? bindHost,
    String? targetHost,
    int? targetPort,
    bool? enabled,
    String? note,
  }) => ForwardPort(
    direction: direction ?? this.direction,
    listenPort: listenPort ?? this.listenPort,
    bindHost: bindHost ?? this.bindHost,
    targetHost: targetHost ?? this.targetHost,
    targetPort: targetPort ?? this.targetPort,
    enabled: enabled ?? this.enabled,
    note: note ?? this.note,
  );

  Map<String, Object> toJson() => {
    if (isRemote) 'direction': direction.wireName,
    if (isRemote) 'remotePort': listenPort else 'localPort': listenPort,
    if (bindHost != loopbackBindHost) 'bindHost': bindHost,
    'targetHost': targetHost,
    'targetPort': targetPort,
    if (!enabled) 'enabled': enabled,
    if (note.isNotEmpty) 'note': note,
  };

  factory ForwardPort.fromJson(Map<String, dynamic> json) {
    final direction = ForwardPortDirection.fromWire(
      json['direction'] as String?,
    );
    final rawBindHost = (json['bindHost'] as String?)?.trim();
    final bindHost = rawBindHost == null || rawBindHost.isEmpty
        ? loopbackBindHost
        : rawBindHost;
    final rawNote = json['note'];
    final listenPort = direction.isRemote
        ? (json['remotePort'] ?? json['listenPort'] ?? json['localPort'])
        : (json['localPort'] ?? json['listenPort']);
    return ForwardPort(
      direction: direction,
      listenPort: listenPort as int,
      bindHost: bindHost,
      targetHost: json['targetHost'] as String? ?? '127.0.0.1',
      targetPort: json['targetPort'] as int,
      enabled: json['enabled'] as bool? ?? true,
      note: rawNote is String ? rawNote.trim() : '',
    );
  }

  static void validateAll(List<ForwardPort> ports, {bool allowEmpty = true}) {
    if (!allowEmpty) {
      if (ports.isEmpty) {
        throw StateError('请添加至少一组端口映射');
      }
      if (ports.every((port) => !port.enabled)) {
        throw StateError('请至少启用一组端口映射');
      }
    }
    final localPorts = <int>{};
    final remotePorts = <int>{};
    for (final port in ports) {
      if (port.bindHost != loopbackBindHost && port.bindHost != anyBindHost) {
        throw StateError(port.isRemote ? '请填写有效的远端监听地址' : '请填写有效的本地监听地址');
      }
      if (port.targetHost.trim().isEmpty ||
          RegExp(r'\s|[/\\]').hasMatch(port.targetHost)) {
        throw StateError('请填写有效的目标地址');
      }
      if (port.listenPort < 1 ||
          port.listenPort > 65535 ||
          port.targetPort < 1 ||
          port.targetPort > 65535) {
        throw StateError('请填写有效的端口（1-65535）');
      }
      if (port.note.length > 200 ||
          port.note.contains('\n') ||
          port.note.contains('\r')) {
        throw StateError('备注长度不能超过 200 个字符');
      }
      if (port.isRemote) {
        if (!remotePorts.add(port.listenPort)) {
          throw StateError('远程监听端口不能重复');
        }
      } else {
        if (!localPorts.add(port.listenPort)) {
          throw StateError('本地端口不能重复');
        }
      }
    }
  }

  @override
  bool operator ==(Object other) =>
      other is ForwardPort &&
      other.direction == direction &&
      other.listenPort == listenPort &&
      other.bindHost == bindHost &&
      other.targetHost == targetHost &&
      other.targetPort == targetPort &&
      other.enabled == enabled &&
      other.note == note;

  @override
  int get hashCode => Object.hash(
    direction,
    listenPort,
    bindHost,
    targetHost,
    targetPort,
    enabled,
    note,
  );
}
