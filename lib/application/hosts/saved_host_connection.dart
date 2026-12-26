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

class OpenSavedHostOutcome {
  const OpenSavedHostOutcome({
    this.session,
    this.host,
    this.reused = false,
    this.pendingHostKey = false,
    this.hostKeyRejected = false,
    this.denied = false,
    this.error,
    this.note = '',
  });

  final Session? session;
  final Host? host;
  final bool reused;
  final bool pendingHostKey;
  final bool hostKeyRejected;
  final bool denied;
  final String? error;
  final String note;

  bool get ok => error == null && session != null;
}

/// Resolve saved credentials (bound identity or host-owned) and optional
/// multi-hop SSH/Page gateway chain without exposing secret contents.
Future<SavedHostConnectionPlan> prepareSavedHostConnection({
  required Host host,
  required HostController hosts,
  required GatewayController gateways,
  required IdentityController identities,
}) async {
  final credentials = await _resolveSavedCredentials(host, hosts, identities);
  if (credentials.error != null) {
    return (credentials: null, gateway: null, error: credentials.error);
  }

  SshGateway? gateway;
  if (host.gatewayId case final gatewayId?) {
    final nodes = await gateways.loadChainNodes(gatewayId);
    if (!nodes.containsKey(gatewayId)) {
      return (
        credentials: null,
        gateway: null,
        error: 'Configured gateway no longer exists in PagaShell.',
      );
    }
    final List<Host> chain;
    try {
      chain = resolveGatewayChainById(gatewayId, nodes);
    } on SshEngineException catch (error) {
      return (credentials: null, gateway: null, error: error.message);
    }
    SshGateway? current;
    for (final hop in chain) {
      if (hop.gatewayType == GatewayType.page) {
        final String? token;
        try {
          token = await gateways.passwordOf(hop.id);
        } on SecretStoreException {
          return (
            credentials: null,
            gateway: null,
            error: 'Unable to read saved credentials from PagaShell vault. Unlock or re-save the credential in PagaShell.',
          );
        }
        if (token == null || token.isEmpty) {
          return (
            credentials: null,
            gateway: null,
            error: 'Gateway Page access token is not saved in PagaShell.',
          );
        }
        current = SshGateway.page(host: hop, token: token);
      } else {
        final gatewayCreds = await _resolveSavedCredentials(
          hop,
          gateways,
          identities,
        );
        if (gatewayCreds.error != null) {
          return (
            credentials: null,
            gateway: null,
            error:
                'Gateway has no saved credentials in PagaShell: ${gatewayCreds.error}',
          );
        }
        current = SshGateway(
          host: hop,
          credentials: gatewayCreds.value!,
          gateway: current,
        );
      }
    }
    gateway = current;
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
    return (
      value: null,
      error: 'Unable to read saved credentials from PagaShell vault. Unlock or re-save the credential in PagaShell.',
    );
  }
}

/// Return public inventory metadata for saved services. Never exposes secrets,
/// fingerprints, or host notes.
Future<List<Map<String, Object?>>> listSavedHostSummaries({
  required HostController hosts,
  required SessionController sessions,
  KnownHostRepository? knownHosts,
  String? query,
  bool includeAll = false,
}) async {
  final normalizedQuery = query?.trim().toLowerCase() ?? '';
  final loaded = await hosts.loadAll(query: includeAll ? null : query);
  final filtered = loaded.where((host) {
    if (!includeAll) return host.supportsSshChannels;
    if (normalizedQuery.isEmpty) return true;
    final haystack = '${host.searchText} ${host.protocolSearchTerms}';
    return haystack.contains(normalizedQuery);
  }).toList()..sort((a, b) => a.name.compareTo(b.name));

  if (filtered.isEmpty) return const [];

  final keys = knownHosts;
  final trusted = keys == null || filtered.length == 1
      ? null
      : {
          for (final key in await keys.listAll())
            (key.protocol, key.hostname, key.port),
        };
  final connected = <String, List<String>>{};
  for (final session in sessions.sessions) {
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
  if (sshOnly && !host.supportsSshChannels) {
    return OpenSavedHostOutcome(
      host: host,
      error: host.moshEnabled
          ? 'MCP SSH tools require a regular SSH connection. Mosh is enabled for this service.'
          : 'RDP and VNC desktop services are not supported by MCP SSH tools.',
      note: host.moshEnabled ? 'Mosh enabled' : 'unsupported desktop protocol',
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
      return OpenSavedHostOutcome(
        host: host,
        error: SshEngineException.unsupportedChannels(host).message,
        note: 'unsupported desktop channel',
        denied: true,
      );
    }
    targetKind = SessionKind.remoteDesktop;
  } else if (host.serviceType.usesTerminalLogin) {
    if (requestedKind != null && requestedKind != SessionKind.terminal) {
      return OpenSavedHostOutcome(
        host: host,
        error: 'Terminal login services only support terminal sessions.',
        note: 'unsupported terminal service kind',
        denied: true,
      );
    }
    targetKind = SessionKind.terminal;
  } else if (host.moshEnabled) {
    if (requestedKind == SessionKind.fileTransfer ||
        requestedKind == SessionKind.remoteDesktop) {
      return OpenSavedHostOutcome(
        host: host,
        error: SshEngineException.moshChannelsMessage,
        note: 'Mosh channel unsupported',
        denied: true,
      );
    }
    targetKind = SessionKind.terminal;
  } else {
    if (requestedKind == SessionKind.remoteDesktop) {
      return OpenSavedHostOutcome(
        host: host,
        error: 'SSH hosts do not support remoteDesktop sessions.',
        note: 'unsupported ssh kind',
        denied: true,
      );
    }
    targetKind = requestedKind ?? SessionKind.terminal;
  }

  bool matchesExisting(Session session) =>
      session.host.id == host.id &&
      session.kind == targetKind &&
      (session.kind != SessionKind.terminal ||
          session.host.moshEnabled == host.moshEnabled);

  if (reuseExisting) {
    final ready = sessions.sessions.firstWhereOrNull(
      (session) =>
          matchesExisting(session) &&
          (sshOnly
              ? isReadySshSession(session)
              : session.phase == SessionPhase.ready),
    );
    if (ready != null) {
      if (!sshOnly) sessions.activate(ready.id);
      return OpenSavedHostOutcome(
        session: ready,
        host: host,
        reused: true,
        note: 'reused ${ready.id}',
      );
    }
    if (!requireTrustedHostKey) {
      final pending = sessions.sessions.firstWhereOrNull(
        (session) =>
            matchesExisting(session) &&
            session.phase == SessionPhase.hostKeyPending,
      );
      if (pending != null) {
        if (pending.host.isSsh && pending.hostKeyReview?.hasChanged == true) {
          return OpenSavedHostOutcome(
            host: host,
            error: 'Host key changed; connection rejected.',
            hostKeyRejected: true,
            denied: true,
            note: 'host key rejected',
          );
        }
        sessions.activate(pending.id);
        return OpenSavedHostOutcome(
          session: pending,
          host: host,
          reused: true,
          pendingHostKey: true,
          note: 'host key pending ${pending.id}',
        );
      }
    }
  }

  if (host.serviceType.usesTerminalLogin) {
    final String? openedId;
    try {
      openedId = await sessions.openTerminalService(host).timeout(timeout);
    } on TimeoutException {
      return OpenSavedHostOutcome(
        host: host,
        error: 'Connection timed out after ${timeout.inSeconds} seconds.',
        note: 'connection timeout',
      );
    } on SshEngineException catch (error) {
      return OpenSavedHostOutcome(
        host: host,
        error: error.message,
        note: error.message,
      );
    }
    final session = openedId == null ? null : sessions.sessionById(openedId);
    if (session == null || session.phase != SessionPhase.ready) {
      return OpenSavedHostOutcome(
        host: host,
        error: session?.error ?? 'Failed to open terminal service.',
        note: 'connection failed',
      );
    }
    return OpenSavedHostOutcome(
      session: session,
      host: host,
      reused: false,
      note: 'connected ${session.id}',
    );
  }

  final prepared = await prepareSavedHostConnection(
    host: host,
    hosts: hosts,
    gateways: gateways,
    identities: identities,
  );
  if (prepared.error != null) {
    return OpenSavedHostOutcome(
      host: host,
      error: prepared.error,
      denied: true,
      note: 'missing saved credentials',
    );
  }

  final existingIds = sessions.sessions.map((s) => s.id).toSet();
  final openFuture = sessions.open(
    host,
    prepared.credentials!,
    kind: targetKind,
    gateway: prepared.gateway,
    requireTrustedHostKey: requireTrustedHostKey,
  );

  String openedId;
  if (!requireTrustedHostKey) {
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

    final worker = ever(sessions.sessions, (_) => checkPending());
    checkPending();
    unawaited(openFuture.then<void>((_) {}, onError: (Object _) {}));
    try {
      final result = await Future.any<Object>([
        openFuture,
        pendingCompleter.future,
      ]).timeout(timeout);
      if (result is Session) {
        if (result.host.isSsh && result.hostKeyReview?.hasChanged == true) {
          await sessions.close(result.id);
          return OpenSavedHostOutcome(
            host: host,
            error: 'Host key changed; connection rejected.',
            hostKeyRejected: true,
            denied: true,
            note: 'host key rejected',
          );
        }
        sessions.activate(result.id);
        return OpenSavedHostOutcome(
          session: result,
          host: host,
          reused: false,
          pendingHostKey: true,
          note: 'host key pending ${result.id}',
        );
      }
      openedId = result as String;
    } on TimeoutException {
      final created = sessions.sessions.firstWhereOrNull(
        (s) => s.host.id == host.id && !existingIds.contains(s.id),
      );
      if (created != null && created.phase != SessionPhase.hostKeyPending) {
        await sessions.close(created.id);
      }
      return OpenSavedHostOutcome(
        host: host,
        error: 'Connection timed out after ${timeout.inSeconds} seconds.',
        note: 'connection timeout',
      );
    } on SshEngineException catch (error) {
      return OpenSavedHostOutcome(
        host: host,
        error: error.message,
        note: error.message,
      );
    } finally {
      worker.dispose();
    }
  } else {
    try {
      openedId = await openFuture.timeout(timeout);
    } on TimeoutException {
      final created = sessions.sessions.firstWhereOrNull(
        (s) => s.host.id == host.id && !existingIds.contains(s.id),
      );
      if (created != null) {
        await sessions.close(created.id);
      }
      return OpenSavedHostOutcome(
        host: host,
        error: 'SSH connection timed out after ${timeout.inSeconds} seconds.',
        note: 'connection timeout',
      );
    } on SshEngineException catch (error) {
      return OpenSavedHostOutcome(
        host: host,
        error: error.message,
        note: error.message,
      );
    }
  }

  final session = sessions.sessionById(openedId);
  if (session == null ||
      session.phase != SessionPhase.ready ||
      (sshOnly && !isReadySshSession(session))) {
    final errorMessage = session?.error ?? 'Connection failed.';
    final hostKeyRejected =
        session?.hostKeyFailure != null || errorMessage.contains('主机指纹');
    if (session != null && session.phase != SessionPhase.hostKeyPending) {
      await sessions.close(session.id);
    }
    return OpenSavedHostOutcome(
      host: host,
      error: errorMessage,
      hostKeyRejected: hostKeyRejected,
      denied: hostKeyRejected,
      note: hostKeyRejected ? 'host key rejected' : 'connection failed',
    );
  }

  return OpenSavedHostOutcome(
    session: session,
    host: host,
    reused: false,
    note: 'connected ${session.id}',
  );
}
