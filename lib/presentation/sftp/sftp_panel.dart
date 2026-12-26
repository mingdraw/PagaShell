import 'dart:async';
import 'dart:io' show Platform;
import 'dart:math' as math;

import 'package:file_drop/file_drop.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:path/path.dart' as p;
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../application/hosts/host_controller.dart';
import '../../application/session/session.dart';
import '../../application/session/session_controller.dart';
import '../../application/settings/settings_controller.dart';
import '../../application/sftp/local_file_controller.dart';
import '../../application/sftp/sftp_controller.dart';
import '../../application/transfer/directory_transfer.dart';
import '../../application/transfer/transfer_controller.dart';
import '../../domain/entities/file_entry.dart';
import '../../domain/entities/host.dart';
import '../../domain/entities/host_tree_item.dart';
import '../../domain/entities/local_file_entry.dart';
import '../../domain/entities/small_text_file.dart';
import '../../domain/repositories/local_file_repository.dart';
import '../../domain/ssh/ssh_engine.dart';
import '../components/app_dialog.dart';
import '../components/app_icon.dart';
import '../components/app_icon_button.dart';
import '../components/app_text_form_field.dart';
import '../localization/app_translations.dart';
import '../navigation/app_navigation.dart';
import '../navigation/app_notice.dart';
import '../shell/connect_flow.dart';
import '../shell/widgets/host_tree_drag.dart';
import '../theme/app_theme.dart';
import 'file_browser_pane.dart';
import 'sftp_endpoint_selector.dart';
import 'sftp_permissions_dialog.dart';
import 'small_text_file_dialog.dart';

typedef LocalDirectoryPicker = Future<String?> Function({
  String? initialDirectory,
  String? confirmButtonText,
});

typedef _FileConflictDecision = ({
  DirectoryConflictAction action,
  bool applyToRemaining,
});

/// 冲突策略只在当前批次中共享，新的传输操作重新询问。
class _TransferBatch {
  _TransferBatch(
    this.sessionId,
    this.right, {
    this.source = FileBrowserSide.local,
    this.peer,
    this.passwordGrant,
    this.relayOnly = false,
  });
  final String sessionId;
  final _PeerView? right;
  final FileBrowserSide source;
  final _PeerView? peer;
  final SftpPasswordGrant? passwordGrant;
  final bool relayOnly;
  late final controller = Get.find<TransferController>();
  DirectoryConflictAction? conflictAction;
  bool cancelled = false;
}

Future<Future<void> Function()> _acquireExternalSource(
  Uint8List? bookmark,
) async {
  var accessing =
      bookmark != null &&
      bookmark.isNotEmpty &&
      await DesktopDrop.instance.startAccessingSecurityScopedResource(
        bookmark: bookmark,
      );
  return () async {
    if (!accessing) return;
    accessing = false;
    try {
      await DesktopDrop.instance.stopAccessingSecurityScopedResource(
        bookmark: bookmark!,
      );
    } on PlatformException {
      // 原生插件退出时由系统回收进程权限。
    } on MissingPluginException {
      // 应用退出阶段原生通道可能已经注销。
    }
  };
}

class _PeerView {
  _PeerView(this.connection, this.browser, this.loaded, this.tag);

  final FileTransferPeer connection;
  Host get host => connection.host;
  final SftpController browser;
  final Worker loaded;
  final String tag;
  final showHidden = true.obs;
  TransferService get service => (id: host.id, name: host.name);
  final route = Rxn<SftpCopyRoute>();
  (SshEngineSession, SshEngineSession)? endpoints;
  StreamSubscription<SftpCopyRoute>? subscription;

  void clearRoute() {
    endpoints = null;
    unawaited(subscription?.cancel());
    subscription = null;
    route.value = null;
  }

  void prepare(SshEngineSession right, {bool refresh = false}) {
    final left = browser.engine;
    if (!refresh && endpoints == (left, right)) return;
    clearRoute();
    endpoints = (left, right);
    if (left is! RemoteCopySession) {
      route.value = SftpCopyRoute.relayUnsupported;
      return;
    }
    subscription = (left as RemoteCopySession)
        .prepareCopyTo(right, refresh: refresh)
        .listen(
          (value) => route.value = value,
          onError: (Object _) => route.value = SftpCopyRoute.relayUnreachable,
          onDone: () => route.value ??= SftpCopyRoute.relayUnreachable,
        );
  }
}

/// 从服务打开时固定右栏，从顶栏打开时两栏都可选 SSH 服务。
/// 传输任务交给 [TransferController]，底部传输条展示本会话的任务进度。
class SftpPanel extends StatefulWidget {
  const SftpPanel({
    super.key,
    required this.session,
    required this.localFiles,
    this.directoryPicker = getDirectoryPath,
    this.active = true,
    this.onReconnect,
  });

  final Session session;
  final LocalFileRepository localFiles;
  final LocalDirectoryPicker directoryPicker;
  final bool active;
  final Future<SshEngineSession> Function()? onReconnect;

  @override
  State<SftpPanel> createState() => _SftpPanelState();
}

class _SftpPanelState extends State<SftpPanel> {
  late final _settings = Get.isRegistered<SettingsController>()
      ? Get.find<SettingsController>()
      : null;
  SftpController? _fixed;
  _PeerView? _right;
  SftpController? get _rightBrowser => _right?.browser ?? _fixed;
  Host? get _rightHost =>
      _right?.host ?? (_fixed == null ? null : widget.session.host);
  bool _localSelected = false;
  late LocalFileController _local;
  late String _tag;
  Future<String?>? _appliedTerminalDirectory;
  final _transferSubscriptions = <StreamSubscription<TransferStatus>>{};
  final _endedTransfers = <StreamSubscription<TransferStatus>>[];
  final _pendingRefresh = <Object, (int, String?)>{};
  late Worker _whenLoaded;
  int? _refreshFrame;
  final _preparingTargets = <(String?, String), Object>{};
  final _filePane = shadcn.AbsoluteResizablePaneController(0);
  final _localPane = shadcn.FlexibleResizablePaneController(1);
  final _remotePane = shadcn.FlexibleResizablePaneController(1);
  final _showRemoteHidden = true.obs;
  final _transferPane = shadcn.AbsoluteResizablePaneController(
    AppTheme.transferProgressDefaultHeight,
    collapsed: true,
  );
  bool _transferExpanded = false;
  double _expandedTransferHeight = AppTheme.transferProgressDefaultHeight;
  bool _choosingLocalDirectory = false;
  final _deleting = <FileBrowserSide>{};
  final _fileMoves = <FileBrowserSide>{};
  final _peers = <String, _PeerView>{};
  _PeerView? _peer;
  SftpPasswordGrant? _pendingPasswordGrant;
  final _connecting = <FileBrowserSide, String>{};
  final _relayPairs = <(String, String)>{};
  bool get _transferEnabled =>
      _rightBrowser != null &&
      (_peer != null || _localSelected) &&
      _connecting.isEmpty;
  (String, String)? get _pair {
    final a = _peer?.host.id;
    final b = _rightHost?.id;
    if (a == null || b == null) return null;
    return a.compareTo(b) < 0 ? (a, b) : (b, a);
  }

  bool get _relayOnly => _relayPairs.contains(_pair);
  final _remoteRows =
      <SftpController, (List<SftpDirEntry>, String, List<FileBrowserEntry>)>{};

  // Directory snapshots are immutable. Loading, focus and window resizing can
  // rebuild the pane without remapping all the files in the directory.
  List<FileBrowserEntry> _remoteEntries(SftpController browser) {
    final source = browser.browserEntries;
    final directory = browser.cwd.value;
    final cached = _remoteRows[browser];
    if (cached != null &&
        identical(cached.$1, source) &&
        cached.$2 == directory) {
      return cached.$3;
    }
    final rows = [
      for (final entry in source)
        FileBrowserEntry(
          name: entry.name,
          path: SftpController.join(directory, entry.name),
          isDir: entry.isDir,
          size: entry.size,
          modified: entry.modified,
          permissions: entry.permissions,
          isSymlink: entry.isSymlink,
          symlinkTarget: entry.symlinkTarget,
        ),
    ];
    _remoteRows[browser] = (source, directory, rows);
    return rows;
  }

  @override
  void initState() {
    super.initState();
    _bindBrowser();
  }

  void _bindBrowser() {
    _tag = 'sftp-${widget.session.id}-${identityHashCode(this)}';
    final ends = widget.session.fileEndpoints;
    _localSelected = ends?.local ?? true;
    if (ends == null) {
      Get.find<TransferController>().registerService(
        widget.session.id,
        widget.session.host.id,
      );
      _appliedTerminalDirectory = _readyTerminalDirectory;
      _fixed = Get.put<SftpController>(
        SftpController(
          engine: widget.session.engineSession!,
          reconnect: widget.onReconnect == null
              ? null
              : () => widget.onReconnect!(),
          terminalDirectory: _appliedTerminalDirectory,
        ),
        tag: _tag,
      );
    }
    _local = Get.put(
      LocalFileController(
        files: widget.localFiles,
        onRecordDirectory: _recordRecentLocalDirectory,
        loadOnInit: _localSelected,
      ),
      tag: _tag,
    );
    _whenLoaded = everAll(
      [?_fixed?.loading, ?_fixed?.reconnecting, _local.loading],
      (loading) {
        if (loading == false) {
          _prepareRoute();
          _scheduleTransferRefresh();
        }
      },
    );
    final local = _local;
    final revision = local.navigationRevision;
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted || local != _local) return;
      if (ends?.left case final left?) unawaited(_selectPeer(left));
      if (ends?.right case final right?) {
        unawaited(_selectPeer(right, right: true));
      }
      if (!_localSelected) return;
      await local.initialNavigation;
      if (!_isCurrentLocalNavigation(local, revision)) return;
      final denied = local.permissionDeniedPath.value;
      if (denied != null) {
        await _authorizeLocalDirectory(local, denied, revision);
      }
    });
  }

  Future<String?>? get _readyTerminalDirectory =>
      widget.session.phase == SessionPhase.ready
      ? widget.session.fileTransferDirectory
      : null;

  @override
  void didUpdateWidget(SftpPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!widget.active) _pendingPasswordGrant = null;
    if (oldWidget.session.id != widget.session.id) {
      _showRemoteHidden.value = true;
      _transferExpanded = false;
      _expandedTransferHeight = AppTheme.transferProgressDefaultHeight;
      _transferPane.collapse();
    }
    if (oldWidget.session.id != widget.session.id ||
        oldWidget.localFiles != widget.localFiles) {
      _releaseBrowser();
      _bindBrowser();
      return;
    }
    final browser = _fixed;
    if (browser == null) return;
    final engine = widget.session.engineSession!;
    final engineChanged = !identical(browser.engine, engine);
    if (engineChanged) {
      _pendingPasswordGrant = null;
      for (final view in _peers.values) {
        view.clearRoute();
      }
      browser.replaceEngine(engine);
    }
    if (engineChanged || oldWidget.session.phase != widget.session.phase) {
      _prepareRoute();
    }
    final directory = _readyTerminalDirectory;
    if (directory != null && !identical(directory, _appliedTerminalDirectory)) {
      _appliedTerminalDirectory = directory;
      unawaited(browser.followTerminalDirectory(directory));
    } else if (engineChanged) {
      unawaited(browser.refreshDirectory(reconnectIfNeeded: false));
    }
  }

  void _releaseBrowser() {
    _whenLoaded.dispose();
    _connecting.clear();
    _relayPairs.clear();
    _right = null;
    _peer = null;
    _pendingPasswordGrant = null;
    for (final view in _peers.values) {
      view.loaded.dispose();
      view.clearRoute();
      Get.delete<SftpController>(tag: view.tag);
    }
    _peers.clear();
    _remoteRows.clear();
    _preparingTargets.clear();
    if (_refreshFrame case final id?) {
      WidgetsBinding.instance.cancelFrameCallbackWithId(id);
      _refreshFrame = null;
    }
    _pendingRefresh.clear();
    for (final subscription in _transferSubscriptions) {
      unawaited(subscription.cancel());
    }
    _transferSubscriptions.clear();
    if (_fixed != null) {
      Get.delete<SftpController>(tag: _tag);
      _fixed = null;
    }
    Get.delete<LocalFileController>(tag: _tag);
  }

  @override
  void dispose() {
    _releaseBrowser();
    _filePane.dispose();
    _localPane.dispose();
    _remotePane.dispose();
    _transferPane.dispose();
    super.dispose();
  }

  void _toggleTransferExpanded() {
    setState(() {
      _transferExpanded = !_transferExpanded;
      if (_transferExpanded) {
        _transferPane.expand();
      } else {
        _transferPane.collapse();
      }
    });
  }

  void _resizeTransfer(double height) {
    final expanded = !_transferPane.collapsed;
    if (expanded) _expandedTransferHeight = height;
    if (_transferExpanded != expanded) {
      setState(() => _transferExpanded = expanded);
    }
  }

  bool _current(
    SftpController? browser,
    LocalFileController local, [
    SshEngineSession? engine,
  ]) =>
      mounted &&
      (browser == null ||
          browser == _fixed ||
          _peers.values.any((peer) => peer.browser == browser)) &&
      local == _local &&
      (engine == null ||
          (browser != null &&
              identical(engine, browser.engine) &&
              !browser.needsReconnect.value &&
              !browser.reconnecting.value));

  bool get _canChoosePeer =>
      Get.isRegistered<HostController>() &&
      Get.isRegistered<SessionController>();

  bool _eligible(Host host, {required bool right}) =>
      canSelectFilePeer(host, right ? _peer?.host.id : _rightHost?.id) &&
      _connecting[right ? FileBrowserSide.local : FileBrowserSide.remote] !=
          host.id;

  void _showPeer(_PeerView? next, {required bool right}) {
    if (right
        ? _right == next
        : _peer == next && (_localSelected || next != null)) {
      return;
    }
    _peer?.clearRoute();
    setState(() {
      _pendingPasswordGrant = null;
      if (right) {
        _right = next;
      } else {
        _peer = next;
        _localSelected = next == null;
      }
    });
    if (widget.session.isFileWorkspace) {
      Get.find<SessionController>().setFileTransferEndpoints(
        widget.session.id,
        (left: _peer?.host, right: _right?.host, local: _localSelected),
      );
    }
    if (_localSelected && _local.navigationRevision == 0) {
      unawaited(_completeLocalNavigation(_local, _local.refreshDirectory()));
    }
  }

  Future<void> _selectPeer(Host? host, {bool right = false}) async {
    final side = right ? FileBrowserSide.remote : FileBrowserSide.local;
    if (_connecting.containsKey(side) ||
        !widget.active ||
        (right && (!widget.session.isFileWorkspace || host == null))) {
      return;
    }
    if (host == null) {
      _showPeer(null, right: false);
      return;
    }
    if (!_eligible(host, right: right)) return;
    final owner = _local;
    final sessionId = widget.session.id;
    bool current() => mounted && owner == _local;
    setState(() {
      _pendingPasswordGrant = null;
      _connecting[side] = host.id;
    });
    try {
      final existing = _peers[host.id];
      if (existing != null) {
        existing.connection.checkService(host);
        _showPeer(existing, right: right);
        if (existing.browser.needsReconnect.value) {
          await existing.browser.refreshDirectory();
        }
        return;
      }
      final hosts = Get.find<HostController>();
      final connection = await Get.find<SessionController>()
          .openFileTransferPeer(
            sessionId,
            host,
            prepare: () => prepareHostConnection(context, host, hosts),
            review: (review) => current() && widget.active
                ? showGatewayHostKeyReviewDialog(context, host, review)
                : Future.value(false),
          );
      if (connection == null || !current()) return;
      connection.checkService(hosts.byId(host.id));
      final tag = '$_tag-peer-${host.id}';
      final browser = Get.put(
        SftpController(
          engine: connection.session,
          reconnect: () {
            if (_peer?.connection == connection ||
                _right?.connection == connection) {
              _pendingPasswordGrant = null;
              _peer?.clearRoute();
            }
            connection.checkService(hosts.byId(host.id));
            return connection.connect(
              (review) => current() && widget.active
                  ? showGatewayHostKeyReviewDialog(context, host, review)
                  : Future.value(false),
              reconnect: true,
            );
          },
        ),
        tag: tag,
      );
      final loaded = everAll(
        [browser.loading, browser.reconnecting, browser.needsReconnect],
        (loading) {
          if (browser.needsReconnect.value) connection.reportConnected(false);
          if (loading == false) {
            if (_peer?.browser == browser || _right?.browser == browser) {
              _prepareRoute();
            }
            _scheduleTransferRefresh();
          }
        },
      );
      final view = _PeerView(connection, browser, loaded, tag);
      _peers[host.id] = view;
      _showPeer(view, right: right);
      unawaited(_settings?.recordRecentHost(host.id).catchError((Object _) {}));
    } on Object catch (error) {
      if (current() && widget.active) {
        AppNotice.error(
          AppTranslations.error(
            error is SshEngineException ? error.message : '连接失败，请检查连接配置和网络后重试',
          ),
        );
      }
    } finally {
      if (current()) {
        setState(() => _connecting.remove(side));
        _prepareRoute();
      }
    }
  }

  bool _pairReady(_PeerView peer) {
    final right = _rightBrowser;
    return right != null &&
        widget.session.phase == SessionPhase.ready &&
        !right.needsReconnect.value &&
        !right.reconnecting.value &&
        !peer.browser.needsReconnect.value &&
        !peer.browser.reconnecting.value;
  }

  void _prepareRoute({bool refresh = false}) {
    final peer = _peer;
    if (peer == null || !_transferEnabled || _relayOnly || !_pairReady(peer)) {
      return;
    }
    peer.prepare(_rightBrowser!.engine, refresh: refresh);
  }

  SftpRouteMenu _routeMenu(_PeerView peer) {
    final pair = _pair!;
    return SftpRouteMenu(
      route: _relayOnly ? SftpCopyRoute.relayManual : peer.route.value,
      leftName: peer.host.name,
      rightName: _rightHost!.name,
      connected: _pairReady(peer),
      onRelayChanged: (manual) {
        if (!mounted ||
            peer != _peer ||
            pair != _pair ||
            _relayOnly == manual) {
          return;
        }
        setState(() {
          if (manual) {
            _relayPairs.add(pair);
          } else {
            _relayPairs.remove(pair);
          }
          _pendingPasswordGrant = null;
        });
        if (manual) {
          peer.clearRoute();
        } else {
          // Keep a healthy connection, but retry an earlier failed handshake.
          _prepareRoute(refresh: true);
        }
      },
      onRefresh: () {
        if (mounted && peer == _peer && pair == _pair) {
          _prepareRoute(refresh: true);
        }
      },
    );
  }

  Widget? _selector({bool right = false, bool empty = false}) =>
      !_canChoosePeer || (right && !widget.session.isFileWorkspace)
      ? null
      : SftpEndpointSelector(
          right: right,
          empty: empty,
          canSelect: (host) => _eligible(host, right: right),
          selected: right ? _right?.host : _peer?.host,
          connectedIds: {
            for (final view in _peers.values)
              if (!view.browser.needsReconnect.value) view.host.id,
          },
          connecting: _connecting.containsKey(
            right ? FileBrowserSide.remote : FileBrowserSide.local,
          ),
          onSelected: (host) => _selectPeer(host, right: right),
          routeMenu: right || _peer == null || !_transferEnabled
              ? null
              : _routeMenu(_peer!),
        );

  Future<void> _upload() async {
    final browser = _rightBrowser!;
    final directory = browser.cwd.value;
    final files = await openFiles();
    if (files.isEmpty || !mounted || browser != _rightBrowser) return;
    await _transferFiles(
      files.map(
        (file) => FileBrowserEntry(
          path: file.path,
          name: file.name,
          isDir: false,
          size: 0,
        ),
      ),
      FileBrowserSide.local,
      directory,
    );
  }

  Future<void> _uploadExternal(List<DropItem> files, String directory) async {
    final browser = _rightBrowser!;
    final local = _local;
    final batch = _TransferBatch(widget.session.id, _right);
    final seen = <String>{};
    for (final file in files) {
      if (!_current(browser, local)) return;
      // 混合拖放中只要有一项匹配 acceptedKinds，插件就会传入整个列表。
      final path = file.localPath;
      if (path == null || !p.isAbsolute(path) || !seen.add(path)) continue;
      final bookmark = file.appleBookmark;
      var started = false;
      Future<void> Function()? release;
      try {
        release = await _acquireExternalSource(bookmark);
        final entry = await local.files.entryAt(path);
        if (!_current(browser, local)) return;
        final proceed = await _transferFile(
          entry,
          directory,
          batch,
          releaseUploadSource: release,
          acquireUploadSource: () => _acquireExternalSource(bookmark),
          onUploadStarted: () => started = true,
        );
        if (!proceed) return;
      } on Object {
        if (mounted && browser == _rightBrowser) {
          AppNotice.error('无法读取拖入的文件，请检查访问权限'.tr);
        }
        return;
      } finally {
        if (!started) await release?.call();
      }
    }
  }

  Future<void> _uploadDirectory() async {
    if (_choosingLocalDirectory) return;
    final browser = _rightBrowser!;
    final batch = _TransferBatch(widget.session.id, _right);
    final local = _local;
    final directory = browser.cwd.value;
    _choosingLocalDirectory = true;
    String? path;
    try {
      path = await widget.directoryPicker(
        initialDirectory: local.cwd.value,
        confirmButtonText: '上传文件夹'.tr,
      );
    } on Object {
      if (mounted) AppNotice.error('无法打开目录选择窗口，请重试'.tr);
    } finally {
      _choosingLocalDirectory = false;
    }
    if (path == null || !_current(browser, local)) return;
    late LocalFileEntry entry;
    try {
      entry = await local.files.entryAt(path);
    } on Object {
      if (mounted) AppNotice.error('无法读取文件夹，请检查访问权限'.tr);
      return;
    }
    if (!_current(browser, local)) return;
    await _transferFile(
      FileBrowserEntry(
        path: path,
        name: entry.name,
        isDir: true,
        size: entry.size,
      ),
      directory,
      batch,
    );
  }

  Future<void> _chooseLocalDirectory() async {
    if (_choosingLocalDirectory) return;
    final local = _local;
    final revision = local.navigationRevision;
    _choosingLocalDirectory = true;
    try {
      final path = await widget.directoryPicker(
        initialDirectory: local.cwd.value.isEmpty
            ? local.files.homeDirectory
            : local.cwd.value,
      );
      if (path != null && _isCurrentLocalNavigation(local, revision)) {
        await local.navigate(path);
      }
    } on Object {
      if (_isCurrentLocalNavigation(local, revision)) {
        AppNotice.error('无法打开目录选择窗口，请重试'.tr);
      }
    } finally {
      _choosingLocalDirectory = false;
    }
  }

  bool _isCurrentLocalNavigation(LocalFileController local, int revision) =>
      mounted && local == _local && revision == local.navigationRevision;

  void _recordRecentLocalDirectory(String path) {
    if (_settings case final settings?) {
      unawaited(settings.recordRecentLocalDirectory(path));
    }
  }

  Future<void> _navigateLocalDirectory(
    String path, {
    bool recordRecent = false,
  }) => _completeLocalNavigation(
    _local,
    _local.navigate(path, recordRecent: recordRecent),
    recordRecent: recordRecent,
  );

  Future<void> _completeLocalNavigation(
    LocalFileController local,
    Future<void> navigation, {
    bool recordRecent = false,
  }) async {
    final revision = local.navigationRevision;
    await navigation;
    final deniedPath = local.permissionDeniedPath.value;
    if (deniedPath != null && _isCurrentLocalNavigation(local, revision)) {
      await _authorizeLocalDirectory(
        local,
        deniedPath,
        revision,
        recordRecent: recordRecent,
      );
    }
  }

  Future<void> _authorizeLocalDirectory(
    LocalFileController local,
    String path,
    int revision, {
    bool recordRecent = false,
  }) async {
    final selected = await _requestLocalDirectoryAccess(local, path, revision);
    if (selected != null && _isCurrentLocalNavigation(local, revision)) {
      // 系统选择窗口已为所选目录授予本次进程的沙盒访问权限。
      await local.navigate(
        selected,
        recordRecent: recordRecent && selected == path,
      );
    }
  }

  Future<String?> _requestLocalDirectoryAccess(
    LocalFileController local,
    String path,
    int revision,
  ) async {
    if (_choosingLocalDirectory ||
        !_isCurrentLocalNavigation(local, revision)) {
      return null;
    }
    _choosingLocalDirectory = true;
    try {
      final selected = await widget.directoryPicker(
        initialDirectory: path,
        confirmButtonText: '授权访问'.tr,
      );
      return _isCurrentLocalNavigation(local, revision) ? selected : null;
    } on Object {
      if (_isCurrentLocalNavigation(local, revision)) {
        AppNotice.error('无法打开目录选择窗口，请重试'.tr);
      }
      return null;
    } finally {
      _choosingLocalDirectory = false;
    }
  }

  Future<void> _transferFiles(
    Iterable<FileBrowserEntry> files,
    FileBrowserSide source,
    String directory, {
    _PeerView? peer,
  }) async {
    if (!_transferEnabled || (peer != null && peer != _peer)) return;
    final browser = _rightBrowser!;
    final local = _local;
    final grant = peer == null ? null : _pendingPasswordGrant;
    if (grant != null) setState(() => _pendingPasswordGrant = null);
    final batch = _TransferBatch(
      widget.session.id,
      _right,
      source: source,
      peer: peer,
      passwordGrant: grant,
      relayOnly: _relayOnly,
    );
    for (final file in files) {
      if (!_current(browser, local)) return;
      if (!await _transferFile(file, directory, batch)) return;
    }
  }

  Future<void> _dropFiles(FileTransferDrag data, String directory) async {
    if (data.sessionId != widget.session.id ||
        data.peerId != _peer?.host.id ||
        data.rightId != _right?.host.id) {
      return;
    }
    await _transferFiles(data.files, data.source, directory, peer: _peer);
  }

  bool _hasActiveTransfer(
    bool local,
    String path, {
    bool isDir = false,
    _PeerView? peer,
  }) => Get.find<TransferController>().pathBusy(
    local ? TransferPath.local : TransferPath.remote,
    path,
    sessionId: peer == null
        ? widget.session.id
        : TransferController.serviceScope(peer.host.id),
    isDirectory: isDir,
  );

  Future<void> _moveFiles(FileTransferDrag data, String directory) async {
    if (data.sessionId != widget.session.id ||
        data.peerId != _peer?.host.id ||
        data.rightId != _right?.host.id ||
        !_fileMoves.add(data.source)) {
      return;
    }
    final peer = data.source == FileBrowserSide.local ? _peer : _right;
    final local = data.source == FileBrowserSide.local && peer == null;
    final paths = local ? p.context : p.posix;
    final localBrowser = _local;
    final browser = peer?.browser ?? _fixed;
    final engine = browser?.engine;
    final mover = localBrowser.files;
    final failures = <String>[];
    bool current() => _current(browser, localBrowser, local ? null : engine);
    var moved = 0;
    try {
      final targetDirectory = local
          ? directory
          : await engine!.canonicalize(directory);
      final occupied = local
          ? <String>{}
          : (await engine!.listDir(targetDirectory))
                .map((entry) => entry.name)
                .toSet();
      for (final entry in data.files) {
        if (!current()) return;
        final target = local
            ? localBrowser.files.pathOf(targetDirectory, entry.name)
            : SftpController.join(targetDirectory, entry.name);
        try {
          // 服务端返回的名称同样必须是单个文件名。
          if (entry.name.isEmpty ||
              entry.name == '.' ||
              entry.name == '..' ||
              entry.name.contains('/') ||
              paths.equals(entry.path, target) ||
              (entry.isDir && paths.isWithin(entry.path, targetDirectory)) ||
              occupied.contains(entry.name) ||
              _hasActiveTransfer(
                local,
                entry.path,
                isDir: entry.isDir,
                peer: peer,
              ) ||
              _hasActiveTransfer(
                local,
                target,
                isDir: entry.isDir,
                peer: peer,
              )) {
            failures.add(entry.name);
            continue;
          }
          if (local) {
            if (mover is! LocalFileMover) return;
            await (mover as LocalFileMover).moveTo(
              entry.path,
              target,
              isDir: entry.isDir,
            );
          } else {
            if (entry.isDir) {
              final source = await engine!.canonicalize(entry.path);
              if (!current()) return;
              if (paths.equals(source, targetDirectory) ||
                  paths.isWithin(source, targetDirectory)) {
                failures.add(entry.name);
                continue;
              }
            }
            // 使用标准 SFTP RENAME；不使用覆盖目标的 POSIX 扩展。
            await engine!.rename(entry.path, target);
          }
          occupied.add(entry.name);
          moved++;
        } on Object catch (error) {
          failures.add(entry.name);
          if (error is SshEngineException && error.isConnectionClosed) break;
        }
      }
      if (!current()) return;
      if (moved > 0) {
        if (local) {
          await localBrowser.refreshDirectory();
        } else {
          await browser!.refreshDirectory(reconnectIfNeeded: false);
        }
      }
      if (!current()) return;
      if (failures.isNotEmpty) {
        AppNotice.error('部分文件未能移动，请检查重名、目录权限或进行中的传输');
      } else if (moved > 0) {
        AppNotice.success('已移动 @count 项'.trParams({'count': '$moved'}));
      }
    } on Object {
      if (current()) AppNotice.error('无法移动文件，请检查目标目录');
    } finally {
      _fileMoves.remove(data.source);
    }
  }

  Future<void> _editText(
    FileBrowserEntry entry, {
    required bool local,
    _PeerView? peer,
  }) async {
    final browser = peer?.browser ?? _fixed;
    final localBrowser = _local;
    final engine = browser?.engine;
    final Object access = local ? localBrowser.files : engine!;
    if (access is! SmallTextFileAccess) return;
    bool current() => _current(browser, localBrowser, local ? null : engine);
    final saved = await AppNavigation.dialog<bool>(
      SmallTextFileDialog(
        name: entry.name,
        path: entry.path,
        read: () => access.readSmallText(entry.path),
        save: (original, text) async {
          if (!current()) {
            throw const SmallTextFileException('文件连接已变更，请重新打开');
          }
          if (_hasActiveTransfer(local, entry.path, peer: peer)) {
            throw const SmallTextFileException('文件正在传输，请稍后再保存');
          }
          await access.saveSmallText(entry.path, original, text);
        },
      ),
    );
    if (saved != true || !current()) return;
    if (local) {
      await localBrowser.refreshDirectory();
    } else {
      await browser!.refreshDirectory(reconnectIfNeeded: false);
    }
  }

  /// false 表示取消或连接已变更，调用方应停止本批次；跳过仍继续。
  Future<bool> _transferFile(
    FileBrowserEntry data,
    String directory,
    _TransferBatch batch, {
    Future<void> Function()? releaseUploadSource,
    TransferSourceAccess? acquireUploadSource,
    VoidCallback? onUploadStarted,
  }) async {
    if (!mounted || batch.sessionId != widget.session.id || batch.cancelled) {
      return false;
    }
    final browser = batch.right?.browser ?? _fixed;
    if (browser == null ||
        widget.session.phase != SessionPhase.ready ||
        browser.needsReconnect.value ||
        browser.reconnecting.value) {
      return false;
    }
    if (directory.isEmpty) {
      AppNotice.error('请先打开目标目录'.tr);
      return false;
    }
    final local = _local;
    final engine = browser.engine;
    final sessionId = widget.session.id;
    final right = batch.right;
    final rightScope = right == null
        ? sessionId
        : TransferController.serviceScope(right.host.id);
    final upload = batch.source == FileBrowserSide.local;
    final peer = batch.peer;
    final peerBrowser = peer?.browser;
    final peerEngine = peerBrowser?.engine;
    if (peerBrowser != null) {
      if (peerBrowser.needsReconnect.value || peerBrowser.reconnecting.value) {
        return false;
      }
      if (data.isSymlink) {
        AppNotice.error('服务间传输不支持符号链接'.tr);
        return true;
      }
      if (data.name.isEmpty ||
          data.name == '.' ||
          data.name == '..' ||
          data.name.contains('/') ||
          data.name.contains('\x00')) {
        AppNotice.error('文件名包含当前系统不支持的字符'.tr);
        return true;
      }
    }
    final controller = batch.controller;
    if (controller.isClosed) return false;
    (String?, String)? targetKey;
    final preparation = Object();
    try {
      for (final endpoint in [?peer, ?right]) {
        endpoint.connection.checkService(
          Get.find<HostController>().byId(endpoint.host.id),
        );
      }
      final remotePath = upload
          ? SftpController.join(directory, data.name)
          : data.path;
      final localPath = upload
          ? data.path
          : peer == null
          ? local.files.pathOf(directory, data.name)
          : SftpController.join(directory, data.name);
      final target = upload ? remotePath : localPath;
      final targetEngine = upload ? engine : peerEngine;
      final targetScope = upload
          ? rightScope
          : peer == null
          ? null
          : TransferController.serviceScope(peer.host.id);
      bool transferConflict() {
        final busy = controller.transferBusy(
          sourcePath: data.path,
          sourceScope: !upload
              ? rightScope
              : peer == null
              ? null
              : TransferController.serviceScope(peer.host.id),
          destinationPath: target,
          destinationScope: targetScope,
          isDirectory: data.isDir,
          replaceFile: true,
        );
        if (busy) AppNotice.error('文件正在传输，请稍后再操作'.tr);
        return busy;
      }

      if (transferConflict()) return true;
      final ignoreCase = targetEngine == null && Platform.isWindows;
      final key = (targetScope, ignoreCase ? target.toLowerCase() : target);
      if (data.isDir && _preparingTargets.containsKey(key)) return true;
      _preparingTargets[key] = preparation;
      targetKey = key;

      final source = targetEngine ?? local.files;
      Future<bool?> listTarget() async {
        final entries = targetEngine != null
            ? await targetEngine.listDir(directory)
            : await local.files.listDirectory(directory);
        String key(String name) => ignoreCase ? name.toLowerCase() : name;
        final name = key(data.name);
        return entries.firstWhereOrNull((e) => key(e.name) == name)?.isDir;
      }

      Future<bool?> checkTarget() =>
          !ignoreCase && source is TransferTargetSource
          ? source.targetIsDir(target)
          : listTarget();

      final revision = local.navigationRevision;
      bool? isDir;
      try {
        isDir = await checkTarget();
      } on LocalDirectoryAccessDenied {
        final selected = await _requestLocalDirectoryAccess(
          local,
          directory,
          revision,
        );
        if (selected == null) return false;
        // 授权后仍检查原落点，不能改到文件选择器返回的其他目录。
        isDir = await checkTarget();
      }
      if (!_current(browser, local)) return false;
      if (_preparingTargets[key] != preparation) return true;
      if (isDir != null && isDir != data.isDir) {
        AppNotice.error((isDir ? '目标位置存在同名目录' : '目标文件与目录类型不一致').tr);
        return true;
      }
      Future<DirectoryConflictAction> resolveConflict(String name) async {
        if (!_current(browser, local) || batch.cancelled) {
          return DirectoryConflictAction.cancel;
        }
        var action = batch.conflictAction;
        if (action == null) {
          final decision = await AppNavigation.dialog<_FileConflictDecision>(
            _FileConflictDialog(name: name),
          );
          if (decision == null) {
            batch.cancelled = true;
            return DirectoryConflictAction.cancel;
          }
          if (!_current(browser, local)) return DirectoryConflictAction.cancel;
          action = decision.action;
          if (decision.applyToRemaining) batch.conflictAction = action;
        }
        return action;
      }

      if (isDir == false) {
        final action = await resolveConflict(data.name);
        if (action == DirectoryConflictAction.cancel) return false;
        if (action == DirectoryConflictAction.skip) return true;
      }
      if (!_current(browser, local, engine) ||
          controller.isClosed ||
          widget.session.phase != SessionPhase.ready ||
          (peerBrowser != null && !_current(peerBrowser, local, peerEngine))) {
        return false;
      }
      if (_preparingTargets[key] != preparation || transferConflict()) {
        return true;
      }
      Future<bool> authorize(String path) async =>
          _current(browser, local) &&
          await _requestLocalDirectoryAccess(
                local,
                path,
                local.navigationRevision,
              ) !=
              null;
      final task = peer != null
          ? controller.startRemoteCopy(
              sessionId: sessionId,
              rightService: right?.service,
              engineSession: engine,
              peerSession: peerEngine!,
              recover: _recoverTransfer,
              passwordGrant: batch.passwordGrant,
              copy: RemoteCopy(
                peerId: peer.host.id,
                peerName: peer.host.name,
                ownerName: right?.host.name ?? widget.session.host.name,
                peerPath: localPath,
                fromPeer: upload,
                relayOnly: batch.relayOnly,
              ),
              remotePath: remotePath,
              isDirectory: data.isDir,
              onConflict: resolveConflict,
            )
          : upload
          ? controller.startUpload(
              sessionId: sessionId,
              rightService: right?.service,
              engineSession: engine,
              localPath: localPath,
              remotePath: remotePath,
              releaseSource: releaseUploadSource,
              acquireSource: acquireUploadSource,
              isDirectory: data.isDir,
              localFiles: local.files,
              onConflict: resolveConflict,
              authorizeLocalDirectory: authorize,
            )
          : controller.startDownload(
              sessionId: sessionId,
              rightService: right?.service,
              engineSession: engine,
              remotePath: remotePath,
              localPath: localPath,
              isDirectory: data.isDir,
              localFiles: local.files,
              onConflict: resolveConflict,
              authorizeLocalDirectory: authorize,
            );
      if (upload) onUploadStarted?.call();
      _watchTransferResult(task, directory, browser, peer);
      if (data.isDir && task.status.value.active) {
        await task.status.stream.firstWhere((status) => !status.active);
      }
      return !batch.cancelled && task.status.value != TransferStatus.cancelled;
    } on Object catch (e) {
      if (_current(browser, local)) {
        AppNotice.error(
          AppTranslations.error(
            e is SshEngineException
                ? e.message
                : e is LocalDirectoryAccessDenied
                ? '需要授权才能访问此文件夹'
                : e is LocalDirectoryPermissionDenied
                ? '没有访问此文件夹的权限'
                : e is ArgumentError
                ? '文件名包含当前系统不支持的字符'
                : '无法开始文件传输，请重试',
          ),
        );
      }
      return false;
    } finally {
      if (targetKey != null && _preparingTargets[targetKey] == preparation) {
        _preparingTargets.remove(targetKey);
      }
    }
  }

  // 同一帧只读一次各侧目录。传输在旧快照返回前结束时，等该侧空闲再读；
  // 后发的导航已包含这些变更，读取失败时也不能用后台刷新覆盖错误。
  void _scheduleTransferRefresh() {
    if (_pendingRefresh.isEmpty || _refreshFrame != null) return;
    _refreshFrame = WidgetsBinding.instance.scheduleFrameCallback((_) {
      _refreshFrame = null;
      for (final browser
          in _pendingRefresh.keys.whereType<SftpController>().toList()) {
        if (!browser.loading.value &&
            _pendingRefresh.remove(browser) ==
                (browser.navigationRevision, browser.error.value)) {
          unawaited(browser.refreshDirectory(reconnectIfNeeded: false));
        }
      }
      if (!_local.loading.value &&
          _pendingRefresh.remove(_local) ==
              (_local.navigationRevision, _local.error.value)) {
        unawaited(_local.refreshDirectory());
      }
    });
  }

  void _watchTransferResult(
    TransferTask task,
    String destination,
    SftpController browser,
    _PeerView? peer,
  ) {
    final local = _local;
    void finish(TransferStatus status) {
      if (!_current(browser, local)) return;
      if (status == TransferStatus.failed && task.connectionInterrupted) {
        if (task.error.value ==
            SftpCopyInterruption.targetUnconfirmed.message) {
          (task.toRight ? browser : peer?.browser)?.markConnectionClosed(
            reason: task.error.value,
          );
        } else if (peer == null) {
          browser.markConnectionClosed();
        }
        // 独立的传输通道中断无需重刷两栏。重连失败的一侧保留自己的错误。
        if (peer != null) return;
      }
      final completed = status == TransferStatus.done && task.didTransfer;
      final remote = task.toRight ? browser : peer?.browser;
      if (remote != null) {
        if (completed) remote.recordRecentDirectory(destination);
        _pendingRefresh[remote] = (
          remote.navigationRevision,
          remote.error.value,
        );
      } else {
        if (completed) _recordRecentLocalDirectory(destination);
        _pendingRefresh[local] = (local.navigationRevision, local.error.value);
      }
      _scheduleTransferRefresh();
    }

    final initialStatus = task.status.value;
    if (!initialStatus.active) {
      finish(initialStatus);
      if (initialStatus != TransferStatus.failed) return;
    }
    late StreamSubscription<TransferStatus> subscription;
    subscription = task.status.listen((status) {
      if (status.active) return;
      if (status != TransferStatus.failed) {
        if (!_transferSubscriptions.remove(subscription)) return;
        // 等 GetX 分发完本次通知，批量解绑，避免它为每一项创建定时器。
        if (_endedTransfers.isEmpty) {
          scheduleMicrotask(() {
            for (final ended in _endedTransfers) {
              unawaited(ended.cancel());
            }
            _endedTransfers.clear();
          });
        }
        _endedTransfers.add(subscription);
      }
      finish(status);
    });
    _transferSubscriptions.add(subscription);
  }

  SftpController? _taskRight(TransferTask task) => task.rightService == null
      ? _fixed
      : _peers[task.rightService!.id]?.browser;

  Future<void> _recoverTransfer(
    TransferTask task,
    SftpCopyInterruption cause,
    SshEngineSession failedPeer,
    SshEngineSession failedRight,
  ) async {
    final copy = task.copy!;
    final left = _peers[copy.peerId]?.browser;
    final right = _taskRight(task);
    if (!mounted || left == null || right == null) {
      throw const SshEngineException('文件传输标签已关闭');
    }
    bool active() =>
        mounted &&
        task.status.value.active &&
        widget.session.id == task.sessionId &&
        _peers[copy.peerId]?.browser == left &&
        _taskRight(task) == right;
    if (!active()) throw const SshEngineException('文件传输标签已关闭');
    if (_pendingPasswordGrant != null) {
      setState(() => _pendingPasswordGrant = null);
    }
    if (task.rightService == null && Get.isRegistered<SessionController>()) {
      await Get.find<SessionController>().checkFileTransferService(
        task.sessionId,
        widget.session.host,
      );
    }
    await SftpController.recoverPair(
      left.recoverTransfer(
        failed: failedPeer,
        closed: copy.fromPeer ? cause.sourceClosed : cause.reconnectTarget,
        active: active,
      ),
      right.recoverTransfer(
        failed: failedRight,
        closed: copy.fromPeer ? cause.reconnectTarget : cause.sourceClosed,
        active: active,
      ),
    );
    if (!active()) throw const SshEngineException('文件传输标签已关闭');
  }

  bool _canRetryTransfer(TransferTask task) =>
      !widget.session.phase.isBusy &&
      _taskRight(task)?.reconnecting.value == false &&
      (task.copy == null ||
          _peers[task.copy!.peerId]?.browser.reconnecting.value == false) &&
      Get.find<TransferController>().canRetry(
        task,
        canReconnect: widget.onReconnect != null || task.rightService != null,
      );

  Future<void> _retryTransfers(List<TransferTask> tasks) async {
    final local = _local;
    final pending = tasks.where(_canRetryTransfer).toList();
    if (pending.isEmpty) return;
    if (_pendingPasswordGrant != null) {
      setState(() => _pendingPasswordGrant = null);
    }
    // 服务切换后，重试和重连只访问任务入队时绑定的两端。
    final ends = <SftpController>{};
    final probe = <SftpController>{};
    for (final task in pending) {
      final right = _taskRight(task)!;
      final left = _peers[task.copy?.peerId]?.browser;
      ends.addAll([?left, right]);
      if (!task.connectionInterrupted) continue;
      if (left == null) {
        right.markConnectionClosed();
      } else {
        probe.addAll([left, right]);
      }
    }
    await Future.wait(probe.map((end) => end.probeTransferConnection()));
    if (ends.any((end) => !_current(end, local))) return;
    final reconnect = ends.where((end) => end.needsReconnect.value).toList();
    await Future.wait(reconnect.map((end) => end.refreshDirectory()));
    for (final end in reconnect) {
      if (!_current(end, local)) return;
      // bindPeer / bindSession 已恢复断线任务，避免同一次操作重复启动。
      pending.removeWhere(
        (task) =>
            (_taskRight(task) == end ||
                _peers[task.copy?.peerId]?.browser == end) &&
            (end.needsReconnect.value ||
                task.connectionInterrupted ||
                task.status.value.active),
      );
    }
    final controller = Get.find<TransferController>();
    await Future.wait(pending.map((task) => controller.retry(task.id)));
  }

  Future<void> _mkdirLocal() async {
    final local = _local;
    final directory = local.cwd.value;
    if (directory.isEmpty || local.loading.value || local.error.value != null) {
      return;
    }
    await _promptName(
      context,
      title: '新建目录',
      onCommit: (name) async {
        if (!mounted ||
            !identical(local, _local) ||
            local.cwd.value != directory) {
          return '本地目录已变更，请重试';
        }
        try {
          await local.createDirectory(name);
          return null;
        } on LocalFileTargetExists {
          return '目标位置已存在同名文件或目录';
        } on ArgumentError {
          return '请输入有效的目录名称';
        } on UnsupportedError {
          return '请输入有效的目录名称';
        } on Object {
          return '无法新建目录，请检查名称和目录权限';
        }
      },
    );
  }

  Future<void> _mkdir(SftpController browser) async {
    final directory = browser.cwd.value;
    final name = await _promptName(context, title: '新建目录');
    if (name == null ||
        name.isEmpty ||
        !mounted ||
        !_current(browser, _local) ||
        directory != browser.cwd.value) {
      return;
    }
    _showFileOperationError(await browser.createDir(name));
  }

  Future<void> _rename(
    FileBrowserEntry entry, {
    bool local = false,
    _PeerView? peer,
  }) async {
    final browser = peer?.browser ?? _fixed;
    final localBrowser = _local;
    final directory = local ? localBrowser.cwd.value : browser!.cwd.value;
    final name = await _promptName(context, title: '重命名', initial: entry.name);
    if (name == null ||
        name.isEmpty ||
        name == entry.name ||
        !_current(browser, localBrowser) ||
        directory != (local ? localBrowser.cwd.value : browser!.cwd.value)) {
      return;
    }
    final target = local ? p.join(directory, name) : browser!.pathOf(name);
    if (_hasActiveTransfer(local, entry.path, isDir: entry.isDir, peer: peer) ||
        _hasActiveTransfer(local, target, isDir: entry.isDir, peer: peer)) {
      AppNotice.error('文件正在传输，请稍后再操作'.tr);
      return;
    }
    _showFileOperationError(
      local
          ? await localBrowser.rename(entry, name)
          : await browser!.rename(entry.name, name),
    );
  }

  void _showFileOperationError(String? error) {
    if (mounted && widget.active && error != null) AppNotice.error(error);
  }

  Future<void> _delete(
    List<FileBrowserEntry> entries, {
    bool local = false,
    _PeerView? peer,
  }) async {
    final side = local || (peer != null && peer == _peer)
        ? FileBrowserSide.local
        : FileBrowserSide.remote;
    if (entries.isEmpty || !_deleting.add(side)) return;
    final browser = peer?.browser ?? _fixed;
    final localBrowser = _local;
    final directory = local ? localBrowser.cwd.value : browser!.cwd.value;
    final revision = local
        ? localBrowser.navigationRevision
        : browser!.navigationRevision;
    final engine = browser?.engine;
    final selected = List<FileBrowserEntry>.of(entries);
    final single = selected.length == 1;
    final hasDirectory = selected.any((entry) => entry.isDir);
    try {
      final ok = await AppNavigation.dialog<bool>(
        AppDialog(
          title: Text(
            single
                ? '删除「@name」？'.trParams({'name': selected.single.name})
                : '删除选中的 @count 项？'.trParams({'count': '${selected.length}'}),
          ),
          content: Text(
            hasDirectory
                ? (single ? '将递归删除该目录及其全部内容。' : '将递归删除所选目录及其全部内容，此操作不可撤销。').tr
                : '该操作不可撤销。'.tr,
          ),
          actions: [
            shadcn.OutlineButton(
              onPressed: () => AppNavigation.closeDialog(result: false),
              child: Text('取消'.tr),
            ),
            shadcn.PrimaryButton(
              onPressed: () => AppNavigation.closeDialog(result: true),
              child: Text('删除'.tr),
            ),
          ],
        ),
      );
      if (!(ok ?? false) ||
          !_current(browser, localBrowser) ||
          directory != (local ? localBrowser.cwd.value : browser!.cwd.value) ||
          revision !=
              (local
                  ? localBrowser.navigationRevision
                  : browser!.navigationRevision) ||
          (!local && !identical(engine, browser!.engine))) {
        return;
      }
      if (selected.any(
        (entry) => _hasActiveTransfer(
          local,
          entry.path,
          isDir: entry.isDir,
          peer: peer,
        ),
      )) {
        AppNotice.error('文件正在传输，请稍后再操作'.tr);
        return;
      }
      final error = await switch ((local, single)) {
        (true, true) => localBrowser.remove(selected.single),
        (true, false) => localBrowser.removeMany(selected),
        (false, true) => browser!.remove(selected.single),
        (false, false) => browser!.removeMany(selected),
      };
      _showFileOperationError(error);
    } finally {
      _deleting.remove(side);
    }
  }

  Future<void> _editPermissions(
    FileBrowserEntry entry,
    SftpController browser,
  ) async {
    final mode = entry.permissions;
    if (mode == null ||
        entry.isSymlink ||
        browser.loading.value ||
        browser.needsReconnect.value ||
        browser.pathOf(entry.name) != entry.path) {
      return;
    }
    final revision = browser.navigationRevision;
    final updated = await AppNavigation.dialog<int>(
      SftpPermissionsDialog(path: entry.path, mode: mode),
    );
    if (!mounted ||
        updated == null ||
        updated == mode ||
        !_current(browser, _local) ||
        revision != browser.navigationRevision) {
      return;
    }
    _showFileOperationError(await browser.changeMode(entry.path, updated));
  }

  Future<void> _togglePasswordGrant(
    _PeerView peer, {
    required bool fromLeft,
    required String username,
  }) async {
    final left = peer.browser.engine;
    final right = _rightBrowser!.engine;
    final owner = fromLeft ? left : right;
    final recipient = fromLeft ? right : left;
    if (_pendingPasswordGrant?.permits(owner, recipient) ?? false) {
      setState(() => _pendingPasswordGrant = null);
      return;
    }
    final origin = fromLeft ? peer.host : _rightHost!;
    final receiver = fromLeft ? _rightHost! : peer.host;
    final colors = shadcn.Theme.of(context).colorScheme;
    Widget detail(String label, String value) => Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: 3,
      children: [
        Text(
          label,
          style: TextStyle(fontSize: 12, color: colors.mutedForeground),
        ),
        Text(value, style: const TextStyle(fontWeight: FontWeight.w600)),
      ],
    );
    final approved = await AppNavigation.dialog<bool>(
      AppDialog(
        title: Text('允许下一批传输使用密码直连？'.tr),
        scrollable: true,
        content: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          spacing: 12,
          children: [
            Text('两个方向都无法用密钥直连时，才会尝试用密码登录。'.tr),
            detail(
              '密码所属账号'.tr,
              '${origin.name} · $username@${origin.hostname}:${origin.port}',
            ),
            detail(
              '接收密码的服务'.tr,
              '${receiver.name} · ${receiver.hostname}:${receiver.port}',
            ),
            Text('授权仅限下一批文件和目录，重连或重试后失效。'.tr),
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: 8,
              children: [
                AppIcon(
                  AppIcons.shieldAlert,
                  color: colors.destructive,
                  size: 16,
                ),
                Expanded(
                  child: Text(
                    '接收方及其管理员可以读取并保存密码。请只授权完全信任的服务。'.tr,
                    style: const TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                ),
              ],
            ),
          ],
        ),
        actions: [
          shadcn.OutlineButton(
            onPressed: () => AppNavigation.closeDialog(result: false),
            child: Text('取消'.tr),
          ),
          shadcn.DestructiveButton(
            key: const ValueKey('sftp-confirm-password-grant'),
            onPressed: () => AppNavigation.closeDialog(result: true),
            child: Text('仅授权下一批'.tr),
          ),
        ],
      ),
    );
    if (approved != true ||
        !mounted ||
        !widget.active ||
        _peer != peer ||
        _relayOnly ||
        !_current(peer.browser, _local, left) ||
        !_current(_rightBrowser, _local, right)) {
      return;
    }
    setState(() {
      _pendingPasswordGrant = SftpPasswordGrant(
        owner: owner,
        recipient: recipient,
      );
    });
  }

  Widget _remoteBrowser({_PeerView? left}) {
    final endpoint = left ?? _right;
    final browser = endpoint?.browser ?? _fixed!;
    final peer = _peer;
    final hidden = endpoint?.showHidden ?? _showRemoteHidden;
    final side = left == null ? FileBrowserSide.remote : FileBrowserSide.local;
    final ownerName = _rightHost?.name;
    final username = switch (browser.engine) {
      RemoteCopySession(:final passwordUsername) => passwordUsername,
      _ => null,
    };
    final other = left == null ? peer?.browser.engine : _rightBrowser?.engine;
    final allowGrant =
        peer != null &&
        !_relayOnly &&
        username != null &&
        _transferEnabled &&
        _pairReady(peer);
    return FileBrowserPane(
      key: endpoint == null ? null : ValueKey(endpoint.host.id),
      sessionId: widget.session.id,
      peerId: peer?.host.id,
      rightId: _right?.host.id,
      serviceName: endpoint?.host.name ?? (peer == null ? null : ownerName),
      transferService: left == null ? peer?.host.name : ownerName,
      transferEnabled: _transferEnabled,
      endpointSelector: _selector(right: left == null),
      onPasswordGrant: allowGrant
          ? () => _togglePasswordGrant(
              peer,
              fromLeft: left != null,
              username: username,
            )
          : null,
      passwordGranted:
          other != null &&
          (_pendingPasswordGrant?.permits(browser.engine, other) ?? false),
      side: side,
      active: widget.active,
      focusOnActivate: left == null,
      cwd: browser.cwd.value,
      recentDirectories: browser.recentDirectories.toList(growable: false),
      loading: browser.loading.value,
      error: browser.error.value,
      onDismissError:
          browser.cwd.value.isNotEmpty && !browser.needsReconnect.value
          ? () => browser.error.value = null
          : null,
      entries: _remoteEntries(browser),
      onNavigate: browser.navigate,
      onPathSubmitted: (path) => browser.navigate(path, recordRecent: true),
      onUp: browser.up,
      onRefresh: browser.refreshDirectory,
      onMkdir: () => _mkdir(browser),
      onUpload: _localSelected ? _upload : null,
      onUploadDirectory: _localSelected ? _uploadDirectory : null,
      onOpen: (entry) => browser.enter(entry.name),
      onTransfer: (entries) => _transferFiles(
        entries,
        side,
        left != null
            ? _rightBrowser?.cwd.value ?? ''
            : peer?.browser.cwd.value ?? _local.cwd.value,
        peer: peer,
      ),
      onDrop: _dropFiles,
      onExternalDrop: left == null ? _uploadExternal : null,
      onRename: (entry) => _rename(entry, peer: endpoint),
      onMove: _moveFiles,
      onEditText: browser.engine is SmallTextFileAccess
          ? (entry) => unawaited(_editText(entry, local: false, peer: endpoint))
          : null,
      onEditPermissions: browser.engine is SftpPermissionsSource
          ? (entry) => unawaited(_editPermissions(entry, browser))
          : null,
      onDelete: (entries) => _delete(entries, peer: endpoint),
      showHidden: hidden.value,
      onShowHiddenChanged: (value) => hidden.value = value,
    );
  }

  Widget _endpointPane({required bool right, Widget Function()? local}) {
    final side = right ? FileBrowserSide.remote : FileBrowserSide.local;
    Widget content() {
      if (right ? _rightBrowser == null : _peer == null && !_localSelected) {
        return Center(
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              spacing: 10,
              children: [
                ?_selector(right: right, empty: true),
                Text(
                  '或从侧栏拖入 SSH 服务'.tr,
                  textAlign: TextAlign.center,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12,
                    color: shadcn.Theme.of(context).colorScheme.mutedForeground,
                  ),
                ),
              ],
            ),
          ),
        );
      }
      return Obx(
        () => right
            ? _remoteBrowser()
            : _peer == null
            ? local!()
            : _remoteBrowser(left: _peer),
      );
    }

    if (!_canChoosePeer || (right && !widget.session.isFileWorkspace)) {
      return content();
    }
    Host? dropped(HostTreeItem item) {
      if (item is! ServiceTerminalDrag ||
          !widget.active ||
          _connecting.containsKey(side)) {
        return null;
      }
      final host = Get.find<HostController>().byId(item.id);
      return host != null && _eligible(host, right: right) ? host : null;
    }

    return DragTarget<HostTreeItem>(
      key: ValueKey(right ? 'sftp-right-service-drop' : 'sftp-service-drop'),
      onWillAcceptWithDetails: (details) => dropped(details.data) != null,
      onAcceptWithDetails: (details) {
        if (dropped(details.data) case final host?) {
          unawaited(_selectPeer(host, right: right));
        }
      },
      builder: (context, candidates, rejected) => DecoratedBox(
        position: DecorationPosition.foreground,
        decoration: BoxDecoration(
          border: candidates.isEmpty
              ? null
              : Border.all(
                  color: shadcn.Theme.of(context).colorScheme.primary,
                  width: 2,
                ),
        ),
        child: content(),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final maxHeight = math.max(
          AppTheme.transferProgressCollapsedHeight,
          constraints.maxHeight - AppTheme.fileBrowserMinHeight,
        );
        final minHeight = math.min(
          AppTheme.transferProgressMinHeight,
          maxHeight,
        );
        final height = _expandedTransferHeight.clamp(minHeight, maxHeight);
        // 窗口缩小时只限制显示高度，保留用户选择的展开高度。
        if (_transferPane.value != height) _transferPane.size = height;
        final fileHeight = math.max(
          0.0,
          constraints.maxHeight -
              (_transferExpanded
                  ? height
                  : AppTheme.transferProgressCollapsedHeight),
        );
        if (_filePane.value != fileHeight) _filePane.size = fileHeight;
        return shadcn.ResizablePanel.vertical(
          key: const ValueKey('sftp-transfer-resizable'),
          // 边框由传输条绘制，折叠时分隔区域必须为零，避免命中拖动光标。
          dividerBuilder: (_) => const SizedBox.shrink(),
          draggerThickness: _transferExpanded ? null : 0,
          draggerBuilder: (_) => _transferExpanded
              ? const shadcn.VerticalResizableDragger(
                  key: ValueKey('sftp-transfer-resize-handle'),
                )
              : const SizedBox.shrink(),
          children: [
            shadcn.ResizablePane.controlled(
              controller: _filePane,
              minSize: math.min(
                AppTheme.fileBrowserMinHeight,
                math.max(
                  0,
                  constraints.maxHeight -
                      AppTheme.transferProgressCollapsedHeight,
                ),
              ),
              child: shadcn.ResizablePanel.horizontal(
                key: const ValueKey('sftp-panes-resizable'),
                dividerBuilder: (_) =>
                    Container(width: 1, color: AppTheme.border(context)),
                draggerBuilder: (_) => const shadcn.HorizontalResizableDragger(
                  key: ValueKey('sftp-panes-resize-handle'),
                ),
                children: [
                  shadcn.ResizablePane.controlled(
                    controller: _localPane,
                    minSize: math.min(
                      180.0,
                      math.max(0.0, (constraints.maxWidth - 8) / 2),
                    ),
                    child: _endpointPane(
                      right: false,
                      local: () => FileBrowserPane(
                        sessionId: widget.session.id,
                        rightId: _right?.host.id,
                        transferEnabled: _transferEnabled,
                        side: FileBrowserSide.local,
                        endpointSelector: _selector(),
                        serviceName: _canChoosePeer ? '本机'.tr : null,
                        active: widget.active,
                        roots: _local.roots.toList(growable: false),
                        recentDirectories:
                            _settings?.recentLocalDirectories ?? const [],
                        cwd: _local.cwd.value.isEmpty
                            ? _local.files.homeDirectory
                            : _local.cwd.value,
                        loading: _local.loading.value,
                        error: _local.error.value,
                        onDismissError:
                            _local.cwd.value.isNotEmpty &&
                                _local.permissionDeniedPath.value == null
                            ? () => _local.error.value = null
                            : null,
                        entries: _local.allEntries,
                        onNavigate: _navigateLocalDirectory,
                        onPathSubmitted: (path) =>
                            _navigateLocalDirectory(path, recordRecent: true),
                        onUp: _local.up,
                        onRefresh: () => _completeLocalNavigation(
                          _local,
                          _local.refreshDirectory(),
                        ),
                        onBrowse: _chooseLocalDirectory,
                        onMkdir: _mkdirLocal,
                        onAuthorize: _local.permissionDeniedPath.value == null
                            ? null
                            : () => _authorizeLocalDirectory(
                                _local,
                                _local.permissionDeniedPath.value!,
                                _local.navigationRevision,
                              ),
                        onOpen: (entry) => _navigateLocalDirectory(entry.path),
                        onTransfer: (entries) => _transferFiles(
                          entries,
                          FileBrowserSide.local,
                          _rightBrowser?.cwd.value ?? '',
                        ),
                        onDrop: _dropFiles,
                        onRename: (entry) => _rename(entry, local: true),
                        onMove: _local.files is LocalFileMover
                            ? _moveFiles
                            : null,
                        onEditText: _local.files is SmallTextFileAccess
                            ? (entry) =>
                                  unawaited(_editText(entry, local: true))
                            : null,
                        onDelete: (entry) => _delete(entry, local: true),
                        showHidden: _local.showHidden.value,
                        onShowHiddenChanged: (value) =>
                            _local.showHidden.value = value,
                      ),
                    ),
                  ),
                  shadcn.ResizablePane.controlled(
                    controller: _remotePane,
                    minSize: math.min(
                      180.0,
                      math.max(0.0, (constraints.maxWidth - 8) / 2),
                    ),
                    child: _endpointPane(right: true),
                  ),
                ],
              ),
            ),
            shadcn.ResizablePane.controlled(
              controller: _transferPane,
              minSize: minHeight,
              collapsedSize: AppTheme.transferProgressCollapsedHeight,
              onSizeChange: _resizeTransfer,
              onSizeChangeCancel: _resizeTransfer,
              child: _TransferStrip(
                sessionId: widget.session.id,
                expanded: _transferExpanded,
                onToggle: _toggleTransferExpanded,
                canRetry: _canRetryTransfer,
                onRetry: (tasks) => unawaited(_retryTransfers(tasks)),
              ),
            ),
          ],
        );
      },
    );
  }
}

class _FileConflictDialog extends StatefulWidget {
  const _FileConflictDialog({required this.name});

  final String name;

  @override
  State<_FileConflictDialog> createState() => _FileConflictDialogState();
}

class _FileConflictDialogState extends State<_FileConflictDialog> {
  bool _applyToRemaining = false;

  void _choose(DirectoryConflictAction action) =>
      AppNavigation.closeDialog<_FileConflictDecision>(
        result: (action: action, applyToRemaining: _applyToRemaining),
      );

  @override
  Widget build(BuildContext context) => AppDialog(
    maxWidth: AppTheme.fileConflictDialogMaxWidth,
    title: Text('覆盖「@name」？'.trParams({'name': widget.name})),
    content: DefaultTextStyle.merge(
      style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w400),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('目标目录已存在同名文件，是否覆盖？'.tr),
          const SizedBox(height: 12),
          shadcn.Checkbox(
            theme: const shadcn.CheckboxTheme(size: 14, gap: 8),
            state: _applyToRemaining
                ? shadcn.CheckboxState.checked
                : shadcn.CheckboxState.unchecked,
            onChanged: (state) => setState(
              () => _applyToRemaining = state == shadcn.CheckboxState.checked,
            ),
            trailing: Text(
              '后续文件采用相同操作'.tr,
              style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w400),
            ),
          ),
        ],
      ),
    ),
    actions: [
      shadcn.OutlineButton(
        onPressed: () => AppNavigation.closeDialog<_FileConflictDecision>(),
        child: Text('取消'.tr),
      ),
      shadcn.OutlineButton(
        onPressed: () => _choose(DirectoryConflictAction.skip),
        child: Text('跳过'.tr),
      ),
      shadcn.PrimaryButton(
        onPressed: () => _choose(DirectoryConflictAction.overwrite),
        child: Text('覆盖'.tr),
      ),
    ],
  );
}

/// 本会话的传输任务条，默认折叠。
class _TransferStrip extends StatelessWidget {
  const _TransferStrip({
    required this.sessionId,
    required this.expanded,
    required this.onToggle,
    required this.canRetry,
    required this.onRetry,
  });

  final String sessionId;
  final bool expanded;
  final VoidCallback onToggle;
  final bool Function(TransferTask) canRetry;
  final ValueChanged<List<TransferTask>> onRetry;

  @override
  Widget build(BuildContext context) {
    final controller = Get.find<TransferController>();
    final colors = shadcn.Theme.of(context).colorScheme;
    final style = TextStyle(fontSize: 11, color: colors.mutedForeground);
    Widget action(
      String label,
      AppIcons icon,
      VoidCallback onPressed, {
      Key? key,
      double size = 14,
    }) => AppIconButton.text(
      key: key,
      semanticLabel: label,
      tooltip: label,
      icon: AppIcon(icon, size: size),
      onPressed: onPressed,
    );
    Widget rate(double speed) => Text(
      '总速率 @speed'.trParams({'speed': formatTransferRate(speed)}),
      key: const ValueKey('sftp-total-transfer-rate'),
      overflow: TextOverflow.ellipsis,
      style: style,
    );

    final header = Obx(() {
      final group = controller.summaryOf(sessionId);
      final running = group.running.isNotEmpty;
      final failed = group.failed.length;
      final queued = group.queued;
      final retryable = [
        for (final task in group.failed)
          if (!task.retrying.value && canRetry(task)) task,
      ];
      final title = Row(
        children: [
          Flexible(
            flex: 2,
            child: Text(
              '传输进度 · @count 项 · @running 项进行中'.trParams({
                'count': '${group.count}',
                'running': '${group.running.length}',
              }),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: style,
            ),
          ),
          if (queued > 0) ...[
            const SizedBox(width: 8),
            Text(
              '排队 @count'.trParams({'count': '$queued'}),
              key: const ValueKey('sftp-transfer-queued-badge'),
              style: style,
            ),
          ],
          if (failed > 0) ...[
            const SizedBox(width: 8),
            _failureBadge(failed, colors.destructive),
          ],
          const SizedBox(width: 12),
          Flexible(
            child: running ? Obx(() => rate(group.bytesPerSecond)) : rate(0),
          ),
        ],
      );
      final actions = Row(
        children: [
          action(
            (expanded ? '折叠传输进度' : '展开传输进度').tr,
            expanded ? AppIcons.chevronDown : AppIcons.chevronUp,
            onToggle,
            size: 15,
          ),
          Expanded(
            child: MouseRegion(
              cursor: SystemMouseCursors.click,
              child: GestureDetector(
                key: const ValueKey('sftp-transfer-header-toggle'),
                behavior: HitTestBehavior.opaque,
                onTap: onToggle,
                child: SizedBox(height: double.infinity, child: title),
              ),
            ),
          ),
          if (retryable.isNotEmpty)
            action(
              '全部重试'.tr,
              AppIcons.rotateCw,
              () => onRetry(retryable),
              key: const ValueKey('sftp-transfer-retry-all'),
            ),
          if (running || queued > 0)
            action('全部取消'.tr, AppIcons.x, () {
              for (final task in controller.tasksOf(sessionId)) {
                if (task.status.value.active) {
                  unawaited(controller.cancel(task.id));
                }
              }
            }, key: const ValueKey('sftp-transfer-cancel-all')),
          action(
            '清除已完成'.tr,
            AppIcons.listX,
            () => controller.clearFinished(sessionId: sessionId),
            size: 15,
          ),
          const SizedBox(width: 12),
        ],
      );
      return Stack(
        children: [
          SizedBox(
            height: AppTheme.transferProgressCollapsedHeight - 1,
            child: actions,
          ),
          if (running || failed > 0)
            Positioned(
              left: 0,
              right: 0,
              bottom: 0,
              height: 2,
              child: IgnorePointer(
                child: running
                    ? Obx(() => _progress(colors, group.fraction))
                    : ColoredBox(
                        key: const ValueKey('sftp-transfer-failed-hairline'),
                        color: colors.destructive.withValues(alpha: 0.7),
                      ),
              ),
            ),
        ],
      );
    });
    return Container(
      key: const ValueKey('sftp-transfer-progress'),
      decoration: BoxDecoration(
        border: Border(top: BorderSide(color: AppTheme.border(context))),
      ),
      child: Column(
        children: [
          header,
          if (expanded)
            Expanded(
              child: Obx(() => _history(controller.tasksOf(sessionId), colors)),
            ),
        ],
      ),
    );
  }

  Widget _history(List<TransferTask> tasks, shadcn.ColorScheme colors) {
    if (tasks.isEmpty) {
      return Center(
        child: Text(
          '暂无传输任务'.tr,
          style: TextStyle(fontSize: 12, color: colors.mutedForeground),
        ),
      );
    }
    return ListView.builder(
      key: const ValueKey('sftp-transfer-list'),
      padding: EdgeInsets.zero,
      itemExtent: AppTheme.transferProgressRowHeight,
      itemCount: tasks.length,
      itemBuilder: (_, index) => _TransferRow(
        key: ValueKey('sftp-transfer-row-${tasks[index].id}'),
        task: tasks[index],
        canRetry: canRetry,
        onRetry: (task) => onRetry([task]),
      ),
    );
  }

  static Widget _progress(shadcn.ColorScheme colors, double? fraction) {
    if (fraction == null) return const SizedBox.shrink();
    return ColoredBox(
      color: colors.border.withValues(alpha: 0.4),
      child: Align(
        alignment: Alignment.centerLeft,
        child: FractionallySizedBox(
          key: const ValueKey('sftp-transfer-overall-progress'),
          widthFactor: fraction,
          child: ColoredBox(
            color: colors.primary,
            child: const SizedBox.expand(),
          ),
        ),
      ),
    );
  }

  static Widget _failureBadge(int count, Color color) => Container(
    key: const ValueKey('sftp-transfer-failed-badge'),
    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
    decoration: BoxDecoration(
      color: color.withValues(alpha: 0.12),
      border: Border.all(color: color.withValues(alpha: 0.4)),
      borderRadius: BorderRadius.circular(10),
    ),
    child: Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        AppIcon(AppIcons.circleAlert, size: 11, color: color),
        const SizedBox(width: 4),
        Text(
          '失败 @count'.trParams({'count': '$count'}),
          style: TextStyle(
            fontSize: 10,
            fontWeight: FontWeight.w600,
            color: color,
          ),
        ),
      ],
    ),
  );
}

class _TransferRow extends StatelessWidget {
  const _TransferRow({
    required this.task,
    required this.canRetry,
    required this.onRetry,
    super.key,
  });

  final TransferTask task;
  final bool Function(TransferTask) canRetry;
  final ValueChanged<TransferTask> onRetry;

  String _routeHint(SftpCopyRoute route) => switch (route) {
    SftpCopyRoute.directPush => '源服务通过 SFTP 推送到目标服务'.tr,
    SftpCopyRoute.directPull => '目标服务通过 SFTP 从源服务拉取'.tr,
    SftpCopyRoute.relayUnsupported => '当前环境或文件不支持直连，已通过 PagaShell 中转'.tr,
    SftpCopyRoute.relayUnreachable => '服务间 SSH 连接或认证失败，已通过 PagaShell 中转'.tr,
    SftpCopyRoute.relayInterrupted => '直连中断，已通过 PagaShell 续传'.tr,
    SftpCopyRoute.relayManual => '已手动选择 PagaShell 中转'.tr,
  };

  @override
  Widget build(BuildContext context) {
    final colors = shadcn.Theme.of(context).colorScheme;
    final controller = Get.find<TransferController>();
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
      child: Obx(() {
        final status = task.status.value;
        final icon = switch (status) {
          TransferStatus.queued || TransferStatus.running =>
            task.copy != null
                ? (task.toRight ? AppIcons.arrowRight : AppIcons.arrowLeft)
                : task.kind == TransferKind.upload
                ? AppIcons.upload
                : AppIcons.download,
          TransferStatus.done => AppIcons.circleCheck,
          TransferStatus.failed => AppIcons.circleAlert,
          TransferStatus.cancelled => AppIcons.circleX,
        };
        final color = switch (status) {
          TransferStatus.failed => colors.destructive,
          TransferStatus.done => StatusColors.ready,
          _ => colors.mutedForeground,
        };
        final labelStyle = TextStyle(fontSize: 11, color: color);
        final rawFailureReason = status == TransferStatus.failed
            ? task.error.value?.trim()
            : null;
        final failureReason = rawFailureReason == null
            ? null
            : AppTranslations.error(rawFailureReason);
        final failureMessage = failureReason == null || failureReason.isEmpty
            ? '传输未完成，请检查连接后重试'.tr
            : failureReason;
        final label = Obx(() {
          final total = task.total.value;
          return Text(
            switch (status) {
              TransferStatus.queued => '等待传输'.tr,
              TransferStatus.running ||
              TransferStatus.failed ||
              TransferStatus.cancelled when total <= 0 => '—',
              _ => formatFileSize(total),
            },
            key: ValueKey('sftp-transfer-label-${task.id}'),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: labelStyle,
          );
        });
        final content = Row(
          key: ValueKey('sftp-transfer-content-${task.id}'),
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            _TransferStatusAction(
              key: ValueKey('sftp-transfer-action-${task.id}'),
              icon: icon,
              color: color,
              hoverIcon: status.active ? AppIcons.x : AppIcons.rotateCw,
              loading: task.retrying.value,
              semanticLabel: switch (status) {
                TransferStatus.queued || TransferStatus.running => '停止传输'.tr,
                TransferStatus.failed => '重试传输'.tr,
                _ => '',
              },
              onPressed: switch (status) {
                TransferStatus.queued ||
                TransferStatus.running => () => controller.cancel(task.id),
                TransferStatus.failed
                    when !task.retrying.value && canRetry(task) =>
                  () => onRetry(task),
                _ => null,
              },
            ),
            const SizedBox(width: 6),
            SizedBox(
              key: ValueKey('sftp-transfer-name-${task.id}'),
              width: 140,
              child: Text(
                task.fileName,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: labelStyle.copyWith(
                  color: status == TransferStatus.running
                      ? colors.foreground
                      : color,
                ),
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: shadcn.ComponentTheme(
                data: shadcn.LinearProgressIndicatorTheme(
                  minHeight: 3,
                  color: status == TransferStatus.running
                      ? colors.primary
                      : color,
                  backgroundColor: status == TransferStatus.failed
                      ? color.withValues(alpha: 0.2)
                      : null,
                ),
                child: status == TransferStatus.done
                    ? shadcn.LinearProgressIndicator(
                        key: ValueKey('sftp-transfer-progress-${task.id}'),
                        value: 1,
                      )
                    : Obx(
                        () => shadcn.LinearProgressIndicator(
                          key: ValueKey('sftp-transfer-progress-${task.id}'),
                          value: status == TransferStatus.running
                              ? task.fraction
                              : (task.fraction ?? 0),
                        ),
                      ),
              ),
            ),
            const SizedBox(width: 8),
            ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 220),
              child: label,
            ),
          ],
        );
        final copy = task.copy;
        final route = copy == null ? null : task.route.value;
        final direct =
            route == SftpCopyRoute.directPush ||
            route == SftpCopyRoute.directPull;
        final remote = task.rightService?.name;
        final showServices = copy != null || remote != null;
        final source = copy?.sourceName ?? (task.toRight ? '本机'.tr : remote);
        final destination =
            copy?.destinationName ?? (task.toRight ? remote : '本机'.tr);
        Widget detailWidget(double maxWidth) {
          Widget buildDetail(String text) => ConstrainedBox(
            constraints: BoxConstraints(maxWidth: maxWidth),
            child: shadcn.Tooltip(
              tooltip: (context) =>
                  AppTheme.tooltip(context, child: Text(text)),
              child: Text(
                text,
                key: ValueKey('sftp-transfer-detail-${task.id}'),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                textAlign: TextAlign.right,
                style: TextStyle(fontSize: 10, color: colors.mutedForeground),
              ),
            ),
          );
          if (status == TransferStatus.cancelled) {
            return buildDetail('已取消'.tr);
          }
          if (status != TransferStatus.running) return const SizedBox.shrink();
          return Obx(() {
            String? detail;
            if (task.copy != null && task.recovery.value != null) {
              final recovery = task.recovery.value!;
              final label = '正在恢复中转（@attempt/@max）'.trParams({
                'attempt': recovery.attempt.toString(),
                'max': TransferController.maxRecoveryAttempts.toString(),
              });
              final reason = switch (recovery.cause) {
                SftpCopyInterruption.source => '源端连接断开'.tr,
                SftpCopyInterruption.destination => '目标端连接断开'.tr,
                SftpCopyInterruption.both => '两端连接断开'.tr,
                SftpCopyInterruption.channel => '文件通道中断'.tr,
                SftpCopyInterruption.timeout => '等待响应超时'.tr,
                SftpCopyInterruption.targetUnconfirmed => '目标端写入待确认'.tr,
                SftpCopyInterruption.unknown => null,
              };
              detail = reason == null ? label : '$label · $reason';
            } else if (task.verifyingResume.value) {
              final check = task.verification.value;
              final label = '正在校验断点'.tr;
              if (check == null || check.total <= 0) {
                detail = label;
              } else {
                final percent = check.transferred * 100 ~/ check.total;
                detail =
                    '$label $percent% · ${formatFileSize(check.transferred)} / ${formatFileSize(check.total)}';
              }
            } else {
              final total = task.total.value;
              final transferred = task.transferred.value;
              final speed = task.bytesPerSecond.value;
              final fraction = task.fraction;
              final percent = fraction == null
                  ? null
                  : (fraction * 100).round();
              final eta = formatTransferEta(total - transferred, speed);
              final parts = [
                if (percent != null)
                  '${formatFileSize(transferred)} / ${formatFileSize(total)} ($percent%)',
                if (speed.isFinite && speed > 0) formatTransferRate(speed),
                if (eta != null) '剩余 @eta'.trParams({'eta': eta}),
              ];
              detail = parts.isEmpty ? null : parts.join(' · ');
            }
            if (detail == null) return const SizedBox.shrink();
            return buildDetail(detail);
          });
        }

        final pathWidget = Obx(() {
          final path = showServices
              ? '$source → $destination · ${task.currentPath.value}'
              : task.currentPath.value;
          final pathDetail = showServices
              ? '$source  ${task.sourcePath}\n$destination  ${task.destinationPath}'
              : path;
          return shadcn.Tooltip(
            tooltip: (context) =>
                AppTheme.tooltip(context, child: Text(pathDetail)),
            child: Text(
              path,
              key: ValueKey('sftp-transfer-path-${task.id}'),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 10, color: colors.mutedForeground),
            ),
          );
        });
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SizedBox(height: 26, child: content),
            const SizedBox(height: 2),
            Padding(
              padding: const EdgeInsets.only(left: 32),
              child: SizedBox(
                height: 14,
                child: LayoutBuilder(
                  builder: (context, constraints) {
                    final gap = math.min(8.0, constraints.maxWidth);
                    final trailingWidth = math.min(
                      220.0,
                      math.max(0.0, (constraints.maxWidth - gap) / 2),
                    );
                    return Row(
                      children: [
                        if (route != null) ...[
                          ConstrainedBox(
                            constraints: BoxConstraints(
                              maxWidth: constraints.maxWidth * .32,
                            ),
                            child: shadcn.Tooltip(
                              tooltip: (context) => AppTheme.tooltip(
                                context,
                                child: Text(_routeHint(route)),
                              ),
                              child: Text(
                                (direct ? '直连' : 'PagaShell 中转').tr,
                                key: ValueKey('sftp-transfer-route-${task.id}'),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 10,
                                  fontWeight: FontWeight.w600,
                                  color: direct
                                      ? StatusColors.ready
                                      : colors.mutedForeground,
                                ),
                              ),
                            ),
                          ),
                          SizedBox(width: gap),
                        ],
                        Expanded(child: pathWidget),
                        if (status == TransferStatus.failed) ...[
                          SizedBox(width: gap),
                          ConstrainedBox(
                            constraints: BoxConstraints(
                              maxWidth: trailingWidth,
                            ),
                            child: shadcn.Tooltip(
                              tooltip: (context) => AppTheme.tooltip(
                                context,
                                child: Text(failureMessage),
                              ),
                              child: Text(
                                failureMessage,
                                key: ValueKey('sftp-transfer-error-${task.id}'),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                textAlign: TextAlign.right,
                                style: TextStyle(
                                  fontSize: 10,
                                  color: colors.destructive,
                                ),
                              ),
                            ),
                          ),
                        ] else if (status == TransferStatus.cancelled ||
                            status == TransferStatus.running) ...[
                          SizedBox(width: gap),
                          detailWidget((constraints.maxWidth - gap) * 0.7),
                        ],
                      ],
                    );
                  },
                ),
              ),
            ),
          ],
        );
      }),
    );
  }
}

class _TransferStatusAction extends StatefulWidget {
  const _TransferStatusAction({
    required this.icon,
    required this.hoverIcon,
    required this.color,
    required this.semanticLabel,
    required this.onPressed,
    this.loading = false,
    super.key,
  });

  final AppIcons icon;
  final AppIcons hoverIcon;
  final Color color;
  final String semanticLabel;
  final VoidCallback? onPressed;
  final bool loading;

  @override
  State<_TransferStatusAction> createState() => _TransferStatusActionState();
}

class _TransferStatusActionState extends State<_TransferStatusAction> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) => MouseRegion(
    onEnter: (_) => setState(() => _hovered = true),
    onExit: (_) => setState(() => _hovered = false),
    child: SizedBox(
      width: 26,
      height: 26,
      child: widget.loading
          ? const Center(
              child: SizedBox(
                width: 13,
                height: 13,
                child: shadcn.CircularProgressIndicator(strokeWidth: 1.8),
              ),
            )
          : widget.onPressed == null
          ? Center(child: AppIcon(widget.icon, size: 13, color: widget.color))
          : AppIconButton.text(
              semanticLabel: widget.semanticLabel,
              tooltip: widget.semanticLabel,
              icon: AppIcon(
                _hovered ? widget.hoverIcon : widget.icon,
                size: 13,
                color: widget.color,
              ),
              onPressed: widget.onPressed,
            ),
    ),
  );
}

String formatTransferRate(double bytesPerSecond) =>
    '${formatFileSize(bytesPerSecond.isFinite ? bytesPerSecond.clamp(0, double.infinity).round() : 0)}/s';

String? formatTransferEta(int remainingBytes, double bytesPerSecond) {
  if (remainingBytes <= 0 || !bytesPerSecond.isFinite || bytesPerSecond < 1) {
    return null;
  }
  final seconds = (remainingBytes / bytesPerSecond).ceil();
  if (seconds < 60) return '${seconds}s';
  if (seconds < 3600) {
    final minutes = seconds ~/ 60;
    final rem = seconds % 60;
    return rem == 0 ? '${minutes}m' : '${minutes}m ${rem}s';
  }
  final hours = seconds ~/ 3600;
  final minutes = (seconds % 3600) ~/ 60;
  return minutes == 0 ? '${hours}h' : '${hours}h ${minutes}m';
}

Future<String?> _promptName(
  BuildContext context, {
  required String title,
  String initial = '',
  Future<String?> Function(String name)? onCommit,
}) {
  return AppNavigation.dialog<String>(
    _NameDialog(title: title, initial: initial, onCommit: onCommit),
  );
}

class _NameDialog extends StatefulWidget {
  const _NameDialog({
    required this.title,
    required this.initial,
    this.onCommit,
  });

  final String title;
  final String initial;

  /// Returns a translation key on failure so the name can be corrected.
  final Future<String?> Function(String name)? onCommit;

  @override
  State<_NameDialog> createState() => _NameDialogState();
}

class _NameDialogState extends State<_NameDialog> {
  final _formKey = GlobalKey<FormState>();
  late final TextEditingController _controller = TextEditingController(
    text: widget.initial,
  );
  bool _saving = false;
  String? _error;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_saving || !_formKey.currentState!.validate()) return;
    final name = _controller.text.trim();
    if (widget.onCommit case final commit?) {
      setState(() {
        _saving = true;
        _error = null;
      });
      final error = await commit(name);
      if (!mounted || ModalRoute.of(context)?.isCurrent != true) return;
      if (error != null) {
        setState(() {
          _saving = false;
          _error = error;
        });
        return;
      }
    }
    AppNavigation.closeDialog(result: name);
  }

  @override
  Widget build(BuildContext context) {
    return AppDialog(
      title: Text(widget.title.tr),
      maxWidth: AppTheme.folderDialogMaxWidth,
      content: Form(
        key: _formKey,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            AppTextFormField(
              controller: _controller,
              autofocus: true,
              enabled: !_saving,
              smartPunctuation: false,
              autovalidateMode: AutovalidateMode.onUserInteraction,
              decoration: AppInputDecoration(labelText: '名称'.tr),
              validator: (value) =>
                  (value ?? '').trim().isEmpty ? '必填'.tr : null,
              onFieldSubmitted: (_) => _submit(),
            ),
          ],
        ),
      ),
      feedback: _error == null
          ? null
          : Text(
              _error!.tr,
              style: TextStyle(
                color: shadcn.Theme.of(context).colorScheme.destructive,
              ),
            ),
      actions: [
        shadcn.OutlineButton(
          onPressed: _saving ? null : () => AppNavigation.closeDialog<void>(),
          child: Text('取消'.tr),
        ),
        shadcn.PrimaryButton(
          onPressed: _saving ? null : _submit,
          child: Text('确定'.tr),
        ),
      ],
    );
  }
}
