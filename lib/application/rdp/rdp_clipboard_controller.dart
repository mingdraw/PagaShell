import 'dart:async';

import 'package:get/get.dart';

import '../../domain/rdp/rdp_clipboard.dart';
import '../../domain/ssh/ssh_engine.dart';
import '../../src/serial_queue.dart';

enum _ClipboardState { off, starting, ready, disposed }

class _RemoteCopy(final int id, {required final bool files}) {
  ClipboardOffer? offer;
  bool listRequested = false;
  bool registered = false;
  Completer<ClipboardContent?>? result;
  Timer? idle;

  void finish(ClipboardContent? content) {
    idle?.cancel();
    final pending = result;
    if (pending != null && !pending.isCompleted) pending.complete(content);
  }
}

/// A shared clipboard may have one desktop owner even when several panels are
/// visible. Keep its deferred offers on blur until another desktop takes over.
class RdpClipboardFocus {
  RdpClipboardController? _owner;

  void claim(RdpClipboardController? next) {
    if (identical(_owner, next)) return;
    _owner?.setActive(false);
    _owner = next;
  }

  void release(RdpClipboardController? current) {
    if (identical(_owner, current)) _owner = null;
  }
}

/// One owner per active desktop. Clipboard failures never fail the RDP session.
class RdpClipboardController {
  RdpClipboardController({
    required this.session,
    required this.local,
    required this.onError,
  }) {
    _events = session.clipboardEvents.listen(
      _receive,
      onError: (Object _) {
        _discardRemote();
        progress.value = null;
        if (_active) onError('RDP 剪贴板已断开，请重新连接');
      },
    );
  }

  final RdpClipboardSession session;
  final LocalClipboard local;
  final void Function(String) onError;
  final progress = Rxn<RdpClipboardEvent>();
  late final StreamSubscription<RdpClipboardEvent> _events;
  StreamSubscription<void>? _localEvents;
  bool _notificationsUnavailable = false;
  bool _localChangePending = false;
  bool _drainingLocalChanges = false;
  ClipboardSnapshot? _last;
  _ClipboardState _state = _ClipboardState.off;
  bool get _active =>
      _state == _ClipboardState.starting || _state == _ClipboardState.ready;
  bool _foreground = true;
  bool get _watchLocal => _active && _foreground;
  bool _publishFailed = false;
  RdpClipboardEvent? _pendingRemote;
  int _generation = 0;
  int _remoteSerial = 0;
  final _activation = SerialQueue();
  Future<void>? _syncing;
  Future<void>? _writingRemote;
  _RemoteCopy? _remote;

  void setActive(bool active) {
    if (_state == _ClipboardState.disposed || active == _active) return;
    _state = active ? _ClipboardState.starting : _ClipboardState.off;
    final generation = ++_generation;
    _remoteSerial++;
    _discardRemote();
    _pendingRemote = null;
    _stopWatching();
    progress.value = null;
    // Serialize enable/disable: a slow activation cannot reactivate a closed tab.
    unawaited(
      _activation.run(() async {
        try {
          await session.setClipboardActive(active);
          if (!_current(generation)) return;
          await _syncing;
          if (!_current(generation)) return;
          _last = null;
          if (_foreground) {
            await syncLocal();
          } else {
            _last = await local.read();
          }
          if (!_current(generation)) return;
          _state = _ClipboardState.ready;
          final pending = _pendingRemote;
          _pendingRemote = null;
          if (pending != null) _receive(pending);
          _startWatching();
        } on Object {
          if (_current(generation)) onError('无法访问本机剪贴板');
        }
      }),
    );
  }

  bool _current(int generation) => _active && generation == _generation;

  /// Keep remote offers alive when switching from RDP to the local paste target.
  void setForeground(bool foreground) {
    if (_state == _ClipboardState.disposed || foreground == _foreground) return;
    _foreground = foreground;
    _stopWatching();
    if (foreground && _active) {
      unawaited(_resumeLocal());
    } else if (_remote case final copy? when !foreground) {
      _exposeFileOffer(copy);
    }
  }

  Future<void> _resumeLocal() async {
    await _activation.done;
    await syncLocal();
    _startWatching();
  }

  void _stopWatching() {
    _localChangePending = false;
    unawaited(_localEvents?.cancel());
    _localEvents = null;
  }

  void _startWatching() {
    if (!_watchLocal || _localEvents != null) return;
    final adapter = local;
    final changes =
        !_notificationsUnavailable && adapter is ObservableLocalClipboard
        ? adapter.changes
        : null;
    _localEvents =
        changes?.listen(
          (_) => unawaited(_onLocalChange()),
          onError: (Object _) => _fallbackToPolling(),
          onDone: _fallbackToPolling,
        ) ??
        Stream<void>.periodic(const Duration(milliseconds: 500))
            .listen((_) => unawaited(syncLocal()));
  }

  void _fallbackToPolling() {
    _notificationsUnavailable = true;
    _stopWatching();
    _startWatching();
  }

  Future<void> _onLocalChange() async {
    _localChangePending = true;
    if (_drainingLocalChanges) return;
    _drainingLocalChanges = true;
    try {
      while (_localChangePending) {
        _localChangePending = false;
        // A copy may arrive after an in-flight read took its snapshot.
        await _syncing;
        await syncLocal();
      }
    } finally {
      _drainingLocalChanges = false;
    }
  }

  Future<void> syncLocal({bool retryFailed = false}) {
    if (!_watchLocal) return Future<void>.value();
    return _syncing ??= _sync(retryFailed: retryFailed)
        .whenComplete(() => _syncing = null);
  }

  /// A paste must re-read after any older poll, then follow its wire barrier.
  Future<bool> syncBeforePaste() async {
    await _activation.done;
    await _syncing;
    await syncLocal(retryFailed: true);
    if (!_watchLocal || _publishFailed) return false;
    try {
      await session.prepareClipboardPaste();
    } on Object {
      if (_active) onError('无法粘贴剪贴板内容，请重试');
      return false;
    }
    return _watchLocal;
  }

  Future<void> _sync({required bool retryFailed}) async {
    final generation = _generation;
    try {
      await _writingRemote;
      if (!_current(generation) || !_foreground) return;
      final snapshot = await local.read();
      if (!_current(generation) || !_foreground) return;
      if (snapshot.isRemoteOffer) {
        _last = snapshot;
        _publishFailed = false;
        return;
      }
      if (snapshot.changeId == _last?.changeId &&
          (!retryFailed || !_publishFailed)) {
        return;
      }
      if (!_publishFailed &&
          _remote == null &&
          _last != null &&
          snapshot.content.sameAs(_last!.content)) {
        _last = snapshot;
        return;
      }
      _remoteSerial++;
      _discardRemote();
      _last = snapshot;
      progress.value = null;
      await session.updateClipboard(snapshot.content);
      _publishFailed = false;
    } on Object catch (error) {
      if (_current(generation)) {
        _publishFailed = true;
        onError(
          error is SshEngineException ? error.message : 'RDP 剪贴板同步失败，请重新复制',
        );
      }
    }
  }

  void _receive(RdpClipboardEvent event) {
    if (!_active) return;
    if (_state == _ClipboardState.starting) {
      _pendingRemote = event;
      return;
    }
    final copy = _remote?.id == event.offerId ? _remote : null;
    switch (event.kind) {
      case RdpClipboardEventKind.ready:
        progress.value = null;
      case RdpClipboardEventKind.offerCleared:
        _remoteSerial++;
        _discardRemote();
        progress.value = null;
      case RdpClipboardEventKind.receiving:
        if (event.offerId == 0) {
          _remoteSerial++;
        } else if (copy != null) {
          _renewPasteTimeout(copy);
        } else {
          return;
        }
        progress.value = event;
      case RdpClipboardEventKind.error:
        if (event.offerId != 0) {
          if (copy == null) return;
          if (copy.offer == null) {
            _discardRemote();
          } else {
            copy.finish(null);
          }
        }
        progress.value = null;
        onError(event.error ?? 'RDP 剪贴板传输失败，请重新复制');
      case RdpClipboardEventKind.text:
      case RdpClipboardEventKind.files:
        if (event.offerId != 0) {
          if (copy == null) return;
          progress.value = null;
          copy.finish(
            copy.files == (event.kind == RdpClipboardEventKind.files)
                ? event.content
                : null,
          );
          return;
        }
        _discardRemote();
        progress.value = null;
        unawaited(_applyRemote(event.content, ++_remoteSerial));
      case RdpClipboardEventKind.textOffer:
      case RdpClipboardEventKind.fileOffer:
        if (local is! DeferredLocalClipboard || event.offerId == 0) return;
        final files = event.kind == RdpClipboardEventKind.fileOffer;
        _discardRemote();
        progress.value = null;
        final incoming = _remote = _RemoteCopy(event.offerId, files: files);
        final serial = ++_remoteSerial;
        if (files) {
          _exposeFileOffer(incoming);
        } else {
          final offer = incoming.offer = ClipboardOffer(
            read: () => _readOffer(incoming),
          );
          unawaited(_applyRemote(event.content, serial, offer: offer));
        }
      case RdpClipboardEventKind.fileList:
        if (copy == null || !copy.files) return;
        final count = event.content.files.length;
        if (count == 0) {
          _discardRemote();
          return;
        }
        copy.offer ??= ClipboardOffer(
          fileCount: count,
          read: () => _readOffer(copy),
        );
        _exposeFileOffer(copy);
    }
  }

  void _exposeFileOffer(_RemoteCopy copy) {
    if (_foreground || !copy.files) return;
    final offer = copy.offer;
    if (offer == null) {
      if (!copy.listRequested) {
        copy.listRequested = true;
        unawaited(_requestFileList(copy));
      }
    } else if (!copy.registered) {
      copy.registered = true;
      // Re-arm the provider if the OS probed the old one while RDP was active.
      (local as DeferredLocalClipboard).revoke(offer);
      unawaited(
        _applyRemote(const ClipboardContent(), _remoteSerial, offer: offer),
      );
    }
  }

  Future<void> _requestFileList(_RemoteCopy copy) async {
    try {
      await session.requestClipboard(copy.id, fileListOnly: true);
    } on Object catch (error) {
      if (!identical(_remote, copy)) return;
      _discardRemote();
      onError(error is SshEngineException ? error.message : '无法读取远端文件清单，请重新复制');
    }
  }

  void _discardRemote() {
    final copy = _remote;
    _remote = null;
    if (copy == null) return;
    copy.finish(null);
    if (copy.offer case final offer?) {
      (local as DeferredLocalClipboard).revoke(offer);
    }
  }

  void _renewPasteTimeout(_RemoteCopy copy) {
    copy.idle?.cancel();
    if (copy.result == null || copy.result!.isCompleted) return;
    copy.idle = Timer(const Duration(seconds: 75), () {
      if (!identical(_remote, copy)) return;
      copy.finish(null);
      progress.value = null;
      onError('远端剪贴板读取超时，请重新复制');
      unawaited(cancelTransfer());
    });
  }

  Future<ClipboardContent?> _readOffer(_RemoteCopy copy) async {
    if (!_active || !identical(_remote, copy)) return null;
    if (copy.result case final existing?) return existing.future;
    if (copy.files && _foreground) {
      // A background clipboard reader can probe an offer after focus returns
      // to RDP. Leave the contents on the peer and re-arm on the next switch.
      copy.registered = false;
      return null;
    }
    final result = copy.result = Completer<ClipboardContent?>();
    _renewPasteTimeout(copy);
    try {
      await session.requestClipboard(copy.id);
    } on Object catch (error) {
      copy.finish(null);
      if (identical(_remote, copy)) {
        onError(
          error is SshEngineException ? error.message : 'RDP 剪贴板传输失败，请重新复制',
        );
      }
    }
    return result.future;
  }

  Future<void> _applyRemote(
    ClipboardContent content,
    int serial, {
    ClipboardOffer? offer,
  }) async {
    final generation = _generation;
    try {
      await _syncing;
      await _writingRemote;
      final current = await local.read();
      if (!_current(generation) || serial != _remoteSerial) return;
      if (offer?.files == true && _foreground) {
        // Focus can return while the clipboard snapshot is in flight.
        _remote?.registered = false;
        return;
      }
      if (!current.isRemoteOffer &&
          _last != null &&
          current.changeId != _last!.changeId) {
        // A new local copy wins over an older download/format response.
        await syncLocal();
        return;
      }
      final writeDone = Completer<void>();
      _writingRemote = writeDone.future;
      ClipboardSnapshot? written;
      try {
        written = offer == null
            ? await local.write(content, expectedChangeId: current.changeId)
            : await (local as DeferredLocalClipboard).offer(
                offer,
                expectedChangeId: current.changeId,
              );
        if (_current(generation) && written != null) {
          _last = written;
          _publishFailed = false;
        }
      } finally {
        // The OS can notify before the write's reply crosses the platform
        // channel. Make the new change ID visible before another read.
        _writingRemote = null;
        writeDone.complete();
      }
      if (written == null && _current(generation) && serial == _remoteSerial) {
        await syncLocal();
      }
    } on Object {
      if (_current(generation)) onError('无法写入本机剪贴板');
    }
  }

  Future<void> cancelTransfer() async {
    _remoteSerial++;
    _discardRemote();
    progress.value = null;
    try {
      await session.cancelClipboardTransfer();
    } on Object {
      if (_active) onError('RDP 剪贴板传输失败，请重新复制');
    }
  }

  void dispose() {
    if (_state == _ClipboardState.disposed) return;
    _state = _ClipboardState.disposed;
    _remoteSerial++;
    _discardRemote();
    _stopWatching();
    unawaited(_events.cancel());
    unawaited(_activation.run(() => session.setClipboardActive(false)));
    progress.close();
  }
}
