import 'dart:async';
import 'dart:convert';
import 'dart:io' show InternetAddress, NetworkInterface, Platform, stderr;
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge.dart'
    show AnyhowException;
import 'package:path/path.dart' as path;
import 'package:path_provider/path_provider.dart';

import '../../domain/entities/file_entry.dart';
import '../../domain/entities/forward_port.dart';
import '../../domain/entities/global_dynamic_proxy_config.dart';
import '../../domain/entities/host.dart';
import '../../domain/entities/identity.dart';
import '../../domain/entities/proxy_config.dart';
import '../../domain/entities/small_text_file.dart';
import '../../domain/projects/code_project.dart';
import '../../domain/proxy/dynamic_proxy_engine.dart';
import '../../domain/proxy/proxy_tun.dart';
import '../../domain/proxy/system_proxy.dart';
import '../../domain/rdp/rdp_clipboard.dart';
import '../../domain/rdp/rdp_engine.dart';
import '../../domain/rdp/rdp_network_stats.dart';
import '../../domain/rdp/rdp_preferences.dart';
import '../../domain/ssh/agent_ops.dart';
import '../../domain/ssh/crontab.dart';
import '../../domain/ssh/docker_manager.dart';
import '../../domain/ssh/firewall.dart';
import '../../domain/ssh/host_key.dart';
import '../../domain/ssh/network_ports.dart';
import '../../domain/ssh/process_manager.dart';
import '../../domain/ssh/server_status.dart';
import '../../domain/ssh/ssh_agent.dart';
import '../../domain/ssh/ssh_engine.dart';
import '../../domain/ssh/ssh_public_key.dart';
import '../../domain/ssh/x11_forwarding.dart';
import '../../domain/terminal/local_terminal.dart';
import '../../domain/terminal/terminal_frame.dart';
import '../../domain/terminal/terminal_history.dart';
import '../../domain/vnc/vnc_engine.dart';
import '../../src/rust/api/agent_ops.dart' as agent;
import '../../src/rust/api/crontab.dart' as cron;
import '../../src/rust/api/desktop.dart' as desktop;
import '../../src/rust/api/docker.dart' as docker;
import '../../src/rust/api/firewall.dart' as firewall;
import '../../src/rust/api/network_ports.dart' as network_ports;
import '../../src/rust/api/paga_code.dart' as paga_code;
import '../../src/rust/api/page.dart' as page;
import '../../src/rust/api/proxy.dart' as proxy;
import '../../src/rust/api/ssh.dart' as rust;
import '../../src/rust/api/ssh_keys.dart' as ssh_keys;
import '../../src/rust/api/terminal.dart' as native_terminal;
import '../../src/rust/api/vnc.dart' as vnc;
import '../terminal/rust_local_terminal_engine.dart';
import '../terminal/rust_terminal_frame.dart';
import '../terminal/rust_terminal_recording.dart';
import 'docker_parser.dart';
import 'firewall_parser.dart';
import 'rdp_bitmap_cache.dart';
import 'rdp_connection_error.dart';
import 'rust_operation_tables.dart';
import 'rust_server_status.dart';
import 'rust_transfer_stream.dart';
import 'server_profile_parser.dart';
import 'terminal_directory_query.dart';
import 'terminal_history_query.dart';

page.PageGateway _pageSettings(SshGateway gateway) => page.PageGateway(
  serverHost: gateway.host.hostname,
  serverPort: gateway.host.port,
  clientId: gateway.host.pageClientId,
  token: gateway.credentials.password ?? '',
  serverFingerprint: gateway.host.pageServerFingerprint,
);

X11Status _x11Status(rust.SshX11Status status) => switch (status) {
  rust.SshX11Status.ready => X11Status.ready,
  rust.SshX11Status.noDisplay => X11Status.noDisplay,
  rust.SshX11Status.invalidDisplay => X11Status.invalidDisplay,
  rust.SshX11Status.noAuthority => X11Status.noAuthority,
  rust.SshX11Status.localUnavailable => X11Status.localUnavailable,
  rust.SshX11Status.authRejected => X11Status.authRejected,
  rust.SshX11Status.serverRejected => X11Status.serverRejected,
  rust.SshX11Status.timeout => X11Status.timeout,
  rust.SshX11Status.unavailable => X11Status.unavailable,
  rust.SshX11Status.interrupted => X11Status.interrupted,
};

/// Rust 引擎（russh）的 [SshEngine] 适配器。
///
/// 桥接层职责：域模型 ↔ FFI 参数转换、字节流 → UTF-8 解码（容忍分片的
/// 多字节字符）、异常语义转换。协议逻辑全部在 Rust 侧。
class RustSshEngine
    implements
        SshEngine,
        MoshEngine,
        X11DisplayProbe,
        PrivateKeyValidator,
        SshAgentKeyProvider,
        SshKeyGenerator,
        DynamicProxyEngine,
        GlobalDynamicProxyEngine {
  const RustSshEngine({this.readAgentEndpoint});

  final Future<String?> Function()? readAgentEndpoint;

  @override
  Future<X11Status> probeX11() async => _x11Status(await rust.sshProbeX11());

  Future<String?> _agentEndpoint() async {
    try {
      return await readAgentEndpoint?.call();
    } on Object {
      throw const SshEngineException('无法读取 SSH Agent 设置');
    }
  }

  @override
  Future<List<SshAgentKey>> listAgentKeys() async {
    final endpoint = await _agentEndpoint();
    try {
      final keys = await rust.sshListAgentKeys(endpoint: endpoint);
      return [
        for (final key in keys)
          SshAgentKey(
            fingerprint: key.fingerprint,
            algorithm: key.algorithm,
            comment: key.comment,
          ),
      ];
    } on AnyhowException catch (e) {
      throw SshEngineException(e.message.split('\n').first);
    }
  }

  @override
  Future<ProxyGatewaySession> connectSshGateway(
    SshGateway gateway, {
    List<String> directAddresses = const [],
    HostKeyVerifier? verifyHostKey,
    Future<void>? cancelled,
  }) async {
    gateway.chain;
    final session = await _connect(
      gateway.host,
      gateway.credentials,
      gateway: gateway.gateway,
      verifyHostKey: verifyHostKey,
      cancelled: cancelled,
      directAddresses: directAddresses,
    ) as _RustEngineSession;
    return _RustProxyGatewaySession(session);
  }

  @override
  Future<GlobalDynamicProxySession> startGlobalProxy(
    GlobalDynamicProxyConfig config, {
    required List<ProxyGatewayRoute> gateways,
    UpstreamProxyConfig? upstream,
    bool tunActive = false,
    Map<String, List<String>> tunControlAddresses = const {},
  }) async {
    config.validate(forStart: true);
    final tunLocalAddresses = await _readTunLocalAddresses(tunActive);
    final bindings = _buildGatewayBindings(gateways);
    try {
      final id = await proxy.proxyStartMulti(
        configJson: jsonEncode(
          config.toMultiEngineJson(
            gateways: [
              for (final gateway in gateways)
                (id: gateway.gatewayId, rules: gateway.rules),
            ],
            upstream: upstream,
            tunActive: tunActive,
            tunControlAddresses: tunControlAddresses,
            tunLocalAddresses: tunLocalAddresses,
          ),
        ),
        gateways: bindings,
      );
      return _RustGlobalProxySession(id);
    } on AnyhowException catch (e) {
      throw SshEngineException(e.message.split('\n').first, e);
    }
  }

  @override
  Future<DynamicProxySession> startProxy(
    ProxyConfig config, {
    SshGateway? gateway,
    UpstreamProxyConfig? upstream,
    Map<String, List<String>> tunControlAddresses = const {},
    HostKeyVerifier? verifyHostKey,
    Future<void>? cancelled,
  }) async {
    config.validate(forStart: true);
    _RustEngineSession? sshGateway;
    int? id;
    var wasCancelled = false;
    var finished = false;
    var success = false;
    Future<void> cleanup() async {
      try {
        if (id != null) await proxy.proxyStop(proxyId: id);
      } finally {
        await sshGateway?.close();
      }
    }

    void checkCancelled() {
      if (wasCancelled) throw const SshEngineException('连接已取消');
    }

    if (cancelled != null) {
      unawaited(
        cancelled.then((_) async {
          if (finished) return;
          wasCancelled = true;
          await cleanup();
        }),
      );
    }
    try {
      checkCancelled();
      if (gateway == null) throw const SshEngineException('所选网关不可用');
      final chain = gateway.chain;
      if (gateway.host.gatewayType == GatewayType.ssh) {
        final outermost = chain.first;
        final hostname = normalizeTunControlHostname(outermost.host.hostname);
        sshGateway = await _connect(
          gateway.host,
          gateway.credentials,
          gateway: gateway.gateway,
          verifyHostKey: verifyHostKey,
          cancelled: cancelled,
          directAddresses: outermost.host.gatewayType == GatewayType.ssh
              ? (tunControlAddresses[hostname] ?? const [])
              : const [],
        ) as _RustEngineSession;
      }
      checkCancelled();
      final interfaces = config.usesTun && tunControlAddresses.isNotEmpty
          ? await NetworkInterface.list(
              includeLoopback: true,
              includeLinkLocal: true,
            )
          : const <NetworkInterface>[];
      final tunLocalAddresses = {
        for (final interface in interfaces)
          for (final address in interface.addresses)
            InternetAddress.fromRawAddress(address.rawAddress).address,
      }.toList();
      checkCancelled();
      id = await proxy.proxyStart(
        configJson: jsonEncode(
          config.toEngineJson(
            upstream: upstream,
            tunControlAddresses: tunControlAddresses,
            tunLocalAddresses: tunLocalAddresses,
          ),
        ),
        sshGatewayId: sshGateway?._sessionId,
        pageGateway: gateway.host.gatewayType == GatewayType.page
            ? _pageSettings(gateway)
            : null,
      );
      checkCancelled();
      success = true;
      return _RustProxySession(id, sshGateway);
    } on AnyhowException catch (e) {
      throw SshEngineException(e.message.split('\n').first, e);
    } finally {
      finished = true;
      if (!success) await cleanup();
    }
  }

  @override
  Future<void> validatePrivateKey(
    String privateKey, {
    String? passphrase,
  }) async {
    try {
      await rust.sshValidatePrivateKey(
        privateKey: privateKey,
        passphrase: passphrase,
      );
    } on Object {
      throw const SshEngineException('私钥格式无效或口令错误，请检查私钥与口令');
    }
  }

  @override
  Future<GeneratedSshKeyPair> generateKeyPair({
    required SshKeyAlgorithm algorithm,
    String comment = '',
    String? passphrase,
  }) async {
    try {
      final result = await ssh_keys.sshGenerateKeyPair(
        algorithm: algorithm.wireId,
        comment: comment,
        passphrase: passphrase,
      );
      return GeneratedSshKeyPair(
        privateKeyPem: result.privateKeyPem,
        publicKeyOpenSsh: result.publicKeyOpenssh,
        fingerprintSha256: result.fingerprintSha256,
        algorithm: result.algorithm,
        comment: result.comment,
      );
    } on AnyhowException catch (e) {
      throw SshEngineException(e.message.split('\n').first);
    } on Object {
      throw const SshEngineException('生成 SSH 密钥对失败');
    }
  }

  @override
  Future<SshPublicKeyInfo> derivePublicKey(
    String privateKey, {
    String? passphrase,
  }) async {
    try {
      final result = await ssh_keys.sshDerivePublicKey(
        privateKey: privateKey,
        passphrase: passphrase,
      );
      return SshPublicKeyInfo(
        publicKeyOpenSsh: result.publicKeyOpenssh,
        fingerprintSha256: result.fingerprintSha256,
        algorithm: result.algorithm,
        comment: result.comment,
      );
    } on AnyhowException catch (e) {
      throw SshEngineException(e.message.split('\n').first);
    } on Object {
      throw const SshEngineException('私钥格式无效或口令错误，请检查私钥与口令');
    }
  }

  @override
  Future<SshEngineSession> connect(
    Host host,
    SshCredentials credentials, {
    HostKeyVerifier? verifyHostKey,
    Future<void>? cancelled,
    SshGateway? gateway,
  }) => _connect(
    host,
    credentials,
    verifyHostKey: verifyHostKey,
    cancelled: cancelled,
    gateway: gateway,
  );

  Future<SshEngineSession> _connect(
    Host host,
    SshCredentials credentials, {
    HostKeyVerifier? verifyHostKey,
    Future<void>? cancelled,
    SshGateway? gateway,
    List<String> directAddresses = const [],
  }) async => _RustEngineSession(
    await _connectNative(
      host,
      credentials,
      verifyHostKey: verifyHostKey,
      cancelled: cancelled,
      gateway: gateway,
      directAddresses: directAddresses,
    ),
    credentials.username ?? host.username,
    credentials.password,
  );

  @override
  Future<LocalTerminalProcess> connectMosh(
    Host host,
    SshCredentials credentials, {
    required HostKeyVerifier verifyHostKey,
    required Future<void> cancelled,
    required int cols,
    required int rows,
  }) async => RustLocalTerminalEngine.attachMosh(
    await _connectNative(
      host,
      credentials,
      verifyHostKey: verifyHostKey,
      cancelled: cancelled,
      moshSize: (cols: cols, rows: rows),
    ),
  );

  Future<int> _connectNative(
    Host host,
    SshCredentials credentials, {
    HostKeyVerifier? verifyHostKey,
    Future<void>? cancelled,
    SshGateway? gateway,
    List<String> directAddresses = const [],
    ({int cols, int rows})? moshSize,
  }) async {
    if (moshSize != null) {
      if (!host.moshEnabled || !host.hasValidServiceAuth || gateway != null) {
        throw const SshEngineException('Mosh 仅支持直连，请检查服务配置');
      }
    } else if (!host.supportsSshChannels) {
      throw SshEngineException.unsupportedChannels(host);
    }
    final hops = gateway?.chain ?? const <SshGateway>[];
    for (final hop in hops) {
      if (!hop.host.supportsSshChannels) {
        throw const SshEngineException('网关支持 SSH 或 Page 类型');
      }
    }
    final ownedIds = <int>{};
    var wasCancelled = false;
    var finished = false;
    if (cancelled != null) {
      unawaited(
        cancelled.then((_) async {
          if (finished) return;
          wasCancelled = true;
          for (final id in ownedIds.toList().reversed) {
            await rust.sshDisconnect(sessionId: id).catchError((Object _) {});
          }
        }),
      );
    }
    try {
      if (host.gatewayId != null && gateway?.host.id != host.gatewayId) {
        throw const SshEngineException('所选网关不可用，请检查服务的网关配置');
      }
      for (var i = 0; i < hops.length; i++) {
        final expectedParentId = hops[i].host.gatewayId;
        if (expectedParentId != null &&
            (i == 0 || hops[i - 1].host.id != expectedParentId)) {
          throw const SshEngineException('网关链路中的上级网关已不存在，请检查网关配置');
        }
      }
      if (verifyHostKey == null) {
        throw const SshEngineException('未配置主机密钥校验，已拒绝连接');
      }
      Future<rust.SshHandshake> handshakeDirect(Host endpoint) async {
        final addresses = directAddresses.isNotEmpty
            ? directAddresses
            : [endpoint.hostname];
        AnyhowException? lastError;
        for (final address in addresses) {
          if (wasCancelled) throw const SshEngineException('连接已取消');
          try {
            if (moshSize != null) {
              return await rust.moshHandshake(
                host: address,
                port: endpoint.port,
              );
            }
            return await rust.sshHandshake(host: address, port: endpoint.port);
          } on AnyhowException catch (error) {
            lastError = error;
          }
        }
        throw lastError!;
      }

      Future<int> connectEndpoint(
        Host endpoint,
        SshCredentials login, {
        int? gatewayId,
        page.PageGateway? pageGateway,
      }) async {
        if (wasCancelled) throw const SshEngineException('连接已取消');
        final handshake = pageGateway != null
            ? await rust.sshHandshakeViaPage(
                host: endpoint.hostname,
                port: endpoint.port,
                gateway: pageGateway,
              )
            : gatewayId == null
            ? await handshakeDirect(endpoint)
            : await rust.sshHandshakeViaGateway(
                host: endpoint.hostname,
                port: endpoint.port,
                gatewayId: gatewayId,
              );
        ownedIds.add(handshake.sessionId);
        if (wasCancelled) throw const SshEngineException('连接已取消');
        final accepted = await verifyHostKey(
          SshHostKey(
            hostname: endpoint.hostname,
            port: endpoint.port,
            keyType: handshake.keyType,
            fingerprint: handshake.fingerprint,
          ),
        );
        if (!accepted || wasCancelled) {
          throw const SshEngineException('主机密钥未获信任，已取消连接');
        }
        final username = login.username ?? endpoint.username;
        final agentEndpoint = login.authType == AuthType.agent
            ? await _agentEndpoint()
            : null;
        if (wasCancelled) throw const SshEngineException('连接已取消');
        final sessionId = switch (login.authType) {
          AuthType.password => await rust.sshAuthenticate(
            sessionId: handshake.sessionId,
            expectedFingerprint: handshake.fingerprint,
            username: username,
            password: login.password!,
          ),
          AuthType.privateKey => await rust.sshAuthenticatePrivateKey(
            sessionId: handshake.sessionId,
            expectedFingerprint: handshake.fingerprint,
            username: username,
            privateKey: login.privateKey!,
            passphrase: login.passphrase,
          ),
          AuthType.agent => await rust.sshAuthenticateAgent(
            sessionId: handshake.sessionId,
            expectedFingerprint: handshake.fingerprint,
            username: username,
            endpoint: agentEndpoint,
            keyFingerprint: login.agentFingerprint,
          ),
          _ => throw const SshEngineException('暂不支持此认证方式'),
        };
        if (wasCancelled) throw const SshEngineException('连接已取消');
        return sessionId;
      }

      int? prevSshId;
      page.PageGateway? pendingPageGateway;
      for (final hop in hops) {
        if (hop.host.gatewayType == GatewayType.page) {
          pendingPageGateway = _pageSettings(hop);
        } else {
          prevSshId = await connectEndpoint(
            hop.host,
            hop.credentials,
            gatewayId: prevSshId,
            pageGateway: pendingPageGateway,
          );
          pendingPageGateway = null;
        }
      }
      final sessionId = await connectEndpoint(
        host,
        credentials,
        gatewayId: prevSshId,
        pageGateway: pendingPageGateway,
      );
      if (moshSize != null) {
        // The bootstrap must be disconnected in finally, including on success.
        return await rust.moshOpen(
          sessionId: sessionId,
          udpPorts: host.moshUdpPorts,
          cols: moshSize.cols,
          rows: moshSize.rows,
        );
      }
      // Rust 目标会话接管网关链路的生命周期，关闭目标时沿上级递归关闭全部跳板。
      ownedIds.clear();
      return sessionId;
    } on SshEngineException {
      rethrow;
    } on AnyhowException catch (e) {
      throw SshEngineException(e.message.split('\n').first, e);
    } on Object catch (e) {
      throw SshEngineException(e.toString(), e);
    } finally {
      finished = true;
      for (final id in ownedIds.toList().reversed) {
        await rust.sshDisconnect(sessionId: id).catchError((Object _) {});
      }
    }
  }
}

bool get _desktopTextureEnabled =>
    (Platform.isWindows || Platform.isMacOS || Platform.isLinux) &&
    _allowsDesktopFeature(
      Platform.environment['PAGASHELL_RDP_TEXTURE'] ??
          const String.fromEnvironment('PAGASHELL_RDP_TEXTURE'),
    );

bool get _startupHardwareAccelerationEnabled =>
    const bool.fromEnvironment('PAGASHELL_RDP_GPU') ||
    Platform.environment['PAGASHELL_RDP_GPU'] == '1' ||
    Platform.environment['PAGASHELL_RDP_HWDEC'] == '1';

bool _allowsDesktopFeature(String? value) => value != '0' && value != 'false';

class RustRdpEngine implements RdpEngine {
  const RustRdpEngine({
    this.preferences,
    this.bitmapCache,
    this.readAgentEndpoint,
  });

  final Future<RdpPreferences> Function()? preferences;
  final RdpBitmapCache? bitmapCache;
  final Future<String?> Function()? readAgentEndpoint;

  static RdpPreferences get startupPreferences => RdpPreferences(
    performanceMode: const bool.fromEnvironment('PAGASHELL_RDP_PERFORMANCE'),
    hardwareAcceleration: _startupHardwareAccelerationEnabled,
  );

  @override
  Future<RdpEngineSession> connectDesktop(
    Host host,
    SshCredentials credentials, {
    required HostKeyVerifier verifyHostKey,
    Future<void>? cancelled,
    SshGateway? gateway,
    bool? audioPlaybackOverride,
  }) async {
    if (credentials.authType != AuthType.password) {
      throw const SshEngineException('RDP 仅支持密码认证，请修改所选凭证');
    }
    if (host.gatewayId != null && gateway?.host.id != host.gatewayId) {
      throw const SshEngineException('所选网关不可用，请检查服务的网关配置');
    }
    final hops = gateway?.chain ?? const <SshGateway>[];
    for (var i = 0; i < hops.length; i++) {
      final hop = hops[i];
      if (!hop.host.supportsSshChannels) {
        throw const SshEngineException('网关支持 SSH 或 Page 类型');
      }
      final expectedParentId = hop.host.gatewayId;
      if (expectedParentId != null &&
          (i == 0 || hops[i - 1].host.id != expectedParentId)) {
        throw const SshEngineException('网关链路中的上级网关已不存在，请检查网关配置');
      }
    }
    _RustEngineSession? sshGateway;
    int? id;
    var textureAttached = false;
    var wasCancelled = false;
    var finished = false;
    Future<void> cleanup() async {
      final sessionId = id;
      if (sessionId != null) {
        if (textureAttached) {
          textureAttached = false;
          await _RustDesktopSession.detachTextureForSession(sessionId);
        }
        await desktop
            .desktopDisconnect(sessionId: sessionId)
            .catchError((Object _) {});
      }
      await sshGateway?.close();
    }

    void checkCancelled() {
      if (wasCancelled) throw const SshEngineException('连接已取消');
    }

    if (cancelled != null) {
      unawaited(
        cancelled.then((_) async {
          if (finished) return;
          wasCancelled = true;
          await cleanup();
        }),
      );
    }
    var success = false;
    try {
      checkCancelled();
      if (gateway != null && gateway.host.gatewayType == GatewayType.ssh) {
        sshGateway =
            await RustSshEngine(readAgentEndpoint: readAgentEndpoint).connect(
              gateway.host,
              gateway.credentials,
              gateway: gateway.gateway,
              verifyHostKey: verifyHostKey,
              cancelled: cancelled,
            ) as _RustEngineSession;
      }
      checkCancelled();
      final desktop.DesktopHandshake prepared;
      // Register a cancellable worker before starting network I/O on any OS.
      final worker = await desktop.desktopWorkerOpen();
      id = worker.sessionId;
      checkCancelled();
      if (gateway?.host.gatewayType == GatewayType.page) {
        prepared = await desktop.desktopWorkerHandshakeViaPage(
          sessionId: id,
          host: host.hostname,
          port: host.port,
          gateway: _pageSettings(gateway!),
        );
      } else if (sshGateway != null) {
        prepared = await desktop.desktopWorkerHandshakeViaSsh(
          sessionId: id,
          host: host.hostname,
          port: host.port,
          sshGatewayId: sshGateway._sessionId,
        );
      } else {
        prepared = await desktop.desktopWorkerHandshake(
          sessionId: id,
          host: host.hostname,
          port: host.port,
        );
      }
      id = prepared.sessionId;
      checkCancelled();
      if (!await verifyHostKey(
        SshHostKey(
          hostname: host.hostname,
          port: host.port,
          keyType: 'X.509 SHA-256',
          fingerprint: prepared.fingerprint,
          protocol: ServerIdentityProtocol.rdp,
          certificateError: prepared.certificateError,
        ),
      )) {
        throw const SshEngineException('RDP 证书未获信任，已取消连接');
      }
      checkCancelled();
      final keyboardState = await _windowsRdpKeyboardState();
      final options = await preferences?.call() ?? startupPreferences;
      final audioPlayback = audioPlaybackOverride ?? options.audioPlayback;
      final useGpuCompositing =
          options.hardwareAcceleration &&
          _allowsDesktopFeature(Platform.environment['PAGASHELL_RDP_GPU']);
      final useH264HardwareDecoding =
          options.hardwareAcceleration &&
          _allowsDesktopFeature(Platform.environment['PAGASHELL_RDP_HWDEC']);
      checkCancelled();
      if (_desktopTextureEnabled) {
        textureAttached = await _RustDesktopSession.attachTextureForSession(id);
      }
      final cache = await bitmapCache?.config();
      checkCancelled();
      await desktop.desktopAuthenticate(
        sessionId: id,
        expectedFingerprint: prepared.fingerprint,
        username: credentials.username ?? host.username,
        password: credentials.password!,
        domain: credentials.rdpDomain ?? host.rdpDomain,
        keyboardLayout: keyboardState?['layout'],
        performanceMode: options.performanceMode,
        audioPlayback: audioPlayback,
        gpuCompositing: textureAttached && useGpuCompositing,
        h264HardwareDecoding: useH264HardwareDecoding,
        bitmapCache: cache,
        rdpDriveMappings: [
          for (final mapping in host.rdpDriveMappings)
            desktop.DesktopDriveMapping(
              name: mapping.name,
              localPath: mapping.localPath,
            ),
        ],
      );
      checkCancelled();
      success = true;
      return _RustRdpDesktopSession(
        id,
        sshGateway,
        audioPlayback: audioPlayback,
        preAttachedTexture: textureAttached,
      );
    } on AnyhowException catch (e) {
      checkCancelled();
      throw rdpConnectionError(e.message, cause: e);
    } finally {
      finished = true;
      if (!success) await cleanup();
    }
  }
}

class RustVncEngine implements VncEngine {
  const RustVncEngine({this.preferences, this.readAgentEndpoint});

  final Future<RdpPreferences> Function()? preferences;
  final Future<String?> Function()? readAgentEndpoint;

  @override
  Future<RdpEngineSession> connectDesktop(
    Host host,
    SshCredentials credentials, {
    required HostKeyVerifier verifyHostKey,
    Future<void>? cancelled,
    SshGateway? gateway,
    bool? audioPlaybackOverride,
  }) async {
    if (credentials.authType != AuthType.password) {
      throw const SshEngineException('VNC 仅支持密码认证，请修改所选凭证');
    }
    if (host.gatewayId != null && gateway?.host.id != host.gatewayId) {
      throw const SshEngineException('所选网关不可用，请检查服务的网关配置');
    }
    final hops = gateway?.chain ?? const <SshGateway>[];
    for (var i = 0; i < hops.length; i++) {
      final hop = hops[i];
      if (!hop.host.supportsSshChannels) {
        throw const SshEngineException('网关支持 SSH 或 Page 类型');
      }
      final expectedParentId = hop.host.gatewayId;
      if (expectedParentId != null &&
          (i == 0 || hops[i - 1].host.id != expectedParentId)) {
        throw const SshEngineException('网关链路中的上级网关已不存在，请检查网关配置');
      }
    }
    _RustEngineSession? sshGateway;
    int? id;
    var textureAttached = false;
    var wasCancelled = false;
    var finished = false;
    var success = false;
    Future<void> cleanup() async {
      final sessionId = id;
      if (sessionId != null) {
        if (textureAttached) {
          textureAttached = false;
          await _RustDesktopSession.detachTextureForSession(sessionId);
        }
        await vnc.vncDisconnect(sessionId: sessionId).catchError((Object _) {});
      }
      await sshGateway?.close();
    }

    void checkCancelled() {
      if (wasCancelled) throw const SshEngineException('连接已取消');
    }

    if (cancelled != null) {
      unawaited(
        cancelled.then((_) async {
          if (finished) return;
          wasCancelled = true;
          await cleanup();
        }),
      );
    }
    try {
      checkCancelled();
      if (gateway != null && gateway.host.gatewayType == GatewayType.ssh) {
        sshGateway =
            await RustSshEngine(readAgentEndpoint: readAgentEndpoint).connect(
              gateway.host,
              gateway.credentials,
              gateway: gateway.gateway,
              verifyHostKey: verifyHostKey,
              cancelled: cancelled,
            ) as _RustEngineSession;
      }
      checkCancelled();
      final username = (credentials.username ?? host.username).trim();
      final pageGateway = gateway?.host.gatewayType == GatewayType.page
          ? _pageSettings(gateway!)
          : null;
      final options = await preferences?.call() ?? const RdpPreferences();
      final audioPlayback = audioPlaybackOverride ?? options.audioPlayback;
      checkCancelled();
      final worker = await vnc.vncWorkerOpen();
      id = worker.sessionId;
      checkCancelled();
      await vnc.vncWorkerConnect(
        sessionId: id,
        host: host.hostname,
        port: host.port,
        username: username,
        password: credentials.password ?? '',
        audioPlayback: audioPlayback,
        sshGatewayId: sshGateway?._sessionId,
        pageGateway: pageGateway,
      );
      checkCancelled();
      if (_desktopTextureEnabled) {
        textureAttached = await _RustDesktopSession.attachTextureForSession(id);
      }
      checkCancelled();
      success = true;
      return _RustVncDesktopSession(
        id,
        sshGateway,
        audioPlayback: audioPlayback,
        preAttachedTexture: textureAttached,
      );
    } on AnyhowException catch (e) {
      checkCancelled();
      if (e.message.contains('VNC_ARD_USERNAME_REQUIRED')) {
        throw VncAuthenticationException(
          'macOS 屏幕共享需要使用系统用户名和密码登录。',
          requiresUsername: true,
          cause: e,
        );
      }
      if (e.message.contains('VNC_ARD_AUTH_FAILED')) {
        throw VncAuthenticationException(
          'macOS 用户名或密码无效，或该用户无屏幕共享/远程管理权限，请核对后重试。',
          requiresUsername: true,
          cause: e,
        );
      }
      if (e.message.contains('VNC_AUTH_FAILED')) {
        throw VncAuthenticationException('VNC 服务器未接受密码，请重新输入。', cause: e);
      }
      throw SshEngineException(e.message.split('\n').first, e);
    } finally {
      finished = true;
      if (!success) await cleanup();
    }
  }
}

Future<Map<String, int>?> _windowsRdpKeyboardState() async {
  if (!Platform.isWindows) return null;
  const channel = MethodChannel('pagashell/rdpKeyboard');
  try {
    return await channel.invokeMapMethod<String, int>('state');
  } on PlatformException {
    return null;
  } on MissingPluginException {
    return null;
  }
}

class _RustRdpDesktopSession extends _RustDesktopSession
    implements RdpBatchInputSession, RdpKeyboardSyncSession {
  _RustRdpDesktopSession(
    super.id,
    super.gateway, {
    required super.audioPlayback,
    super.preAttachedTexture = false,
  });

  @override
  Future<void> synchronizeKeyboard(int toggleFlags) async {
    final state = await _windowsRdpKeyboardState();
    await _input(kind: 3, flags: state?['toggleFlags'] ?? toggleFlags);
  }

  @override
  Future<void> inputBatch(List<RdpInputEvent> events) async {
    if (_closed) return;
    try {
      await desktop.desktopInputBatch(
        sessionId: id,
        events: [
          for (final event in events)
            switch (event) {
              RdpKeyInput() => desktop.DesktopInputEvent(
                pointer: false,
                code: event.scanCode,
                flags: (event.down ? 0 : 1) | (event.extended ? 2 : 0),
                x: 0,
                y: 0,
              ),
              RdpPointerInput() => desktop.DesktopInputEvent(
                pointer: true,
                code: event.wheel,
                flags: event.flags,
                x: event.x,
                y: event.y,
              ),
            },
        ],
      );
    } on AnyhowException catch (error) {
      throw _runtimeError(error);
    }
  }
}

class _RustVncDesktopSession extends _RustDesktopSession
    implements VncEngineSession, RdpBatchInputSession {
  _RustVncDesktopSession(
    super.id,
    super.gateway, {
    required super.audioPlayback,
    super.preAttachedTexture = false,
  }) : super(isVnc: true);

  @override
  Future<void> keySymbol(int keysym, {required bool down}) =>
      _input(code: keysym, flags: down ? 0 : 1);

  @override
  Future<void> inputBatch(List<RdpInputEvent> events) async {
    if (_closed) return;
    try {
      await vnc.vncInputBatch(
        sessionId: id,
        events: [
          for (final event in events)
            switch (event) {
              RdpKeyInput() => vnc.VncInputEvent(
                pointer: false,
                code: event.scanCode,
                flags: event.down ? 0 : 1,
                x: 0,
                y: 0,
              ),
              RdpPointerInput() => vnc.VncInputEvent(
                pointer: true,
                code: event.wheel,
                flags: event.flags,
                x: event.x,
                y: event.y,
              ),
            },
        ],
      );
    } on AnyhowException catch (error) {
      throw SshEngineException(error.message.split('\n').first, error);
    }
  }
}

class _RustDesktopSession
    implements
        RdpEngineSession,
        RdpNetworkSession,
        RdpAudioSession,
        RdpClipboardSession,
        RdpFrameVisibilitySession,
        RdpPresentationSession {
  _RustDesktopSession(
    this.id,
    this.gateway, {
    required bool audioPlayback,
    this.isVnc = false,
    bool preAttachedTexture = false,
  }) : _audioMode = audioPlayback
           ? DesktopAudioMode.playing
           : DesktopAudioMode.disabled {
    _textureWanted = preAttachedTexture;
    if (preAttachedTexture) {
      _textureRegistration = Future<bool>.value(true);
    }
  }
  static const _textureChannel = MethodChannel('pagashell/rdpTexture');

  static Future<bool> attachTextureForSession(int sessionId) async {
    try {
      return await _textureChannel.invokeMethod<bool>('attach', sessionId) ??
          false;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  static Future<void> detachTextureForSession(int sessionId) async {
    try {
      await _textureChannel.invokeMethod<void>('detach', sessionId);
    } on PlatformException {
      // The runner also unregisters textures when its window closes.
    } on MissingPluginException {
      // The engine may already have been torn down.
    }
  }

  final int id;
  final _RustEngineSession? gateway;
  final bool isVnc;
  bool _textureWanted = false;
  bool _closed = false;
  Future<void>? _closing;
  Future<bool>? _textureRegistration;
  _RdpPresentationIntervals? _presentationTimings;
  int? _frameStreamToken;
  void Function()? _resumeFrames;
  bool _framesVisible = true;
  bool get _traceFrames =>
      Platform.environment['PAGASHELL_RDP_TRACE_FRAMES'] == '1';

  @override
  void setFramesVisible(bool visible) {
    _framesVisible = visible;
    if (!visible) _presentationTimings?.pause();
    if (_frameStreamToken case final token?) {
      desktop.desktopFrameStreamSetVisible(
        sessionId: id,
        token: token,
        visible: visible,
      );
    }
    if (visible) _resumeFrames?.call();
  }

  @override
  Future<void> suspendPresentation() async {
    if (_closed) return;
    _networkTimer?.cancel();
    _networkTimer = null;
    await _detachTexture(preserveIntent: true);
  }

  @override
  Future<void> resumePresentation() async {
    if (_closed || !_textureWanted || _textureRegistration != null) return;
    if (await attachTextureForSession(id)) {
      _textureRegistration = Future<bool>.value(true);
    }
  }

  RdpNetworkStats? _latestNetworkStats;
  StreamController<RdpNetworkStats>? _networkController;
  Timer? _networkTimer;
  bool _networkPolling = false;

  static RdpNetworkStats _mapNetworkStats(desktop.DesktopNetworkStats raw) =>
      RdpNetworkStats(
        rttMs: raw.rttMs,
        throughputKbps: raw.throughputKbps,
        bandwidthKbps: raw.bandwidthKbps,
        packetLossPermille: raw.packetLossPermille,
        fps: raw.fps,
        signalLevel: raw.signalLevel,
        qualityTier: RdpQualityTier.fromWire(raw.qualityTier),
        qualityMode: RdpQualityMode.fromWire(raw.qualityMode),
        transport: RdpTransportKind.fromWire(raw.transportKind),
      );

  @override
  RdpNetworkStats? get latestNetworkStats => _latestNetworkStats;

  @override
  Stream<RdpNetworkStats> get networkStats {
    _networkController ??= StreamController<RdpNetworkStats>.broadcast(
      onListen: _startNetworkPolling,
      onCancel: _stopNetworkPolling,
    );
    return _networkController!.stream;
  }

  void _startNetworkPolling() {
    if (_closed || _networkTimer != null) return;
    unawaited(_pollNetworkStats());
    _networkTimer = Timer.periodic(
      const Duration(seconds: 1),
      (_) => unawaited(_pollNetworkStats()),
    );
  }

  void _stopNetworkPolling() {
    if (_networkController?.hasListener ?? false) return;
    _networkTimer?.cancel();
    _networkTimer = null;
  }

  Future<void> _pollNetworkStats() async {
    if (_closed || _networkPolling) return;
    final controller = _networkController;
    if (controller == null || controller.isClosed || !controller.hasListener) {
      return;
    }
    _networkPolling = true;
    try {
      final raw = await (isVnc
          ? vnc.vncNetworkStats
          : desktop.desktopNetworkStats)(sessionId: id);
      if (_closed || controller.isClosed) return;
      final stats = _mapNetworkStats(raw);
      if (_latestNetworkStats != stats) {
        _latestNetworkStats = stats;
        controller.add(stats);
      }
    } on Object {
      // Transient IPC/shutdown errors are handled by the primary frame stream.
    } finally {
      _networkPolling = false;
    }
  }

  DesktopAudioMode _audioMode;
  @override
  DesktopAudioMode get audioMode => _audioMode;

  @override
  Future<void> setAudioPlayback(bool enabled) async {
    if (_closed || enabled == (_audioMode == DesktopAudioMode.playing)) return;
    if (!isVnc && _audioMode == DesktopAudioMode.disabled) {
      throw const SshEngineException('需要重新连接以启用远端声音');
    }
    try {
      await (isVnc ? vnc.vncSetAudioPlayback : desktop.desktopSetAudioPlayback)(
        sessionId: id,
        enabled: enabled,
      );
      if (_closed) return;
      _audioMode = enabled
          ? DesktopAudioMode.playing
          : isVnc
          ? DesktopAudioMode.disabled
          : DesktopAudioMode.muted;
    } on AnyhowException catch (error) {
      throw _runtimeError(error);
    }
  }

  @override
  Future<void> setQualityMode(RdpQualityMode mode) async {
    if (_closed) return;
    try {
      await (isVnc ? vnc.vncSetQualityMode : desktop.desktopSetQualityMode)(
        sessionId: id,
        mode: mode.wireValue,
      );
      await _pollNetworkStats();
    } on AnyhowException catch (error) {
      throw SshEngineException(error.message.split('\n').first, error);
    }
  }

  Future<void> _detachTexture({bool preserveIntent = false}) async {
    final registration = _textureRegistration;
    if (!preserveIntent) _textureWanted = false;
    if (registration == null) return;
    _textureRegistration = preserveIntent ? null : Future<bool>.value(false);
    if (!await registration) return;
    await detachTextureForSession(id);
  }

  SshEngineException _runtimeError(AnyhowException error) => isVnc
      ? SshEngineException(error.message.split('\n').first, error)
      : rdpSessionError(error.message, cause: error);

  @override
  Stream<RdpFrame> get frames => _desktopFrames();

  Stream<RdpFrame> _desktopFrames() {
    int? token;
    int? consumed;
    StreamSubscription<desktop.DesktopFrame>? source;
    late final StreamController<RdpFrame> controller;
    if (_traceFrames) {
      _presentationTimings = _RdpPresentationIntervals(isVnc ? 'VNC' : 'RDP');
    }

    void resume() {
      if (_closed ||
          !_framesVisible ||
          controller.isClosed ||
          !controller.hasListener ||
          (token != null && _frameStreamToken != token) ||
          controller.isPaused) {
        return;
      }
      final sequence = consumed;
      if (sequence != null && source != null) {
        consumed = null;
        desktop.desktopFrameConsume(
          sessionId: id,
          token: token!,
          sequence: sequence,
        );
        return;
      }
      if (source != null) return;
      try {
        token = desktop.desktopFrameStreamOpen(sessionId: id);
        _frameStreamToken = token;
        source = desktop
            .desktopFrameStream(sessionId: id, token: token!)
            .listen(
              (frame) {
                if (_closed ||
                    !controller.hasListener ||
                    _frameStreamToken != token) {
                  return;
                }
                if (_framesVisible) _presentationTimings?.delivered();
                consumed = frame.sequence;
                _publishFrame(controller, frame);
                // asyncMap pauses this controller for the duration of decoding.
                // The same pause also covers a hidden tab or a minimized window.
                resume();
              },
              onError: (Object error, StackTrace stack) {
                if (!_closed && controller.hasListener) {
                  controller.addError(
                    error is AnyhowException ? _runtimeError(error) : error,
                    stack,
                  );
                }
              },
              onDone: () => unawaited(controller.close()),
            );
        resume();
      } on Object catch (error, stack) {
        controller.addError(error, stack);
        unawaited(controller.close());
      }
    }

    controller = StreamController<RdpFrame>(
      sync: true,
      onListen: () {
        _resumeFrames = resume;
        consumed = 0;
        scheduleMicrotask(resume);
      },
      onResume: resume,
      onCancel: () async {
        if (identical(_resumeFrames, resume)) _resumeFrames = null;
        if (token case final current?) {
          if (_frameStreamToken == current) _frameStreamToken = null;
          desktop.desktopFrameStreamStop(sessionId: id, token: current);
        }
        await source?.cancel();
      },
    );
    return controller.stream;
  }

  void _publishFrame(
    StreamController<RdpFrame> controller,
    desktop.DesktopFrame frame,
  ) {
    final cursor = frame.cursor;
    controller.add(
      RdpFrame(
        width: frame.width,
        height: frame.height,
        rgba: frame.rgba,
        patchWidth: frame.bitmapWidth,
        patchHeight: frame.bitmapHeight,
        textureId: frame.textureId?.toInt(),
        tiles: [
          for (final tile in frame.tiles)
            RdpTile(
              x: tile.x,
              y: tile.y,
              width: tile.width,
              height: tile.height,
              sourceX: tile.sourceX,
              sourceY: tile.sourceY,
            ),
        ],
        cursor: cursor == null
            ? null
            : RdpCursor(
                kind: switch (cursor.kind) {
                  1 => RdpCursorKind.hidden,
                  2 => RdpCursorKind.bitmap,
                  _ => RdpCursorKind.system,
                },
                width: cursor.width,
                height: cursor.height,
                hotspotX: cursor.hotspotX,
                hotspotY: cursor.hotspotY,
                rgba: cursor.rgba,
              ),
      ),
    );
    if (frame.textureId == null) {
      // Native upload already failed and Rust sent a fresh CPU frame.
      unawaited(_detachTexture());
    }
  }

  Future<void> _input({
    int kind = 0,
    int code = 0,
    int flags = 0,
    int x = 0,
    int y = 0,
    String text = '',
  }) async {
    if (_closed) return;
    try {
      await (isVnc ? vnc.vncInput : desktop.desktopInput)(
        sessionId: id,
        kind: kind,
        code: code,
        flags: flags,
        x: x,
        y: y,
        text: text,
      );
    } on AnyhowException catch (e) {
      throw _runtimeError(e);
    }
  }

  @override
  Future<void> key(int scanCode, {required bool down, bool extended = false}) =>
      _input(code: scanCode, flags: (down ? 0 : 1) | (extended ? 2 : 0));
  @override
  Future<void> pointer(int x, int y, int flags, {int wheel = 0}) =>
      _input(kind: 1, x: x, y: y, flags: flags, code: wheel);
  @override
  Future<void> text(String text) => _input(kind: 2, text: text);
  @override
  Future<bool> resize(int width, int height) async {
    if (_closed) {
      throw SshEngineException(isVnc ? 'VNC 会话已关闭' : 'RDP 会话已关闭');
    }
    try {
      return await (isVnc ? vnc.vncResize : desktop.desktopResize)(
        sessionId: id,
        width: width,
        height: height,
      );
    } on AnyhowException catch (e) {
      throw _runtimeError(e);
    }
  }

  @override
  Stream<RdpClipboardEvent> get clipboardEvents async* {
    var sequence = 0;
    while (!_closed) {
      try {
        final event =
            await (isVnc
                ? vnc.vncClipboardEvent
                : desktop.desktopClipboardEvent)(
              sessionId: id,
              afterSequence: sequence,
            );
        if (_closed) return;
        if (event == null) continue;
        sequence = event.sequence;
        yield RdpClipboardEvent(
          kind: RdpClipboardEventKind.values[event.kind],
          offerId: event.offerId,
          content: ClipboardContent(text: event.text, files: event.files),
          transferred: event.transferred.toInt(),
          total: event.total.toInt(),
          error: event.error,
        );
      } on AnyhowException {
        if (_closed) return;
        throw SshEngineException(
          isVnc ? 'VNC 剪贴板已断开，请重新连接' : 'RDP 剪贴板已断开，请重新连接',
        );
      }
    }
  }

  @override
  Future<void> setClipboardActive(bool active) async {
    if (_closed) return;
    if (isVnc) {
      await vnc.vncClipboardActive(sessionId: id, active: active);
      return;
    }
    final directory = active
        ? path.join((await getTemporaryDirectory()).path, 'rdp-clipboard')
        : '';
    await desktop.desktopClipboardActive(
      sessionId: id,
      active: active,
      cacheDirectory: directory,
    );
  }

  @override
  Future<void> updateClipboard(ClipboardContent content) async {
    if (_closed) return;
    try {
      if (isVnc) {
        await vnc.vncClipboardUpdate(sessionId: id, text: content.text);
        return;
      }
      await desktop.desktopClipboardUpdate(
        sessionId: id,
        text: content.text,
        files: content.files,
      );
    } on AnyhowException catch (error) {
      throw SshEngineException(error.message.split('\n').first);
    }
  }

  @override
  Future<void> requestClipboard(
    int offerId, {
    bool fileListOnly = false,
  }) async {
    if (_closed) return;
    try {
      if (isVnc) {
        await vnc.vncClipboardRequest(sessionId: id, offerId: offerId);
      } else {
        await desktop.desktopClipboardRequest(
          sessionId: id,
          offerId: offerId,
          fileListOnly: fileListOnly,
        );
      }
    } on AnyhowException catch (error) {
      throw SshEngineException(error.message.split('\n').first);
    }
  }

  @override
  Future<void> prepareClipboardPaste() async {
    if (!_closed && isVnc) await vnc.vncClipboardPreparePaste(sessionId: id);
  }

  @override
  Future<void> cancelClipboardTransfer() async {
    if (_closed) return;
    if (isVnc) {
      await vnc.vncClipboardCancel(sessionId: id);
    } else {
      await desktop.desktopClipboardCancel(sessionId: id);
    }
  }

  @override
  Future<void> close() => _closing ??= () async {
    _closed = true;
    _textureWanted = false;
    _networkTimer?.cancel();
    _networkTimer = null;
    if (_networkController != null && !_networkController!.isClosed) {
      unawaited(_networkController!.close());
    }
    _networkController = null;
    try {
      await (isVnc ? vnc.vncDisconnect : desktop.desktopDisconnect)(
        sessionId: id,
      );
    } finally {
      try {
        await _detachTexture();
      } finally {
        await gateway?.close();
      }
    }
  }();
}

class _RdpPresentationIntervals {
  _RdpPresentationIntervals(this.protocol);

  final String protocol;
  final _clock = Stopwatch()..start();
  final _samples = <int>[];
  int? _last;
  int? _lastReport;

  void pause() {
    _last = null;
    _lastReport = null;
    _samples.clear();
  }

  void delivered() {
    final now = _clock.elapsedMicroseconds;
    final last = _last;
    _last = now;
    if (last == null) return;
    _samples.add(now - last);
    if (_samples.length == 120 ||
        (_samples.length >= 2 && now - (_lastReport ??= last) >= 1000000)) {
      _samples.sort();
      final p95 = _samples[(_samples.length * 0.95).ceil() - 1] / 1000;
      try {
        stderr.writeln(
          'PagaShell $protocol present_interval_p95_ms=${p95.toStringAsFixed(2)}',
        );
      } on Object {
        // A GUI process may have no stderr attached.
      }
      _samples.clear();
      _lastReport = now;
    }
  }
}

class _RustSshExecHandle implements SshExecHandle {
  _RustSshExecHandle(
    this._sessionId,
    this._id,
    Stream<agent.SshExecEvent> events,
  ) {
    _events = StreamController<SshExecEvent>(onCancel: cancel);
    _subscription = events.listen(
      (event) {
        if (event.kind == 'started') {
          if (!_registered.isCompleted) _registered.complete(true);
          return;
        }
        if (_events.isClosed) return;
        final kind = switch (event.kind) {
          'stdout' => SshExecEventKind.stdout,
          'stderr' => SshExecEventKind.stderr,
          'exit' => SshExecEventKind.exit,
          _ => null,
        };
        if (kind != null) {
          _events.add(
            SshExecEvent(
              kind,
              data: event.data,
              exitCode: event.exitCode,
              timedOut: event.timedOut,
              cancelled: event.cancelled,
              truncated: event.truncated,
            ),
          );
        }
      },
      onError: (Object error, StackTrace stack) {
        if (!_registered.isCompleted) _registered.complete(false);
        if (!_events.isClosed) {
          _events.addError(
            const SshEngineException('SSH 后台命令未完成，请检查连接'),
            stack,
          );
        }
      },
      onDone: () {
        if (!_registered.isCompleted) _registered.complete(false);
        _finished = true;
        if (!_events.isClosed) {
          unawaited(_events.close());
        }
      },
    );
  }

  final int _sessionId, _id;
  static const _cancelTimeout = Duration(seconds: 2);
  final _registered = Completer<bool>();
  late final StreamController<SshExecEvent> _events;
  late final StreamSubscription<agent.SshExecEvent> _subscription;
  Future<void>? _cancelling;
  bool _finished = false;

  @override
  Stream<SshExecEvent> get events => _events.stream;

  @override
  Future<void> cancel() => _cancelling ??= () async {
    if (!_events.isClosed) unawaited(_events.close());
    try {
      // Stop can precede Rust registration. If the bridge loses the first
      // event, still attempt cancellation by session and operation ID.
      final registered = await _registered.future.timeout(
        _cancelTimeout,
        onTimeout: () => true,
      );
      if (registered && !_finished) {
        await agent
            .sshExecCancel(sessionId: _sessionId, execId: _id)
            .timeout(_cancelTimeout, onTimeout: () {});
      }
    } finally {
      await _subscription.cancel().timeout(_cancelTimeout, onTimeout: () {});
    }
  }();
}

class _RustPagaCodeChannel implements PagaCodeChannel {
  _RustPagaCodeChannel(this._session, this._connection);
  final int _session;
  final int _connection;

  @override
  Future<String> exchange(String frame) => paga_code.pagaCodeRequest(
    sessionId: _session,
    connectionId: _connection,
    frame: frame,
  );

  @override
  Future<void> close() =>
      paga_code.pagaCodeClose(sessionId: _session, connectionId: _connection);
}

class _RustEngineSession
    with RustTerminalRecorder
    implements
        SshEngineSession,
        ResumableSftpSession,
        RemoteCopySession,
        TransferTargetSource,
        SftpPermissionsSource,
        SmallTextFileAccess,
        ServerStatusSource,
        ServerProfileSource,
        SshExecSource,
        PagaCodeSource,
        RemoteCodeQuerySource,
        RemoteFileOpsSource,
        CrontabSource,
        ProcessManagerSource,
        NetworkPortsSource,
        FirewallSource,
        DockerManagerSource,
        DockerLogsSource,
        DockerContainerActions,
        DockerImageActions,
        DockerComposeActions,
        DockerTerminalSource,
        PortForwardSession,
        PublicKeyDeploySession,
        TerminalDirectorySource,
        TerminalHistorySource,
        X11TerminalSource,
        TerminalScreenSource {
  _RustEngineSession(this._sessionId, this._username, String? password) {
    // The one-line askpass protocol cannot represent all SSH passwords.
    // Check once, never encode or inspect a password while building a pane.
    if (password != null &&
        password.isNotEmpty &&
        !password.contains(RegExp(r'[\x00\r\n]')) &&
        utf8.encode(password).length <= 1024) {
      _password = password;
    }
  }

  final String _username;
  String? _password;

  @override
  String? get passwordUsername => _password == null ? null : _username;

  @override
  int get recordingId => _sessionId;
  @override
  bool get recordsSsh => true;

  static int _nextExecId = 0;

  @override
  Future<PagaCodeChannel> openPagaCode() async {
    if (_closed) throw const SshEngineException('终端已关闭');
    final id = await paga_code.pagaCodeOpen(sessionId: _sessionId);
    return _RustPagaCodeChannel(_sessionId, id);
  }

  @override
  SshExecHandle startExec(String command, {required int timeoutSecs}) {
    if (_closed) throw const SshEngineException('终端已关闭');
    _nextExecId = (_nextExecId + 1) & 0xffffffff;
    return _RustSshExecHandle(
      _sessionId,
      _nextExecId,
      agent.sshExecStream(
        sessionId: _sessionId,
        execId: _nextExecId,
        command: command,
        timeoutSecs: timeoutSecs,
      ),
    );
  }

  @override
  SshExecHandle startCodeQuery(String query) {
    if (_closed) throw const SshEngineException('终端已关闭');
    _nextExecId = (_nextExecId + 1) & 0xffffffff;
    return _RustSshExecHandle(
      _sessionId,
      _nextExecId,
      agent.sshCodeQueryStream(
        sessionId: _sessionId,
        execId: _nextExecId,
        query: query,
      ),
    );
  }

  @override
  Future<ServerProfile> readServerProfile() => _guard(() async {
    if (_closed) throw const SshEngineException('终端已关闭');
    return parseServerProfile(
      await agent.sshReadServerProfile(sessionId: _sessionId),
    );
  });

  @override
  Future<void> validateRemoteText(String content, {required String encoding}) =>
      _remoteFile(
        () => agent.sshValidateRemoteText(content: content, encoding: encoding),
      );

  @override
  Future<RemoteTextSnapshot> readRemoteText(
    String path, {
    required bool useSudo,
    String? encoding,
    String? knownSha256,
  }) => _remoteFile(() async {
    final file = await agent.sshReadRemoteText(
      sessionId: _sessionId,
      path: path,
      useSudo: useSudo,
      encoding: encoding,
      knownSha256: knownSha256,
    );
    return RemoteTextSnapshot(
      text: file.text,
      sha256: file.sha256,
      sizeBytes: file.sizeBytes,
      modifiedUnix: file.modifiedUnix,
      usedSudo: file.usedSudo,
      unchanged: file.unchanged,
    );
  });

  @override
  Future<RemoteWriteResult> writeRemoteText(
    String path,
    String content, {
    required String? expectedSha256,
    required bool createIfMissing,
    required bool createParentDirs,
    required String backupSuffix,
    required bool useSudo,
    String? encoding,
  }) => _remoteFile(() async {
    final result = await agent.sshWriteRemoteText(
      sessionId: _sessionId,
      request: agent.RemoteWriteRequest(
        path: path,
        content: content,
        expectedSha256: expectedSha256,
        createIfMissing: createIfMissing,
        createParentDirs: createParentDirs,
        backupSuffix: backupSuffix,
        useSudo: useSudo,
        encoding: encoding,
      ),
    );
    return RemoteWriteResult(
      sha256: result.newSha256,
      backupPath: result.backupPath,
      createdNew: result.createdNew,
      usedSudo: result.usedSudo,
    );
  });

  @override
  Future<void> restoreRemoteBackup(
    String path, {
    required String? backupPath,
    required String currentSha256,
    required String? backupSha256,
    required bool useSudo,
  }) => _remoteFile(
    () => agent.sshRestoreRemoteBackup(
      sessionId: _sessionId,
      path: path,
      backupPath: backupPath,
      expectedCurrentSha256: currentSha256,
      expectedBackupSha256: backupSha256,
      useSudo: useSudo,
    ),
  );

  Future<T> _remoteFile<T>(Future<T> Function() operation) async {
    if (_closed) throw const RemoteFileOpsException(RemoteFileError.failed);
    try {
      return await operation();
    } on AnyhowException catch (error) {
      throw RemoteFileOpsException(switch (error.message
          .split('\n')
          .first
          .trim()) {
        'FILE_NOT_FOUND' => RemoteFileError.notFound,
        'FILE_CONFLICT' || 'FILE_ALREADY_EXISTS' => RemoteFileError.conflict,
        'SUDO_PASSWORD_REQUIRED' => RemoteFileError.sudoPasswordRequired,
        'INVALID_TARGET' => RemoteFileError.invalidTarget,
        'INVALID_ENCODING' ||
        '仅支持 UTF-8 文本文件' => RemoteFileError.invalidEncoding,
        'SENSITIVE_FILE' => RemoteFileError.sensitive,
        'FILE_TOO_LARGE' || '文本文件不能超过 2 MiB' => RemoteFileError.tooLarge,
        'REMOTE_FILE_OUTCOME_UNKNOWN' => RemoteFileError.outcomeUnknown,
        _ => RemoteFileError.failed,
      });
    }
  }

  @override
  Future<SmallTextFile> readSmallText(String path) => _guard(() async {
    final file = await rust.sftpReadText(sessionId: _sessionId, path: path);
    final timestamp = file.modifiedUnix;
    return SmallTextFile(
      file.text,
      timestamp == null
          ? null
          : DateTime.fromMillisecondsSinceEpoch(timestamp * 1000),
    );
  });

  @override
  Future<void> saveSmallText(
    String path,
    SmallTextFile original,
    String text,
  ) => _guard(
    () => rust.sftpSaveText(
      sessionId: _sessionId,
      path: path,
      original: rust.SftpTextFile(
        text: original.text,
        modifiedUnix: original.modified == null
            ? null
            : original.modified!.millisecondsSinceEpoch ~/ 1000,
      ),
      text: text,
    ),
  );

  final int _sessionId;
  bool _closed = false;

  // 终端输入串行发送：同时只有一个 sshWrite 在途，期间的输入合并为下一次
  // 调用。各自独立的异步 FFI 调用在多线程运行时上不保证执行顺序，快速输入
  // 或分片粘贴可能乱序；合并也减少了逐键的跨语言调用与全局会话锁竞争。
  final _pendingInput = BytesBuilder(copy: false);
  bool _writingInput = false;
  bool _awaitingShellFrame = false;

  @override
  Stream<PortForwardEvent> startPortForwards(List<ForwardPort> ports) async* {
    if (_closed) throw const SshEngineException('端口转发已断开');
    try {
      await for (final event in rust.sshStartPortForwards(
        sessionId: _sessionId,
        ports: [
          for (final port in ports)
            rust.ForwardPortSpec(
              direction: port.isRemote
                  ? rust.ForwardPortDirection.remote
                  : rust.ForwardPortDirection.local,
              listenPort: port.listenPort,
              bindHost: port.bindHost,
              targetHost: port.targetHost,
              targetPort: port.targetPort,
            ),
        ],
      )) {
        yield PortForwardEvent(
          kind: event.kind,
          direction: switch (event.direction) {
            rust.ForwardPortDirection.local => ForwardPortDirection.local,
            rust.ForwardPortDirection.remote => ForwardPortDirection.remote,
            null => null,
          },
          listenPort: event.listenPort,
          message: event.message,
        );
      }
    } on AnyhowException catch (e) {
      throw SshEngineException(e.message.split('\n').first, e);
    }
  }

  @override
  Future<ServerStatusSample> readServerStatus({ServerStatusSample? previous}) =>
      _guard(() async {
        if (_closed) throw const SshEngineException('终端已关闭');
        final prior = previous is RustServerStatus ? previous : null;
        return RustServerStatus.fromNative(
          await rust.sshReadStatusSample(
            sessionId: _sessionId,
            previous: prior?.baseline,
          ),
          prior,
        );
      });

  @override
  Future<ProcessSnapshot> readProcesses({ProcessSnapshot? previous}) =>
      _guard(() async {
        if (_closed) throw const SshEngineException('进程管理连接已关闭');
        final sample = await rust.sshReadProcesses(
          sessionId: _sessionId,
          previous: previous is RustProcessSnapshot
              ? previous.sample.table
              : null,
        );
        return RustProcessSnapshot(sample);
      });

  @override
  Future<NetworkPortsSnapshot> readNetworkPorts() => _guard(() async {
    if (_closed) throw const SshEngineException('网络端口连接已关闭');
    return rustNetworkPorts(
      await network_ports.sshReadNetworkPorts(sessionId: _sessionId),
    );
  });

  @override
  Future<CrontabSnapshot> readCrontab() => _guard(() async {
    if (_closed) throw const SshEngineException('SSH 会话已关闭，请重新连接');
    return _crontab(await cron.sshReadCrontab(sessionId: _sessionId));
  });

  @override
  Future<CrontabSnapshot> writeCrontab({
    required String expected,
    required String content,
  }) => _guard(() async {
    if (_closed) throw const SshEngineException('SSH 会话已关闭，请重新连接');
    return _crontab(
      await cron.sshWriteCrontab(
        sessionId: _sessionId,
        expected: expected,
        content: content,
      ),
    );
  });

  static CrontabSnapshot _crontab(cron.RemoteCrontab table) => CrontabSnapshot(
    content: table.content,
    login: table.login,
    // Keep wall-clock values independent of the desktop time zone.
    serverTime: DateTime.parse('${table.serverTime}Z'),
    zone: table.zone,
  );

  @override
  Future<FirewallSnapshot> readFirewall() => _guard(() async {
    if (_closed) throw const SshEngineException('防火墙管理连接已关闭');
    return parseFirewallSnapshot(
      await firewall.sshReadFirewall(sessionId: _sessionId),
    );
  });

  @override
  Future<void> addFirewallRules(
    FirewallBackend backend,
    List<FirewallRuleInput> rules,
  ) => _guard(() async {
    if (_closed) throw const SshEngineException('防火墙管理连接已关闭');
    await firewall.sshAddFirewallRules(
      sessionId: _sessionId,
      backend: _firewallBackend(backend),
      rules: [for (final rule in rules) _firewallRuleSpec(rule)],
    );
  });

  @override
  Future<void> deleteFirewallRule(FirewallRule rule) => _guard(() async {
    if (_closed) throw const SshEngineException('防火墙管理连接已关闭');
    await firewall.sshDeleteFirewallRule(
      sessionId: _sessionId,
      backend: _firewallBackend(rule.backend),
      existingRaw: rule.rawRule,
    );
  });

  @override
  Future<void> runFirewallServiceAction(
    FirewallBackend backend,
    FirewallServiceAction action,
  ) => _guard(() async {
    if (_closed) throw const SshEngineException('防火墙管理连接已关闭');
    await firewall.sshRunFirewallServiceAction(
      sessionId: _sessionId,
      backend: _firewallBackend(backend),
      action: switch (action) {
        FirewallServiceAction.enable =>
          firewall.FirewallServiceActionKind.enable,
        FirewallServiceAction.disable =>
          firewall.FirewallServiceActionKind.disable,
        FirewallServiceAction.reload =>
          firewall.FirewallServiceActionKind.reload,
      },
    );
  });

  static firewall.FirewallBackendKind _firewallBackend(
    FirewallBackend backend,
  ) => switch (backend) {
    FirewallBackend.firewalld => firewall.FirewallBackendKind.firewalld,
    FirewallBackend.ufw => firewall.FirewallBackendKind.ufw,
    FirewallBackend.nftables => firewall.FirewallBackendKind.nftables,
    FirewallBackend.iptables => firewall.FirewallBackendKind.iptables,
  };

  static firewall.FirewallRuleSpec _firewallRuleSpec(FirewallRuleInput rule) =>
      firewall.FirewallRuleSpec(
        action: switch (rule.action) {
          FirewallAction.allow => firewall.FirewallActionKind.allow,
          FirewallAction.deny => firewall.FirewallActionKind.deny,
        },
        protocol: switch (rule.protocol) {
          FirewallProtocol.tcp => firewall.FirewallProtocolKind.tcp,
          FirewallProtocol.udp => firewall.FirewallProtocolKind.udp,
          FirewallProtocol.tcpUdp => firewall.FirewallProtocolKind.tcpUdp,
        },
        port: rule.port,
        source: rule.source,
        priority: rule.priority,
        comment: rule.comment,
      );

  @override
  Future<List<DockerResource>> readDockerResources(DockerResourceKind kind) =>
      _guard(() async {
        if (_closed) throw const SshEngineException('Docker 管理连接已关闭');
        return parseDockerResources(
          await docker.sshReadDockerResources(
            sessionId: _sessionId,
            kind: _dockerKind(kind),
          ),
          kind,
        );
      });

  @override
  Future<DockerLogSession> openDockerLogs(DockerResource container) =>
      _guard(() async {
        if (_closed || container.kind != DockerResourceKind.container) {
          throw const SshEngineException('无法打开容器日志，请检查连接');
        }
        final logs = _RustDockerLogSession(
          await docker.sshOpenDockerLogs(
            sessionId: _sessionId,
            containerId: container.id,
          ),
        );
        if (_closed) {
          await logs.close();
          throw const SshEngineException('Docker 管理连接已关闭');
        }
        return logs;
      });

  @override
  Future<DockerDetails> readDockerDetails(DockerResource resource) =>
      _guard(() async {
        if (_closed) throw const SshEngineException('Docker 管理连接已关闭');
        return parseDockerDetails(
          await docker.sshReadDockerDetails(
            sessionId: _sessionId,
            kind: _dockerKind(resource.kind),
            resourceId: resource.id,
          ),
          resource,
        );
      });

  @override
  Future<DockerActionResult> runDockerContainerAction(
    DockerResource container,
    DockerContainerAction action, {
    String? targetImage,
    bool forcePull = false,
  }) => _guard(() async {
    if (_closed) throw const SshEngineException('Docker 操作连接已关闭');
    if (container.kind != DockerResourceKind.container) {
      throw const SshEngineException('此操作仅支持容器');
    }
    final warning = await docker.sshRunDockerContainerAction(
      sessionId: _sessionId,
      containerId: container.id,
      action: switch (action) {
        DockerContainerAction.start => docker.DockerContainerAction.start,
        DockerContainerAction.stop => docker.DockerContainerAction.stop,
        DockerContainerAction.upgrade => docker.DockerContainerAction.upgrade,
        DockerContainerAction.delete => docker.DockerContainerAction.delete,
      },
      targetImage: targetImage,
      forcePull: forcePull,
    );
    return DockerActionResult(warning: warning);
  });

  @override
  Future<DockerActionResult> runDockerImageAction(
    DockerImageAction action, {
    DockerResource? image,
  }) => _guard(() async {
    if (_closed) throw const SshEngineException('Docker 操作连接已关闭');
    if (image != null && image.kind != DockerResourceKind.image) {
      throw const SshEngineException('此操作仅支持镜像');
    }
    await docker.sshRunDockerImageAction(
      sessionId: _sessionId,
      action: switch (action) {
        DockerImageAction.delete => docker.DockerImageAction.delete,
        DockerImageAction.pruneUntagged =>
          docker.DockerImageAction.pruneUntagged,
        DockerImageAction.pruneUnused => docker.DockerImageAction.pruneUnused,
      },
      imageId: image?.id,
    );
    return const DockerActionResult();
  });

  static docker.DockerResourceKind _dockerKind(DockerResourceKind kind) =>
      switch (kind) {
        DockerResourceKind.compose => docker.DockerResourceKind.compose,
        DockerResourceKind.container => docker.DockerResourceKind.container,
        DockerResourceKind.image => docker.DockerResourceKind.image,
        DockerResourceKind.network => docker.DockerResourceKind.network,
        DockerResourceKind.volume => docker.DockerResourceKind.volume,
      };

  @override
  Future<DockerActionResult> runDockerComposeAction(
    DockerResource project,
    DockerComposeAction action,
  ) => _guard(() async {
    if (_closed) throw const SshEngineException('Docker 操作连接已关闭');
    if (project.kind != DockerResourceKind.compose) {
      throw const SshEngineException('此操作仅支持编排');
    }
    final warning = await docker.sshRunDockerComposeAction(
      sessionId: _sessionId,
      projectName: project.id,
      action: switch (action) {
        DockerComposeAction.start => docker.DockerComposeAction.start,
        DockerComposeAction.stop => docker.DockerComposeAction.stop,
        DockerComposeAction.rebuild => docker.DockerComposeAction.rebuild,
        DockerComposeAction.delete => docker.DockerComposeAction.delete,
      },
    );
    return DockerActionResult(warning: warning);
  });

  @override
  Future<ProcessDetails> readProcessDetails(RemoteProcess process) =>
      _guard(() async {
        if (_closed) throw const SshEngineException('进程管理连接已关闭');
        return rustProcessDetails(
          await rust.sshReadProcessDetails(
            sessionId: _sessionId,
            pid: process.pid,
            startedAt: process.startedAt,
          ),
        );
      });

  @override
  Future<void> terminateProcess(RemoteProcess process) => _guard(() async {
    if (_closed) throw const SshEngineException('进程管理连接已关闭');
    await rust.sshTerminateProcess(
      sessionId: _sessionId,
      pid: process.pid,
      startedAt: process.startedAt,
    );
  });

  @override
  Future<String?> readTerminalDirectory() async =>
      _closed ? null : queryTerminalDirectory(this);

  @override
  Future<TerminalHistorySnapshot> readTerminalHistory() =>
      queryTerminalHistory(this);

  @override
  Stream<TerminalFrame> startTerminalShell({
    required int cols,
    required int rows,
    int scrollback = 10000,
  }) {
    if (_closed) throw const SshEngineException('终端已关闭');
    return rust
        .sshStartTerminal(
          sessionId: _sessionId,
          cols: cols,
          rows: rows,
          scrollback: scrollback,
        )
        .map(decodeTerminalFrame);
  }

  @override
  Stream<TerminalFrame> startX11Terminal({
    required int cols,
    required int rows,
    required void Function(X11Status status) onStatus,
    int scrollback = 10000,
  }) {
    if (_closed) throw const SshEngineException('终端已关闭');
    _awaitingShellFrame = true;
    return _bufferedShellFrames(
      rust
          .sshStartX11Terminal(
            sessionId: _sessionId,
            cols: cols,
            rows: rows,
            scrollback: scrollback,
          )
          .where((event) {
            if (event.status case final status?) onStatus(_x11Status(status));
            return event.frame != null;
          })
          .map((event) => event.frame!),
    );
  }

  @override
  Future<void> stopX11() => rust.sshStopX11(sessionId: _sessionId);

  @override
  Stream<TerminalFrame> startDockerTerminalShell({
    required DockerTerminalTarget target,
    required int cols,
    required int rows,
    int scrollback = 10000,
  }) {
    if (_closed) throw const SshEngineException('终端已关闭');
    _awaitingShellFrame = true;
    return _bufferedShellFrames(
      rust.sshStartDockerTerminal(
        sessionId: _sessionId,
        containerId: target.id,
        cols: cols,
        rows: rows,
        scrollback: scrollback,
      ),
    );
  }

  // X11 协商与容器预检可能等待数秒，PTY 就绪前保留输入。
  Stream<TerminalFrame> _bufferedShellFrames(
    Stream<native_terminal.TerminalFrame> frames,
  ) async* {
    try {
      yield* frames
          .map((frame) {
            _awaitingShellFrame = false;
            if (!_writingInput && _pendingInput.isNotEmpty) {
              unawaited(_drainInput());
            }
            return decodeTerminalFrame(frame);
          })
          .handleError((Object error, StackTrace stack) {
            Error.throwWithStackTrace(
              error is AnyhowException
                  ? SshEngineException(error.message.split('\n').first, error)
                  : error,
              stack,
            );
          });
    } on AnyhowException catch (e) {
      throw SshEngineException(e.message.split('\n').first, e);
    } finally {
      _awaitingShellFrame = false;
      _pendingInput.clear();
    }
  }

  @override
  Future<void> acknowledgeTerminalFrame(int frameId) => _guard(() async {
    if (_closed) return;
    rust.sshTerminalAck(sessionId: _sessionId, frameId: frameId);
  });

  @override
  void write(String data) {
    if (_closed || data.isEmpty) return;
    _pendingInput.add(utf8.encode(data));
    if (!_writingInput && !_awaitingShellFrame) unawaited(_drainInput());
  }

  Future<void> _drainInput() async {
    _writingInput = true;
    try {
      while (!_closed && !_awaitingShellFrame && _pendingInput.isNotEmpty) {
        final bytes = _pendingInput.takeBytes();
        try {
          await rust.sshWrite(sessionId: _sessionId, data: bytes);
        } on Object {
          // 与此前一致：终端关闭等写入失败由会话生命周期处理，不向输入方抛出。
        }
      }
    } finally {
      _writingInput = false;
    }
  }

  @override
  void resizeTerminal(int width, int height) {
    if (_closed) return;
    unawaited(
      rust
          .sshResize(sessionId: _sessionId, cols: width, rows: height)
          .catchError((Object _) {}),
    );
  }

  /// 每个传输的进程内唯一 id，供取消指令定位 Rust 侧的取消标志。
  static int _nextTransferId = 1;

  @override
  Future<bool?> targetIsDir(String path) =>
      _guard(() => rust.sftpTargetIsDir(sessionId: _sessionId, path: path));

  @override
  Future<List<SftpDirEntry>> listDir(String path) => _guard(() async {
    final entries = await rust.sftpListDir(sessionId: _sessionId, path: path);
    return [
      for (final e in entries)
        SftpDirEntry(
          name: e.name,
          isDir: e.isDir,
          size: e.size.toInt(),
          permissions: e.permissions,
          isSymlink: e.isSymlink,
          symlinkTarget: e.symlinkTarget,
          modified: e.modifiedUnix == BigInt.zero
              ? null
              : DateTime.fromMillisecondsSinceEpoch(
                  e.modifiedUnix.toInt() * 1000,
                ),
        ),
    ];
  });

  @override
  Future<String> canonicalize(String path) =>
      _guard(() => rust.sftpCanonicalize(sessionId: _sessionId, path: path));

  @override
  Stream<SftpTransferProgress> download(String remotePath, String localPath) =>
      _download(remotePath, localPath, resume: false);

  @override
  Stream<SftpTransferProgress> downloadResuming(
    String remotePath,
    String localPath,
  ) => _download(remotePath, localPath, resume: true);

  Stream<SftpTransferProgress> _download(
    String remotePath,
    String localPath, {
    required bool resume,
  }) {
    final transferId = _nextTransferId++;
    return _wrapTransfer(
      transferId,
      rust.sftpDownload(
        sessionId: _sessionId,
        transferId: transferId,
        remotePath: remotePath,
        localPath: localPath,
        resume: resume,
      ),
    );
  }

  @override
  Stream<SftpTransferProgress> upload(String localPath, String remotePath) =>
      _upload(localPath, remotePath, resume: false);

  @override
  Stream<SftpTransferProgress> uploadResuming(
    String localPath,
    String remotePath,
  ) => _upload(localPath, remotePath, resume: true);

  Stream<SftpTransferProgress> _upload(
    String localPath,
    String remotePath, {
    required bool resume,
  }) {
    final transferId = _nextTransferId++;
    return _wrapTransfer(
      transferId,
      rust.sftpUpload(
        sessionId: _sessionId,
        transferId: transferId,
        localPath: localPath,
        remotePath: remotePath,
        resume: resume,
      ),
    );
  }

  @override
  Stream<SftpCopyRoute> prepareCopyTo(
    SshEngineSession destination, {
    bool refresh = false,
  }) {
    if (destination is! _RustEngineSession) {
      return Stream.value(SftpCopyRoute.relayUnsupported);
    }
    if (_closed || destination._closed) {
      return Stream.error(
        const SshEngineException(SshEngineException.connectionClosedMessage),
      );
    }
    final observerId = _nextTransferId++;
    return rustCopyRouteStream(
      open: () => rust.sftpPrepareCopy(
        sourceId: _sessionId,
        destinationId: destination._sessionId,
        observerId: observerId,
        refresh: refresh,
      ),
      cancel: () => rust
          .sftpCancelTransfer(transferId: observerId)
          .catchError((Object _) {}),
    );
  }

  @override
  Stream<SftpTransferProgress> copyTo(
    SshEngineSession destination,
    String sourcePath,
    String destinationPath, {
    required bool resume,
    bool relayOnly = false,
    SftpPasswordGrant? passwordGrant,
  }) {
    if (destination is! _RustEngineSession) {
      throw const SshEngineException('当前连接不支持服务间传输');
    }
    if (_closed || destination._closed) {
      throw const SshEngineException(
        SshEngineException.connectionClosedMessage,
      );
    }
    rust.SftpCopyPassword? authorization;
    if (!relayOnly && passwordGrant != null) {
      final owner = passwordGrant.permits(this, destination)
          ? this
          : passwordGrant.permits(destination, this)
          ? destination
          : null;
      if (owner != null && owner.passwordUsername != null) {
        authorization = rust.SftpCopyPassword(
          ownerId: owner._sessionId,
          password: owner._password!,
        );
      }
    }
    final transferId = _nextTransferId++;
    return _wrapTransfer(
      transferId,
      rust.sftpCopyBetween(
        sourceId: _sessionId,
        destinationId: destination._sessionId,
        authorization: authorization,
        relayOnly: relayOnly,
        transferId: transferId,
        sourcePath: sourcePath,
        destinationPath: destinationPath,
        resume: resume,
      ),
      waitForRegistration: true,
    );
  }

  @override
  Future<void> createDir(String path) =>
      _guard(() => rust.sftpMkdir(sessionId: _sessionId, path: path));

  @override
  Future<void> rename(String oldPath, String newPath) => _guard(
    () => rust.sftpRename(sessionId: _sessionId, from: oldPath, to: newPath),
  );

  @override
  Future<void> remove(String path, {required bool isDir}) => _guard(
    () => rust.sftpRemove(sessionId: _sessionId, path: path, isDir: isDir),
  );

  @override
  Future<void> changeMode(String path, int mode) => _guard(
    () => rust.sftpChmod(sessionId: _sessionId, path: path, mode: mode),
  );

  @override
  Future<PublicKeyDeployStatus> deployPublicKey(String publicKey) =>
      _guard(() async {
        if (_closed) throw const SshEngineException('SSH 会话已关闭，请重新连接');
        final status = await ssh_keys.sshDeployPublicKey(
          sessionId: _sessionId,
          publicKey: publicKey,
        );
        return switch (status) {
          'deployed' => PublicKeyDeployStatus.deployed,
          'already_present' => PublicKeyDeployStatus.alreadyPresent,
          _ => throw const SshEngineException('远端免密部署返回了无法识别的结果'),
        };
      });

  @override
  Future<List<RemotePublicKeyEntry>> listRemotePublicKeys() => _guard(() async {
    if (_closed) throw const SshEngineException('SSH 会话已关闭，请重新连接');
    final entries = await ssh_keys.sshListRemotePublicKeys(
      sessionId: _sessionId,
    );
    return [
      for (final entry in entries)
        RemotePublicKeyEntry(
          fileName: entry.fileName,
          remotePath: entry.remotePath,
          publicKeyOpenSsh: entry.publicKeyOpenssh,
          fingerprintSha256: entry.fingerprintSha256,
          algorithm: entry.algorithm,
          comment: entry.comment,
        ),
    ];
  });

  @override
  Future<RemotePublicKeyEntry> generateRemoteKeyPair({
    required SshKeyAlgorithm algorithm,
    String? fileName,
    String comment = '',
  }) => _guard(() async {
    if (_closed) throw const SshEngineException('SSH 会话已关闭，请重新连接');
    final entry = await ssh_keys.sshGenerateRemoteKeyPair(
      sessionId: _sessionId,
      algorithm: algorithm.wireId,
      fileName: fileName,
      comment: comment,
    );
    return RemotePublicKeyEntry(
      fileName: entry.fileName,
      remotePath: entry.remotePath,
      publicKeyOpenSsh: entry.publicKeyOpenssh,
      fingerprintSha256: entry.fingerprintSha256,
      algorithm: entry.algorithm,
      comment: entry.comment,
    );
  });

  /// 把 Rust 进度流包装为 domain 流：
  /// 监听方取消订阅（且传输未结束）时向 Rust 发取消指令，
  /// Rust 侧停止传输并保留已写入文件；错误统一转成 [SshEngineException]。
  Stream<SftpTransferProgress> _wrapTransfer(
    int transferId,
    Stream<rust.TransferProgress> inner, {
    bool waitForRegistration = false,
  }) => rustTransferStream(
    inner,
    waitForRegistration: waitForRegistration,
    cancel: () => rust
        .sftpCancelTransfer(transferId: transferId)
        .catchError((Object _) {}),
  );

  /// 统一异常语义转换。
  static Future<T> _guard<T>(Future<T> Function() action) async {
    try {
      return await action();
    } on AnyhowException catch (e) {
      throw SshEngineException(e.message.split('\n').first, e);
    }
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _password = null;
    try {
      await rust.sshDisconnect(sessionId: _sessionId);
    } on Object {
      // 断开失败不影响本地清理。
    }
  }
}

class _RustDockerLogSession implements DockerLogSession {
  _RustDockerLogSession(this.id);

  final int id;
  Future<void>? _closing;

  Stream<List<int>> _chunks() async* {
    try {
      if (_closing == null) yield* docker.sshStreamDockerLogs(logId: id);
    } on AnyhowException catch (e) {
      throw SshEngineException(e.message.split('\n').first, e);
    }
  }

  @override
  Stream<String> get output =>
      const Utf8Decoder(allowMalformed: true).bind(_chunks());

  @override
  Future<void> close() => _closing ??= docker.sshCloseDockerLogs(logId: id);
}

class _RustProxySession
    implements
        DynamicProxySession,
        DynamicProxyTrafficSource,
        DynamicProxyHotReload {
  _RustProxySession(this.id, this.gateway) {
    done = proxy.proxyWait(proxyId: id).then((error) {
      if (error != null) throw SshEngineException(error);
    });
  }
  final int id;
  final _RustEngineSession? gateway;
  @override
  late final Future<void> done;
  Future<void>? _closing;

  @override
  Future<ProxyTraffic?> readTraffic() async {
    final traffic = await proxy.proxyTraffic(proxyId: id);
    if (traffic == null) return null;
    return (sent: traffic.sent.toInt(), received: traffic.received.toInt());
  }

  @override
  Future<void> updateRouting(
    ProxyConfig config, {
    UpstreamProxyConfig? upstream,
  }) async {
    config.validate();
    try {
      await proxy.proxyUpdateRules(
        proxyId: id,
        configJson: jsonEncode(config.toEngineJson(upstream: upstream)),
      );
    } on AnyhowException catch (e) {
      throw SshEngineException(e.message.split('\n').first, e);
    }
  }

  @override
  Future<void> close() => _closing ??= () async {
    try {
      await proxy.proxyStop(proxyId: id);
    } finally {
      await gateway?.close();
    }
  }();
}

Future<List<String>> _readTunLocalAddresses(bool tunActive) async {
  if (!tunActive) return const [];
  final interfaces = await NetworkInterface.list(
    includeLoopback: true,
    includeLinkLocal: true,
  );
  return {
    for (final interface in interfaces)
      for (final address in interface.addresses)
        InternetAddress.fromRawAddress(address.rawAddress).address,
  }.toList(growable: false);
}

class _RustProxyGatewaySession implements ProxyGatewaySession {
  _RustProxyGatewaySession(this._session) {
    done = proxy
        .proxyWaitSshGateway(sshGatewayId: _session._sessionId)
        .then<void>(
          (_) {},
          onError: (Object _) {
            // Treat missing handle after teardown as closed.
          },
        );
  }

  final _RustEngineSession _session;

  @override
  late final Future<void> done;

  @override
  Future<void> close() => _session.close();
}

List<proxy.ProxyGatewayBinding> _buildGatewayBindings(
  List<ProxyGatewayRoute> gateways,
) {
  final bindings = <proxy.ProxyGatewayBinding>[];
  for (final route in gateways) {
    final ssh = route.sshSession;
    final pageGw = route.pageGateway;
    if (ssh == null && pageGw == null) continue;
    if (ssh != null && ssh is! _RustProxyGatewaySession) {
      throw const SshEngineException('网关会话类型无效');
    }
    bindings.add(
      proxy.ProxyGatewayBinding(
        gatewayId: route.gatewayId,
        sshGatewayId: ssh is _RustProxyGatewaySession
            ? ssh._session._sessionId
            : null,
        pageGateway: pageGw == null ? null : _pageSettings(pageGw),
      ),
    );
  }
  return bindings;
}

class _RustGlobalProxySession implements GlobalDynamicProxySession {
  _RustGlobalProxySession(this.id) {
    done = proxy.proxyWait(proxyId: id).then((error) {
      if (error != null) throw SshEngineException(error);
    });
  }

  final int id;
  @override
  late final Future<void> done;
  Future<void>? _closing;

  @override
  Future<ProxyTrafficSnapshot?> readTraffic() async {
    final traffic = await proxy.proxyTraffic(proxyId: id);
    if (traffic == null) return null;
    return ProxyTrafficSnapshot(
      sent: traffic.sent.toInt(),
      received: traffic.received.toInt(),
      gateways: [
        for (final entry in traffic.gateways)
          ProxyGatewayTrafficSnapshot(
            gatewayId: entry.gatewayId,
            sent: entry.sent.toInt(),
            received: entry.received.toInt(),
          ),
      ],
    );
  }

  @override
  Future<void> updateRoutes(
    GlobalDynamicProxyConfig config, {
    required List<ProxyGatewayRoute> gateways,
    UpstreamProxyConfig? upstream,
    bool tunActive = false,
    Map<String, List<String>> tunControlAddresses = const {},
  }) async {
    config.validate();
    final tunLocalAddresses = await _readTunLocalAddresses(tunActive);
    final bindings = _buildGatewayBindings(gateways);
    try {
      await proxy.proxyUpdateRoutes(
        proxyId: id,
        configJson: jsonEncode(
          config.toMultiEngineJson(
            gateways: [
              for (final gateway in gateways)
                (id: gateway.gatewayId, rules: gateway.rules),
            ],
            upstream: upstream,
            tunActive: tunActive,
            tunControlAddresses: tunControlAddresses,
            tunLocalAddresses: tunLocalAddresses,
          ),
        ),
        gateways: bindings,
      );
    } on AnyhowException catch (e) {
      throw SshEngineException(e.message.split('\n').first, e);
    }
  }

  @override
  Future<void> close() => _closing ??= proxy.proxyStop(proxyId: id);
}
