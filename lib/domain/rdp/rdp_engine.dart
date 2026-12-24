import 'dart:typed_data';

import '../entities/host.dart';
import '../ssh/host_key.dart';
import '../ssh/ssh_engine.dart';
import 'rdp_network_stats.dart';

abstract interface class RdpEngine {
  Future<RdpEngineSession> connectDesktop(
    Host host,
    SshCredentials credentials, {
    required HostKeyVerifier verifyHostKey,
    Future<void>? cancelled,
    SshGateway? gateway,
    bool? audioPlaybackOverride,
  });
}

class RdpFrame {
  const RdpFrame({
    required this.width,
    required this.height,
    required this.rgba,
    this.x = 0,
    this.y = 0,
    int? patchWidth,
    int? patchHeight,
    this.tiles = const [],
    this.cursor,
    this.textureId,
  }) : patchWidth = patchWidth ?? width,
       patchHeight = patchHeight ?? height;
  final int width;
  final int height;
  final int x;
  final int y;
  final int patchWidth;
  final int patchHeight;
  final Uint8List rgba;

  /// Atlas source/destination rectangles; empty for a single rectangle frame.
  final List<RdpTile> tiles;
  final RdpCursor? cursor;

  /// Native desktop presentation. Such frames carry dimensions and cursor
  /// metadata, without an RGBA payload.
  final int? textureId;
}

class RdpTile {
  const RdpTile({
    required this.x,
    required this.y,
    required this.width,
    required this.height,
    required this.sourceX,
    required this.sourceY,
  });
  final int x;
  final int y;
  final int width;
  final int height;
  final int sourceX;
  final int sourceY;
}

enum RdpCursorKind { system, hidden, bitmap }

class RdpCursor {
  const RdpCursor({
    required this.kind,
    this.width = 0,
    this.height = 0,
    this.hotspotX = 0,
    this.hotspotY = 0,
    required this.rgba,
  });
  final RdpCursorKind kind;
  final int width;
  final int height;
  final int hotspotX;
  final int hotspotY;
  final Uint8List rgba;
}

abstract interface class RdpEngineSession {
  Stream<RdpFrame> get frames;
  Future<void> key(int scanCode, {required bool down, bool extended = false});
  Future<void> pointer(int x, int y, int flags, {int wheel = 0});
  Future<void> text(String text);

  /// True once the display request was sent; actual size arrives in [frames].
  /// False when the remote server does not offer dynamic Display Control.
  Future<bool> resize(int width, int height);
  Future<void> close();
}

/// Lets a viewer distinguish tab visibility from a transient decoding pause.
abstract interface class RdpFrameVisibilitySession {
  void setFramesVisible(bool visible);
}

/// Releases presentation-only resources while the workspace is hidden.
/// The remote desktop session remains connected and can be resumed in place.
abstract interface class RdpPresentationSession {
  Future<void> suspendPresentation();
  Future<void> resumePresentation();
}

sealed class RdpInputEvent {
  const RdpInputEvent();
}

final class RdpKeyInput extends RdpInputEvent {
  const RdpKeyInput(this.scanCode, {required this.down, this.extended = false});

  final int scanCode;
  final bool down;
  final bool extended;
}

final class RdpPointerInput extends RdpInputEvent {
  const RdpPointerInput(this.x, this.y, this.flags, {this.wheel = 0});

  final int x;
  final int y;
  final int flags;
  final int wheel;
}

abstract interface class RdpBatchInputSession implements RdpEngineSession {
  Future<void> inputBatch(List<RdpInputEvent> events);
}

abstract interface class RdpKeyboardSyncSession implements RdpEngineSession {
  Future<void> synchronizeKeyboard(int toggleFlags);
}

abstract interface class RdpNetworkSession implements RdpEngineSession {
  RdpNetworkStats? get latestNetworkStats;
  Stream<RdpNetworkStats> get networkStats;
  Future<void> setQualityMode(RdpQualityMode mode);
}

/// A muted RDP stream still receives and acknowledges audio packets.
enum DesktopAudioMode { playing, muted, disabled }

abstract interface class RdpAudioSession implements RdpEngineSession {
  DesktopAudioMode get audioMode;

  /// Controls local RDP playback or the live VNC audio subscription.
  /// Changing RDP channel negotiation requires a new connection.
  Future<void> setAudioPlayback(bool enabled);
}

/// 远程桌面拒绝了可重新输入的凭据；账号状态或协议错误不属于此类。
class DesktopAuthenticationException extends SshEngineException {
  const DesktopAuthenticationException(
    String message, {
    this.requiresUsername = false,
    Object? cause,
  }) : super(message, cause);

  /// 远端要求输入用户名与密码（例如 macOS 屏幕共享 ARD 认证）。
  final bool requiresUsername;
}

class RdpAuthenticationException extends DesktopAuthenticationException {
  const RdpAuthenticationException(super.message, {super.cause});
}

/// The RDP server ended the session with a graphics reset or encoding error.
class RdpGraphicsException extends SshEngineException {
  const RdpGraphicsException(String message, {Object? cause})
    : super(message, cause);
}

/// The requested size exceeds the server's limits, or the resize timed out.
class RdpResolutionChangeException extends SshEngineException {
  const RdpResolutionChangeException(String message, {Object? cause})
    : super(message, cause);
}
