import 'dart:async';

import 'package:get/get.dart';

import '../../domain/entities/host.dart';
import '../../domain/gateways/gateway_chain.dart';
import '../../domain/projects/code_project.dart';
import '../../domain/repositories/known_host_repository.dart';
import '../../domain/ssh/host_key.dart';
import '../../domain/ssh/ssh_engine.dart';
import '../gateways/gateway_controller.dart';
import '../hosts/host_controller.dart';
import '../identities/identity_controller.dart';

typedef ProjectTrust = Future<bool> Function(HostKeyReview review);

abstract interface class ProjectConnector {
  List<Host> get services;
  Worker watch(void Function() changed);
  Future<PagaCodeChannel> open(
    CodeProject project, {
    required Future<void> cancelled,
    ProjectTrust? trust,
  });
}

/// Opens a fresh SSH transport and owns its gateway chain for one project.
/// Terminal sessions, including any prompted passwords, are never consulted.
class SavedProjectConnector implements ProjectConnector {
  SavedProjectConnector({
    required this.engine,
    required this.hosts,
    required this.identities,
    required this.gateways,
    required this.knownHosts,
  });

  final SshEngine engine;
  final HostController hosts;
  final IdentityController identities;
  final GatewayController gateways;
  final KnownHostRepository? knownHosts;

  @override
  List<Host> get services => [
    for (final host in hosts.sorted)
      if (host.isSsh && host.gatewayType == GatewayType.ssh)
        host
            .withMoshAllowed(false)
            .copyWith(
              username:
                  identities.byId(host.identityId)?.username ?? host.username,
            ),
  ];

  @override
  Worker watch(void Function() changed) =>
      everAll([hosts.hosts, identities.identities], (_) => changed());

  Future<SshCredentials> _login(Host host, HostController directory) async {
    if (host.identityId != null) {
      final identity = await identities.findSaved(host.identityId);
      if (identity == null || !identity.supports(ServiceType.ssh)) {
        throw const ProjectException('ssh_credentials_unavailable');
      }
      final credentials = await identities.credentialsOf(identity);
      if (credentials != null) return credentials;
    } else {
      final credentials = await directory.credentialsOf(host);
      if (credentials != null) return credentials;
    }
    throw const ProjectException('ssh_credentials_unavailable');
  }

  Future<SshGateway?> _chain(String? id) async {
    if (id == null) return null;
    final chain = resolveGatewayChainById(
      id,
      await gateways.loadChainNodes(id),
    );
    SshGateway? gateway;
    for (final hop in chain) {
      if (hop.gatewayType == GatewayType.page) {
        final token = await gateways.passwordOf(hop.id);
        if (token == null || token.isEmpty) {
          throw const ProjectException('ssh_gateway_unavailable');
        }
        gateway = SshGateway.page(host: hop, token: token);
      } else {
        gateway = SshGateway(
          host: hop,
          credentials: await _login(hop, gateways),
          gateway: gateway,
        );
      }
    }
    return gateway;
  }

  @override
  Future<PagaCodeChannel> open(
    CodeProject project, {
    required Future<void> cancelled,
    ProjectTrust? trust,
  }) async {
    final stop = Completer<void>();
    void cancel() {
      if (!stop.isCompleted) stop.complete();
    }

    unawaited(cancelled.then((_) => cancel()));
    void check() {
      if (stop.isCompleted) throw const ProjectException('disconnected');
    }

    var failure = 'ssh_service_unavailable';
    Future<bool> verify(SshHostKey key) async {
      check();
      failure = 'ssh_host_key_untrusted';
      final repository = knownHosts;
      if (repository == null || key.isRdp) return false;
      final stored = await repository.find(
        key.hostname,
        key.port,
        protocol: key.protocol,
      );
      check();
      if (stored == null || !stored.matches(key)) {
        final review = HostKeyReview(presented: key, trusted: stored);
        if (review.hasChanged) failure = 'ssh_host_key_changed';
        if (trust == null) return false;
        final accepted = await Future.any([
          trust(review),
          stop.future.then((_) => false),
        ]);
        if (!accepted || review.hasChanged || stop.isCompleted) return false;
        if (!await repository.trustIfAbsent(key)) {
          failure = 'ssh_host_key_changed';
          return false;
        }
      }
      check();
      failure = 'ssh_connect_failed';
      return true;
    }

    Future<PagaCodeChannel> dial() async {
      SshEngineSession? session;
      try {
        final host = (await hosts.findSaved(project.hostId))
            ?.withMoshAllowed(false);
        if (host == null ||
            !host.isSsh ||
            host.gatewayType != GatewayType.ssh) {
          throw const ProjectException('ssh_service_unavailable');
        }
        check();
        failure = 'ssh_credentials_unavailable';
        final login = await _login(host, hosts);
        if (host.copyWith(username: login.username ?? host.username).address !=
            project.address) {
          throw const ProjectException('ssh_service_changed');
        }
        check();
        failure = 'ssh_gateway_unavailable';
        final chain = await _chain(host.gatewayId);
        check();
        failure = 'ssh_connect_failed';
        session = await engine.connect(
          host,
          login,
          verifyHostKey: verify,
          cancelled: stop.future,
          gateway: chain,
        );
        check();
        failure = 'helper_unavailable';
        if (session is! PagaCodeSource) {
          throw const ProjectException('helper_unavailable');
        }
        final channel = await (session as PagaCodeSource).openPagaCode();
        final owned = _OwnedChannel(session, channel);
        session = null;
        if (stop.isCompleted) {
          await owned.close();
          throw const ProjectException('disconnected');
        }
        return owned;
      } on ProjectException {
        rethrow;
      } on Object {
        // Engine, credential and gateway errors can contain private endpoints.
        throw ProjectException(failure);
      } finally {
        if (session != null) {
          try {
            await session.close();
          } on Object {
            /* already closed */
          }
        }
      }
    }

    return Future.any([
      dial(),
      stop.future.then<PagaCodeChannel>(
        (_) => throw const ProjectException('disconnected'),
      ),
    ]).timeout(
      trust == null ? const Duration(seconds: 35) : const Duration(minutes: 2),
      onTimeout: () {
        cancel();
        throw const ProjectException('ssh_timeout');
      },
    );
  }
}

class _OwnedChannel implements PagaCodeChannel {
  _OwnedChannel(this.session, this.channel);
  final SshEngineSession session;
  final PagaCodeChannel channel;

  @override
  Future<String> exchange(String frame) => channel.exchange(frame);

  @override
  Future<void> close() async {
    try {
      await channel.close().timeout(const Duration(seconds: 3));
    } finally {
      await session.close();
    }
  }
}
