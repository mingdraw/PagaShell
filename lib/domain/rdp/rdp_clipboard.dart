import 'rdp_engine.dart';

class ClipboardContent {
  // Keep the public argument name while normalizing file representations.
  // ignore: prefer_initializing_formals
  const ClipboardContent({String? text, this.files = const []}) : _text = text;
  final String? _text;
  final List<String> files;

  /// File lists take precedence over a textual representation of their paths.
  String? get text => files.isEmpty ? _text : null;

  bool sameAs(ClipboardContent other) =>
      text == other.text &&
      files.length == other.files.length &&
      Iterable<int>.generate(files.length)
          .every((i) => files[i] == other.files[i]);
}

class ClipboardSnapshot {
  const ClipboardSnapshot(
    this.changeId,
    this.content, {
    this.isRemoteOffer = false,
  });
  final String changeId;
  final ClipboardContent content;

  /// Reading the active remote offer must never fetch or send its contents.
  final bool isRemoteOffer;
}

/// Metadata for a copy that remains on the peer until the OS requests it.
class ClipboardOffer {
  const ClipboardOffer({this.fileCount = 0, required this.read});

  /// One system pasteboard item per top-level file or directory.
  final int fileCount;
  bool get files => fileCount > 0;
  final Future<ClipboardContent?> Function() read;
}

abstract interface class LocalClipboard {
  Future<ClipboardSnapshot> read();

  /// Null if another app changed the clipboard before this conditional write.
  Future<ClipboardSnapshot?> write(
    ClipboardContent content, {
    required String expectedChangeId,
  });
}

abstract interface class ObservableLocalClipboard implements LocalClipboard {
  /// Null when the platform has no clipboard change notifications.
  Stream<void>? get changes;
}

abstract interface class DeferredLocalClipboard implements LocalClipboard {
  Future<ClipboardSnapshot?> offer(
    ClipboardOffer copy, {
    required String expectedChangeId,
  });
  void revoke(ClipboardOffer copy);
}

enum RdpClipboardEventKind {
  ready,
  text,
  files,
  receiving,
  error,
  textOffer,
  fileList,
  offerCleared,
  fileOffer,
}

class RdpClipboardEvent {
  const RdpClipboardEvent({
    required this.kind,
    this.offerId = 0,
    this.content = const ClipboardContent(),
    this.transferred = 0,
    this.total = 0,
    this.error,
  });
  final RdpClipboardEventKind kind;
  final int offerId;
  final ClipboardContent content;
  final int transferred;
  final int total;
  final String? error;
}

/// Optional clipboard capability for RDP and VNC sessions.
abstract interface class RdpClipboardSession implements RdpEngineSession {
  Stream<RdpClipboardEvent> get clipboardEvents;
  Future<void> setClipboardActive(bool active);
  Future<void> updateClipboard(ClipboardContent content);
  Future<void> requestClipboard(int offerId, {bool fileListOnly = false});
  Future<void> prepareClipboardPaste();
  Future<void> cancelClipboardTransfer();
}
