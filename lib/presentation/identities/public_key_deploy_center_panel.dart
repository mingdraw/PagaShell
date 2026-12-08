import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../application/gateways/gateway_controller.dart';
import '../../application/hosts/host_controller.dart';
import '../../application/hosts/host_tree_controller.dart';
import '../../application/identities/identity_controller.dart';
import '../../application/identities/public_key_deploy_controller.dart';
import '../../domain/entities/folder.dart';
import '../../domain/entities/host.dart';
import '../../domain/entities/host_tree_item.dart';
import '../../domain/entities/identity.dart';
import '../../domain/gateways/gateway_chain.dart';
import '../../domain/ssh/host_key.dart';
import '../../domain/ssh/ssh_engine.dart';
import '../../domain/ssh/ssh_public_key.dart';
import '../../domain/vault/secret_store.dart';
import '../components/app_copy_button.dart';
import '../components/app_icon.dart';
import '../components/app_icon_button.dart';
import '../components/app_list_row.dart';
import '../components/app_select_field.dart';
import '../components/app_tree_expansion.dart';
import '../components/connection_tree_select_popup.dart';
import '../components/export_file.dart';
import '../localization/app_translations.dart';
import '../navigation/app_notice.dart';
import '../theme/app_theme.dart';
import 'identity_edit_dialog.dart';
import 'public_key_deploy_dialog.dart';
import 'ssh_key_generate_dialog.dart';

/// 全局唯一「公钥部署」工作区面板。
///
/// 与「端口转发」「动态代理」共享一致的桌面视觉语言：顶部固定标题栏与主操作区、
/// 紧凑模式切换工具条、自适应左右双栏布局（宽屏左侧来源与策略、右侧目标服务与实时状态融合列表；
/// 窄屏自动折叠为单列滚动）。部署运行态托管于 [PublicKeyDeployController]，切换或重开页签不丢失。
class PublicKeyDeployCenterPanel extends StatefulWidget {
  const PublicKeyDeployCenterPanel({
    this.initialIdentity,
    this.initialSourceHost,
    this.saveFile = saveExportFile,
    super.key,
  });

  final Identity? initialIdentity;
  final Host? initialSourceHost;
  final Future<bool> Function(Uint8List, String) saveFile;

  @override
  State<PublicKeyDeployCenterPanel> createState() =>
      _PublicKeyDeployCenterPanelState();
}

class _PublicKeyDeployCenterPanelState
    extends State<PublicKeyDeployCenterPanel> {
  static const double _twoPaneBreakpoint = 820;
  static const double _leftPaneWidth = 380;

  final TextEditingController _targetSearch = TextEditingController();
  final ScrollController _leftScroll = ScrollController();
  final ScrollController _narrowScroll = ScrollController();
  final ScrollController _targetsScroll = ScrollController();
  final Set<String> _selectedTargetIds = <String>{};
  final Set<String> _expandedTargetFolders = <String>{};
  final Set<String> _collapsedSearchTargetFolders = <String>{};

  late PublicKeySourceMode _mode;
  String? _selectedIdentityId;
  String? _selectedSourceHostId;

  // Mode 1: derived public key for selected local private-key identity.
  SshPublicKeyInfo? _localPublicKey;
  String? _localKeyLoadedForIdentityId;
  bool _loadingLocalKey = false;
  String? _localKeyError;
  int _localKeyRequestId = 0;

  // Mode 2: remote ~/.ssh/*.pub keys on selected source SSH service.
  List<RemotePublicKeyEntry> _remoteKeys = const [];
  RemotePublicKeyEntry? _selectedRemoteKey;
  bool _loadingRemoteKeys = false;
  bool _generatingRemoteKey = false;
  String? _remoteError;
  String? _remoteKeysLoadedForHostId;
  int _remoteKeyRequestId = 0;
  Completer<void>? _remoteCancelCompleter;

  // Mode 1 options.
  bool _verifyKeyLogin = true;
  bool _switchTargetToIdentity = false;

  String? _deployError;
  String _query = '';
  bool _notifyDroppedPresetOnInit = false;
  bool _clearMismatchedRunOnInit = false;
  Worker? _presetWorker;

  IdentityController get _identityController => Get.find<IdentityController>();
  HostController get _hostController => Get.find<HostController>();
  PublicKeyDeployController get _deployController =>
      Get.find<PublicKeyDeployController>();

  @override
  void initState() {
    super.initState();
    _targetSearch.addListener(_onSearchChanged);
    _initializeSelection();
    _presetWorker = ever(_deployController.presetVersion, (_) {
      if (mounted) _consumePendingPreset();
    });

    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (_clearMismatchedRunOnInit) {
        _clearMismatchedRunOnInit = false;
        _deployController.clearActiveRunResults();
      }
      if (_notifyDroppedPresetOnInit) {
        _notifyDroppedPresetOnInit = false;
        AppNotice.error('已有正在进行的公钥部署任务，请等待完成或先取消'.tr);
      }
      _loadInitialSource();
    });
  }

  void _restoreActiveRunSelection() {
    _mode =
        _deployController.activeRunMode.value ??
        PublicKeySourceMode.localIdentity;
    _selectedIdentityId = _deployController.activeRunIdentityId.value;
    _selectedSourceHostId = _deployController.activeRunSourceHostId.value;
    _selectedTargetIds.addAll(_deployController.activeRunTargetIds);
    if (_mode == PublicKeySourceMode.localIdentity &&
        _selectedIdentityId == null) {
      _selectedIdentityId = _localPrivateKeyIdentities().firstOrNull?.id;
    }
    if (_mode == PublicKeySourceMode.remoteHost &&
        _selectedSourceHostId != null) {
      _selectedTargetIds.remove(_selectedSourceHostId);
    }
  }

  void _syncInitialRunResults({
    required PublicKeySourceMode mode,
    String? identityId,
    String? sourceHostId,
  }) {
    if (_deployController.matchesActiveRun(
      mode: mode,
      identityId: identityId,
      sourceHostId: sourceHostId,
    )) {
      _selectedTargetIds.addAll(_deployController.activeRunTargetIds);
      if (mode == PublicKeySourceMode.remoteHost && sourceHostId != null) {
        _selectedTargetIds.remove(sourceHostId);
      }
    } else if (_deployController.hasActiveRunResults) {
      _clearMismatchedRunOnInit = true;
    }
  }

  void _initializeSelection() {
    final initialIdentity = widget.initialIdentity;
    final initialHost = widget.initialSourceHost;
    final preset = (initialIdentity == null && initialHost == null)
        ? _deployController.consumeActivePreset()
        : null;

    if (initialHost != null &&
        !initialHost.isDesktop &&
        initialIdentity == null) {
      _mode = PublicKeySourceMode.remoteHost;
      _selectedSourceHostId = initialHost.id;
      if (!_deployController.isDeploying.value) {
        _syncInitialRunResults(
          mode: PublicKeySourceMode.remoteHost,
          sourceHostId: initialHost.id,
        );
      }
      return;
    }
    if (initialIdentity != null &&
        initialIdentity.serviceType == ServiceType.ssh &&
        initialIdentity.authType == AuthType.privateKey) {
      _mode = PublicKeySourceMode.localIdentity;
      _selectedIdentityId = initialIdentity.id;
      if (!_deployController.isDeploying.value) {
        _syncInitialRunResults(
          mode: PublicKeySourceMode.localIdentity,
          identityId: initialIdentity.id,
        );
      }
      return;
    }

    if (_deployController.isDeploying.value) {
      _restoreActiveRunSelection();
      if (preset != null) {
        _notifyDroppedPresetOnInit = true;
      }
      return;
    }

    if (preset != null) {
      if (preset.mode == PublicKeySourceMode.remoteHost &&
          preset.sourceHostId != null) {
        _mode = PublicKeySourceMode.remoteHost;
        _selectedSourceHostId = preset.sourceHostId;
        _syncInitialRunResults(
          mode: PublicKeySourceMode.remoteHost,
          sourceHostId: preset.sourceHostId,
        );
        return;
      }
      if (preset.mode == PublicKeySourceMode.localIdentity &&
          preset.identityId != null) {
        _mode = PublicKeySourceMode.localIdentity;
        _selectedIdentityId = preset.identityId;
        _syncInitialRunResults(
          mode: PublicKeySourceMode.localIdentity,
          identityId: preset.identityId,
        );
        return;
      }
    }

    if (_deployController.hasActiveRunResults) {
      _restoreActiveRunSelection();
      return;
    }

    _mode = PublicKeySourceMode.localIdentity;
    final available = _localPrivateKeyIdentities();
    if (available.isNotEmpty) {
      _selectedIdentityId = available.first.id;
    }
  }

  void _loadInitialSource() {
    if (_mode == PublicKeySourceMode.localIdentity) {
      final identity = _selectedLocalIdentity();
      if (identity != null) {
        unawaited(_loadLocalPublicKey(identity));
      }
    } else if (!_deployController.isDeploying.value) {
      final sourceHost = _selectedSourceHost();
      if (sourceHost != null) {
        unawaited(_loadRemotePublicKeys(sourceHost));
      }
    }
  }

  void _consumePendingPreset() {
    final preset = _deployController.consumeActivePreset();
    if (preset == null) return;
    if (_deployController.isDeploying.value) {
      AppNotice.error('已有正在进行的公钥部署任务，请等待完成或先取消'.tr);
      return;
    }
    if (preset.mode == PublicKeySourceMode.remoteHost &&
        preset.sourceHostId != null) {
      final targetHostId = preset.sourceHostId!;
      final hostChanged =
          _mode != PublicKeySourceMode.remoteHost ||
          _selectedSourceHostId != targetHostId;
      if (!_deployController.matchesActiveRun(
        mode: PublicKeySourceMode.remoteHost,
        sourceHostId: targetHostId,
      )) {
        _deployController.clearActiveRunResults();
      }
      setState(() {
        _mode = PublicKeySourceMode.remoteHost;
        _selectedSourceHostId = targetHostId;
        _selectedTargetIds.remove(targetHostId);
        _deployError = null;
        if (hostChanged) {
          _remoteKeys = const [];
          _selectedRemoteKey = null;
          _remoteError = null;
          _remoteKeysLoadedForHostId = null;
        }
      });
      final sourceHost = _selectedSourceHost();
      if (sourceHost != null &&
          (hostChanged || _remoteKeysLoadedForHostId != sourceHost.id)) {
        unawaited(_loadRemotePublicKeys(sourceHost));
      }
      return;
    }

    if (preset.mode == PublicKeySourceMode.localIdentity &&
        preset.identityId != null) {
      final targetIdentityId = preset.identityId!;
      final identityChanged =
          _mode != PublicKeySourceMode.localIdentity ||
          _selectedIdentityId != targetIdentityId;
      if (!_deployController.matchesActiveRun(
        mode: PublicKeySourceMode.localIdentity,
        identityId: targetIdentityId,
      )) {
        _deployController.clearActiveRunResults();
      }
      setState(() {
        _mode = PublicKeySourceMode.localIdentity;
        _selectedIdentityId = targetIdentityId;
        _deployError = null;
        if (identityChanged) {
          _localPublicKey = null;
          _localKeyLoadedForIdentityId = null;
          _localKeyError = null;
        }
      });
      final identity = _selectedLocalIdentity();
      if (identity != null && (identityChanged || _localPublicKey == null)) {
        unawaited(_loadLocalPublicKey(identity));
      }
    }
  }

  @override
  void dispose() {
    _presetWorker?.dispose();
    _cancelIfPending(_remoteCancelCompleter);
    _targetSearch.removeListener(_onSearchChanged);
    _targetSearch.dispose();
    _leftScroll.dispose();
    _narrowScroll.dispose();
    _targetsScroll.dispose();
    super.dispose();
  }

  void _onSearchChanged() {
    final next = _targetSearch.text.trim();
    if (!mounted || next == _query) return;
    setState(() {
      _query = next;
      _collapsedSearchTargetFolders.clear();
    });
  }

  void _cancelIfPending(Completer<void>? completer) {
    if (completer != null && !completer.isCompleted) {
      completer.complete();
    }
  }

  void _clearLastRunState() {
    _deployController.clearActiveRunResults();
    _deployError = null;
  }

  List<Identity> _localPrivateKeyIdentities() => _identityController.sorted
      .where(
        (identity) =>
            identity.serviceType == ServiceType.ssh &&
            identity.authType == AuthType.privateKey,
      )
      .toList(growable: false);

  Identity? _selectedLocalIdentity() {
    final id = _selectedIdentityId;
    if (id == null) return null;
    for (final identity in _localPrivateKeyIdentities()) {
      if (identity.id == id) return identity;
    }
    return null;
  }

  List<Host> _sshHosts() => _hostController.sorted
      .where((host) => !host.isDesktop)
      .toList(growable: false);

  Host? _selectedSourceHost() {
    final id = _selectedSourceHostId;
    if (id == null) return null;
    for (final host in _sshHosts()) {
      if (host.id == id) return host;
    }
    return null;
  }

  String? _jumpGatewayLabel(Host host) {
    final gatewayId = host.gatewayId;
    if (gatewayId == null) return null;
    if (!Get.isRegistered<GatewayController>()) {
      return '经网关'.tr;
    }
    final chain = describeGatewayChain(
      gatewayId,
      Get.find<GatewayController>().hosts,
    );
    return chain.error?.tr ?? '经 @gateway'.trParams({'gateway': chain.label});
  }

  String? _activePublicKeyOpenSsh() => switch (_mode) {
    PublicKeySourceMode.localIdentity =>
      _selectedLocalIdentity() != null &&
              _localKeyLoadedForIdentityId == _selectedIdentityId
          ? _localPublicKey?.publicKeyOpenSsh
          : null,
    PublicKeySourceMode.remoteHost =>
      _selectedSourceHost() != null &&
              _remoteKeysLoadedForHostId == _selectedSourceHostId
          ? _selectedRemoteKey?.publicKeyOpenSsh
          : null,
  };

  Future<void> _loadLocalPublicKey(Identity identity) async {
    final requestId = ++_localKeyRequestId;
    setState(() {
      _loadingLocalKey = true;
      _localPublicKey = null;
      _localKeyLoadedForIdentityId = null;
      _localKeyError = null;
    });
    try {
      final info = await _identityController.derivePublicKeyOf(identity);
      if (!mounted || requestId != _localKeyRequestId) return;
      setState(() {
        _localPublicKey = info;
        _localKeyLoadedForIdentityId = identity.id;
      });
    } on SshEngineException catch (e) {
      if (!mounted || requestId != _localKeyRequestId) return;
      setState(() => _localKeyError = e.message);
    } on SecretStoreException catch (e) {
      if (!mounted || requestId != _localKeyRequestId) return;
      setState(() => _localKeyError = e.message);
    } on Object {
      if (!mounted || requestId != _localKeyRequestId) return;
      setState(() => _localKeyError = '解析公钥失败，请检查私钥凭证');
    } finally {
      if (mounted && requestId == _localKeyRequestId) {
        setState(() => _loadingLocalKey = false);
      }
    }
  }

  Future<void> _createNewPrivateKeyIdentity() async {
    if (_deployController.isDeploying.value) return;
    final beforeIds = _localPrivateKeyIdentities().map((e) => e.id).toSet();
    await showIdentityEditDialog(context);
    if (!mounted) return;
    final after = _localPrivateKeyIdentities();
    final created = after.firstWhereOrNull((i) => !beforeIds.contains(i.id));
    final next = created ?? _selectedLocalIdentity() ?? after.firstOrNull;
    if (next == null) return;
    final changed = _selectedIdentityId != next.id;
    setState(() {
      if (changed) {
        _clearLastRunState();
      }
      _selectedIdentityId = next.id;
    });
    await _loadLocalPublicKey(next);
  }

  Future<void> _loadRemotePublicKeys(Host sourceHost) async {
    if (_deployController.isDeploying.value || _generatingRemoteKey) return;
    _cancelIfPending(_remoteCancelCompleter);
    final cancelCompleter = Completer<void>();
    _remoteCancelCompleter = cancelCompleter;
    final requestId = ++_remoteKeyRequestId;
    setState(() {
      _loadingRemoteKeys = true;
      _remoteError = null;
    });
    try {
      final entries = await _deployController.listRemotePublicKeys(
        sourceHost,
        confirmHostKey: _confirmHostKey,
        promptCredentials: _promptCredentials,
        cancelled: cancelCompleter.future,
      );
      if (!mounted || requestId != _remoteKeyRequestId) return;
      setState(() {
        _remoteKeys = entries;
        _remoteKeysLoadedForHostId = sourceHost.id;
        final previous = _selectedRemoteKey;
        final activeFileName =
            _deployController.activeRunSourceHostId.value == sourceHost.id
            ? _deployController.activeRunRemoteKeyFileName.value
            : null;
        if (previous != null &&
            entries.any((e) => e.fileName == previous.fileName)) {
          _selectedRemoteKey = entries.firstWhere(
            (e) => e.fileName == previous.fileName,
          );
        } else if (activeFileName != null &&
            entries.any((e) => e.fileName == activeFileName)) {
          _selectedRemoteKey = entries.firstWhere(
            (e) => e.fileName == activeFileName,
          );
        } else {
          _selectedRemoteKey = entries.isNotEmpty ? entries.first : null;
        }
      });
    } on SshEngineException catch (e) {
      if (!mounted || requestId != _remoteKeyRequestId) return;
      setState(() {
        _remoteError = e.message;
        _remoteKeys = const [];
        _selectedRemoteKey = null;
      });
    } on SecretStoreException catch (e) {
      if (!mounted || requestId != _remoteKeyRequestId) return;
      setState(() {
        _remoteError = e.message;
        _remoteKeys = const [];
        _selectedRemoteKey = null;
      });
    } on Object {
      if (!mounted || requestId != _remoteKeyRequestId) return;
      setState(() {
        _remoteError = '读取远端公钥失败，请检查网络连接和登录凭据';
        _remoteKeys = const [];
        _selectedRemoteKey = null;
      });
    } finally {
      if (mounted && requestId == _remoteKeyRequestId) {
        setState(() => _loadingRemoteKeys = false);
      }
      if (identical(_remoteCancelCompleter, cancelCompleter)) {
        _remoteCancelCompleter = null;
      }
    }
  }

  Future<void> _generateRemoteKeyPair(Host sourceHost) async {
    if (_deployController.isDeploying.value ||
        _loadingRemoteKeys ||
        _generatingRemoteKey) {
      return;
    }
    setState(() => _generatingRemoteKey = true);
    try {
      final created = await showRemoteKeyGenerateDialog(
        context,
        sourceHost: sourceHost,
        deployController: _deployController,
        confirmHostKey: _confirmHostKey,
        promptCredentials: _promptCredentials,
      );
      if (!mounted || created == null) return;
      final updated = <RemotePublicKeyEntry>[
        created,
        for (final existing in _remoteKeys)
          if (existing.fileName != created.fileName) existing,
      ];
      setState(() {
        _remoteKeys = updated;
        _selectedRemoteKey = created;
        _remoteKeysLoadedForHostId = sourceHost.id;
        _remoteError = null;
        _clearLastRunState();
      });
      AppNotice.success('已在源服务生成新密钥对'.tr);
    } finally {
      if (mounted) setState(() => _generatingRemoteKey = false);
    }
  }

  Future<bool> _confirmHostKey(HostKeyReview review) async {
    if (!mounted) return false;
    return showDeployHostKeyConfirmDialog(review);
  }

  Future<SshCredentials?> _promptCredentials(
    Host host, {
    required bool isGateway,
  }) async {
    if (!mounted) return null;
    return showDeployCredentialPromptDialog(host, isGateway: isGateway);
  }

  void _switchMode(PublicKeySourceMode nextMode) {
    if (nextMode == _mode ||
        _deployController.isDeploying.value ||
        _loadingRemoteKeys ||
        _generatingRemoteKey) {
      return;
    }
    setState(() {
      _mode = nextMode;
      _clearLastRunState();
      if (nextMode == PublicKeySourceMode.remoteHost) {
        if (_selectedSourceHostId != null) {
          _selectedTargetIds.remove(_selectedSourceHostId);
        }
      } else {
        if (_selectedIdentityId == null) {
          final available = _localPrivateKeyIdentities();
          if (available.isNotEmpty) {
            _selectedIdentityId = available.first.id;
          }
        }
      }
    });
    if (nextMode == PublicKeySourceMode.localIdentity) {
      final identity = _selectedLocalIdentity();
      if (identity != null && _localPublicKey == null && !_loadingLocalKey) {
        unawaited(_loadLocalPublicKey(identity));
      }
    } else {
      final sourceHost = _selectedSourceHost();
      if (sourceHost != null &&
          _remoteKeysLoadedForHostId != sourceHost.id &&
          !_loadingRemoteKeys) {
        unawaited(_loadRemotePublicKeys(sourceHost));
      }
    }
  }

  void _selectSourceHost(String? hostId) {
    if (hostId == null ||
        hostId == _selectedSourceHostId ||
        _deployController.isDeploying.value) {
      return;
    }
    setState(() {
      _selectedSourceHostId = hostId;
      _selectedTargetIds.remove(hostId);
      _remoteKeys = const [];
      _selectedRemoteKey = null;
      _remoteError = null;
      _remoteKeysLoadedForHostId = null;
      _clearLastRunState();
    });
    final sourceHost = _selectedSourceHost();
    if (sourceHost != null) {
      unawaited(_loadRemotePublicKeys(sourceHost));
    }
  }

  Future<void> _startDeploy({
    List<Host>? targetsOverride,
    bool retainPreviousResults = false,
  }) async {
    if (_deployController.isDeploying.value) return;
    final publicKey = _activePublicKeyOpenSsh();
    if (publicKey == null || publicKey.trim().isEmpty) return;

    final allTargets = _availableTargets(_sshHosts());
    final runTargets =
        targetsOverride ??
        allTargets
            .where((host) => _selectedTargetIds.contains(host.id))
            .toList(growable: false);
    if (runTargets.isEmpty) return;

    final isLocalMode = _mode == PublicKeySourceMode.localIdentity;
    final localIdentity = isLocalMode ? _selectedLocalIdentity() : null;
    if (isLocalMode && localIdentity == null) return;
    if (!isLocalMode && _selectedSourceHost() == null) return;
    final remoteFileName = isLocalMode ? null : _selectedRemoteKey?.fileName;

    setState(() => _deployError = null);

    try {
      await _deployController.deployPublicKey(
        publicKeyOpenSsh: publicKey,
        targets: runTargets,
        localIdentityToBind: localIdentity,
        sourceMode: _mode,
        sourceHostId: isLocalMode ? null : _selectedSourceHostId,
        remoteKeyFileName: remoteFileName,
        retainPreviousResults: retainPreviousResults,
        verifyKeyLogin: isLocalMode && _verifyKeyLogin,
        switchTargetToIdentity: isLocalMode && _switchTargetToIdentity,
        confirmHostKey: _confirmHostKey,
        promptCredentials: _promptCredentials,
      );
    } on SshEngineException catch (e) {
      if (mounted) setState(() => _deployError = e.message);
    } on SecretStoreException catch (e) {
      if (mounted) setState(() => _deployError = e.message);
    } on Object {
      if (mounted) setState(() => _deployError = '公钥部署失败');
    }
  }

  void _cancelDeploy() {
    _deployController.cancelActiveDeploy();
  }

  List<Host> _availableTargets(List<Host> hosts) {
    if (_mode == PublicKeySourceMode.remoteHost &&
        _selectedSourceHostId != null) {
      return hosts
          .where((host) => host.id != _selectedSourceHostId)
          .toList(growable: false);
    }
    return hosts;
  }

  bool _matchesTargetSearch(Host host, String query) =>
      host.name.toLowerCase().contains(query) ||
      host.hostname.toLowerCase().contains(query) ||
      host.username.toLowerCase().contains(query) ||
      host.tags.any((tag) => tag.toLowerCase().contains(query)) ||
      _deployController.effectiveUsernameOf(host).toLowerCase().contains(query);

  _TargetTree _buildTargetTree(Map<String, Host> availableById) {
    final tree = Get.isRegistered<HostTreeController>()
        ? Get.find<HostTreeController>().snapshot
        : null;
    final query = _query.toLowerCase();
    final searching = query.isNotEmpty;
    final rows = <_TargetTreeEntry?>[];
    final targetIds = <String>[];
    final matchingTargetIds = <String>[];
    final seenTargetIds = <String>{};
    var selectedCount = 0;

    void addHost(Host host, int depth, bool visible, bool ancestorMatches) {
      if (!seenTargetIds.add(host.id)) return;
      targetIds.add(host.id);
      if (_selectedTargetIds.contains(host.id)) selectedCount++;
      if (ancestorMatches || _matchesTargetSearch(host, query)) {
        matchingTargetIds.add(host.id);
        if (visible) rows.add(_TargetTreeHost(host, depth));
      }
    }

    void visit(
      String? parentId,
      int depth,
      bool visible,
      bool ancestorMatches,
    ) {
      for (final node in tree?.childrenOf(parentId) ?? const <HostTreeNode>[]) {
        if (node.folder case final folder?) {
          final expanded = searching
              ? !_collapsedSearchTargetFolders.contains(folder.id)
              : _expandedTargetFolders.contains(folder.id);
          final rowIndex = visible ? rows.length : null;
          if (rowIndex != null) rows.add(null);
          // Each folder's descendants occupy one range, even when collapsed or filtered.
          final firstTarget = targetIds.length;
          final firstMatch = matchingTargetIds.length;
          final firstSelected = selectedCount;
          visit(
            folder.id,
            depth + 1,
            visible && expanded,
            ancestorMatches || folder.name.toLowerCase().contains(query),
          );
          if (rowIndex != null && matchingTargetIds.length > firstMatch) {
            rows[rowIndex] = _TargetTreeFolder(
              folder,
              depth,
              expanded: expanded,
              firstTarget: firstTarget,
              endTarget: targetIds.length,
              selectedCount: selectedCount - firstSelected,
            );
          }
        } else if (availableById[node.item.id] case final host?) {
          addHost(host, depth, visible, ancestorMatches);
        }
      }
    }

    visit(null, 0, true, !searching);
    // Folder and service feeds refresh independently. Keep unplaced targets visible.
    for (final host in availableById.values) {
      addHost(host, 0, true, !searching);
    }
    return (
      rows: rows.whereType<_TargetTreeEntry>().toList(growable: false),
      targetIds: targetIds,
      matchingTargetIds: matchingTargetIds,
    );
  }

  void _toggleTargetFolder(String id) {
    final toggled = _query.isEmpty
        ? _expandedTargetFolders
        : _collapsedSearchTargetFolders;
    setState(() {
      if (!toggled.remove(id)) toggled.add(id);
    });
  }

  void _toggleTargetSelection(Iterable<String> ids) {
    if (_deployController.isDeploying.value) return;
    setState(() {
      if (ids.every(_selectedTargetIds.contains)) {
        _selectedTargetIds.removeAll(ids);
      } else {
        _selectedTargetIds.addAll(ids);
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final colors = shadcn.Theme.of(context).colorScheme;
    return Obx(() {
      _identityController.identities.length;
      _hostController.hosts.length;
      if (Get.isRegistered<GatewayController>()) {
        Get.find<GatewayController>().hosts.length;
      }

      final deploying = _deployController.isDeploying.value;
      _deployController.activeRunMode.value;
      _deployController.activeRunPublicKey.value;
      _deployController.activeRunIdentityId.value;
      _deployController.activeRunSourceHostId.value;
      _deployController.activeRunRemoteKeyFileName.value;
      _deployController.activeRunTargetIds.length;
      _deployController.activeRunResults.length;

      final localIdentities = _localPrivateKeyIdentities();
      final selectedIdentity = localIdentities.firstWhereOrNull(
        (identity) => identity.id == _selectedIdentityId,
      );
      final sshHosts = _sshHosts();
      final selectedSourceHost = sshHosts.firstWhereOrNull(
        (host) => host.id == _selectedSourceHostId,
      );
      final availableTargets = _availableTargets(sshHosts);
      final availableById = <String, Host>{
        for (final host in availableTargets) host.id: host,
      };
      final targetTree = _buildTargetTree(availableById);
      final selectedTargets = availableTargets
          .where((host) => _selectedTargetIds.contains(host.id))
          .toList(growable: false);

      final activePublicKey = _activePublicKeyOpenSsh()?.trim();
      final matchesCurrentRun = _deployController.matchesActiveRun(
        mode: _mode,
        identityId: selectedIdentity?.id,
        sourceHostId: selectedSourceHost?.id,
        publicKeyOpenSsh: activePublicKey,
      );
      final showRunResults = deploying || matchesCurrentRun;
      final runResults = showRunResults
          ? Map<String, TargetDeployResult>.of(
              _deployController.activeRunResults,
            )
          : const <String, TargetDeployResult>{};
      final runMode = showRunResults
          ? (_deployController.activeRunMode.value ?? _mode)
          : _mode;
      final runRemoteFileName = showRunResults
          ? _deployController.activeRunRemoteKeyFileName.value
          : null;

      var deployedCount = 0;
      var existingCount = 0;
      var failedCount = 0;
      var cancelledCount = 0;
      var completedCount = 0;
      for (final result in runResults.values) {
        if (result.isFinished) completedCount++;
        if (result.phase == TargetDeployPhase.failed ||
            result.hasPostDeployError) {
          failedCount++;
        } else if (result.phase == TargetDeployPhase.deployed) {
          deployedCount++;
        } else if (result.phase == TargetDeployPhase.alreadyPresent) {
          existingCount++;
        } else if (result.phase == TargetDeployPhase.cancelled) {
          cancelledCount++;
        }
      }
      final totalRunCount = showRunResults
          ? _deployController.totalRunTargetCount
          : 0;
      final succeededCount = deployedCount + existingCount;

      final retryTargets = (!deploying && matchesCurrentRun)
          ? [
              for (final id in _deployController.activeRunTargetIds)
                if ((_deployController.activeRunResults[id]?.needsRetry ??
                        false) &&
                    (_mode != PublicKeySourceMode.remoteHost ||
                        id != _selectedSourceHostId))
                  ?availableById[id],
            ]
          : const <Host>[];

      final hasPublicKey = activePublicKey?.isNotEmpty == true;
      final canStartDeploy =
          !deploying &&
          !_loadingLocalKey &&
          !_loadingRemoteKeys &&
          !_generatingRemoteKey &&
          hasPublicKey &&
          selectedTargets.isNotEmpty;

      final (statusLabel, statusColor) = deploying
          ? (
              '部署中 · @done/@total'.trParams({
                'done': '$completedCount',
                'total': '$totalRunCount',
              }),
              StatusColors.connecting,
            )
          : showRunResults && failedCount > 0
          ? (
              '部分失败 · @failed 失败'.trParams({'failed': '$failedCount'}),
              StatusColors.failed,
            )
          : showRunResults && cancelledCount > 0
          ? (
              '已取消 · @ok/@total 成功'.trParams({
                'ok': '$succeededCount',
                'total': '$totalRunCount',
              }),
              StatusColors.closed,
            )
          : showRunResults && totalRunCount > 0
          ? (
              '已完成 · @ok 成功'.trParams({'ok': '$succeededCount'}),
              StatusColors.ready,
            )
          : ('就绪'.tr, StatusColors.closed);

      return Padding(
        key: const ValueKey('public-key-deploy-center'),
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _buildHeader(
              colors: colors,
              statusLabel: statusLabel,
              statusColor: statusColor,
              deploying: deploying,
              hasPublicKey: hasPublicKey,
              canStartDeploy: canStartDeploy,
              selectedCount: selectedTargets.length,
              retryTargets: retryTargets,
            ),
            const SizedBox(height: 12),
            _buildModeToolbar(
              colors: colors,
              deploying: deploying,
              selectedCount: selectedTargets.length,
              totalCount: availableTargets.length,
            ),
            if (_deployError != null) ...[
              const SizedBox(height: 10),
              _NoticeBanner(
                key: const ValueKey('deploy-center-error-banner'),
                icon: AppIcons.circleAlert,
                accent: colors.destructive,
                text: AppTranslations.error(_deployError!),
              ),
            ],
            const SizedBox(height: 12),
            Expanded(
              child: LayoutBuilder(
                builder: (context, constraints) {
                  final isWide = constraints.maxWidth >= _twoPaneBreakpoint;
                  final sourceCard = _buildSourceCard(
                    context,
                    colors: colors,
                    deploying: deploying,
                    localIdentities: localIdentities,
                    selectedIdentity: selectedIdentity,
                    sshHosts: sshHosts,
                    selectedSourceHost: selectedSourceHost,
                  );
                  final policyCard = _buildPolicyCard(
                    context,
                    colors: colors,
                    deploying: deploying,
                    selectedIdentity: selectedIdentity,
                    selectedTargets: selectedTargets,
                  );
                  final targetsCard = _buildTargetsCard(
                    context,
                    colors: colors,
                    deploying: deploying,
                    expandList: isWide,
                    targetTree: targetTree,
                    selectedTargets: selectedTargets,
                    showRunResults: showRunResults,
                    runResults: runResults,
                    runMode: runMode,
                    runRemoteFileName: runRemoteFileName,
                    deployedCount: deployedCount,
                    existingCount: existingCount,
                    failedCount: failedCount,
                    cancelledCount: cancelledCount,
                  );

                  if (isWide) {
                    return Row(
                      key: const ValueKey('deploy-center-two-pane'),
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        SizedBox(
                          width: _leftPaneWidth,
                          child: SingleChildScrollView(
                            controller: _leftScroll,
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              spacing: 12,
                              children: [sourceCard, policyCard],
                            ),
                          ),
                        ),
                        const SizedBox(width: 14),
                        Expanded(child: targetsCard),
                      ],
                    );
                  }

                  return SingleChildScrollView(
                    key: const ValueKey('deploy-center-narrow-scroll'),
                    controller: _narrowScroll,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      spacing: 12,
                      children: [sourceCard, policyCard, targetsCard],
                    ),
                  );
                },
              ),
            ),
          ],
        ),
      );
    });
  }

  Widget _buildHeader({
    required shadcn.ColorScheme colors,
    required String statusLabel,
    required Color statusColor,
    required bool deploying,
    required bool hasPublicKey,
    required bool canStartDeploy,
    required int selectedCount,
    required List<Host> retryTargets,
  }) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      Wrap(
        spacing: 12,
        runSpacing: 8,
        alignment: WrapAlignment.spaceBetween,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          Wrap(
            spacing: 8,
            runSpacing: 4,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              AppIcon(AppIcons.shieldKey, size: 18, color: colors.primary),
              Text(
                '公钥部署'.tr,
                style: const TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w600,
                ),
              ),
              shadcn.OutlineBadge(
                key: const ValueKey('deploy-center-status-badge'),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Container(
                      key: const ValueKey('deploy-center-status-dot'),
                      width: 7,
                      height: 7,
                      decoration: BoxDecoration(
                        color: statusColor,
                        shape: BoxShape.circle,
                      ),
                    ),
                    const SizedBox(width: 6),
                    Text(statusLabel),
                  ],
                ),
              ),
            ],
          ),
          Wrap(
            spacing: 8,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              if (deploying)
                shadcn.OutlineButton(
                  key: const ValueKey('deploy-cancel'),
                  size: shadcn.ButtonSize.small,
                  leading: const AppIcon(AppIcons.square, size: 13),
                  onPressed: _cancelDeploy,
                  child: Text('取消部署'.tr),
                ),
              if (!deploying && retryTargets.isNotEmpty)
                shadcn.OutlineButton(
                  key: const ValueKey('deploy-retry-failed'),
                  size: shadcn.ButtonSize.small,
                  leading: const AppIcon(AppIcons.rotateCw, size: 13),
                  onPressed: hasPublicKey
                      ? () => unawaited(
                          _startDeploy(
                            targetsOverride: retryTargets,
                            retainPreviousResults: true,
                          ),
                        )
                      : null,
                  child: Text('重试失败项'.tr),
                ),
              shadcn.PrimaryButton(
                key: const ValueKey('deploy-start'),
                size: shadcn.ButtonSize.small,
                leading: const AppIcon(AppIcons.upload, size: 13),
                onPressed: canStartDeploy
                    ? () => unawaited(_startDeploy())
                    : null,
                child: Text(
                  deploying
                      ? '部署中…'.tr
                      : selectedCount > 0
                      ? '开始部署 (@count)'.trParams({'count': '$selectedCount'})
                      : '开始部署'.tr,
                ),
              ),
            ],
          ),
        ],
      ),
      const SizedBox(height: 4),
      Text(
        '将本地私钥凭证或远端 SSH 服务公钥幂等部署到多台主机，私钥始终留在本地或源服务器'.tr,
        style: TextStyle(fontSize: 12, color: colors.mutedForeground),
      ),
    ],
  );

  Widget _buildModeToolbar({
    required shadcn.ColorScheme colors,
    required bool deploying,
    required int selectedCount,
    required int totalCount,
  }) {
    final disabled = deploying || _loadingRemoteKeys || _generatingRemoteKey;
    return Wrap(
      spacing: 12,
      runSpacing: 8,
      alignment: WrapAlignment.spaceBetween,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        Container(
          key: const ValueKey('deploy-source-mode'),
          padding: const EdgeInsets.all(3),
          decoration: BoxDecoration(
            color: AppTheme.surface(context),
            border: Border.all(color: AppTheme.border(context)),
            borderRadius: BorderRadius.circular(8),
          ),
          child: Wrap(
            spacing: 4,
            runSpacing: 4,
            children: [
              _ModePillButton(
                key: const ValueKey('deploy-mode-local'),
                icon: AppIcons.fileKey,
                label: '本地私钥凭证'.tr,
                selected: _mode == PublicKeySourceMode.localIdentity,
                enabled: !disabled,
                onTap: () => _switchMode(PublicKeySourceMode.localIdentity),
              ),
              _ModePillButton(
                key: const ValueKey('deploy-mode-remote'),
                icon: AppIcons.server,
                label: '远端 SSH 服务（服务间互信）'.tr,
                selected: _mode == PublicKeySourceMode.remoteHost,
                enabled: !disabled,
                onTap: () => _switchMode(PublicKeySourceMode.remoteHost),
              ),
            ],
          ),
        ),
        Text(
          '已选 @selected / 共 @total 台 SSH 服务'.trParams({
            'selected': '$selectedCount',
            'total': '$totalCount',
          }),
          style: TextStyle(fontSize: 12, color: colors.mutedForeground),
        ),
      ],
    );
  }

  Widget _buildSourceCard(
    BuildContext context, {
    required shadcn.ColorScheme colors,
    required bool deploying,
    required List<Identity> localIdentities,
    required Identity? selectedIdentity,
    required List<Host> sshHosts,
    required Host? selectedSourceHost,
  }) {
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: AppTheme.surface(context),
        border: Border.all(color: AppTheme.border(context)),
        borderRadius: BorderRadius.circular(10),
      ),
      child: _mode == PublicKeySourceMode.localIdentity
          ? _buildLocalSourceContent(
              context,
              colors: colors,
              deploying: deploying,
              localIdentities: localIdentities,
              selectedIdentity: selectedIdentity,
            )
          : _buildRemoteSourceContent(
              context,
              colors: colors,
              deploying: deploying,
              sshHosts: sshHosts,
              selectedSourceHost: selectedSourceHost,
            ),
    );
  }

  Widget _buildLocalSourceContent(
    BuildContext context, {
    required shadcn.ColorScheme colors,
    required bool deploying,
    required List<Identity> localIdentities,
    required Identity? selectedIdentity,
  }) {
    Widget identityLabel(Identity identity) => Text(
      '@name（@username）'.trParams({
        'name': identity.name,
        'username': identity.username,
      }),
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
    );

    if (localIdentities.isEmpty) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              AppIcon(AppIcons.fileKey, size: 15, color: colors.primary),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  '选择本地私钥凭证'.tr,
                  style: const TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 18),
            decoration: BoxDecoration(
              color: colors.background,
              border: Border.all(color: AppTheme.border(context)),
              borderRadius: BorderRadius.circular(8),
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              spacing: 10,
              children: [
                AppIcon(
                  AppIcons.fileKey,
                  size: 22,
                  color: colors.mutedForeground,
                ),
                Text(
                  '暂无已保存的 SSH 私钥凭证，请先新建私钥凭证后再部署公钥。'.tr,
                  textAlign: TextAlign.center,
                  style: TextStyle(fontSize: 12, color: colors.mutedForeground),
                ),
                shadcn.OutlineButton(
                  key: const ValueKey('deploy-create-identity'),
                  size: shadcn.ButtonSize.small,
                  onPressed: deploying
                      ? null
                      : () => unawaited(_createNewPrivateKeyIdentity()),
                  leading: const AppIcon(AppIcons.plus, size: 13),
                  child: Text('新建私钥凭证'.tr),
                ),
              ],
            ),
          ),
        ],
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Row(
          children: [
            AppIcon(AppIcons.fileKey, size: 15, color: colors.primary),
            const SizedBox(width: 6),
            Expanded(
              child: Text(
                '选择本地私钥凭证'.tr,
                style: const TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
            shadcn.OutlineButton(
              key: const ValueKey('deploy-create-identity'),
              size: shadcn.ButtonSize.small,
              onPressed: deploying
                  ? null
                  : () => unawaited(_createNewPrivateKeyIdentity()),
              leading: const AppIcon(AppIcons.plus, size: 13),
              child: Text('新建'.tr),
            ),
          ],
        ),
        const SizedBox(height: 10),
        AppSelectField<String>(
          key: const ValueKey('deploy-local-identity-select'),
          label: '本地私钥凭证'.tr,
          showLabel: false,
          initialValue: selectedIdentity?.id,
          items: [
            for (final identity in localIdentities)
              AppSelectOption(
                value: identity.id,
                child: identityLabel(identity),
              ),
          ],
          popupBuilder: (_) => ConnectionTreeSelectPopup.identities(
            keyPrefix: 'deploy-local-identity',
            serviceType: ServiceType.ssh,
            authTypes: const {AuthType.privateKey},
            itemBuilder: identityLabel,
            selectedId: selectedIdentity?.id,
          ),
          onChanged: deploying
              ? null
              : (id) {
                  if (id == null || id == _selectedIdentityId) return;
                  final next = localIdentities.firstWhereOrNull(
                    (identity) => identity.id == id,
                  );
                  setState(() {
                    _selectedIdentityId = id;
                    _clearLastRunState();
                  });
                  if (next != null) {
                    unawaited(_loadLocalPublicKey(next));
                  }
                },
        ),
        if (selectedIdentity != null) ...[
          const SizedBox(height: 12),
          if (_loadingLocalKey)
            Text(
              '正在解析公钥…'.tr,
              style: TextStyle(fontSize: 12, color: colors.mutedForeground),
            )
          else if (_localKeyError != null)
            Row(
              children: [
                Expanded(
                  child: Text(
                    AppTranslations.error(_localKeyError!),
                    style: TextStyle(fontSize: 12, color: colors.destructive),
                  ),
                ),
                const SizedBox(width: 8),
                shadcn.OutlineButton(
                  size: shadcn.ButtonSize.small,
                  density: shadcn.ButtonDensity.compact,
                  onPressed: () =>
                      unawaited(_loadLocalPublicKey(selectedIdentity)),
                  child: Text('重试'.tr),
                ),
              ],
            )
          else if (_localPublicKey != null &&
              _localKeyLoadedForIdentityId == selectedIdentity.id)
            SshPublicKeyPreviewCard(
              key: const ValueKey('deploy-local-public-key-card'),
              publicKey: _localPublicKey!,
              exportName: selectedIdentity.name,
              saveFile: widget.saveFile,
            ),
        ],
      ],
    );
  }

  Widget _buildRemoteSourceContent(
    BuildContext context, {
    required shadcn.ColorScheme colors,
    required bool deploying,
    required List<Host> sshHosts,
    required Host? selectedSourceHost,
  }) {
    final busy = deploying || _loadingRemoteKeys || _generatingRemoteKey;
    Widget sourceLabel(Host host) => Text(
      '${host.name} (${_deployController.effectiveUsernameOf(host)}@${host.hostname}:${host.port})',
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
    );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Row(
          children: [
            AppIcon(AppIcons.server, size: 15, color: colors.primary),
            const SizedBox(width: 6),
            Expanded(
              child: Text(
                '选择源 SSH 服务'.tr,
                style: const TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 10),
        if (sshHosts.isEmpty)
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 16),
            decoration: BoxDecoration(
              color: colors.background,
              border: Border.all(color: AppTheme.border(context)),
              borderRadius: BorderRadius.circular(8),
            ),
            child: Text(
              '暂无可用的 SSH 服务，请先在侧边栏新建 SSH 服务。'.tr,
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 12, color: colors.mutedForeground),
            ),
          )
        else ...[
          AppSelectField<String>(
            key: const ValueKey('deploy-source-host-select'),
            label: '源 SSH 服务'.tr,
            showLabel: false,
            initialValue: selectedSourceHost?.id,
            items: [
              for (final host in sshHosts)
                AppSelectOption(value: host.id, child: sourceLabel(host)),
            ],
            popupBuilder: (_) => ConnectionTreeSelectPopup.sshServices(
              keyPrefix: 'deploy-source-host',
              itemBuilder: sourceLabel,
              selectedId: selectedSourceHost?.id,
            ),
            onChanged: busy ? null : _selectSourceHost,
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              shadcn.OutlineButton(
                key: const ValueKey('deploy-load-remote-keys'),
                size: shadcn.ButtonSize.small,
                onPressed: selectedSourceHost != null && !busy
                    ? () => unawaited(_loadRemotePublicKeys(selectedSourceHost))
                    : null,
                leading: const AppIcon(AppIcons.refreshCw, size: 13),
                child: Text(_loadingRemoteKeys ? '读取中…'.tr : '读取公钥'.tr),
              ),
              shadcn.OutlineButton(
                key: const ValueKey('deploy-generate-remote-key'),
                size: shadcn.ButtonSize.small,
                onPressed: selectedSourceHost != null && !busy
                    ? () =>
                          unawaited(_generateRemoteKeyPair(selectedSourceHost))
                    : null,
                leading: const AppIcon(AppIcons.keyPlus, size: 13),
                child: Text(_generatingRemoteKey ? '生成中…'.tr : '生成密钥'.tr),
              ),
            ],
          ),
          const SizedBox(height: 10),
          _NoticeBanner(
            icon: AppIcons.shieldCheck,
            accent: colors.primary,
            tinted: true,
            text: '仅读取或生成源服务 ~/.ssh/*.pub 公钥，私钥始终留在源服务器，不会离开源服务器'.tr,
          ),
          if (selectedSourceHost != null && _remoteError != null) ...[
            const SizedBox(height: 10),
            Text(
              AppTranslations.error(_remoteError!),
              style: TextStyle(fontSize: 12, color: colors.destructive),
            ),
          ],
          if (!_loadingRemoteKeys &&
              _remoteError == null &&
              selectedSourceHost != null &&
              _remoteKeysLoadedForHostId == selectedSourceHost.id &&
              _remoteKeys.isEmpty) ...[
            const SizedBox(height: 10),
            Text(
              '源服务 ~/.ssh/ 中未找到可用公钥（.pub），可点击「生成密钥」创建。'.tr,
              style: TextStyle(fontSize: 12, color: colors.mutedForeground),
            ),
          ],
          if (selectedSourceHost != null &&
              _remoteKeysLoadedForHostId == selectedSourceHost.id &&
              _remoteKeys.isNotEmpty) ...[
            const SizedBox(height: 12),
            Text(
              '选择源服务公钥'.tr,
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w500,
                color: colors.mutedForeground,
              ),
            ),
            const SizedBox(height: 6),
            Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: 6,
              children: [
                for (final entry in _remoteKeys)
                  _RemotePublicKeyTile(
                    key: ValueKey('remote-key-${entry.fileName}'),
                    entry: entry,
                    selected: _selectedRemoteKey == entry,
                    enabled: !deploying,
                    onTap: () {
                      if (_selectedRemoteKey != entry) {
                        setState(() {
                          _selectedRemoteKey = entry;
                          _clearLastRunState();
                        });
                      }
                    },
                  ),
              ],
            ),
          ],
          if (selectedSourceHost != null &&
              _remoteKeysLoadedForHostId == selectedSourceHost.id &&
              _selectedRemoteKey != null) ...[
            const SizedBox(height: 12),
            SshPublicKeyPreviewCard(
              key: const ValueKey('deploy-remote-public-key-card'),
              title: '已选远端公钥：@file'.trParams({
                'file': _selectedRemoteKey!.fileName,
              }),
              publicKey: SshPublicKeyInfo(
                publicKeyOpenSsh: _selectedRemoteKey!.publicKeyOpenSsh,
                fingerprintSha256: _selectedRemoteKey!.fingerprintSha256,
                algorithm: _selectedRemoteKey!.algorithm,
                comment: _selectedRemoteKey!.comment,
              ),
              exportName: _selectedRemoteKey!.fileName,
              saveFile: widget.saveFile,
            ),
          ],
        ],
      ],
    );
  }

  Widget _buildPolicyCard(
    BuildContext context, {
    required shadcn.ColorScheme colors,
    required bool deploying,
    required Identity? selectedIdentity,
    required List<Host> selectedTargets,
  }) {
    final identityUsername = selectedIdentity?.username.trim() ?? '';
    final mismatchedTargets =
        _mode == PublicKeySourceMode.localIdentity &&
            _switchTargetToIdentity &&
            identityUsername.isNotEmpty
        ? selectedTargets
              .where(
                (host) =>
                    _deployController.effectiveUsernameOf(host) !=
                    identityUsername,
              )
              .toList(growable: false)
        : const <Host>[];

    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: AppTheme.surface(context),
        border: Border.all(color: AppTheme.border(context)),
        borderRadius: BorderRadius.circular(10),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              AppIcon(AppIcons.shieldCheck, size: 15, color: colors.primary),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  '部署策略与安全边界'.tr,
                  style: const TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          if (_mode == PublicKeySourceMode.remoteHost)
            _NoticeBanner(
              icon: AppIcons.shieldCheck,
              accent: colors.primary,
              tinted: true,
              text: '仅追加源服务公钥到目标服务 ~/.ssh/authorized_keys（chmod 700/600），不会修改源服务 known_hosts 或跳过主机指纹校验。'
                  .tr,
            )
          else ...[
            _PolicyOptionRow(
              key: const ValueKey('deploy-option-verify'),
              checked: _verifyKeyLogin,
              enabled: !deploying,
              title: '部署后验证免密登录'.tr,
              description: '部署完成后立即使用此私钥尝试连接，确认免密生效'.tr,
              onToggle: () =>
                  setState(() => _verifyKeyLogin = !_verifyKeyLogin),
            ),
            const SizedBox(height: 8),
            _PolicyOptionRow(
              key: const ValueKey('deploy-option-switch'),
              checked: _switchTargetToIdentity,
              enabled: !deploying,
              title: '部署成功后将目标服务切换为此私钥凭证'.tr,
              description: '仅在部署与验证均通过后绑定此凭证，并清除旧主机密码'.tr,
              onToggle: () => setState(
                () => _switchTargetToIdentity = !_switchTargetToIdentity,
              ),
            ),
            if (mismatchedTargets.isNotEmpty) ...[
              const SizedBox(height: 10),
              _NoticeBanner(
                key: const ValueKey('deploy-username-mismatch-warning'),
                icon: AppIcons.triangleAlert,
                accent: StatusColors.connecting,
                tinted: true,
                text: '所选目标服务中有 @count 台的当前登录用户名与凭证用户名（@username）不一致（@hosts）。公钥将部署到目标当前用户，但切换凭证后将以 @username 登录，请先确认目标服务器用户配置。'
                    .trParams({
                      'count': '${mismatchedTargets.length}',
                      'username': identityUsername,
                      'hosts': mismatchedTargets.map((h) => h.name).join('、'),
                    }),
              ),
            ],
          ],
        ],
      ),
    );
  }

  Widget _buildTargetsCard(
    BuildContext context, {
    required shadcn.ColorScheme colors,
    required bool deploying,
    required bool expandList,
    required _TargetTree targetTree,
    required List<Host> selectedTargets,
    required bool showRunResults,
    required Map<String, TargetDeployResult> runResults,
    required PublicKeySourceMode runMode,
    required String? runRemoteFileName,
    required int deployedCount,
    required int existingCount,
    required int failedCount,
    required int cancelledCount,
  }) {
    final Widget listBody;
    if (targetTree.targetIds.isEmpty) {
      listBody = Padding(
        padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 36),
        child: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            spacing: 8,
            children: [
              AppIcon(AppIcons.server, size: 22, color: colors.mutedForeground),
              Text(
                _mode == PublicKeySourceMode.remoteHost &&
                        _selectedSourceHostId != null
                    ? '没有其他可部署的目标 SSH 服务'.tr
                    : '暂无可部署的 SSH 服务'.tr,
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 13, color: colors.mutedForeground),
              ),
            ],
          ),
        ),
      );
    } else if (targetTree.matchingTargetIds.isEmpty) {
      listBody = Padding(
        padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 32),
        child: Center(
          child: Text(
            '没有匹配的目标 SSH 服务'.tr,
            style: TextStyle(fontSize: 13, color: colors.mutedForeground),
          ),
        ),
      );
    } else {
      final rows = targetTree.rows;
      final indexByItem = <HostTreeItem, int>{
        for (var index = 0; index < rows.length; index++)
          rows[index].item: index,
      };
      listBody = ListView.separated(
        controller: expandList ? _targetsScroll : null,
        shrinkWrap: !expandList,
        physics: expandList ? null : const NeverScrollableScrollPhysics(),
        itemCount: rows.length,
        findItemIndexCallback: (key) =>
            key is ValueKey<HostTreeItem> ? indexByItem[key.value] : null,
        separatorBuilder: (_, _) =>
            Container(height: 1, color: AppTheme.border(context)),
        itemBuilder: (context, index) {
          final row = rows[index];
          final key = ValueKey(row.item);
          if (row is _TargetTreeFolder) {
            return _TargetFolderRow(
              key: key,
              folder: row,
              onToggleExpanded: () => _toggleTargetFolder(row.folder.id),
              onToggleSelection: deploying
                  ? null
                  : () => _toggleTargetSelection(
                      targetTree.targetIds.getRange(
                        row.firstTarget,
                        row.endTarget,
                      ),
                    ),
            );
          }
          final host = (row as _TargetTreeHost).host;
          final checked = _selectedTargetIds.contains(host.id);
          final result = runResults[host.id];
          final effectiveUser =
              result?.effectiveUsername ??
              _deployController.effectiveUsernameOf(host);
          final gatewayLabel = _jumpGatewayLabel(host);
          final verifyCommand =
              result != null &&
                  runMode == PublicKeySourceMode.remoteHost &&
                  result.isSuccess
              ? _deployController.buildTrustVerifyCommand(
                  target: host,
                  targetUsername: effectiveUser,
                  remoteKeyFileName: runRemoteFileName,
                )
              : null;

          return _TargetDeployRow(
            key: key,
            host: host,
            indent: row.indent,
            effectiveUsername: effectiveUser,
            gatewayLabel: gatewayLabel,
            checked: checked,
            deploying: deploying,
            result: result,
            runMode: runMode,
            verifyCommand: verifyCommand,
            onToggle: () => _toggleTargetSelection([host.id]),
          );
        },
      );
    }

    return Container(
      decoration: BoxDecoration(
        color: AppTheme.surface(context),
        border: Border.all(color: AppTheme.border(context)),
        borderRadius: BorderRadius.circular(10),
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: expandList ? MainAxisSize.max : MainAxisSize.min,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 12, 14, 10),
            child: Wrap(
              spacing: 8,
              runSpacing: 6,
              alignment: WrapAlignment.spaceBetween,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Wrap(
                  spacing: 6,
                  runSpacing: 4,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Text(
                      '目标 SSH 服务'.tr,
                      style: const TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    shadcn.OutlineBadge(
                      child: Text(
                        '已选 @count 台'.trParams({
                          'count': '${selectedTargets.length}',
                        }),
                        style: const TextStyle(fontSize: 11),
                      ),
                    ),
                    if (showRunResults) ...[
                      if (deployedCount > 0)
                        _ResultCountPill(
                          color: StatusColors.ready,
                          label: '已部署 @count'.trParams({
                            'count': '$deployedCount',
                          }),
                        ),
                      if (existingCount > 0)
                        _ResultCountPill(
                          color: StatusColors.ready,
                          label: '已存在 @count'.trParams({
                            'count': '$existingCount',
                          }),
                        ),
                      if (failedCount > 0)
                        _ResultCountPill(
                          color: StatusColors.failed,
                          label: '失败 @count'.trParams({
                            'count': '$failedCount',
                          }),
                        ),
                      if (cancelledCount > 0)
                        _ResultCountPill(
                          color: StatusColors.closed,
                          label: '已取消 @count'.trParams({
                            'count': '$cancelledCount',
                          }),
                        ),
                      if (!deploying)
                        shadcn.GhostButton(
                          key: const ValueKey('deploy-clear-results'),
                          size: shadcn.ButtonSize.small,
                          density: shadcn.ButtonDensity.compact,
                          onPressed: () {
                            _deployController.clearActiveRunResults();
                            setState(() => _deployError = null);
                          },
                          child: Text(
                            '清空结果'.tr,
                            style: TextStyle(
                              fontSize: 11,
                              color: colors.mutedForeground,
                            ),
                          ),
                        ),
                    ],
                  ],
                ),
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    shadcn.GhostButton(
                      key: const ValueKey('deploy-targets-select-all'),
                      size: shadcn.ButtonSize.small,
                      density: shadcn.ButtonDensity.compact,
                      onPressed:
                          deploying || targetTree.matchingTargetIds.isEmpty
                          ? null
                          : () => setState(() {
                              _selectedTargetIds.addAll(
                                targetTree.matchingTargetIds,
                              );
                            }),
                      child: Text('全选'.tr),
                    ),
                    const SizedBox(width: 4),
                    shadcn.GhostButton(
                      key: const ValueKey('deploy-targets-clear'),
                      size: shadcn.ButtonSize.small,
                      density: shadcn.ButtonDensity.compact,
                      onPressed: deploying || _selectedTargetIds.isEmpty
                          ? null
                          : () => setState(_selectedTargetIds.clear),
                      child: Text('清空'.tr),
                    ),
                  ],
                ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 0, 14, 10),
            child: SizedBox(
              height: AppTheme.inputCompactMinHeight,
              child: shadcn.TextField(
                key: const ValueKey('deploy-target-search'),
                controller: _targetSearch,
                enabled: !deploying,
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                placeholder: Text(
                  '搜索目录、服务名称、地址或用户名'.tr,
                  style: const TextStyle(
                    fontSize: AppTheme.inputCompactFontSize,
                  ),
                ),
                style: const TextStyle(fontSize: AppTheme.inputCompactFontSize),
                features: [
                  const shadcn.InputFeature.leading(
                    AppIcon(AppIcons.search, size: 13),
                  ),
                  if (_query.isNotEmpty)
                    shadcn.InputFeature.trailing(
                      AppIconButton(
                        icon: const AppIcon(AppIcons.x, size: 12),
                        semanticLabel: '清空搜索'.tr,
                        density: shadcn.ButtonDensity.compact,
                        onPressed: _targetSearch.clear,
                      ),
                    ),
                ],
              ),
            ),
          ),
          Container(height: 1, color: AppTheme.border(context)),
          if (expandList) Expanded(child: listBody) else listBody,
        ],
      ),
    );
  }
}

typedef _TargetTree = ({
  List<_TargetTreeEntry> rows,
  List<String> targetIds,
  List<String> matchingTargetIds,
});

sealed class _TargetTreeEntry {
  const _TargetTreeEntry(this.item, int depth)
    : indent = depth > 5 ? 60 : depth * 12.0;

  final HostTreeItem item;
  final double indent;
}

class _TargetTreeHost extends _TargetTreeEntry {
  _TargetTreeHost(this.host, int depth)
    : super(HostTreeItem.host(host.id), depth);

  final Host host;
}

class _TargetTreeFolder extends _TargetTreeEntry {
  _TargetTreeFolder(
    this.folder,
    int depth, {
    required this.expanded,
    required this.firstTarget,
    required this.endTarget,
    required this.selectedCount,
  }) : super(HostTreeItem.folder(folder.id), depth);

  final Folder folder;
  final bool expanded;
  final int firstTarget;
  final int endTarget;
  final int selectedCount;

  int get targetCount => endTarget - firstTarget;
}

class _ModePillButton extends StatelessWidget {
  const _ModePillButton({
    required this.icon,
    required this.label,
    required this.selected,
    required this.enabled,
    required this.onTap,
    super.key,
  });

  final AppIcons icon;
  final String label;
  final bool selected;
  final bool enabled;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colors = shadcn.Theme.of(context).colorScheme;
    final foreground = selected ? colors.foreground : colors.mutedForeground;
    return Opacity(
      opacity: enabled ? 1.0 : 0.55,
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: selected ? colors.background : const Color(0x00000000),
          border: Border.all(
            color: selected
                ? colors.primary.withValues(alpha: 0.45)
                : const Color(0x00000000),
          ),
          borderRadius: BorderRadius.circular(6),
        ),
        child: AppSurfaceAction(
          borderRadius: BorderRadius.circular(6),
          onTap: enabled ? onTap : null,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                AppIcon(
                  icon,
                  size: 14,
                  color: selected ? colors.primary : colors.mutedForeground,
                ),
                const SizedBox(width: 6),
                Flexible(
                  child: Text(
                    label,
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
                      color: foreground,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _RemotePublicKeyTile extends StatelessWidget {
  const _RemotePublicKeyTile({
    required this.entry,
    required this.selected,
    required this.enabled,
    required this.onTap,
    super.key,
  });

  final RemotePublicKeyEntry entry;
  final bool selected;
  final bool enabled;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colors = shadcn.Theme.of(context).colorScheme;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: selected
            ? colors.primary.withValues(alpha: 0.08)
            : colors.background,
        border: Border.all(
          color: selected ? colors.primary : AppTheme.border(context),
        ),
        borderRadius: BorderRadius.circular(8),
      ),
      child: AppSurfaceAction(
        borderRadius: BorderRadius.circular(8),
        onTap: enabled ? onTap : null,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
          child: Row(
            children: [
              AppIcon(
                selected ? AppIcons.circleCheck : AppIcons.fileKey,
                size: 16,
                color: selected ? colors.primary : colors.mutedForeground,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Row(
                      children: [
                        Flexible(
                          child: Text(
                            entry.fileName,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                        const SizedBox(width: 6),
                        shadcn.OutlineBadge(
                          child: Text(
                            entry.algorithm,
                            style: const TextStyle(fontSize: 10),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 2),
                    Text(
                      entry.comment.isEmpty
                          ? entry.fingerprintSha256
                          : '${entry.fingerprintSha256} · ${entry.comment}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontFamily: 'Cascadia Mono',
                        fontSize: 11,
                        color: colors.mutedForeground,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _PolicyOptionRow extends StatelessWidget {
  const _PolicyOptionRow({
    required this.checked,
    required this.enabled,
    required this.title,
    required this.description,
    required this.onToggle,
    super.key,
  });

  final bool checked;
  final bool enabled;
  final String title;
  final String description;
  final VoidCallback onToggle;

  @override
  Widget build(BuildContext context) {
    final colors = shadcn.Theme.of(context).colorScheme;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: colors.background,
        border: Border.all(
          color: checked
              ? colors.primary.withValues(alpha: 0.35)
              : AppTheme.border(context),
        ),
        borderRadius: BorderRadius.circular(8),
      ),
      child: AppSurfaceAction(
        borderRadius: BorderRadius.circular(8),
        onTap: enabled ? onToggle : null,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsets.only(top: 1),
                child: shadcn.Checkbox(
                  state: checked
                      ? shadcn.CheckboxState.checked
                      : shadcn.CheckboxState.unchecked,
                  onChanged: enabled ? (_) => onToggle() : null,
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      title,
                      style: const TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      description,
                      style: TextStyle(
                        fontSize: 11,
                        color: colors.mutedForeground,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _TargetFolderRow extends StatelessWidget {
  const _TargetFolderRow({
    required this.folder,
    required this.onToggleExpanded,
    required this.onToggleSelection,
    super.key,
  });

  final _TargetTreeFolder folder;
  final VoidCallback onToggleExpanded;
  final VoidCallback? onToggleSelection;

  @override
  Widget build(BuildContext context) {
    final colors = shadcn.Theme.of(context).colorScheme;
    final id = folder.folder.id;
    final name = folder.folder.name;
    final counts = {
      'selected': '${folder.selectedCount}',
      'total': '${folder.targetCount}',
    };
    final state = folder.selectedCount == 0
        ? shadcn.CheckboxState.unchecked
        : folder.selectedCount == folder.targetCount
        ? shadcn.CheckboxState.checked
        : shadcn.CheckboxState.indeterminate;
    return ColoredBox(
      color: colors.muted.withValues(alpha: 0.5),
      child: Row(
        children: [
          SizedBox(width: 14 + folder.indent),
          Semantics(
            label: '选择目录中的 SSH 服务：@name'.trParams({'name': name}),
            child: shadcn.Checkbox(
              key: ValueKey('deploy-target-folder-select-$id'),
              state: state,
              onChanged: onToggleSelection == null
                  ? null
                  : (_) => onToggleSelection!(),
            ),
          ),
          const SizedBox(width: 6),
          Expanded(
            child: Semantics(
              expanded: folder.expanded,
              child: AppSurfaceAction(
                key: ValueKey('deploy-target-folder-$id'),
                onTap: onToggleExpanded,
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(4, 8, 14, 8),
                  child: Row(
                    children: [
                      AppTreeChevron(expanded: folder.expanded),
                      const SizedBox(width: 6),
                      AppIcon(
                        folder.expanded ? AppIcons.folderOpen : AppIcons.folder,
                        size: 15,
                        color: colors.mutedForeground,
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Text(
                        '${folder.selectedCount}/${folder.targetCount}',
                        semanticsLabel: '已选 @selected / 共 @total 台 SSH 服务'
                            .trParams(counts),
                        style: TextStyle(
                          fontSize: 11,
                          color: colors.mutedForeground,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _TargetDeployRow extends StatelessWidget {
  const _TargetDeployRow({
    required this.host,
    required this.indent,
    required this.effectiveUsername,
    required this.gatewayLabel,
    required this.checked,
    required this.deploying,
    required this.result,
    required this.runMode,
    required this.verifyCommand,
    required this.onToggle,
    super.key,
  });

  final Host host;
  final double indent;
  final String effectiveUsername;
  final String? gatewayLabel;
  final bool checked;
  final bool deploying;
  final TargetDeployResult? result;
  final PublicKeySourceMode runMode;
  final String? verifyCommand;
  final VoidCallback onToggle;

  @override
  Widget build(BuildContext context) {
    final colors = shadcn.Theme.of(context).colorScheme;
    final currentResult = result;
    final hasLocalPostDeployDetails =
        currentResult != null &&
        runMode == PublicKeySourceMode.localIdentity &&
        currentResult.isSuccess &&
        (currentResult.verificationPassed != null ||
            currentResult.switchedToIdentity ||
            currentResult.verificationError != null ||
            currentResult.switchError != null);
    final hasInlineDetail =
        currentResult != null &&
        (currentResult.errorMessage != null ||
            hasLocalPostDeployDetails ||
            verifyCommand != null);

    return ColoredBox(
      color: checked
          ? colors.primary.withValues(alpha: 0.04)
          : const Color(0x00000000),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          AppSurfaceAction(
            key: ValueKey('deploy-target-${host.id}'),
            onTap: deploying ? null : onToggle,
            child: Padding(
              padding: EdgeInsets.fromLTRB(14 + indent, 10, 14, 10),
              child: Row(
                children: [
                  shadcn.Checkbox(
                    state: checked
                        ? shadcn.CheckboxState.checked
                        : shadcn.CheckboxState.unchecked,
                    onChanged: deploying ? null : (_) => onToggle(),
                  ),
                  const SizedBox(width: 10),
                  AppIcon(
                    AppIcons.terminal,
                    size: 15,
                    color: host.colorValue != null
                        ? Color(host.colorValue!)
                        : colors.mutedForeground,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Row(
                          children: [
                            Flexible(
                              child: Text(
                                host.name,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  fontSize: 13,
                                  fontWeight: FontWeight.w500,
                                ),
                              ),
                            ),
                            if (gatewayLabel != null) ...[
                              const SizedBox(width: 6),
                              Flexible(
                                child: shadcn.OutlineBadge(
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      const AppIcon(AppIcons.network, size: 10),
                                      const SizedBox(width: 3),
                                      Flexible(
                                        child: Text(
                                          gatewayLabel!,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: const TextStyle(fontSize: 10),
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            ],
                          ],
                        ),
                        const SizedBox(height: 2),
                        Text(
                          '$effectiveUsername@${host.hostname}:${host.port}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontFamily: 'Cascadia Mono',
                            fontSize: 11,
                            color: colors.mutedForeground,
                          ),
                        ),
                      ],
                    ),
                  ),
                  if (currentResult != null) ...[
                    const SizedBox(width: 10),
                    _PhaseStatusPill(
                      key: ValueKey('deploy-result-${host.id}'),
                      result: currentResult,
                    ),
                  ],
                ],
              ),
            ),
          ),
          if (hasInlineDetail)
            Padding(
              padding: EdgeInsets.fromLTRB(44 + indent, 0, 14, 10),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (currentResult.errorMessage != null)
                    Text(
                      AppTranslations.error(currentResult.errorMessage!),
                      style: TextStyle(fontSize: 12, color: colors.destructive),
                    ),
                  if (hasLocalPostDeployDetails) ...[
                    if (currentResult.errorMessage != null)
                      const SizedBox(height: 6),
                    Wrap(
                      spacing: 6,
                      runSpacing: 6,
                      children: [
                        if (currentResult.verificationPassed == true)
                          _StatusTag(
                            label: '免密验证通过'.tr,
                            color: StatusColors.ready,
                          ),
                        if (currentResult.verificationPassed == false)
                          _StatusTag(
                            label: '免密验证失败'.tr,
                            color: StatusColors.failed,
                          ),
                        if (currentResult.switchedToIdentity)
                          _StatusTag(
                            label: '已切换凭证'.tr,
                            color: StatusColors.ready,
                          ),
                      ],
                    ),
                    if (currentResult.verificationError != null) ...[
                      const SizedBox(height: 4),
                      Text(
                        AppTranslations.error(currentResult.verificationError!),
                        style: TextStyle(
                          fontSize: 11,
                          color: colors.destructive,
                        ),
                      ),
                    ],
                    if (currentResult.switchError != null) ...[
                      const SizedBox(height: 4),
                      Text(
                        AppTranslations.error(currentResult.switchError!),
                        style: TextStyle(
                          fontSize: 11,
                          color: colors.destructive,
                        ),
                      ),
                    ],
                  ],
                  if (verifyCommand != null) ...[
                    if (currentResult.errorMessage != null ||
                        hasLocalPostDeployDetails)
                      const SizedBox(height: 6),
                    Text(
                      '在源服务终端执行以下命令验证免密互信：'.tr,
                      style: TextStyle(
                        fontSize: 11,
                        color: colors.mutedForeground,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 5,
                      ),
                      decoration: BoxDecoration(
                        color: colors.background,
                        border: Border.all(color: AppTheme.border(context)),
                        borderRadius: BorderRadius.circular(6),
                      ),
                      child: Row(
                        children: [
                          Expanded(
                            child: shadcn.SelectableText(
                              verifyCommand!,
                              style: const TextStyle(
                                fontFamily: 'Cascadia Mono',
                                fontSize: 11,
                              ),
                            ),
                          ),
                          const SizedBox(width: 6),
                          AppCopyButton(
                            key: ValueKey('deploy-verify-cmd-${host.id}'),
                            text: verifyCommand!,
                            size: 12,
                            semanticLabel: '复制验证命令'.tr,
                          ),
                        ],
                      ),
                    ),
                  ],
                ],
              ),
            ),
        ],
      ),
    );
  }
}

class _PhaseStatusPill extends StatelessWidget {
  const _PhaseStatusPill({required this.result, super.key});

  final TargetDeployResult result;

  @override
  Widget build(BuildContext context) {
    final colors = shadcn.Theme.of(context).colorScheme;
    final (label, color) = switch (result.phase) {
      TargetDeployPhase.pending => ('等待中'.tr, colors.mutedForeground),
      TargetDeployPhase.connecting => ('连接中…'.tr, StatusColors.connecting),
      TargetDeployPhase.deploying => ('部署中…'.tr, StatusColors.connecting),
      TargetDeployPhase.verifying => ('验证免密中…'.tr, StatusColors.connecting),
      TargetDeployPhase.switchingIdentity => (
        '切换凭证中…'.tr,
        StatusColors.connecting,
      ),
      TargetDeployPhase.deployed => (
        '已部署'.tr,
        result.hasPostDeployError
            ? StatusColors.connecting
            : StatusColors.ready,
      ),
      TargetDeployPhase.alreadyPresent => (
        '已存在（已跳过）'.tr,
        result.hasPostDeployError
            ? StatusColors.connecting
            : StatusColors.ready,
      ),
      TargetDeployPhase.failed => ('失败'.tr, StatusColors.failed),
      TargetDeployPhase.cancelled => ('已取消'.tr, StatusColors.closed),
    };

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        border: Border.all(color: color.withValues(alpha: 0.35)),
        borderRadius: BorderRadius.circular(999),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 6,
            height: 6,
            decoration: BoxDecoration(color: color, shape: BoxShape.circle),
          ),
          const SizedBox(width: 5),
          Text(
            label,
            style: TextStyle(
              fontSize: 11,
              fontWeight: FontWeight.w500,
              color: color,
            ),
          ),
        ],
      ),
    );
  }
}

class _ResultCountPill extends StatelessWidget {
  const _ResultCountPill({required this.color, required this.label});

  final Color color;
  final String label;

  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
    decoration: BoxDecoration(
      color: color.withValues(alpha: 0.12),
      borderRadius: BorderRadius.circular(999),
    ),
    child: Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          width: 6,
          height: 6,
          decoration: BoxDecoration(color: color, shape: BoxShape.circle),
        ),
        const SizedBox(width: 5),
        Text(
          label,
          style: TextStyle(
            fontSize: 11,
            fontWeight: FontWeight.w500,
            color: color,
          ),
        ),
      ],
    ),
  );
}

class _NoticeBanner extends StatelessWidget {
  const _NoticeBanner({
    required this.icon,
    required this.accent,
    required this.text,
    this.tinted = false,
    super.key,
  });

  final AppIcons icon;
  final Color accent;
  final String text;
  final bool tinted;

  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
    decoration: BoxDecoration(
      color: tinted
          ? accent.withValues(alpha: 0.06)
          : AppTheme.surface(context),
      border: Border.all(color: accent.withValues(alpha: 0.3)),
      borderRadius: BorderRadius.circular(8),
    ),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.only(top: 1),
          child: AppIcon(icon, size: 15, color: accent),
        ),
        const SizedBox(width: 8),
        Expanded(
          child: Text(
            text,
            style: TextStyle(
              fontSize: 12,
              color: shadcn.Theme.of(context).colorScheme.foreground,
            ),
          ),
        ),
      ],
    ),
  );
}

class _StatusTag extends StatelessWidget {
  const _StatusTag({required this.label, required this.color});

  final String label;
  final Color color;

  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
    decoration: BoxDecoration(
      color: color.withValues(alpha: 0.1),
      border: Border.all(color: color.withValues(alpha: 0.4)),
      borderRadius: BorderRadius.circular(4),
    ),
    child: Text(
      label,
      style: TextStyle(fontSize: 11, fontWeight: FontWeight.w500, color: color),
    ),
  );
}
