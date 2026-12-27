import 'dart:async';
import 'dart:collection';

import 'package:get/get.dart';

import '../../domain/entities/host.dart';
import '../../domain/entities/identity.dart';
import '../../domain/gateways/gateway_chain.dart';
import '../../domain/repositories/known_host_repository.dart';
import '../../domain/ssh/host_key.dart';
import '../../domain/ssh/ssh_engine.dart';
import '../../domain/ssh/ssh_public_key.dart';
import '../../domain/vault/secret_store.dart';
import '../gateways/gateway_controller.dart';
import '../hosts/host_controller.dart';
import '../session/session_controller.dart';
import 'identity_controller.dart';
import 'public_key_deploy_models.dart';

export 'public_key_deploy_models.dart';

/// Map 按目标首次加入的顺序展示。重试、删除和阶段变化只调整对应目标的统计。
class _DeployRun {
  final _results = <String, TargetDeployResult>{};
  late final results = UnmodifiableMapView(_results);
  int completed = 0,
      deployed = 0,
      existing = 0,
      failed = 0,
      cancelled = 0,
      retryable = 0;

  void replace(String id, TargetDeployResult? next) {
    final previous = _results[id];
    if (previous != null) _count(previous, -1);
    if (next == null) {
      _results.remove(id);
    } else {
      _results[id] = next;
      _count(next, 1);
    }
  }

  void _count(TargetDeployResult result, int delta) {
    if (result.isFinished) completed += delta;
    if (result.needsRetry) retryable += delta;
    if (result.phase == TargetDeployPhase.cancelled) cancelled += delta;
    if (result.phase == TargetDeployPhase.failed || result.hasPostDeployError) {
      failed += delta;
    } else if (result.phase == TargetDeployPhase.deployed) {
      deployed += delta;
    } else if (result.phase == TargetDeployPhase.alreadyPresent) {
      existing += delta;
    }
  }
}

/// 统一 SSH 免密部署与远端公钥管理编排控制器。
///
/// 支持两种公钥来源：
/// 1. 本地私钥凭证（Mode 1）：将本地凭证的公钥写入目标服务，并可选验证免密登录及切换目标服务绑定；
/// 2. 远端 SSH 服务（Mode 2）：从源服务读取或生成 `~/.ssh/*.pub` 公钥后部署到目标服务
///    （源服务私钥始终留在源服务器，不离开远端）。
///
/// 所有临时 SSH 会话均在 `finally` 中关闭；支持直连、单跳/多级 SSH 跳板与 Page 网关链路。
class PublicKeyDeployController({
  required final SshEngine _engine,
  required final HostController _hosts,
  required final GatewayController _gateways,
  required final IdentityController _identities,
  final KnownHostRepository? _knownHosts,
  final SessionController? _sessions,
}) extends GetxController {
  /// 由侧栏、凭证管理等入口跳转至「免密部署」时携带的预设定位信息。
  final Rxn<PublicKeyDeployPreset> activePreset = Rxn<PublicKeyDeployPreset>();

  /// 预设递增值，确保重复点击同一凭证或源服务也能触发界面重新同步定位。
  final presetVersion = 0.obs;

  /// 全局免密部署任务运行态，供页签面板与顶栏状态按钮共享，跨页签切换/关闭重开不丢失。
  final isDeploying = false.obs;
  final activeRunMode = Rxn<PublicKeySourceMode>();
  final activeRunPublicKey = RxnString();
  final activeRunIdentityId = RxnString();
  final activeRunSourceHostId = RxnString();
  final activeRunRemoteKeyFileName = RxnString();
  final _run = _DeployRun().obs;

  _CancelState? _activeCancelState;

  Map<String, TargetDeployResult> get activeRunResults => _run.value.results;
  Iterable<String> get activeRunTargetIds => activeRunResults.keys;
  int get totalRunTargetCount => activeRunResults.length;
  int get completedRunTargetCount => _run.value.completed;
  int get deployedRunTargetCount => _run.value.deployed;
  int get existingRunTargetCount => _run.value.existing;
  int get succeededRunTargetCount =>
      deployedRunTargetCount + existingRunTargetCount;
  int get failedRunTargetCount => _run.value.failed;
  int get cancelledRunTargetCount => _run.value.cancelled;
  int get retryableRunTargetCount => _run.value.retryable;
  bool get hasActiveRunResults => activeRunResults.isNotEmpty;

  /// 判断当前缓存结果是否匹配指定来源，防止跨模式或跨来源误复用重试状态。
  bool matchesActiveRun({
    required PublicKeySourceMode mode,
    String? identityId,
    String? sourceHostId,
    String? publicKeyOpenSsh,
  }) {
    if (!hasActiveRunResults || activeRunMode.value != mode) return false;
    final (source, active) = switch (mode) {
      PublicKeySourceMode.localIdentity => (
        identityId,
        activeRunIdentityId.value,
      ),
      PublicKeySourceMode.remoteHost => (
        sourceHostId,
        activeRunSourceHostId.value,
      ),
    };
    return source != null &&
        source.isNotEmpty &&
        source == active &&
        (publicKeyOpenSsh == null ||
            activeRunPublicKey.value == publicKeyOpenSsh.trim());
  }

  /// 打开或切换到全局唯一的「免密部署」页签，并按需设置预设凭证或源服务。
  String? openDeployCenter({
    Identity? initialIdentity,
    Host? initialSourceHost,
  }) {
    if (initialIdentity == null && initialSourceHost == null) {
      activePreset.value = null;
    } else {
      activePreset.value = initialIdentity != null
          ? PublicKeyDeployPreset(
              mode: PublicKeySourceMode.localIdentity,
              identityId: initialIdentity.id,
            )
          : PublicKeyDeployPreset(
              mode: PublicKeySourceMode.remoteHost,
              sourceHostId: initialSourceHost!.id,
            );
      presetVersion.value++;
    }
    return _sessions?.openGlobalPublicKeyDeploy();
  }

  /// 读取并消费当前待应用的预设，避免页签关闭后重开重复覆盖用户选择。
  PublicKeyDeployPreset? consumeActivePreset() {
    final preset = activePreset.value;
    activePreset.value = null;
    return preset;
  }

  /// 清空上次部署结果（部署进行中为无操作）。
  void clearActiveRunResults() {
    if (isDeploying.value) return;
    _run.value = _DeployRun();
    activeRunMode.value = null;
    activeRunPublicKey.value = null;
    activeRunIdentityId.value = null;
    activeRunSourceHostId.value = null;
    activeRunRemoteKeyFileName.value = null;
  }

  /// 取消当前正在进行的免密部署任务（若无任务则为无操作）。
  void cancelActiveDeploy() {
    _activeCancelState?.cancel();
  }

  /// 侧栏删除 SSH 服务前清理关联的预设与历史结果，避免界面残留失效主机引用。
  Future<void> handleHostRemoved(String hostId) async {
    if (activePreset.value?.sourceHostId == hostId) {
      activePreset.value = null;
    }
    if (isDeploying.value) return;
    if (activeRunSourceHostId.value == hostId) {
      clearActiveRunResults();
      return;
    }
    if (activeRunResults.containsKey(hostId)) {
      _run.update((run) => run!.replace(hostId, null));
    }
    if (!hasActiveRunResults) clearActiveRunResults();
  }

  @override
  void onClose() {
    cancelActiveDeploy();
    super.onClose();
  }

  static final RegExp _safeShellTokenPattern = RegExp(
    r'^[A-Za-z0-9._@:\[\]/+-]+$',
  );
  static final RegExp _safeKeyFileNamePattern = RegExp(r'^[A-Za-z0-9._-]+$');

  /// 返回主机当前生效的 SSH 登录用户名（已绑定凭证优先于主机默认用户名）。
  String effectiveUsernameOf(Host host) {
    final bound = _identities.byId(host.identityId);
    if (bound != null && bound.username.trim().isNotEmpty) {
      return bound.username.trim();
    }
    return host.username.trim();
  }

  /// 读取源 SSH 服务 `~/.ssh/*.pub` 列表（仅读取公钥文件，不触碰私钥）。
  Future<List<RemotePublicKeyEntry>> listRemotePublicKeys(
    Host sourceHost, {
    DeployHostKeyPrompter? confirmHostKey,
    DeployCredentialPrompter? promptCredentials,
    Future<void>? cancelled,
  }) => _withSourceSession(
    sourceHost,
    confirmHostKey: confirmHostKey,
    promptCredentials: promptCredentials,
    cancelled: cancelled,
    action: (session) => session.listRemotePublicKeys(),
  );

  /// 在源 SSH 服务上使用 `ssh-keygen` 生成新密钥对，并仅返回生成的 `.pub` 摘要。
  Future<RemotePublicKeyEntry> generateRemoteKeyPair(
    Host sourceHost, {
    required SshKeyAlgorithm algorithm,
    String? fileName,
    String comment = '',
    DeployHostKeyPrompter? confirmHostKey,
    DeployCredentialPrompter? promptCredentials,
    Future<void>? cancelled,
  }) => _withSourceSession(
    sourceHost,
    confirmHostKey: confirmHostKey,
    promptCredentials: promptCredentials,
    cancelled: cancelled,
    action: (session) => session.generateRemoteKeyPair(
      algorithm: algorithm,
      fileName: switch (fileName?.trim()) {
        '' => null,
        final name => name,
      },
      comment: comment.trim(),
    ),
  );

  /// 将单行 OpenSSH 公钥顺序部署到一组目标 SSH 服务（单目标错误隔离、支持取消）。
  ///
  /// - [localIdentityToBind] 非空时启用 Mode 1 部署后步骤（[verifyKeyLogin] 与
  ///   [switchTargetToIdentity]）。
  /// - 若启用 [switchTargetToIdentity] 且同时启用 [verifyKeyLogin]，只有验证通过后才会切换
  ///   目标服务的凭证绑定并清除旧的主机自有密码。
  Future<List<TargetDeployResult>> deployPublicKey({
    required String publicKeyOpenSsh,
    required List<Host> targets,
    Identity? localIdentityToBind,
    PublicKeySourceMode? sourceMode,
    String? sourceHostId,
    String? remoteKeyFileName,
    bool retainPreviousResults = false,
    bool verifyKeyLogin = false,
    bool switchTargetToIdentity = false,
    DeployHostKeyPrompter? confirmHostKey,
    DeployCredentialPrompter? promptCredentials,
    void Function(TargetDeployResult update)? onTargetUpdate,
    Future<void>? cancelled,
  }) async {
    if (isDeploying.value) {
      throw const SshEngineException('已有正在进行的免密部署任务，请等待完成或先取消');
    }
    final normalizedPublicKey = _normalizePublicKey(publicKeyOpenSsh);
    if (targets.isEmpty) return const [];

    if (localIdentityToBind != null &&
        (localIdentityToBind.serviceType != ServiceType.ssh ||
            localIdentityToBind.authType != AuthType.privateKey)) {
      throw const SshEngineException('仅 SSH 私钥凭证支持查看或部署公钥');
    }

    final cancelState = _CancelState(external: cancelled, internal: true);
    _activeCancelState = cancelState;
    isDeploying.value = true;

    try {
      SshCredentials? bindCredentials;
      if (localIdentityToBind != null &&
          (verifyKeyLogin || switchTargetToIdentity)) {
        final resolved = await _identities.credentialsOf(localIdentityToBind);
        final privateKey = resolved?.privateKey;
        if (resolved == null ||
            resolved.authType != AuthType.privateKey ||
            privateKey == null ||
            privateKey.trim().isEmpty) {
          throw const SshEngineException('所选私钥凭证的密文缺失，请重新编辑并导入私钥');
        }
        bindCredentials = resolved;
      }

      await cancelState.syncInitial();

      final effectiveMode =
          sourceMode ??
          (localIdentityToBind != null
              ? PublicKeySourceMode.localIdentity
              : PublicKeySourceMode.remoteHost);
      activeRunMode.value = effectiveMode;
      activeRunPublicKey.value = normalizedPublicKey;
      activeRunIdentityId.value =
          effectiveMode == PublicKeySourceMode.localIdentity
          ? localIdentityToBind?.id
          : null;
      activeRunSourceHostId.value =
          effectiveMode == PublicKeySourceMode.remoteHost ? sourceHostId : null;
      activeRunRemoteKeyFileName.value =
          effectiveMode == PublicKeySourceMode.remoteHost
          ? remoteKeyFileName
          : null;

      final run = retainPreviousResults ? _run.value : _DeployRun();
      for (final target in targets) {
        run.replace(
          target.id,
          TargetDeployResult(
            host: target,
            phase: TargetDeployPhase.pending,
            effectiveUsername: effectiveUsernameOf(target),
          ),
        );
      }
      if (retainPreviousResults) {
        _run.refresh();
      } else {
        _run.value = run;
      }

      final ephemeralTrusted = <String, SshHostKey>{};
      final results = <TargetDeployResult>[];

      void emit(TargetDeployResult state) {
        run.replace(state.host.id, state);
        _run.refresh();
        onTargetUpdate?.call(state);
      }

      for (final target in targets) {
        final username = effectiveUsernameOf(target);
        final phase = cancelState.isCancelled
            ? TargetDeployPhase.cancelled
            : target.supportsSshChannels
            ? TargetDeployPhase.connecting
            : TargetDeployPhase.failed;
        final initial = TargetDeployResult(
          host: target,
          phase: phase,
          errorMessage: phase == TargetDeployPhase.failed
              ? _unsupportedHostMessage(target)
              : null,
          effectiveUsername: username,
        );
        emit(initial);
        if (initial.isFinished) {
          results.add(initial);
          continue;
        }
        final result = await _deployToSingleTarget(
          connecting: initial,
          publicKeyOpenSsh: normalizedPublicKey,
          localIdentityToBind: localIdentityToBind,
          bindCredentials: bindCredentials,
          verifyKeyLogin: verifyKeyLogin,
          switchTargetToIdentity: switchTargetToIdentity,
          confirmHostKey: confirmHostKey,
          promptCredentials: promptCredentials,
          cancelState: cancelState,
          ephemeralTrusted: ephemeralTrusted,
          emit: emit,
        );
        emit(result);
        results.add(result);
      }

      return List.unmodifiable(results);
    } finally {
      if (identical(_activeCancelState, cancelState)) {
        _activeCancelState = null;
      }
      isDeploying.value = false;
    }
  }

  /// 生成用于 Mode 2（源服务 A → 目标服务 B）人工验证互信的 POSIX 安全 `ssh` 命令。
  ///
  /// 严格进行 POSIX shell 转义，绝不附加 `-o StrictHostKeyChecking=no` 或
  /// `UserKnownHostsFile=/dev/null`。
  String buildTrustVerifyCommand({
    required Host target,
    String? targetUsername,
    String? remoteKeyFileName,
  }) {
    final parts = <String>['ssh'];

    final identityArg = _formatIdentityPathArg(remoteKeyFileName);
    if (identityArg != null) {
      parts
        ..add('-i')
        ..add(identityArg);
    }

    if (target.port != 22) {
      parts
        ..add('-p')
        ..add('${target.port}');
    }

    final rawUser = targetUsername != null && targetUsername.trim().isNotEmpty
        ? targetUsername.trim()
        : effectiveUsernameOf(target);
    final rawHost = target.hostname.trim();
    final destination = rawUser.isEmpty ? rawHost : '$rawUser@$rawHost';
    if (destination.startsWith('-')) {
      parts.add('--');
    }
    parts.add(_formatShellToken(destination));
    return parts.join(' ');
  }

  Future<TargetDeployResult> _deployToSingleTarget({
    required TargetDeployResult connecting,
    required String publicKeyOpenSsh,
    required Identity? localIdentityToBind,
    required SshCredentials? bindCredentials,
    required bool verifyKeyLogin,
    required bool switchTargetToIdentity,
    required DeployHostKeyPrompter? confirmHostKey,
    required DeployCredentialPrompter? promptCredentials,
    required _CancelState cancelState,
    required Map<String, SshHostKey> ephemeralTrusted,
    required void Function(TargetDeployResult state) emit,
  }) async {
    final target = connecting.host;
    var effectiveUsername = connecting.effectiveUsername!;
    try {
      final resolved = await _resolveConnection(
        target,
        promptCredentials,
        cancelState,
      );
      effectiveUsername = _effectiveUsernameFromCredentials(
        target,
        resolved.credentials,
      );
      final verifier = _createHostKeyVerifier(
        confirmHostKey: confirmHostKey,
        cancelState: cancelState,
        ephemeralTrusted: ephemeralTrusted,
      );

      final deployStatus = await _withDeploySession(
        target,
        resolved,
        verifier,
        cancelState,
        (session) {
          emit(
            connecting.copyWith(
              phase: TargetDeployPhase.deploying,
              effectiveUsername: effectiveUsername,
            ),
          );
          return session.deployPublicKey(publicKeyOpenSsh);
        },
      );
      var result = TargetDeployResult(
        host: target,
        phase: deployStatus == PublicKeyDeployStatus.alreadyPresent
            ? TargetDeployPhase.alreadyPresent
            : TargetDeployPhase.deployed,
        deployStatus: deployStatus,
        effectiveUsername: effectiveUsername,
      );
      TargetDeployResult cancelled() =>
          result.copyWith(phase: TargetDeployPhase.cancelled);
      if (cancelState.isCancelled) return cancelled();
      if (localIdentityToBind == null) return result;

      if (verifyKeyLogin) {
        emit(result.copyWith(phase: TargetDeployPhase.verifying));
        final verifyUsername =
            switchTargetToIdentity &&
                localIdentityToBind.username.trim().isNotEmpty
            ? localIdentityToBind.username.trim()
            : effectiveUsername;
        final verifyCredentials = SshCredentials.privateKey(
          bindCredentials!.privateKey!,
          passphrase: bindCredentials.passphrase,
          username: verifyUsername,
        );

        SshEngineSession? verifySession;
        try {
          verifySession = await _engine.connect(
            target,
            verifyCredentials,
            verifyHostKey: verifier,
            cancelled: cancelState.future,
            gateway: resolved.gateway,
          );
          if (cancelState.isCancelled) return cancelled();
          result = result.copyWith(verificationPassed: true);
        } on Object catch (error) {
          if (cancelState.isCancelled) return cancelled();
          result = result.copyWith(
            verificationPassed: false,
            verificationError: _describeError(error, fallback: '免密登录验证失败'),
          );
        } finally {
          await _closeSilently(verifySession);
        }
      }

      if (cancelState.isCancelled) return cancelled();

      // 仅在部署成功且（若启用验证）验证通过后，才将目标服务切换为所选私钥凭证。
      if (switchTargetToIdentity &&
          (!verifyKeyLogin || result.verificationPassed == true)) {
        emit(result.copyWith(phase: TargetDeployPhase.switchingIdentity));
        try {
          final latest = await _hosts.findSaved(target.id);
          if (latest == null) {
            throw const SshEngineException('所选服务已不存在');
          }
          await _hosts.bindIdentity(latest, localIdentityToBind.id);
          result = result.copyWith(switchedToIdentity: true);
          if (latest.sshAuth == null) await _hosts.clearPassword(target.id);
        } on Object catch (error) {
          result = result.copyWith(
            switchError: _describeError(
              error,
              fallback: result.switchedToIdentity ? '清除服务旧密码失败' : '切换服务凭证失败',
            ),
          );
        }
      }
      return result;
    } on Object catch (error) {
      final cancelled =
          error is _PromptCancelledException || cancelState.isCancelled;
      return connecting.copyWith(
        phase: cancelled
            ? TargetDeployPhase.cancelled
            : TargetDeployPhase.failed,
        errorMessage: cancelled
            ? null
            : _describeError(error, fallback: '免密部署失败'),
        effectiveUsername: effectiveUsername,
      );
    }
  }

  Future<T> _withSourceSession<T>(
    Host host, {
    required DeployHostKeyPrompter? confirmHostKey,
    required DeployCredentialPrompter? promptCredentials,
    required Future<void>? cancelled,
    required Future<T> Function(PublicKeyDeploySession) action,
  }) async {
    _ensureSshHost(host);
    final cancelState = _CancelState(external: cancelled);
    await cancelState.syncInitial();
    try {
      final connection = await _resolveConnection(
        host,
        promptCredentials,
        cancelState,
      );
      return await _withDeploySession(
        host,
        connection,
        _createHostKeyVerifier(
          confirmHostKey: confirmHostKey,
          cancelState: cancelState,
        ),
        cancelState,
        action,
      );
    } on _PromptCancelledException {
      throw const SshEngineException('连接已取消');
    }
  }

  Future<T> _withDeploySession<T>(
    Host host,
    _ResolvedConnection resolved,
    HostKeyVerifier verifier,
    _CancelState cancelState,
    Future<T> Function(PublicKeyDeploySession) action,
  ) async {
    SshEngineSession? session;
    try {
      session = await _engine.connect(
        host,
        resolved.credentials,
        verifyHostKey: verifier,
        cancelled: cancelState.future,
        gateway: resolved.gateway,
      );
      _checkCancelled(cancelState);
      if (session is! PublicKeyDeploySession) {
        throw const SshEngineException('当前引擎不支持免密部署操作');
      }
      return await action(session as PublicKeyDeploySession);
    } finally {
      await _closeSilently(session);
    }
  }

  Future<_ResolvedConnection> _resolveConnection(
    Host host,
    DeployCredentialPrompter? promptCredentials,
    _CancelState cancelState,
  ) async {
    Future<SshCredentials> credentialsFor(
      Host host, {
      bool isGateway = false,
    }) async {
      _checkCancelled(cancelState);
      final bound = await _identities.findSaved(host.identityId);
      _checkCancelled(cancelState);
      if (bound != null) {
        if (!bound.supports(host.serviceType)) {
          throw const SshEngineException('凭证类型与服务不匹配，请修改所选凭证');
        }
        final creds = await _identities.credentialsOf(bound);
        _checkCancelled(cancelState);
        if (creds != null) return creds;
      }

      final ownCredentials = await (isGateway ? _gateways : _hosts)
          .credentialsOf(host);
      _checkCancelled(cancelState);
      if (ownCredentials != null) return ownCredentials;

      if (promptCredentials != null) {
        final prompted = await promptCredentials(host, isGateway: isGateway);
        _checkCancelled(cancelState);
        if (prompted == null) {
          throw const _PromptCancelledException();
        }
        return prompted;
      }

      throw SshEngineException(
        isGateway ? '未找到网关的已保存登录凭据，请先配置密码或绑定凭证' : '未找到已保存的登录凭据，请先配置密码或绑定凭证',
      );
    }

    final credentials = await credentialsFor(host);

    SshGateway? gateway;
    if (host.gatewayId case final gatewayId?) {
      _checkCancelled(cancelState);
      final nodes = await _gateways.loadChainNodes(gatewayId);
      _checkCancelled(cancelState);
      final chain = resolveGatewayChainById(gatewayId, nodes);
      for (final hop in chain) {
        _checkCancelled(cancelState);
        if (hop.gatewayType == GatewayType.page) {
          final token = await _gateways.passwordOf(hop.id);
          _checkCancelled(cancelState);
          if (token == null || token.isEmpty) {
            throw const SshEngineException('Page 访问令牌未保存，请编辑网关');
          }
          gateway = SshGateway.page(host: hop, token: token);
        } else {
          gateway = SshGateway(
            host: hop,
            credentials: await credentialsFor(hop, isGateway: true),
            gateway: gateway,
          );
        }
      }
    }

    return (credentials: credentials, gateway: gateway);
  }

  HostKeyVerifier _createHostKeyVerifier({
    required DeployHostKeyPrompter? confirmHostKey,
    required _CancelState cancelState,
    Map<String, SshHostKey>? ephemeralTrusted,
  }) {
    return (SshHostKey presented) async {
      if (cancelState.isCancelled) return false;
      final repository = _knownHosts;
      final endpoint =
          '${presented.protocol.name}:${presented.hostname}:${presented.port}';
      Future<SshHostKey?> find(KnownHostRepository repo) => repo.find(
        presented.hostname,
        presented.port,
        protocol: presented.protocol,
      );
      final stored = repository != null
          ? await find(repository)
          : ephemeralTrusted?[endpoint];
      if (cancelState.isCancelled) return false;
      if (stored?.matches(presented) == true) return true;

      final review = HostKeyReview(presented: presented, trusted: stored);
      if (review.hasChanged) {
        if (confirmHostKey != null) await confirmHostKey(review);
        if (cancelState.isCancelled) return false;
        throw HostKeyChangedException(review, '主机指纹已变更，已拒绝连接；请通过可信渠道核验服务器密钥');
      }
      if (confirmHostKey == null) {
        throw const SshEngineException('主机指纹尚未信任，请先在 PagaShell 中手动连接并确认主机指纹');
      }
      final accepted = await confirmHostKey(review);
      if (!accepted || cancelState.isCancelled) return false;
      if (repository == null) {
        ephemeralTrusted?[endpoint] = presented;
      } else if (!await repository.trustIfAbsent(presented)) {
        final latest = await find(repository);
        if (latest != null && !latest.matches(presented)) {
          throw HostKeyChangedException(
            HostKeyReview(presented: presented, trusted: latest),
            '可信主机指纹已发生变化，已拒绝连接',
          );
        }
      }
      return true;
    };
  }

  String _unsupportedHostMessage(Host host) =>
      host.moshEnabled ? '请先关闭 Mosh，再进行 SSH 免密部署。' : '远程桌面服务不支持 SSH 免密部署';

  void _ensureSshHost(Host host) {
    if (!host.supportsSshChannels) {
      throw SshEngineException(_unsupportedHostMessage(host));
    }
  }

  String _normalizePublicKey(String raw) {
    if (raw.contains('\n') || raw.contains('\r') || raw.contains('\x00')) {
      throw const SshEngineException('公钥格式无效，必须为单行 OpenSSH 公钥');
    }
    final trimmed = raw.trim();
    if (trimmed.isEmpty) {
      throw const SshEngineException('公钥内容不能为空');
    }
    return trimmed;
  }

  String _effectiveUsernameFromCredentials(
    Host host,
    SshCredentials credentials,
  ) {
    final override = credentials.username?.trim();
    if (override != null && override.isNotEmpty) return override;
    return host.username.trim();
  }

  void _checkCancelled(_CancelState cancelState) {
    if (cancelState.isCancelled) {
      throw const SshEngineException('连接已取消');
    }
  }

  Future<void> _closeSilently(SshEngineSession? session) async {
    if (session == null) return;
    try {
      await session.close();
    } on Object {
      // 临时会话关闭失败不覆盖业务结果。
    }
  }

  String _describeError(Object error, {required String fallback}) {
    if (error is SshEngineException) return error.message;
    if (error is SecretStoreException) return error.message;
    if (error is StateError) return error.message;
    if (error is ArgumentError && error.message is String) {
      return error.message as String;
    }
    return fallback;
  }

  String? _formatIdentityPathArg(String? remoteKeyFileName) {
    var keyName = remoteKeyFileName?.trim() ?? '';
    if (keyName.isEmpty) return null;
    if (keyName.endsWith('.pub')) {
      keyName = keyName.substring(0, keyName.length - 4);
    }
    if (keyName.isEmpty) return null;

    if (keyName.startsWith('~/.ssh/')) {
      final suffix = keyName.substring('~/.ssh/'.length);
      if (suffix.isEmpty) return null;
      return '~/.ssh/${_formatKeySegment(suffix)}';
    }
    if (keyName.startsWith('~/')) {
      final suffix = keyName.substring('~/'.length);
      if (suffix.isEmpty) return null;
      return '~/${_formatShellToken(suffix)}';
    }
    if (keyName.startsWith('/')) {
      return _formatShellToken(keyName);
    }
    return '~/.ssh/${_formatKeySegment(keyName)}';
  }

  String _formatKeySegment(String segment) {
    if (_safeKeyFileNamePattern.hasMatch(segment)) {
      return segment;
    }
    return _posixShellQuote(segment);
  }

  String _formatShellToken(String token) {
    if (token.isNotEmpty &&
        !token.startsWith('-') &&
        _safeShellTokenPattern.hasMatch(token)) {
      return token;
    }
    return _posixShellQuote(token);
  }

  String _posixShellQuote(String value) =>
      "'${value.replaceAll("'", r"'\''")}'";
}

typedef _ResolvedConnection = ({
  SshCredentials credentials,
  SshGateway? gateway,
});

class _CancelState {
  _CancelState({Future<void>? external, bool internal = false})
    : _combined = (external != null || internal) ? Completer<void>() : null,
      _hasExternal = external != null {
    if (external != null) {
      unawaited(
        external.then(
          (_) => cancel(),
          onError: (Object _, StackTrace _) => cancel(),
        ),
      );
    }
  }

  final Completer<void>? _combined;
  final bool _hasExternal;

  Future<void>? get future => _combined?.future;

  bool get isCancelled => _combined?.isCompleted ?? false;

  void cancel() {
    if (!isCancelled) _combined?.complete();
  }

  Future<void> syncInitial() async {
    if (_hasExternal) {
      await Future<void>.microtask(() {});
    }
  }
}

class _PromptCancelledException implements Exception {
  const _PromptCancelledException();
}
