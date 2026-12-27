import 'dart:async';

import 'package:get/get.dart';

import '../../domain/ssh/docker_manager.dart';
import '../../domain/ssh/ssh_engine.dart';
import 'operations_controller.dart';
import 'src/refresh_cycle.dart';

typedef _DockerResourceSnapshot = ({
  int revision,
  List<DockerResource> resources,
});

typedef DockerPendingAction = ({
  String resourceId,
  DockerContainerAction? action,
  DockerImageAction? imageAction,
  DockerComposeAction? composeAction,
});

class DockerResourceState {
  final resources = PanelRows<DockerResource>();
  final RxString query = ''.obs;
  final RxBool loading = false.obs;
  final RxnString error = RxnString();
  final Rxn<DateTime> updatedAt = Rxn<DateTime>();
  int _revision = 0;
  int _nextRequest = 0;

  List<DockerResource> get visibleResources {
    final term = query.value.trim().toLowerCase();
    return resources.filtered(
      term,
      term.isEmpty ? null : (resource) => resource.matchesTerm(term),
    );
  }
}

/// 分类各自保留列表和搜索；只刷新当前可见分类，详情另行按需读取。
class DockerManagerController({
  required final DockerManagerSource source,
  final Duration interval = const Duration(seconds: 5),
  final Duration timeout = dockerQueryTimeout,
}) extends AutoRefreshController {
  final Rx<DockerResourceKind> selected = DockerResourceKind.container.obs;
  final states = {
    for (final kind in DockerResourceKind.values) kind: DockerResourceState(),
  };
  DockerResourceState get current => states[selected.value]!;
  final Rxn<DockerPendingAction> pendingAction = Rxn<DockerPendingAction>();
  bool get canMutate => source is DockerContainerActions;
  bool get canMutateImages => source is DockerImageActions;
  bool get canMutateCompose => source is DockerComposeActions;
  @override
  bool get busy => pendingAction.value != null;
  @override
  RxBool get loading => current.loading;
  @override
  Rxn<DateTime> get updatedAt => current.updatedAt;
  @override
  Future<void> refreshPanel() => refreshResources();
  final _refresh = RefreshCycle();
  bool _automaticRefreshPaused = false;
  bool _userPaused = false;
  int _failureRevision = 0;

  @override
  void setEnabled(bool enabled) {
    if (!_refresh.setEnabled(enabled)) return;
    _clearLoading();
    if (enabled) {
      unawaited(_refreshResources(automatic: !_refresh.manual));
    } else {
      _refresh.next = null;
    }
  }

  void _clearLoading() {
    for (final state in states.values) {
      state.loading.value = false;
    }
  }

  void select(DockerResourceKind kind) {
    if (_refresh.disposed || selected.value == kind) return;
    selected.value = kind;
    _refresh.timer?.cancel();
    if (_refresh.enabled &&
        (!_userPaused || states[kind]!.updatedAt.value == null) &&
        !_automaticRefreshPaused) {
      // In a paused panel, explicitly opening an unloaded category reads it once.
      unawaited(_refreshResources(automatic: !_userPaused));
    }
  }

  /// 工具栏手动刷新；只有手动请求成功后才能解除错误造成的暂停。
  Future<void> refreshResources() => _refreshResources(automatic: false);

  @override
  void setAutoRefreshPaused(bool paused) {
    if (_refresh.disposed || autoRefreshPaused.value == paused) return;
    _userPaused = paused;
    if (!paused) _automaticRefreshPaused = false;
    _publishPauseState();
    _refresh.timer?.cancel();
    if (!paused) unawaited(_refreshResources(automatic: true));
  }

  bool _canRefresh(bool automatic) =>
      _refresh.enabled && !busy && !(automatic && autoRefreshPaused.value);

  Future<void> _refreshResources({required bool automatic}) async {
    if (!_canRefresh(automatic)) return;
    final generation = _refresh.begin(
      automatic ? RefreshRequest.automatic : RefreshRequest.manual,
    );
    if (generation == null) return;
    bool current() =>
        _refresh.current(generation) && !(automatic && autoRefreshPaused.value);
    final failureRevision = _failureRevision;
    final kind = selected.value;
    final state = states[kind]!;
    final revision = ++state._nextRequest;
    state.loading.value = true;
    try {
      final resources = await _withinTimeout(source.readDockerResources(kind));
      if (!current()) return;
      _applyResources(state, resources, revision);
      if (!automatic) _resumeAutomaticRefresh(failureRevision);
    } on Object catch (e) {
      if (!current() ||
          revision <= state._revision ||
          failureRevision != _failureRevision) {
        return;
      }
      state.error.value = e is SshEngineException
          ? e.message
          : '无法读取 Docker 列表，请重试';
      _pauseAutomaticRefresh();
    } finally {
      _refresh.running = false;
      if (!_refresh.disposed) {
        state.loading.value = false;
        if (_refresh.enabled && (!_automaticRefreshPaused || _refresh.manual)) {
          final again =
              _refresh.next != null ||
              kind != selected.value ||
              !_refresh.current(generation);
          _scheduleRefresh(
            again ? Duration.zero : interval,
            automatic: !_refresh.manual,
          );
        }
      }
    }
  }

  Future<DockerDetails> readDetails(
    DockerResource resource, {
    bool fromInspector = false,
  }) async {
    if (_refresh.disposed || (!_refresh.enabled && !fromInspector)) {
      throw const SshEngineException('Docker 管理连接已关闭');
    }
    if (busy) throw const SshEngineException('容器正在执行操作，请稍后查看信息');
    final generation = _refresh.generation;
    final failureRevision = _failureRevision;
    var active = true;
    void checkCurrent() {
      if (!active ||
          _refresh.disposed ||
          (!fromInspector && !_refresh.current(generation))) {
        throw const SshEngineException('Docker 管理连接已关闭');
      }
    }

    try {
      final (details, snapshot) = await _withinTimeout(
        _readCurrentDetails(resource, checkCurrent),
      );
      checkCurrent();
      if (_refresh.current(generation)) {
        if (snapshot != null) {
          _applyResources(
            states[resource.kind]!,
            snapshot.resources,
            snapshot.revision,
          );
        }
        _resumeAutomaticRefresh(failureRevision);
      }
      return details;
    } on Object {
      if (_refresh.current(generation) && failureRevision == _failureRevision) {
        _pauseAutomaticRefresh();
      }
      rethrow;
    } finally {
      active = false;
    }
  }

  Future<(DockerDetails, _DockerResourceSnapshot?)> _readCurrentDetails(
    DockerResource resource,
    void Function() checkCurrent,
  ) async {
    var target = resource;
    _DockerResourceSnapshot? snapshot;
    late final DockerDetails details;
    try {
      details = await source.readDockerDetails(target);
    } on SshEngineException catch (e) {
      checkCurrent();
      if (resource.kind != DockerResourceKind.container ||
          e.message != 'Docker 资源可能已移除，请刷新后重试') {
        rethrow;
      }
      // 外部更新可能重建同名容器；只在明确不存在时重新解析其当前 ID。
      final revision = ++states[resource.kind]!._nextRequest;
      final resources = await source.readDockerResources(
        DockerResourceKind.container,
      );
      checkCurrent();
      final matches = resources
          .where(
            (candidate) =>
                candidate.kind == resource.kind &&
                candidate.name == resource.name,
          )
          .toList();
      if (matches.length != 1 || matches.single.id == resource.id) rethrow;
      target = matches.single;
      snapshot = (revision: revision, resources: resources);
      details = await source.readDockerDetails(target);
    }
    checkCurrent();
    if (details.resource.identity != target.identity ||
        (snapshot != null && details.resource.name != resource.name)) {
      throw const SshEngineException('Docker 资源已变化，请刷新后重试');
    }
    return (details, snapshot);
  }

  Future<DockerActionResult> runContainerAction(
    DockerResource container,
    DockerContainerAction action, {
    String? targetImage,
    bool forcePull = false,
  }) async {
    if (!_refresh.enabled) {
      throw const SshEngineException('Docker 管理连接已关闭');
    }
    if (!canMutate) throw const SshEngineException('此连接不支持 Docker 容器操作');
    if (busy) throw const SshEngineException('容器正在执行其他操作，请稍后再试');
    if (container.kind != DockerResourceKind.container) {
      throw const SshEngineException('此操作仅支持容器');
    }
    return _runAction(
      pending: (
        resourceId: container.identity,
        action: action,
        imageAction: null,
        composeAction: null,
      ),
      run: () => (source as DockerContainerActions).runDockerContainerAction(
        container,
        action,
        targetImage: targetImage,
        forcePull: forcePull,
      ),
      failureMessage: 'Docker 容器操作失败，请刷新列表检查',
    );
  }

  Future<DockerActionResult> runImageAction(
    DockerImageAction action, {
    DockerResource? image,
  }) async {
    if (!canMutateImages) throw const SshEngineException('此连接不支持 Docker 镜像操作');
    if (action == DockerImageAction.delete) {
      if (image == null || image.kind != DockerResourceKind.image) {
        throw const SshEngineException('此操作仅支持镜像');
      }
      if (image.imageInUse != false) {
        throw SshEngineException(
          image.imageInUse == true ? '镜像正在被容器使用，无法删除' : '无法核对镜像使用状态，请刷新后重试',
        );
      }
    } else if (image != null) {
      throw const SshEngineException('Docker 操作参数无效');
    }
    return _runAction(
      pending: (
        resourceId: image?.identity ?? 'images:prune',
        action: null,
        imageAction: action,
        composeAction: null,
      ),
      run: () => (source as DockerImageActions).runDockerImageAction(
        action,
        image: image,
      ),
      failureMessage: 'Docker 镜像操作失败，请刷新列表检查',
    );
  }

  Future<DockerActionResult> runComposeAction(
    DockerResource project,
    DockerComposeAction action,
  ) async {
    if (!canMutateCompose) {
      throw const SshEngineException('此连接不支持 Docker 编排操作');
    }
    if (project.kind != DockerResourceKind.compose) {
      throw const SshEngineException('此操作仅支持编排');
    }
    return _runAction(
      pending: (
        resourceId: project.identity,
        action: null,
        imageAction: null,
        composeAction: action,
      ),
      run: () => (source as DockerComposeActions).runDockerComposeAction(
        project,
        action,
      ),
      failureMessage: 'Docker 编排操作失败，请刷新列表检查',
    );
  }

  Future<DockerActionResult> _runAction({
    required DockerPendingAction pending,
    required Future<DockerActionResult> Function() run,
    required String failureMessage,
  }) async {
    if (!_refresh.enabled) {
      throw const SshEngineException('Docker 管理连接已关闭');
    }
    if (busy) throw const SshEngineException('Docker 正在执行其他操作，请稍后再试');
    _refresh.invalidate();
    _refresh.next = null;
    _clearLoading();
    pendingAction.value = pending;
    final DockerActionResult result;
    try {
      result = await run();
    } on Object catch (error) {
      if (!_refresh.disposed) _pauseAutomaticRefresh();
      if (error is SshEngineException) rethrow;
      throw SshEngineException(failureMessage);
    } finally {
      pendingAction.value = null;
    }
    if (_refresh.enabled) {
      await refreshResources();
    } else if (!_refresh.disposed) {
      _refresh.next = RefreshRequest.manual;
    }
    return result;
  }

  void _applyResources(
    DockerResourceState state,
    List<DockerResource> resources,
    int revision,
  ) {
    // 轮询与详情重查共用请求顺序，迟到的旧快照不能覆盖新结果。
    if (revision <= state._revision) return;
    state._revision = revision;
    state.resources.value = resources;
    state.updatedAt.value = DateTime.now();
    state.error.value = null;
  }

  void _pauseAutomaticRefresh() {
    _automaticRefreshPaused = true;
    _publishPauseState();
    _failureRevision++;
    _refresh.next = null;
    _refresh.timer?.cancel();
  }

  void _resumeAutomaticRefresh(int failureRevision) {
    if (failureRevision != _failureRevision) return;
    final wasPaused = _automaticRefreshPaused;
    _automaticRefreshPaused = false;
    _publishPauseState();
    if (wasPaused && !_refresh.running) _scheduleRefresh(interval);
  }

  void _publishPauseState() {
    autoRefreshPaused.value = _userPaused || _automaticRefreshPaused;
  }

  void _scheduleRefresh(Duration delay, {bool automatic = true}) {
    if (!_canRefresh(automatic)) return;
    _refresh.timer?.cancel();
    _refresh.timer = Timer(
      delay,
      () => unawaited(_refreshResources(automatic: automatic)),
    );
  }

  Future<T> _withinTimeout<T>(Future<T> request) async {
    try {
      return await request.timeout(timeout);
    } on TimeoutException {
      throw const SshEngineException('Docker 查询超时，请重试');
    }
  }

  @override
  void onClose() {
    _refresh.dispose();
    super.onClose();
  }
}
