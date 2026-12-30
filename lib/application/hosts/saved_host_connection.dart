import 'dart:async';

import 'package:get/get.dart';

import '../../domain/entities/host.dart';
import '../../domain/gateways/gateway_chain.dart';
import '../../domain/repositories/known_host_repository.dart';
import '../../domain/ssh/host_key.dart';
import '../../domain/ssh/ssh_engine.dart';
import '../../domain/vault/secret_store.dart';
import '../ai/ssh_ops_tools.dart';
import '../gateways/gateway_controller.dart';
import '../hosts/host_controller.dart';
import '../identities/identity_controller.dart';
import '../session/session.dart';
import '../session/session_controller.dart';

typedef SavedHostConnectionPlan = ({
  SshCredentials? credentials,
  SshGateway? gateway,
  String? error,
});

class const OpenSavedHostOutcome({
  final Session? session,
  final Host? host,
  final bool reused = false,
  final bool pendingHostKey = false,
  final bool hostKeyRejected = false,
  final bool denied = false,
  final String? error,
  final String note = '',
}) {
  bool get ok => error == null && session != null;
}

const _vaultError =
    'Unable to read saved credentials from PagaShell vault. Unlock or re-save the credential in PagaShell.';

/// Resolve saved credentials (bound identity or host-owned) and optional
/// multi-hop SSH/Page gateway chain without exposing secret contents.
Future<SavedHostConnectionPlan> prepareSavedHostConnection({
  required Host host,
  required HostController hosts,
  required GatewayController gateways,
  required IdentityController identities,
}) async {
  SavedHostConnectionPlan failed(String error) =>
      (credentials: null, gateway: null, error: error);

  final credentials = await _resolveSavedCredentials(host, hosts, identities);
  if (credentials.error case final error?) return failed(error);

  SshGateway? gateway;
  if (host.gatewayId case final gatewayId?) {
    final nodes = await gateways.loadChainNodes(gatewayId);
    if (!nodes.containsKey(gatewayId)) {
      return failed('Configured gateway no longer exists in PagaShell.');
    }
    final List<Host> chain;
    try {
      chain = resolveGatewayChainById(gatewayId, nodes);
    } on SshEngineException catch (error) {
      return failed(error.message);
    }
    for (final hop in chain) {
      if (hop.gatewayType == GatewayType.page) {
        final String? token;
        try {
          token = await gateways.passwordOf(hop.id);
        } on SecretStoreException {
          return failed(_vaultError);
        }
        if (token == null || token.isEmpty) {
          return failed('Gateway Page access token is not saved in PagaShell.');
        }
        gateway = SshGateway.page(host: hop, token: token);
      } else {
        final gatewayCreds = await _resolveSavedCredentials(
          hop,
          gateways,
          identities,
        );
        if (gatewayCreds.error case final error?) {
          return failed(
            'Gateway has no saved credentials in PagaShell: $error',
          );
        }
        gateway = SshGateway(
          host: hop,
          credentials: gatewayCreds.value!,
          gateway: gateway,
        );
      }
    }
  }

  return (credentials: credentials.value, gateway: gateway, error: null);
}

Future<({SshCredentials? value, String? error})> _resolveSavedCredentials(
  Host host,
  HostController hostController,
  IdentityController identities,
) async {
  try {
    final bound = await identities.findSaved(host.identityId);
    if (bound != null) {
      if (!bound.supports(host.serviceType)) {
        return (
          value: null,
          error: 'Bound credential type does not match SSH service. Fix the binding in PagaShell.',
        );
      }
      final creds = await identities.credentialsOf(bound);
      if (creds != null) return (value: creds, error: null);
    }
    final ownCredentials = await hostController.credentialsOf(host);
    if (ownCredentials != null) return (value: ownCredentials, error: null);
    return (
      value: null,
      error:
          'No saved credentials found for "${host.name}". Set up authentication in PagaShell first.',
    );
  } on SecretStoreException {
    return (value: null, error: _vaultError);
  }
}

// A displayed "name (RDP)" can also be a literal saved name. Only fall back
// to the annotated form when the original lookup produced no matches.
({String name, String protocol})? _annotatedDesktop(String text) {
  final open = text.endsWith(')')
      ? '('
      : text.endsWith('）')
      ? '（'
      : null;
  if (open == null) return null;
  final split = text.lastIndexOf(open);
  if (split <= 0) return null;
  final protocol = text
      .substring(split + 1, text.length - 1)
      .trim()
      .toLowerCase();
  final name = text.substring(0, split).trim();
  if (name.isEmpty || (protocol != 'rdp' && protocol != 'vnc')) return null;
  return (name: name, protocol: protocol);
}

/// Return public inventory metadata for saved services. Never exposes secrets,
/// fingerprints, or host notes.
Future<List<Map<String, Object?>>> listSavedHostSummaries({
  required HostController hosts,
  required SessionController sessions,
  Object? backgroundSshOwner,
  KnownHostRepository? knownHosts,
  String? query,
  bool includeAll = false,
  bool desktopEnabled = false,
}) async {
  final normalizedQuery = query?.trim().toLowerCase() ?? '';
  final loaded = await hosts.loadAll(query: includeAll ? null : query);
  final filtered = loaded.where((host) {
    if (!includeAll) return host.supportsSshChannels;
    if (normalizedQuery.isEmpty) return true;
    final haystack = '${host.searchText} ${host.protocolSearchTerms}';
    return haystack.contains(normalizedQuery);
  }).toList();
  if (includeAll && filtered.isEmpty) {
    if (_annotatedDesktop(normalizedQuery) case final target?) {
      filtered.addAll(
        loaded.where(
          (host) =>
              host.serviceType.name == target.protocol &&
              host.name.trim().toLowerCase() == target.name,
        ),
      );
    }
  }
  if (filtered.isEmpty) return const [];
  filtered.sort((a, b) => a.name.compareTo(b.name));

  final keys = knownHosts;
  final trusted = keys == null || filtered.length == 1
      ? null
      : {
          for (final key in await keys.listAll())
            (key.protocol, key.hostname, key.port),
        };
  final connected = <String, List<String>>{};
  final candidates = backgroundSshOwner == null
      ? sessions.sessions
      : sessions.sessions.followedBy(
          sessions.backgroundSshSessions(backgroundSshOwner),
        );
  for (final session in candidates) {
    final ready = includeAll
        ? session.phase == SessionPhase.ready &&
              (session.kind == SessionKind.terminal ||
                  session.kind == SessionKind.remoteDesktop ||
                  session.kind == SessionKind.fileTransfer)
        : isReadySshSession(session);
    if (ready) (connected[session.host.id] ??= []).add(session.id);
  }

  Future<bool?> isTrusted(Host host) async {
    if (keys == null) return null;
    final protocol = switch (host.serviceType) {
      ServiceType.ssh => ServerIdentityProtocol.ssh,
      ServiceType.rdp => ServerIdentityProtocol.rdp,
      ServiceType.vnc || ServiceType.telnet => null,
    };
    if (protocol == null) return false;
    final normalizedHost = host.hostname.trim().toLowerCase();
    return trusted?.contains((protocol, normalizedHost, host.port)) ??
        await keys.find(host.hostname, host.port, protocol: protocol) != null;
  }

  return [
    for (final host in filtered)
      {
        'host_id': host.id,
        'name': host.name,
        'hostname': host.hostname,
        'port': host.port,
        'username': host.username,
        if (includeAll) ...{
          'protocol': host.serviceType.name,
          if (host.moshEnabled) 'moshEnabled': true,
          'supportsOps': host.supportsSshChannels,
          if (host.isDesktop) 'supportsDesktop': desktopEnabled,
        },
        'tags': host.tags,
        'viaGateway': host.gatewayId != null,
        'hasSavedCredentials': host.serviceType.usesTerminalLogin
            ? true
            : host.identityId != null ||
                  host.sshAuth != null ||
                  await hosts.passwordOf(host.id) != null,
        'hostKeyTrusted': await isTrusted(host),
        'connectedSessionIds': connected[host.id] ?? const <String>[],
      },
  ];
}

/// Resolve and open (or reuse/focus) a saved host session in [sessions].
Future<OpenSavedHostOutcome> openSavedHostSession({
  required SessionController sessions,
  required HostController hosts,
  required GatewayController gateways,
  required IdentityController identities,
  String? hostId,
  String? name,
  String? kindName,
  bool reuseExisting = true,
  bool sshOnly = false,
  bool requireTrustedHostKey = true,
  DesktopOpenRequest? desktopOpen,
  Object? backgroundSshOwner,
  bool Function()? cancelled,
  Duration timeout = const Duration(seconds: 30),
}) async {
  final id = hostId?.trim() ?? '';
  final hostName = name?.trim() ?? '';
  if (id.isEmpty && hostName.isEmpty) {
    return const OpenSavedHostOutcome(
      error: 'Provide host_id or name from list_hosts.',
      note: 'missing host_id/name',
    );
  }

  final Host? saved;
  if (id.isNotEmpty) {
    saved = await hosts.findSaved(id);
  } else {
    final matches = (await hosts.loadAll(name: hostName))
        .where((item) => !sshOnly || item.supportsSshChannels)
        .toList();
    if (matches.isEmpty && !sshOnly && kindName?.trim() == 'remoteDesktop') {
      if (_annotatedDesktop(hostName) case final target?) {
        final exact = await hosts.loadAll(name: target.name);
        matches.addAll(
          exact.where(
            (h) =>
                h.name == target.name && h.serviceType.name == target.protocol,
          ),
        );
      }
    }
    if (matches.length > 1) {
      final ids = matches.map((item) => item.id).join(', ');
      return OpenSavedHostOutcome(
        error:
            'Multiple saved hosts share the name "$hostName" (host_ids: $ids). Specify host_id explicitly.',
        note: 'ambiguous host name',
      );
    }
    saved = matches.firstOrNull;
  }

  if (saved == null) {
    return const OpenSavedHostOutcome(
      error: 'Saved host not found. Call list_hosts first.',
      note: 'host not found',
    );
  }

  final host = sessions.connectionHost(saved);
  final desktopRequest = host.isDesktop ? desktopOpen : null;
  // Allow the existing two-minute certificate review plus connection time.
  // Other protocols retain their existing (shorter) timeout.
  final deadline = desktopRequest == null
      ? timeout
      : timeout + const Duration(minutes: 2);
  OpenSavedHostOutcome failure(
    String message,
    String note, {
    bool denied = false,
    bool keyRejected = false,
  }) => OpenSavedHostOutcome(
    host: host,
    error: message,
    note: note,
    denied: denied || keyRejected,
    hostKeyRejected: keyRejected,
  );

  if (sshOnly && !host.supportsSshChannels) {
    return failure(
      host.moshEnabled
          ? 'MCP SSH tools require a regular SSH connection. Mosh is enabled for this service.'
          : 'RDP and VNC desktop services are not supported by MCP SSH tools.',
      host.moshEnabled ? 'Mosh enabled' : 'unsupported desktop protocol',
      denied: true,
    );
  }

  final requestedKind = switch (kindName?.trim()) {
    null || '' => null,
    'terminal' => SessionKind.terminal,
    'fileTransfer' => SessionKind.fileTransfer,
    'remoteDesktop' => SessionKind.remoteDesktop,
    final other => throw ArgumentError.value(
      other,
      'kind',
      'Unsupported session kind',
    ),
  };

  final SessionKind targetKind;
  if (host.isDesktop) {
    if (requestedKind == SessionKind.fileTransfer) {
      return failure(
        SshEngineException.unsupportedChannels(host).message,
        'unsupported desktop channel',
        denied: true,
      );
    }
    targetKind = SessionKind.remoteDesktop;
  } else if (host.serviceType.usesTerminalLogin) {
    if (requestedKind != null && requestedKind != SessionKind.terminal) {
      return failure(
        'Terminal login services only support terminal sessions.',
        'unsupported terminal service kind',
        denied: true,
      );
    }
    targetKind = SessionKind.terminal;
  } else if (host.moshEnabled) {
    if (requestedKind == SessionKind.fileTransfer ||
        requestedKind == SessionKind.remoteDesktop) {
      return failure(
        SshEngineException.moshChannelsMessage,
        'Mosh channel unsupported',
        denied: true,
      );
    }
    targetKind = SessionKind.terminal;
  } else {
    if (requestedKind == SessionKind.remoteDesktop) {
      return failure(
        'SSH hosts do not support remoteDesktop sessions.',
        'unsupported ssh kind',
        denied: true,
      );
    }
    targetKind = requestedKind ?? SessionKind.terminal;
  }

  final background =
      backgroundSshOwner != null &&
      targetKind == SessionKind.terminal &&
      host.supportsSshChannels;
  // A saved host can be edited while its old login is still connected.
  final checkLogin = background || host.isDesktop;
  final bound = checkLogin && reuseExisting && host.identityId != null
      ? await identities.findSaved(host.identityId)
      : null;
  final user = host.identityId == null ? host.username : bound?.username;
  bool matchesExisting(Session session) =>
      session.host.id == host.id &&
      session.kind == targetKind &&
      (!host.isDesktop ||
          (host.serviceType == session.host.serviceType &&
              host.hostname == session.host.hostname &&
              host.port == session.host.port &&
              host.gatewayId == session.host.gatewayId &&
              host.identityId == session.host.identityId &&
              host.username == session.host.username &&
              (host.identityId == null ||
                  bound?.supports(host.serviceType) == true) &&
              (!host.isRdp ||
                  sessions.rdpLoginDomain(session) ==
                      (bound?.rdpDomain ?? host.rdpDomain)))) &&
      (!checkLogin ||
          (session.loginUsername ?? session.host.username) == user) &&
      (session.kind != SessionKind.terminal ||
          (session.host.moshEnabled == host.moshEnabled &&
              session.host.hostname == host.hostname &&
              session.host.port == host.port));

  OpenSavedHostOutcome connected(Session session, {bool reused = false}) =>
      OpenSavedHostOutcome(
        session: session,
        host: host,
        reused: reused,
        note: reused ? 'reused ${session.id}' : 'connected ${session.id}',
      );

  bool changedKey(Session session) =>
      session.host.isSsh && session.hostKeyReview?.hasChanged == true;

  OpenSavedHostOutcome rejectedKey() => failure(
    'Host key changed; connection rejected.',
    'host key rejected',
    keyRejected: true,
  );

  OpenSavedHostOutcome pendingKey(Session session, {required bool reused}) {
    sessions.activate(session.id);
    return OpenSavedHostOutcome(
      session: session,
      host: host,
      reused: reused,
      pendingHostKey: true,
      note: 'host key pending ${session.id}',
    );
  }

  if (cancelled?.call() == true) return failure('Cancelled.', 'cancelled');
  if (desktopRequest != null && !await desktopRequest.check()) {
    return failure('Cancelled.', 'cancelled', denied: true);
  }
  if (reuseExisting) {
    bool usable(Session session) =>
        matchesExisting(session) &&
        (sshOnly || background
            ? isReadySshSession(session)
            : session.phase == SessionPhase.ready);
    final active = sessions.activeSession;
    final ready = active != null && usable(active)
        ? active
        : sessions.sessions.firstWhereOrNull(usable) ??
              (background
                  ? sessions
                        .backgroundSshSessions(backgroundSshOwner)
                        .where(usable)
                        .firstOrNull
                  : null);
    if (ready != null) {
      if (!sshOnly && !background) sessions.activate(ready.id);
      return connected(ready, reused: true);
    }
    if (!background && !requireTrustedHostKey) {
      final pending = sessions.sessions.firstWhereOrNull(
        (session) =>
            matchesExisting(session) &&
            session.phase == SessionPhase.hostKeyPending,
      );
      if (pending != null) {
        if (desktopRequest != null) {
          // A manually opened tab or another caller still owns its handshake.
          // Observe only this session, without accepting or closing it.
          sessions.activate(pending.id);
          final finished = Completer<Session?>();
          void check() {
            final live = sessions.sessionById(pending.id);
            if (!finished.isCompleted && (live == null || !live.phase.isBusy)) {
              finished.complete(live);
            }
          }

          final subscription = ever(sessions.sessions, (_) => check());
          try {
            check();
            final live = await Future.any<Session?>([
              finished.future,
              desktopRequest.cancelled.then((_) => null),
            ]).timeout(deadline, onTimeout: () => null);
            if (live != null &&
                live.phase == SessionPhase.ready &&
                matchesExisting(live) &&
                await desktopRequest.check()) {
              return connected(live, reused: true);
            }
            return failure(
              'Desktop connection not approved.',
              'review incomplete',
              denied: true,
            );
          } finally {
            subscription.dispose();
          }
        }
        return changedKey(pending)
            ? rejectedKey()
            : pendingKey(pending, reused: true);
      }
    }
  }

  OpenSavedHostOutcome timedOut({bool ssh = false}) => failure(
    '${ssh ? 'SSH connection' : 'Connection'} timed out after ${deadline.inSeconds} seconds.',
    'connection timeout',
  );

  if (host.serviceType.usesTerminalLogin) {
    final String? openedId;
    try {
      openedId = await sessions.openTerminalService(host).timeout(timeout);
    } on TimeoutException {
      return timedOut();
    } on SshEngineException catch (error) {
      return failure(error.message, error.message);
    }
    final session = openedId == null ? null : sessions.sessionById(openedId);
    if (session == null || session.phase != SessionPhase.ready) {
      return failure(
        session?.error ?? 'Failed to open terminal service.',
        'connection failed',
      );
    }
    return connected(session);
  }

  final prepared = await prepareSavedHostConnection(
    host: host,
    hosts: hosts,
    gateways: gateways,
    identities: identities,
  );
  if (prepared.error case final error?) {
    return failure(error, 'missing saved credentials', denied: true);
  }

  if (cancelled?.call() == true) return failure('Cancelled.', 'cancelled');
  if (background) {
    try {
      return connected(
        await sessions.openBackgroundSsh(
          backgroundSshOwner,
          host,
          prepared.credentials!,
          gateway: prepared.gateway,
          timeout: timeout,
          cancelled: cancelled,
        ),
      );
    } on TimeoutException {
      return timedOut(ssh: true);
    } on BackgroundHostKeyRejected {
      return failure(
        'Host key unknown or changed. Verify it in PagaShell before using background SSH.',
        'host key rejected',
        keyRejected: true,
      );
    } on Object {
      return failure('Background SSH connection failed.', 'connection failed');
    }
  }

  final existingIds = sessions.sessions.map((s) => s.id).toSet();
  if (desktopRequest != null && !await desktopRequest.check()) {
    return failure('Cancelled.', 'cancelled', denied: true);
  }
  final openFuture = sessions.open(
    host,
    prepared.credentials!,
    kind: targetKind,
    gateway: prepared.gateway,
    requireTrustedHostKey: requireTrustedHostKey,
    desktopOpen: desktopRequest,
  );

  Future<Object> opening = openFuture;
  Worker? worker;
  if (desktopRequest != null) {
    // Keep this exact connection attached to the tool across local approval.
    opening = Future.any<Object>([
      openFuture,
      desktopRequest.cancelled.then((_) => false),
    ]);
  } else if (!requireTrustedHostKey) {
    final pendingCompleter = Completer<Session>();
    void checkPending() {
      if (pendingCompleter.isCompleted) return;
      final pending = sessions.sessions.firstWhereOrNull(
        (s) =>
            !existingIds.contains(s.id) &&
            s.host.id == host.id &&
            s.phase == SessionPhase.hostKeyPending,
      );
      if (pending != null) pendingCompleter.complete(pending);
    }

    worker = ever(sessions.sessions, (_) => checkPending());
    checkPending();
    // Future.any also observes a late failure after the pending tab wins.
    opening = Future.any<Object>([openFuture, pendingCompleter.future]);
  }

  final String openedId;
  try {
    final result = await opening.timeout(deadline);
    if (result == false) {
      return failure('Cancelled.', 'cancelled', denied: true);
    }
    if (result is Session) {
      if (changedKey(result)) {
        await sessions.close(result.id);
        return rejectedKey();
      }
      return pendingKey(result, reused: false);
    }
    openedId = result as String;
  } on TimeoutException {
    if (desktopRequest != null) {
      await desktopRequest.cancel();
      return timedOut();
    }
    final created = sessions.sessions.firstWhereOrNull(
      (s) => s.host.id == host.id && !existingIds.contains(s.id),
    );
    if (created != null &&
        (requireTrustedHostKey ||
            created.phase != SessionPhase.hostKeyPending)) {
      await sessions.close(created.id);
    }
    return timedOut(ssh: requireTrustedHostKey);
  } on SshEngineException catch (error) {
    return failure(error.message, error.message);
  } finally {
    worker?.dispose();
  }

  final session = sessions.sessionById(openedId);
  if (session == null ||
      session.phase != SessionPhase.ready ||
      (sshOnly && !isReadySshSession(session))) {
    final errorMessage = session?.error ?? 'Connection failed.';
    final hostKeyRejected =
        desktopRequest?.certificateDenied == true ||
        session?.hostKeyFailure != null ||
        errorMessage.contains('主机指纹');
    if (session != null && session.phase != SessionPhase.hostKeyPending) {
      await sessions.close(session.id);
    }
    return failure(
      errorMessage,
      hostKeyRejected ? 'host key rejected' : 'connection failed',
      keyRejected: hostKeyRejected,
    );
  }

  return connected(session);
}
