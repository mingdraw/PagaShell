import 'dart:async';
import 'dart:collection';
import 'dart:math' show max;

import 'package:collection/collection.dart' show QueueList;
import 'package:get/get.dart';
import 'package:path/path.dart' as p;

import '../../domain/repositories/local_file_repository.dart';
import '../../domain/ssh/pagalink.dart';
import '../../domain/ssh/ssh_engine.dart';
import 'directory_transfer.dart';
import 'transfer_limiter.dart';

enum TransferKind { upload, download, remoteCopy }

/// 可切换的右栏需要按任务保留服务身份，标签 ID 只用于任务分组和关闭。
typedef TransferService = ({String id, String name});

typedef CopyRecovery = Future<void> Function(
  TransferTask task,
  SftpCopyInterruption cause,
  SshEngineSession peer,
  SshEngineSession right,
);

/// 服务切换后，队列仍然持有入队时的两端和方向。
class const RemoteCopy({
  required final String peerId,
  required final String peerName,
  required final String ownerName,
  required final String peerPath,
  required final bool fromPeer,
  final bool relayOnly = false,
  final PagaLinkPath pagaLink = PagaLinkPath.ordinary,
  final bool? publishReplace,
}) {
  bool get staged => publishReplace != null;
  String get peerScope => TransferController.serviceScope(peerId);
  String get sourceName => fromPeer ? peerName : ownerName;
  String get destinationName => fromPeer ? ownerName : peerName;
}

/// 移动和编辑检查传输两端。本地文件跨会话共享，远程路径按会话隔离。
/// 上传和服务间复制共用远程接收端索引。
enum TransferPath {
  local(true),
  remote(false),
  _peer(false),
  uploadTarget(false, TransferKind.upload),
  downloadTarget(true, TransferKind.download);

  const TransferPath(this._local, [this._kind]);
  final bool _local;
  final TransferKind? _kind;

  String? _scope(String id) => _local ? null : id;
  bool _includes(TransferTask task) => switch (this) {
    local => task.copy == null,
    _peer => task.copy != null,
    uploadTarget => task.kind != TransferKind.download,
    _ => _kind == null || task.kind == _kind,
  };
  String? _taskScope(TransferTask task) => switch (this) {
    local || downloadTarget => null,
    _peer => task.copy!.peerScope,
    uploadTarget => task.destinationScope,
    remote => task.remoteScope,
  };
  String _path(TransferTask task) => switch (this) {
    local || downloadTarget => task.localPath,
    _peer => task.copy!.peerPath,
    uploadTarget => task.destinationPath,
    remote => task.remotePath,
  };
  p.Context _style(TransferTask task) => switch (this) {
    local => p.context,
    downloadTarget => task._paths,
    _ => p.posix,
  };
}

class _PathIndex {
  final exact = <(String?, int), List<TransferTask>>{};
  final children = <(String?, int), List<List<TransferTask>>>{};
  final unindexed = <TransferTask>[];
  bool hasDirectories = false;
  int directoryScans = 0;
  int _indexed = 0, _grouped = 0;

  // 控制器只在队首追加，其他变更都会使索引失效。只在查目录时补齐子树，
  // 即使之前移动过目录，普通文件入队也不用逐层添加父路径。
  void sync(TransferPath side, List<TransferTask> tasks, bool directory) {
    final length = tasks.length;
    final added = length - _indexed;
    final group = directory ? length - _grouped : 0;
    (String?, p.Context, String)? previous;
    late List<TransferTask> siblings;
    for (var i = max(added, group) - 1; i >= 0; i--) {
      final task = tasks[i];
      if (!side._includes(task)) continue;
      // 失败任务可重试，完成或取消的任务不会再启动。
      if (task.status.value.finished && task._retrying?.value != true) continue;
      final path = side._path(task);
      if (_needsScan(path)) {
        if (i < added) unindexed.add(task);
        continue;
      }
      final scope = side._taskScope(task);
      final paths = side._style(task);
      if (i < added) {
        (exact[(scope, paths.hash(path))] ??= []).add(task);
        if (task.isDirectory) hasDirectories = true;
      }
      if (i < group) {
        // 批量传输的同级项共用一组，各层父目录只保留一次引用。
        final parent = _parent(paths, path);
        final key = (scope, paths, parent);
        if (key != previous) {
          previous = key;
          siblings = [];
          for (final hash in _ancestorHashes(paths, parent)) {
            (children[(scope, hash)] ??= []).add(siblings);
          }
        }
        siblings.add(task);
      }
    }
    _indexed = length;
    if (directory) _grouped = length;
  }
}

// path 对含 .. 分量的路径比较和哈希可能不一致，保留原始路径逐条核对。
final _parentSegment = RegExp(r'(^|[/\\])\.\.([/\\]|$)');
final _separator = RegExp(r'[/\\]');
bool _needsScan(String path) =>
    (path.contains('..') && _parentSegment.hasMatch(path)) ||
    // 限制极深路径的父级索引开销，不截断路径或忽略冲突。
    (path.length > 64 && _separator.allMatches(path).skip(32).isNotEmpty);

String _parent(p.Context paths, String path) =>
    paths.dirname(paths.normalize(paths.absolute(path)));

Iterable<int> _ancestorHashes(p.Context paths, String current) sync* {
  while (true) {
    yield paths.hash(current);
    final parent = paths.dirname(current);
    if (parent == current) return;
    current = parent;
  }
}

enum TransferStatus {
  queued,
  running,
  done,
  failed,
  cancelled;

  bool get active => this == queued || this == running;
  bool get finished => this == done || this == cancelled;
}

typedef TransferSourceAccess = Future<Future<void> Function()> Function();

// 本地下载目录由所有标签共享。不同 SSH 会话的同名远程文件互不影响。
typedef _FileTarget = ({String? remoteSession, String path});

class _TransferRequest {
  _TransferRequest(
    this.task,
    this.engine,
    this.acquireSource,
    this.directory,
    this.peer,
    this.recover,
  );
  final TransferTask task;
  SshEngineSession engine;
  SshEngineSession? peer;
  final CopyRecovery? recover;
  late final checkpoint = task.copy == null
      ? null
      : SftpCopyCheckpoint(publishReplace: task.copy!.publishReplace);
  int recoveryAttempts = 0;
  SshEngineSession? get source => task.toRight ? peer : engine;
  SshEngineSession? get destination => task.toRight ? engine : peer;
  final TransferSourceAccess? acquireSource;
  final ({
    DirectoryTransferState state,
    LocalFileRepository? files,
    DirectoryConflictResolver? onConflict,
    DirectoryAccessRequest? authorize,
  })?
  directory;
  bool needsInitialAccess = false;
  Future<void>? Function()? stop;
  Future<void> Function()? releaseSource;
  _TransferAcquisition? retry;

  Timer? _timer;
  SftpTransferProgress? _pending;

  void progress(SftpTransferProgress event) {
    if (_timer != null) {
      _pending = event;
      return;
    }
    _timer = Timer(TransferController.progressInterval, () {
      _timer = null;
      final next = _pending;
      _pending = null;
      if (next != null) progress(next);
    });
    _apply(event);
  }

  void endProgress({bool flush = true}) {
    _timer?.cancel();
    _timer = null;
    final next = _pending;
    _pending = null;
    if (flush && next != null) _apply(next);
  }

  void _apply(SftpTransferProgress event) {
    task.transferred.value = event.transferred;
    task.total.value = event.total;
  }

  Future<void> release() async {
    final callback = releaseSource;
    releaseSource = null;
    if (callback != null) await callback();
  }
}

class _TransferAcquisition {
  final done = Completer<void>();
  bool cancelled = false;
}

/// 单个传输任务。进度/状态字段为响应式，UI 可直接在 Obx 中绑定。
class TransferTask {
  TransferTask({
    required this.id,
    required this.sessionId,
    required this.kind,
    required this.fileName,
    required this.remotePath,
    this.localPath = '',
    this.copy,
    this.rightService,
    String? remoteScope,
    this.isDirectory = false,
  }) : remoteScope = rightService == null
           ? remoteScope ?? sessionId
           : TransferController.serviceScope(rightService.id),
       assert((kind == TransferKind.remoteCopy) == (copy != null));

  final String id;
  final String sessionId;
  final TransferKind kind;
  final String fileName;
  final String remotePath;
  final String localPath;
  final RemoteCopy? copy;
  final TransferService? rightService;
  final String remoteScope;
  bool get toRight => copy?.fromPeer ?? kind == TransferKind.upload;
  String get sourcePath => toRight ? copy?.peerPath ?? localPath : remotePath;
  String get destinationPath =>
      toRight ? remotePath : copy?.peerPath ?? localPath;
  String? get destinationScope => toRight ? remoteScope : copy?.peerScope;
  String? get sourceScope => toRight ? copy?.peerScope : remoteScope;
  late final Rxn<SftpCopyRoute> route = Rxn<SftpCopyRoute>();
  late final recovery = Rxn<({int attempt, SftpCopyInterruption cause})>();
  final bool isDirectory;
  final Rx<TransferStatus> status = TransferStatus.running.obs;

  // 排队期间可能只显示计数，等到传输开始或展开任务行再分配各字段的通知流。
  late final RxString currentPath = sourcePath.obs;
  late final RxInt transferred = 0.obs;
  late final RxInt total = 0.obs;
  RxDouble? _bytesPerSecond;
  RxDouble get bytesPerSecond => _bytesPerSecond ??= 0.0.obs;
  late final RxnString error = RxnString();
  RxBool? _retrying, _verifyingResume;
  RxBool get retrying => _retrying ??= false.obs;
  RxBool get verifyingResume => _verifyingResume ??= false.obs;
  Rxn<SftpTransferProgress>? _verification;
  Rxn<SftpTransferProgress> get verification =>
      _verification ??= Rxn<SftpTransferProgress>();

  bool get connectionInterrupted {
    final reason = error.value;
    return reason == SshEngineException.connectionClosedMessage ||
        reason == SftpCopyInterruption.targetUnconfirmed.message ||
        (copy != null &&
            SftpCopyInterruption.values.any((c) => c.message == reason));
  }

  // 只有由控制器新提交、且引擎尚未打开的任务确定没有进度。
  bool _waitingForFirstOpen = false;
  bool _didTransfer = false;

  /// 成功写入至少一个文件或目录；目录任务全部跳过时为 false。
  bool get didTransfer => _didTransfer;

  static final _drive = RegExp(r'^[a-zA-Z]:[/\\]');
  p.Context get _paths =>
      kind == TransferKind.download &&
          (_drive.hasMatch(localPath) || localPath.startsWith(r'\\'))
      ? p.windows
      : p.posix;

  late final _FileTarget? _target = isDirectory ? null : _fileTarget();

  _FileTarget _fileTarget() {
    final paths = _paths;
    final path = paths.normalize(paths.absolute(destinationPath));
    return (
      remoteSession: destinationScope,
      path: paths == p.windows ? path.toLowerCase() : path,
    );
  }

  /// 完成比例（0~1）；大小未知时为 null（UI 显示不定进度条）。
  double? get fraction => total.value <= 0
      ? null
      : (transferred.value / total.value).clamp(0.0, 1.0).toDouble();
}

/// 传输条只需要总数和可能继续变化的任务，完整历史仍由 tasks 管理。
class _TransferGroup {
  int count = 0;
  // 同一帧可能有多项交错结束，双向链表可一次遍历移除，无需逐项平移。
  final pending = DoubleLinkedQueue<TransferTask>();

  void add(TransferTask task) {
    count++;
    if (!task.status.value.finished) pending.addFirst(task);
  }
}

class TransferSummary {
  TransferSummary._(_TransferGroup? group) : count = group?.count ?? 0 {
    // 一次遍历统计并摘除终态任务。失败项可重试，保留原有顺序。
    group?.pending.removeWhere((task) {
      switch (task.status.value) {
        case TransferStatus.running:
          running.add(task);
        case TransferStatus.queued:
          _queued++;
          // 尚未首次打开的文件没有进度，等开始传输时再由 running 订阅。
          if (!task._waitingForFirstOpen) _resuming.add(task);
        case TransferStatus.failed:
          failed.add(task);
        case TransferStatus.done || TransferStatus.cancelled:
          return true;
      }
      return false;
    });
  }

  final int count;
  final running = <TransferTask>[];
  final failed = <TransferTask>[];
  final _resuming = <TransferTask>[];
  int _queued = 0;
  int get queued => _queued;

  // 速率和字节只由各自的控件订阅，排队任务开始上报进度时无需重建标题。
  double get bytesPerSecond =>
      running.fold(0.0, (sum, task) => sum + task.bytesPerSecond.value);

  double? get fraction {
    if (running.isEmpty) return null;
    var total = 0, transferred = 0;
    // 等待续传的任务可能已有进度，未知文件大小不参与计算。
    for (final task in running.followedBy(_resuming)) {
      final size = task.total.value;
      if (size <= 0) continue;
      total += size;
      transferred += task.transferred.value.clamp(0, size);
    }
    return total > 0 ? (transferred / total).clamp(0.0, 1.0) : null;
  }
}

/// 保持最新任务在前，批量入队时无需逐次搬移整份历史。
class _TransferList extends RxList<TransferTask> {
  _TransferList() {
    value = QueueList<TransferTask>();
  }

  void prepend(TransferTask task, TransferTask? previous) {
    // 删除和插入一起通知，列表、统计和路径索引只刷新一次。
    if (previous != null) {
      final rows = value;
      if (identical(rows.first, previous)) {
        rows[0] = task;
        refresh();
        return;
      }
      // 同一批文件再次提交时，最先要替换的记录通常在队尾。
      rows.removeAt(rows.lastIndexOf(previous));
    }
    insert(0, task);
  }

  @override
  void insert(int index, TransferTask element) {
    final rows = value;
    if (index == 0 && rows is QueueList<TransferTask>) {
      rows.addFirst(element);
    } else {
      rows.insert(index, element);
    }
    refresh();
  }
}

/// 传输队列控制器：发起上传/下载、跟踪进度、取消与清理。
///
/// 引擎会话由调用方（SFTP 面板）传入，本控制器无静态依赖。
class TransferController extends GetxController {
  TransferController({
    Duration Function()? elapsed,
    this.maxConcurrentFiles = 3,
  }) : assert(maxConcurrentFiles > 0),
       _elapsed = elapsed ?? _monotonicClock() {
    _tasksChanged = tasks.listen((rows) {
      final added = _inserting;
      _inserting = null;
      if (added != null && identical(rows.firstOrNull, added)) {
        _record(added);
      } else {
        _paths.clear();
        _groups.clear();
        _files.clear();
        _directories.clear();
        _hasCopies = false;
        rows.reversed.forEach(_record);
      }
    });
  }

  static Duration Function() _monotonicClock() {
    final clock = Stopwatch()..start();
    return () => clock.elapsed;
  }

  final Duration Function() _elapsed;
  final int maxConcurrentFiles;
  static const _rateWindow = Duration(seconds: 3);

  /// 进度写入 Rx 的最小间隔。引擎每 512KB 上报一次，高吞吐时可达每秒数百次，
  /// 逐条写入会让绑定进度的 Obx 跟着重建；首个事件立即生效，之后合并到该间隔。
  static const progressInterval = Duration(milliseconds: 200);
  static const maxRetainedFinishedPerSession = 500;
  static const _recoveryDelays = [
    Duration(seconds: 1),
    Duration(seconds: 3),
    Duration(seconds: 8),
  ];
  static int get maxRecoveryAttempts => _recoveryDelays.length;
  final Map<TransferTask, ListQueue<({Duration time, int bytes})>>
  _rateSamples = {};
  Timer? _rateTimer;

  /// 全部传输任务，新任务在前。
  final _tasks = _TransferList();
  RxList<TransferTask> get tasks => _tasks;
  late final StreamSubscription<List<TransferTask>> _tasksChanged;
  TransferTask? _inserting;
  final _paths = <TransferPath, _PathIndex>{};
  final _groups = <String, _TransferGroup>{};
  final _files = <_FileTarget, TransferTask>{};
  final _directories = <TransferTask>[];
  // 清空已取消的记录也不能提前放行同一文件的下一次写入。
  final _closingFiles = <_FileTarget, Future<void>>{};

  final Map<String, _TransferRequest> _requests = {};
  final Map<String, Future<void>> _cleanup = {};
  final Set<String> _disconnectedSessions = {};
  final _disconnectedPeers = <(String, String)>{};
  final Map<String, TransferLimiter> _limiters = {};
  final _serviceScopes = <String, String>{};
  final _serviceLimiters = <String, TransferLimiter>{};
  bool _hasCopies = false;
  final Map<String, Completer<void>> _pendingInitialAccess = {};
  final Map<String, _TransferAcquisition> _acquiring = {};
  final Set<String> _closingSessions = {};
  bool _disposed = false;
  int _nextId = 1;

  TransferLimiter _limiter(String sessionId) => _limiters.putIfAbsent(
    sessionId,
    () => TransferLimiter(maxConcurrentFiles),
  );

  TransferLimiter _serviceLimiter(String scope) => _serviceLimiters.putIfAbsent(
    scope,
    () => TransferLimiter(maxConcurrentFiles),
  );

  static String serviceScope(String hostId) => 'ssh:$hostId';

  /// 同一保存服务可能同时出现在自己的右栏和其他标签的左栏。
  void registerService(String sessionId, String hostId) {
    _serviceScopes[sessionId] = serviceScope(hostId);
  }

  // 先读取响应式列表，空历史也能订阅首项。关闭控制器后分组已清空，
  // 尚在进行的连接清理仍以实际列表为准。
  bool _hasTasks(String sessionId) =>
      tasks.isNotEmpty && (_disposed || _groups.containsKey(sessionId));

  /// 某会话的任务（新任务在前，供面板传输条展示）。
  List<TransferTask> tasksOf(String sessionId) => _hasTasks(sessionId)
      ? tasks.where((t) => t.sessionId == sessionId).toList()
      : [];

  void _record(TransferTask task) {
    _hasCopies |= task.copy != null;
    (_groups[task.sessionId] ??= _TransferGroup()).add(task);
    if (task._target case final target?) {
      _files[target] = task;
    } else {
      _directories.add(task);
    }
  }

  /// 订阅队列增删，状态变化时只重算本会话尚未结束的任务。
  TransferSummary summaryOf(String sessionId) =>
      TransferSummary._(tasks.isEmpty ? null : _groups[sessionId]);

  double totalBytesPerSecond(String sessionId) =>
      summaryOf(sessionId).bytesPerSecond;

  void _sampleRates() {
    final now = _elapsed();
    // 速率通知可能同步取消任务，只复制正在采样的任务引用。
    for (final task in _rateSamples.keys.toList()) {
      final samples = _rateSamples[task];
      if (samples == null || task.status.value != TransferStatus.running) {
        continue;
      }
      final transferred = task.transferred.value;
      if (now <= samples.last.time) continue;
      samples.add((time: now, bytes: transferred));
      // 保留窗口起点，平滑分块进度上报之间的短暂空档。
      final cutoff = now - _rateWindow;
      while (samples.length > 1 && samples.elementAt(1).time <= cutoff) {
        samples.removeFirst();
      }
      final previous = samples.first;
      final microseconds = (now - previous.time).inMicroseconds;
      if (microseconds <= 0) continue;
      final delta = (transferred - previous.bytes).clamp(0, transferred);
      task.bytesPerSecond.value =
          delta * Duration.microsecondsPerSecond / microseconds;
    }
  }

  void _onProgress(_TransferRequest request, SftpTransferProgress progress) {
    final task = request.task;
    // Rust 已对校验事件节流，不能让它们覆盖待提交的传输进度或参与测速。
    if (progress.route case final route?) task.route.value = route;
    if (progress.currentPath case final path?) task.currentPath.value = path;
    if (progress.verifying) {
      task.verification.value = progress;
      task.verifyingResume.value = true;
      return;
    }
    final verified = task.verifyingResume.value;
    if (verified) {
      task.verifyingResume.value = false;
      task._verification?.value = null;
    }
    final restartRate = verified && !task.isDirectory && request._timer == null;
    request.progress(progress);
    if (restartRate) _startRate(task);
  }

  void _finishRate(TransferTask task) {
    task._verifyingResume?.value = false;
    task._verification?.value = null;
    task._bytesPerSecond?.value = 0;
    _rateSamples.remove(task);
    if (_rateSamples.isEmpty) {
      _rateTimer?.cancel();
      _rateTimer = null;
    }
  }

  TransferTask startDownload({
    required String sessionId,
    TransferService? rightService,
    required SshEngineSession engineSession,
    required String remotePath,
    required String localPath,
    bool isDirectory = false,
    LocalFileRepository? localFiles,
    DirectoryConflictResolver? onConflict,
    DirectoryAccessRequest? authorizeLocalDirectory,
  }) => _start(
    sessionId: sessionId,
    rightService: rightService,
    engineSession: engineSession,
    kind: TransferKind.download,
    remotePath: remotePath,
    localPath: localPath,
    isDirectory: isDirectory,
    localFiles: localFiles,
    onConflict: onConflict,
    authorizeLocalDirectory: authorizeLocalDirectory,
  );

  TransferTask startUpload({
    required String sessionId,
    TransferService? rightService,
    required SshEngineSession engineSession,
    required String localPath,
    required String remotePath,
    Future<void> Function()? releaseSource,
    TransferSourceAccess? acquireSource,
    bool isDirectory = false,
    LocalFileRepository? localFiles,
    DirectoryConflictResolver? onConflict,
    DirectoryAccessRequest? authorizeLocalDirectory,
  }) => _start(
    sessionId: sessionId,
    rightService: rightService,
    engineSession: engineSession,
    kind: TransferKind.upload,
    localPath: localPath,
    remotePath: remotePath,
    releaseSource: releaseSource,
    acquireSource: acquireSource,
    isDirectory: isDirectory,
    localFiles: localFiles,
    onConflict: onConflict,
    authorizeLocalDirectory: authorizeLocalDirectory,
  );

  TransferTask startRemoteCopy({
    required String sessionId,
    TransferService? rightService,
    required SshEngineSession engineSession,
    required SshEngineSession peerSession,
    required RemoteCopy copy,
    CopyRecovery? recover,
    SftpPasswordGrant? passwordGrant,
    required String remotePath,
    bool isDirectory = false,
    DirectoryConflictResolver? onConflict,
  }) => _start(
    sessionId: sessionId,
    rightService: rightService,
    engineSession: engineSession,
    peerSession: peerSession,
    kind: TransferKind.remoteCopy,
    copy: copy,
    recover: copy.staged ? null : recover,
    passwordGrant: copy.relayOnly ? null : passwordGrant,
    remotePath: remotePath,
    isDirectory: isDirectory,
    onConflict: onConflict,
  );

  TransferTask _start({
    required String sessionId,
    required TransferService? rightService,
    required SshEngineSession engineSession,
    required TransferKind kind,
    String localPath = '',
    RemoteCopy? copy,
    CopyRecovery? recover,
    SshEngineSession? peerSession,
    SftpPasswordGrant? passwordGrant,
    required String remotePath,
    required bool isDirectory,
    LocalFileRepository? localFiles,
    DirectoryConflictResolver? onConflict,
    DirectoryAccessRequest? authorizeLocalDirectory,
    Future<void> Function()? releaseSource,
    TransferSourceAccess? acquireSource,
  }) {
    final task = TransferTask(
      id: 'tx-${_nextId++}',
      sessionId: sessionId,
      kind: kind,
      fileName: copy != null
          ? p.posix.basename(copy.fromPeer ? copy.peerPath : remotePath)
          : _baseName(kind == TransferKind.upload ? localPath : remotePath),
      copy: copy,
      rightService: rightService,
      remoteScope: _serviceScopes[sessionId],
      remotePath: remotePath,
      localPath: localPath,
      isDirectory: isDirectory,
    ).._waitingForFirstOpen = true;
    final request = _TransferRequest(
      task,
      engineSession,
      acquireSource,
      isDirectory
          ? (
              state: DirectoryTransferState(),
              files: localFiles,
              onConflict: onConflict,
              authorize: authorizeLocalDirectory,
            )
          : null,
      peerSession,
      recover,
    );
    final target = task._target;
    final previous = _files[target];
    if (previous != null) {
      final old = _detach(previous);
      if (previous.status.value.active && old != null) {
        unawaited(_cancel(old));
      }
      if (!previous.status.value.finished) {
        // 通知原面板结束失败任务的状态订阅，断线重连也不能再恢复旧请求。
        previous.status.value = TransferStatus.cancelled;
      }
      _cleanup.remove(previous.id);
      // 原任务已结束，下一次汇总会从 pending 中摘除它。
      final group = _groups[previous.sessionId]!;
      if (--group.count == 0) _groups.remove(previous.sessionId);
      _paths.clear();
    }
    final closing = _closingFiles[target];
    if (closing != null) task.status.value = TransferStatus.queued;
    _requests[task.id] = request;
    request.releaseSource = releaseSource;
    // 列表通知可能同步取消或再次替换，先让新任务可被安全撤销。
    request.stop = () => closing;
    _inserting = task;
    _tasks.prepend(task, previous);
    if (request.stop == null) return task;
    if (closing == null) {
      _launch(request, resume: false, grant: passwordGrant);
    } else {
      unawaited(_launchAfterClose(request, closing, passwordGrant));
    }
    return task;
  }

  // 等待旧流关闭时不占并发名额。再次顶替或取消时，后继仍须等待原写入结束。
  Future<void> _launchAfterClose(
    _TransferRequest request,
    Future<void> closing,
    SftpPasswordGrant? grant,
  ) async {
    final task = request.task;
    final stop = request.stop;
    try {
      await closing;
    } on Object catch (error) {
      if (!identical(request.stop, stop)) return;
      request.stop = null;
      task.error.value = _errorMessage(error);
      task.status.value = TransferStatus.failed;
      await request.release();
      return;
    }
    if (!identical(request.stop, stop)) return;
    request.stop = null;
    _launch(request, resume: false, grant: grant);
  }

  // 先撤销进行中的重试，再让外部监听者看到终态。
  void _cancelAccess(TransferTask task) {
    _acquiring[task.id]?.cancelled = true;
    _requests[task.id]?.retry = null;
    task._retrying?.value = false;
  }

  _TransferRequest? _detach(TransferTask task) {
    _cancelAccess(task);
    return _requests.remove(task.id);
  }

  // 源文件权限覆盖整个流。未打开且无权限的任务同步结束。
  Future<void>? _stopTransfer(_TransferRequest request) {
    final stop = request.stop;
    request.stop = null;
    final cancelled = stop?.call();
    final release = request.releaseSource;
    request.releaseSource = null;
    if (cancelled == null && release == null) return null;
    return _cleanup[request.task.id] = release == null
        ? cancelled!
        : cancelled?.whenComplete(release) ?? Future<void>.sync(release);
  }

  void _trackClose(TransferTask task, Future<void>? cleanup) {
    final target = task._target;
    if (target == null || cleanup == null) return;
    _closingFiles[target] = cleanup;
    cleanup.whenComplete(() {
      if (identical(_closingFiles[target], cleanup)) {
        _closingFiles.remove(target);
      }
    }).ignore();
  }

  // The grant is never stored on a task or reused after a retry/reconnect.
  void _launch(
    _TransferRequest request, {
    required bool resume,
    SftpPasswordGrant? grant,
  }) {
    final task = request.task;
    final limiter = _limiter(task.sessionId);
    final services = [
      if (task.remoteScope != task.sessionId) _serviceLimiter(task.remoteScope),
      if (task.copy case final copy? when copy.peerScope != task.remoteScope)
        _serviceLimiter(copy.peerScope),
    ];

    Stream<SftpTransferProgress> open() {
      if (request.directory case final directory?) {
        task._waitingForFirstOpen = false;
        return copyDirectory(
          source: request.source,
          destination: request.destination,
          passwordGrant: grant,
          relayOnly: task.copy?.relayOnly ?? false,
          staged: task.copy?.staged ?? false,
          localFiles: directory.files,
          sourcePath: task.sourcePath,
          destinationPath: task.destinationPath,
          onConflict: directory.onConflict,
          authorizeLocalDirectory: directory.authorize,
          state: directory.state,
          resume: resume,
          scheduleFile: (open) => limiter.schedule(open, services: services),
          maxPendingFiles: maxConcurrentFiles,
        );
      }
      if (resume) {
        _finishRate(task);
        task.verifyingResume.value = true;
      }
      task._waitingForFirstOpen = false;
      return openSftpFile(
        source: request.source,
        destination: request.destination,
        checkpoint: request.checkpoint,
        passwordGrant: grant,
        relayOnly: task.copy?.relayOnly ?? false,
        sourcePath: task.sourcePath,
        destinationPath: task.destinationPath,
        resume: resume,
      );
    }

    Stream<SftpTransferProgress> openWithAccess() {
      if (!request.needsInitialAccess) return open();
      final acquisition = _TransferAcquisition();
      StreamSubscription<SftpTransferProgress>? source;
      late final StreamController<SftpTransferProgress> output;

      Future<void> start() async {
        Future<void> Function()? release;
        _acquiring[task.id] = acquisition;
        try {
          await _pendingInitialAccess[task.id]?.future;
          if (acquisition.cancelled) return;
          release = await request.acquireSource!();
          if (acquisition.cancelled) return;
          request.releaseSource = release;
          release = null;
          request.needsInitialAccess = false;
          source = open().listen(
            output.add,
            onError: output.addError,
            onDone: () {
              source = null;
              unawaited(output.close());
            },
          );
        } on Object catch (error, stack) {
          if (!acquisition.cancelled) {
            output.addError(error, stack);
            unawaited(output.close());
          }
        } finally {
          try {
            await release?.call();
          } finally {
            _endAcquisition(task.id, acquisition);
          }
        }
      }

      output = StreamController<SftpTransferProgress>(
        sync: true,
        onListen: () => unawaited(start()),
        onCancel: () {
          acquisition.cancelled = true;
          return source?.cancel();
        },
      );
      return output.stream;
    }

    void onData(SftpTransferProgress p) => _onProgress(request, p);
    void onError(Object e, StackTrace _) {
      request.endProgress();
      final cause = task.copy == null ? null : SftpCopyInterruption.from(e);
      if (cause != null &&
          request.recover != null &&
          task.route.value?.direct != true &&
          request.recoveryAttempts < maxRecoveryAttempts) {
        _recoverCopy(request, cause);
        return;
      }
      if (e is DirectoryTransferCancelled) {
        task.status.value = TransferStatus.cancelled;
        _requests.remove(task.id);
        _trimFinished(task.sessionId);
      } else {
        if (e is SshEngineException && e.isConnectionClosed) {
          // Only a fixed right connection owns the entire tab's queue.
          if (task.copy == null) {
            if (task.rightService case final service?) {
              _disconnectedPeers.add((task.sessionId, service.id));
            } else {
              _disconnectedSessions.add(task.sessionId);
              _limiters[task.sessionId]?.pause();
            }
          }
          task.error.value = SshEngineException.connectionClosedMessage;
        } else {
          task.error.value = _errorMessage(e);
        }
        task.status.value = TransferStatus.failed;
      }
      _finishRate(task);
      _trackClose(task, _stopTransfer(request));
    }

    void onDone() {
      request.endProgress();
      request.stop = null;
      if (task.status.value == TransferStatus.running) {
        task._didTransfer = request.directory?.state.hasCopiedEntries ?? true;
        task.status.value = TransferStatus.done;
        _trimFinished(task.sessionId);
      }
      _finishRate(task);
      if (request.releaseSource != null) _cleanup[task.id] = request.release();
      _requests.remove(task.id);
    }

    if (task.isDirectory) {
      final progress = open();
      _startRate(task);
      request.stop = progress
          .listen(onData, onError: onError, onDone: onDone)
          .cancel;
      return;
    }
    limiter.listen(
      openWithAccess,
      services: services,
      registerCancel: (cancel) => request.stop = cancel,
      onData: onData,
      onError: onError,
      onDone: onDone,
      onQueued: () {
        if (task.status.value.active) {
          task.status.value = TransferStatus.queued;
        }
        if (request.releaseSource != null && request.acquireSource != null) {
          request.needsInitialAccess = true;
          final pending = Completer<void>();
          _pendingInitialAccess[task.id] = pending;
          unawaited(() async {
            try {
              await request.release();
            } on Object {
              // 由系统回收权限；后续获取仍单独校验。
            } finally {
              if (identical(_pendingInitialAccess[task.id], pending)) {
                _pendingInitialAccess.remove(task.id);
              }
              pending.complete();
            }
          }());
        }
      },
      onStarted: () {
        if (task.status.value == TransferStatus.queued) {
          task.status.value = TransferStatus.running;
        }
        if (task.status.value == TransferStatus.running) _startRate(task);
      },
    );
  }

  void _endAcquisition(String id, _TransferAcquisition acquisition) {
    if (identical(_acquiring[id], acquisition)) _acquiring.remove(id);
    acquisition.done.complete();
  }

  void _startRate(TransferTask task) {
    _rateSamples[task] = ListQueue()
      ..add((time: _elapsed(), bytes: task.transferred.value));
    _rateTimer ??= Timer.periodic(
      const Duration(milliseconds: 500),
      (_) => _sampleRates(),
    );
  }

  // Keep the same task and target reservation, but release both transfer
  // slots while the VPN comes back. A newer transfer or cancellation owns
  // the target as soon as stop() runs, even if a login is still in flight.
  void _recoverCopy(_TransferRequest request, SftpCopyInterruption cause) {
    final task = request.task;
    final peer = request.peer!;
    final right = request.engine;
    // 先拦住受影响的队列，再释放传输槽位。否则下一份文件会立即使用坏连接。
    final sourceOnly = cause == SftpCopyInterruption.source;
    final targetOnly = cause.reconnectTarget && !cause.sourceClosed;
    final affected = {
      if (!targetOnly) task.sourceScope!,
      if (!sourceOnly) task.destinationScope!,
    };
    final releases = [
      for (final scope in affected)
        (scope == task.sessionId ? _limiter(scope) : _serviceLimiter(scope))
            .beginRecovery(),
    ];
    void releaseQueues() {
      for (final release in releases) {
        release();
      }
    }

    _finishRate(task);
    final cleanup = _stopTransfer(request) ?? Future<void>.value();
    _trackClose(task, cleanup);
    Timer? timer;
    var stopped = false;
    bool current() =>
        !stopped &&
        !_disposed &&
        identical(_requests[task.id], request) &&
        !_closingSessions.contains(task.sessionId) &&
        task.status.value.active;
    if (!current()) {
      releaseQueues();
      return;
    }
    request.stop = () {
      stopped = true;
      timer?.cancel();
      task.recovery.value = null;
      releaseQueues();
      return cleanup;
    };

    late void Function() schedule;
    Future<void> run() async {
      try {
        await cleanup;
        if (!current()) return;
        await request.recover!(task, cause, peer, right);
        if (!current()) return;
        if (_offline(task)) {
          throw const SshEngineException(
            SshEngineException.connectionClosedMessage,
          );
        }
        task.recovery.value = null;
        if (!current()) return;
        unawaited(_cleanup.remove(task.id));
        request.stop = null;
        _launch(request, resume: !task._waitingForFirstOpen);
        releaseQueues();
      } on Object catch (error) {
        if (!current()) return;
        final temporary = SftpCopyInterruption.temporaryLoginFailure(error);
        if (temporary && request.recoveryAttempts < maxRecoveryAttempts) {
          schedule();
          return;
        }
        request.stop = null;
        task.recovery.value = null;
        task.error.value = temporary ? cause.message : _errorMessage(error);
        task.status.value = TransferStatus.failed;
        releaseQueues();
      }
    }

    schedule = () {
      final delay = _recoveryDelays[request.recoveryAttempts++];
      timer = Timer(delay, run);
      task.recovery.value = (attempt: request.recoveryAttempts, cause: cause);
    };
    schedule();
  }

  bool _offline(TransferTask task) =>
      _disconnectedSessions.contains(task.sessionId) ||
      _disconnectedPeers.contains((task.sessionId, task.copy?.peerId)) ||
      _disconnectedPeers.contains((task.sessionId, task.rightService?.id));

  bool canRetry(TransferTask task, {bool canReconnect = false}) =>
      !_disposed &&
      (canReconnect || !_disconnectedSessions.contains(task.sessionId)) &&
      _requests.containsKey(task.id);

  /// 重连前等待旧传输收尾，保留中断任务供新连接继续。
  Future<void> interruptSession(String sessionId) async {
    _disconnectedSessions.add(sessionId);
    _limiters[sessionId]?.pause();
    await _interrupt(tasksOf(sessionId));
  }

  Future<void> interruptPeer(String sessionId, String peerId) async {
    _disconnectedPeers.add((sessionId, peerId));
    await _interrupt(
      tasksOf(sessionId).where(
        (task) =>
            task.copy?.peerId == peerId || task.rightService?.id == peerId,
      ),
    );
  }

  Future<void> _interrupt(Iterable<TransferTask> interrupted) async {
    final pending = <Future<void>>[];
    for (final task in interrupted) {
      final initialAccess = _pendingInitialAccess[task.id];
      _cancelAccess(task);
      final request = _requests[task.id];
      if (task.status.value.active &&
          !(task.copy != null && task.recovery.value != null)) {
        request?.endProgress();
        task.error.value = SshEngineException.connectionClosedMessage;
        task.status.value = TransferStatus.failed;
        _finishRate(task);
        if (request != null) _trackClose(task, _stopTransfer(request));
      }
      if (_cleanup[task.id] case final cleanup?) pending.add(cleanup);
      if (initialAccess != null) pending.add(initialAccess.future);
      if (_acquiring[task.id] case final acquisition?) {
        pending.add(acquisition.done.future);
      }
    }
    await Future.wait(pending);
  }

  void bindPeer(String sessionId, String peerId, SshEngineSession engine) {
    if (_disposed || _closingSessions.contains(sessionId)) return;
    final interrupted = _disconnectedPeers.remove((sessionId, peerId));
    for (final task in tasksOf(sessionId).reversed) {
      if (task.copy?.peerId == peerId) {
        _requests[task.id]?.peer = engine;
      } else if (task.rightService?.id == peerId) {
        _requests[task.id]?.engine = engine;
      } else {
        continue;
      }
      if (interrupted &&
          task.connectionInterrupted &&
          task.copy?.staged != true) {
        unawaited(retry(task.id));
      }
    }
  }

  void bindSession(String sessionId, SshEngineSession engine) {
    if (_disposed || _closingSessions.contains(sessionId)) return;
    final sessionTasks = tasksOf(sessionId);
    for (final task in sessionTasks) {
      _requests[task.id]?.engine = engine;
    }
    final interrupted = _disconnectedSessions.remove(sessionId);
    _limiters[sessionId]?.resume();
    if (!interrupted) return;
    for (final task in sessionTasks.reversed) {
      if (task.connectionInterrupted && task.copy?.staged != true) {
        unawaited(retry(task.id));
      }
    }
  }

  /// 允许多个任务读同一文件，但不能覆盖别的任务正在读取的文件或目录。
  /// null 表示本地文件系统，远端使用服务或会话作用域。
  bool transferBusy({
    required String sourcePath,
    required String? sourceScope,
    required String destinationPath,
    required String? destinationScope,
    required bool isDirectory,
    bool replaceFile = false,
    String? exceptId,
  }) =>
      pathBusy(
        sourceScope == null
            ? TransferPath.downloadTarget
            : TransferPath.uploadTarget,
        sourcePath,
        sessionId: sourceScope ?? '',
        isDirectory: isDirectory,
        exceptId: exceptId,
      ) ||
      pathBusy(
        destinationScope == null ? TransferPath.local : TransferPath.remote,
        destinationPath,
        sessionId: destinationScope ?? '',
        isDirectory: isDirectory,
        exceptId: exceptId,
        replaceFile: replaceFile,
      );

  /// 子树索引只缩小候选范围，仍核对路径及任务状态。
  bool pathBusy(
    TransferPath side,
    String path, {
    required String sessionId,
    bool isDirectory = false,
    String? exceptId,
    bool replaceFile = false,
  }) {
    if (_hasCopies &&
        side == TransferPath.remote &&
        pathBusy(
          TransferPath._peer,
          path,
          sessionId: sessionId,
          isDirectory: isDirectory,
          exceptId: exceptId,
          replaceFile: replaceFile,
        )) {
      return true;
    }
    final scope = side._scope(_serviceScopes[sessionId] ?? sessionId);
    bool conflicts(TransferTask task) {
      if (task.id == exceptId ||
          !side._includes(task) ||
          side._taskScope(task) != scope ||
          !(task.status.value.active || task._retrying?.value == true)) {
        return false;
      }
      final active = side._path(task);
      final paths = side._style(task);
      if (replaceFile &&
          !isDirectory &&
          !task.isDirectory &&
          task.destinationScope == scope &&
          paths.equals(task.destinationPath, path)) {
        return false;
      }
      return paths.equals(active, path) ||
          (task.isDirectory && paths.isWithin(active, path)) ||
          (isDirectory && paths.isWithin(path, active));
    }

    // 单文件可顶替相同目标，只需防止与整个目录的传输相互覆盖。
    if (replaceFile && !isDirectory && side._kind != null) {
      return _directories.any(conflicts);
    }
    if (_needsScan(path)) return tasks.any(conflicts);
    final index = _paths.putIfAbsent(side, _PathIndex.new);
    // 单个目录只检查源和目标各一次，直接检查可省去建整棵索引。
    if (isDirectory && index.directoryScans < 2) {
      index.directoryScans++;
      return tasks.any(conflicts);
    }
    index.sync(side, tasks, isDirectory);
    bool exact(int hash) => index.exact[(scope, hash)]?.any(conflicts) ?? false;
    bool busy(p.Context paths) {
      final hash = paths.hash(path);
      if (exact(hash)) return true;
      if (isDirectory) {
        final groups = index.children[(scope, hash)];
        if (groups != null && groups.any((group) => group.any(conflicts))) {
          return true;
        }
      }
      return index.hasDirectories &&
          _ancestorHashes(paths, _parent(paths, path)).any(exact);
    }

    return index.unindexed.any(conflicts) ||
        busy(side == TransferPath.local ? p.context : p.posix) ||
        (side == TransferPath.downloadTarget && busy(p.windows));
  }

  /// 失败任务从已校验的位置续传，防止连点及同一目标的并行写入。
  Future<void> retry(String taskId) async {
    final request = _requests[taskId];
    if (_disposed || request == null) return;
    final task = request.task;
    if (_offline(task) ||
        _closingSessions.contains(task.sessionId) ||
        task.status.value != TransferStatus.failed ||
        task.retrying.value) {
      return;
    }
    bool busy() => transferBusy(
      sourcePath: task.sourcePath,
      sourceScope: task.sourceScope,
      destinationPath: task.destinationPath,
      destinationScope: task.destinationScope,
      isDirectory: task.isDirectory,
      exceptId: taskId,
    );
    if (busy()) return;
    final acquisition = _TransferAcquisition();
    request.retry = _acquiring[taskId] = acquisition;
    task.retrying.value = true;
    bool current() =>
        !_disposed &&
        identical(request.retry, acquisition) &&
        !acquisition.cancelled &&
        !_offline(task) &&
        _requests.containsKey(taskId);
    Future<void> Function()? release;
    try {
      await _cleanup[taskId];
      if (!current()) return;
      if (_pendingInitialAccess[taskId] case final pending?) {
        await pending.future;
        if (!current()) return;
      }
      if (request.acquireSource case final acquire?) release = await acquire();
      if (!current() || busy()) return;
      final resume = !task._waitingForFirstOpen;
      request.recoveryAttempts = 0;
      if (!resume) {
        task.transferred.value = 0;
        task.total.value = 0;
      }
      task.currentPath.value = task.sourcePath;
      if (task.copy != null) task.route.value = null;
      task.bytesPerSecond.value = 0;
      task.error.value = null;
      task.status.value = TransferStatus.running;
      if (release != null) request.releaseSource = release;
      request.needsInitialAccess = false;
      release = null;
      if (identical(_acquiring[taskId], acquisition)) {
        _acquiring.remove(taskId);
      }
      _launch(request, resume: resume);
    } on Object catch (e) {
      if (current()) {
        task.error.value = _errorMessage(e);
        task.status.value = TransferStatus.failed;
      }
    } finally {
      try {
        if (release != null) await release();
      } finally {
        if (identical(request.retry, acquisition)) {
          request.retry = null;
          task.retrying.value = false;
        }
        _endAcquisition(taskId, acquisition);
      }
    }
  }

  /// 取消进行中的任务；引擎侧停止传输并释放句柄，保留已写入的文件。
  Future<void> cancel(String taskId) {
    final request = _requests[taskId];
    return (request == null ? null : _cancel(request)) ?? Future.value();
  }

  Future<void>? _cancel(_TransferRequest request) {
    if (request.stop == null) return null;
    final task = request.task;
    final taskId = task.id;
    // 先标记状态：取消订阅后引擎流不再投递任何事件。
    _requests.remove(taskId);
    request.endProgress();
    task.status.value = TransferStatus.cancelled;
    _finishRate(task);
    final cleanup = _stopTransfer(request);
    final access =
        _acquiring[taskId]?.done.future ??
        _pendingInitialAccess[taskId]?.future;
    final closed = access == null
        ? cleanup
        : cleanup?.then((_) => access) ?? access;
    _trackClose(task, closed);
    return closed;
  }

  /// 关闭文件传输标签时，只取消该连接的在途任务。
  Future<void> cancelSession(String sessionId) async {
    _serviceScopes.remove(sessionId);
    _disconnectedPeers.removeWhere((entry) => entry.$1 == sessionId);
    // 已清空历史的连接仍可能持有限流器或等待重连，需继续清理。
    if (!_hasTasks(sessionId) &&
        !_limiters.containsKey(sessionId) &&
        !_disconnectedSessions.contains(sessionId)) {
      return;
    }
    _closingSessions.add(sessionId);
    _limiters[sessionId]?.pause();
    final sessionTasks = tasksOf(sessionId);
    final pending = <Future<void>>[];
    final active = <_TransferRequest>[];
    for (final task in sessionTasks) {
      if (_pendingInitialAccess[task.id] case final access?) {
        pending.add(access.future);
      }
      final request = _detach(task);
      if (task.status.value.active) {
        if (request != null) active.add(request);
      } else if (_cleanup[task.id] case final cleanup?) {
        pending.add(cleanup);
      }
    }
    await Future.wait([
      for (final request in active) ?_cancel(request),
      ...pending,
    ]);
    _disconnectedSessions.remove(sessionId);
    _limiters.remove(sessionId);
    _closingSessions.remove(sessionId);
  }

  void _trimFinished(String sessionId) {
    if (_disposed || !_hasTasks(sessionId)) return;
    var retained = 0;
    Set<String>? evict;
    for (final task in tasks) {
      if (task.sessionId != sessionId) continue;
      if (!task.status.value.finished ||
          task.retrying.value ||
          _cleanup.containsKey(task.id)) {
        continue;
      }
      retained++;
      if (retained > maxRetainedFinishedPerSession) {
        (evict ??= {}).add(task.id);
      }
    }
    if (evict != null) _removeTasks((task) => evict!.contains(task.id));
  }

  void _removeTasks(bool Function(TransferTask) remove) {
    tasks.removeWhere((task) {
      if (!remove(task)) return false;
      _requests.remove(task.id);
      _cleanup.remove(task.id);
      return true;
    });
  }

  /// 清掉已结束的任务，保留仍可重试的失败项（包括等待重连的任务）。
  void clearFinished({String? sessionId}) {
    if (sessionId != null && !_hasTasks(sessionId)) return;
    bool finished(TransferTask task) =>
        (sessionId == null || task.sessionId == sessionId) &&
        !task.status.value.active &&
        !task.retrying.value &&
        (task.status.value != TransferStatus.failed ||
            !_requests.containsKey(task.id));
    if (tasks.any(finished)) _removeTasks(finished);
  }

  @override
  void onClose() {
    _disposed = true;
    unawaited(_tasksChanged.cancel());
    _paths.clear();
    _groups.clear();
    _files.clear();
    _directories.clear();
    _closingFiles.clear();
    final requests = _requests.values.toList();
    _requests.clear();
    _disconnectedSessions.clear();
    for (final limiter in _limiters.values) {
      limiter.pause();
    }
    _limiters.clear();
    for (final limiter in _serviceLimiters.values) {
      limiter.pause();
    }
    _serviceLimiters.clear();
    _disconnectedPeers.clear();
    _serviceScopes.clear();
    for (final acquisition in _acquiring.values) {
      acquisition.cancelled = true;
    }
    _rateTimer?.cancel();
    _rateTimer = null;
    _rateSamples.clear();
    for (final request in requests) {
      request.retry = null;
      request.endProgress(flush: false);
    }
    for (final task in tasks) {
      task._bytesPerSecond?.value = 0;
      task._retrying?.value = false;
    }
    for (final request in requests) {
      if (request.stop != null) unawaited(_stopTransfer(request));
    }
    super.onClose();
  }

  static String _errorMessage(Object error) => switch (error) {
    SshEngineException() => error.message,
    LocalDirectoryAccessDenied() => '需要授权才能访问此文件夹',
    LocalDirectoryPermissionDenied() => '没有访问此文件夹的权限',
    _ => error.toString(),
  };

  /// 取路径最后一段作为展示名（远端为 POSIX，本地兼容 Windows 分隔符）。
  static String _baseName(String path) {
    var end = path.length;
    while (end > 0 && (path[end - 1] == '/' || path[end - 1] == r'\')) {
      end--;
    }
    if (end == 0) return path;
    var start = end;
    while (start > 0 && path[start - 1] != '/' && path[start - 1] != r'\') {
      start--;
    }
    return path.substring(start, end);
  }
}
