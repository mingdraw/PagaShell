import 'dart:async';

import 'package:get/get.dart';

import '../../domain/rdp/rdp_clipboard.dart';
import '../../domain/ssh/ssh_engine.dart';

class _RemoteCopy {
  _RemoteCopy(this.id);

  final int id;
  late final ClipboardOffer offer;
  Completer<ClipboardContent?>? result;
  Timer? idle;

  void finish(ClipboardContent? content) {
    idle?.cancel();
    final pending = result;
    if (pending != null && !pending.isCompleted) pending.complete(content);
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
  Timer? _poll;
  bool _notificationsUnavailable = false;
  bool _localChangePending = false;
  bool _drainingLocalChanges = false;
  ClipboardSnapshot? _last;
  bool _active = false;
  bool _foreground = true;
  bool _disposed = false;
  bool _publishFailed = false;
  bool _initializing = false;
  RdpClipboardEvent? _pendingRemote;
  int _generation = 0;
  int _remoteSerial = 0;
  Future<void>? _activation;
  Future<void>? _syncing;
  Future<void>? _writingRemote;
  _RemoteCopy? _remote;

  void setActive(bool active) {
    if (_disposed || active == _active) return;
    _active = active;
    final generation = ++_generation;
    _remoteSerial++;
    _discardRemote();
    _initializing = active;
    _pendingRemote = null;
    _stopWatching();
    progress.value = null;
    // Serialize enable/disable: a slow activation cannot reactivate a closed tab.
    _activation = (_activation ?? Future<void>.value()).then((_) async {
      try {
        await session.setClipboardActive(active);
        if (!_current(generation) || !active) return;
        await _syncing;
        if (!_current(generation)) return;
        _last = null;
        if (_foreground) {
          await syncLocal();
        } else {
          _last = await local.read();
        }
        if (!_current(generation)) return;
        _initializing = false;
        final pending = _pendingRemote;
        _pendingRemote = null;
        if (pending != null) _receive(pending);
        _startWatching();
      } on Object {
        if (_current(generation)) onError('无法访问本机剪贴板');
      }
    });
  }

  bool _current(int generation) =>
      !_disposed && _active && generation == _generation;

  /// Losing application focus must not cancel a remote copy still in flight.
  /// Pause local publishing while allowing its conditional local write to finish.
  void setForeground(bool foreground) {
    if (_disposed || foreground == _foreground) return;
    _foreground = foreground;
    _stopWatching();
    if (foreground && _active) unawaited(_resumeLocal());
  }

  Future<void> _resumeLocal() async {
    await _activation;
    await syncLocal();
    _startWatching();
  }

  void _stopWatching() {
    _poll?.cancel();
    _poll = null;
    _localChangePending = false;
    unawaited(_localEvents?.cancel());
    _localEvents = null;
  }

  void _startWatching() {
    if (!_active ||
        !_foreground ||
        _disposed ||
        _poll != null ||
        _localEvents != null) {
      return;
    }
    final adapter = local;
    final changes =
        !_notificationsUnavailable && adapter is ObservableLocalClipboard
        ? adapter.changes
        : null;
    if (changes != null) {
      _localEvents = changes.listen(
        (_) => _onLocalChange(),
        onError: (Object _) => _fallbackToPolling(),
        onDone: _fallbackToPolling,
      );
      return;
    }
    _poll = Timer.periodic(
      const Duration(milliseconds: 500),
      (_) => unawaited(syncLocal()),
    );
  }

  void _fallbackToPolling() {
    _notificationsUnavailable = true;
    _stopWatching();
    _startWatching();
  }

  void _onLocalChange() {
    _localChangePending = true;
    if (_drainingLocalChanges) return;
    _drainingLocalChanges = true;
    unawaited(_flushLocalChanges());
  }

  Future<void> _flushLocalChanges() async {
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
    if (!_active || !_foreground || _disposed) return Future<void>.value();
    return _syncing ??= _sync(retryFailed: retryFailed)
        .whenComplete(() => _syncing = null);
  }

  /// A paste must re-read after any older poll, then follow its wire barrier.
  Future<bool> syncBeforePaste() async {
    await _activation;
    await _syncing;
    await syncLocal(retryFailed: true);
    if (!_active || !_foreground || _disposed || _publishFailed) return false;
    try {
      await session.prepareClipboardPaste();
    } on Object {
      if (_active && !_disposed) onError('无法粘贴剪贴板内容，请重试');
      return false;
    }
    return _active && _foreground && !_disposed;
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
    if (!_active || _disposed) return;
    if (_initializing) {
      _pendingRemote = event;
      return;
    }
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
        } else if (_remote case final copy? when copy.id == event.offerId) {
          _renewPasteTimeout(copy);
        } else {
          return;
        }
        progress.value = event;
      case RdpClipboardEventKind.error:
        if (event.offerId != 0) {
          final copy = _remote;
          if (copy == null || copy.id != event.offerId) return;
          copy.finish(null);
        }
        progress.value = null;
        onError(event.error ?? 'RDP 剪贴板传输失败，请重新复制');
      case RdpClipboardEventKind.text:
      case RdpClipboardEventKind.files:
        if (event.offerId != 0) {
          final copy = _remote;
          if (copy == null || copy.id != event.offerId) return;
          progress.value = null;
          copy.finish(
            copy.offer.files == (event.kind == RdpClipboardEventKind.files)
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
        if (files && event.content.files.isEmpty) return;
        _discardRemote();
        progress.value = null;
        final copy = _RemoteCopy(event.offerId);
        copy.offer = ClipboardOffer(
          fileCount: files ? event.content.files.length : 0,
          read: () => _readOffer(copy),
        );
        _remote = copy;
        unawaited(
          _applyRemote(event.content, ++_remoteSerial, offer: copy.offer),
        );
    }
  }

  void _discardRemote() {
    final copy = _remote;
    _remote = null;
    if (copy == null) return;
    copy.finish(null);
    (local as DeferredLocalClipboard).revoke(copy.offer);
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
    if (!_active || _disposed || !identical(_remote, copy)) return null;
    if (copy.result case final existing?) return existing.future;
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
      if (_active && !_disposed) onError('RDP 剪贴板传输失败，请重新复制');
    }
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _active = false;
    _generation++;
    _remoteSerial++;
    _discardRemote();
    _stopWatching();
    unawaited(_events.cancel());
    unawaited(
      (_activation ?? Future<void>.value())
          .then((_) => session.setClipboardActive(false))
          .catchError((Object _) {}),
    );
    progress.close();
  }
}
