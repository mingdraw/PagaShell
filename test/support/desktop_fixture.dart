import 'dart:async';
import 'dart:math';
import 'dart:typed_data';

import 'package:pagashell/application/rdp/desktop_tools.dart';
import 'package:pagashell/application/session/session.dart';
import 'package:pagashell/application/session/session_controller.dart';
import 'package:pagashell/domain/entities/host.dart';
import 'package:pagashell/domain/rdp/rdp_engine.dart';
import 'package:pagashell/domain/vnc/vnc_engine.dart';

import 'fake_rdp_engine.dart';
import 'fake_vnc_engine.dart';

Session desktopSession(RdpEngineSession engine, {String id = 'desktop-1'}) {
  final vnc = engine is VncEngineSession;
  return Session(
    id: id,
    host: Host(
      id: 'host-$id',
      name: vnc ? 'VNC test' : 'RDP test',
      hostname: 'desktop.invalid',
      username: 'private-user',
      note: 'private-note',
      serviceType: vnc ? ServiceType.vnc : ServiceType.rdp,
      port: vnc ? 5900 : 3389,
    ),
    kind: SessionKind.remoteDesktop,
    phase: SessionPhase.ready,
    desktopSession: engine,
  );
}

/// Keeps tool tests independent of a native renderer or external server.
class DesktopFixture {
  DesktopFixture(
    this.sessions,
    this.tools, {
    bool vnc = false,
    String id = 'desktop-1',
    Session? existing,
  }) {
    if (existing != null) {
      session = existing;
      engine = existing.desktopSession! as FakeRdpSession;
    } else {
      engine = vnc ? FakeVncSession() : FakeRdpSession();
      session = desktopSession(engine, id: id);
      sessions.sessions.add(session);
      sessions.activeSessionId.value = id;
    }
    view = DesktopView(
      visible: () => visible,
      backgroundReady: () => backgroundReady,
      size: () => size,
      revision: () => revision,
      sample: (_, _) async {
        samples++;
        return sample;
      },
      capture: (area, edge) async {
        captures.add(area);
        await pendingCapture;
        final scale = min(1, edge / max(area.width, area.height));
        return DesktopPixels(
          width: max(1, (area.width * scale).round()),
          height: max(1, (area.height * scale).round()),
          pngBase64: image,
          sample: sample,
        );
      },
      send: (input, valid) async {
        await pendingInput;
        if (!valid()) return false;
        sent.add(input);
        return true;
      },
    );
    tools.attach(engine, view);
  }

  final SessionController sessions;
  final DesktopTools tools;
  static const image = 'iVBORw0KGgoAAAANSUhEUgAAAAB0ZXN0';
  static const agent = (mcp: false, identity: 'agent');
  static const mcp = (mcp: true, identity: 42);
  late final Session session;
  late final FakeRdpSession engine;
  late final DesktopView view;
  bool visible = true;
  bool backgroundReady = false;
  DesktopSize? size = (width: 2560, height: 1440);
  int revision = 10;
  int samples = 0;
  Uint8List sample = Uint8List(64);
  final captures = <DesktopArea>[];
  final sent = <DesktopInput>[];
  Future<void>? pendingCapture;
  Future<void>? pendingInput;
  String? token;

  Map<String, dynamic> args(
    DesktopTool tool, [
    Map<String, dynamic> values = const {},
  ]) => {
    'session_id': session.id,
    if (tool != DesktopTool.status && tool != DesktopTool.release)
      'purpose': 'Check service',
    if (tool.needsFrame) 'frame_id': token,
    ...values,
  };

  Future<DesktopResult> call(
    DesktopTool tool, {
    Map<String, dynamic> values = const {},
    DesktopCaller caller = agent,
    DesktopGrant? grant,
    bool control = true,
    DesktopCheck? valid,
  }) async {
    final pending = tools.call(
      tool,
      args(tool, values),
      target: session,
      caller: caller,
      canControl: control,
      valid: valid ?? () => true,
    );
    if (grant != null) view.decide(view.prompt.value!, grant);
    final result = await pending;
    if (result.image != null) token = result.data['frame_id']! as String;
    return result;
  }

  Future<DesktopPrompt> prompt({DesktopPrompt? after}) async {
    for (var i = 0; i < 200; i++) {
      if (view.prompt.value case final prompt? when !identical(after, prompt)) {
        return prompt;
      }
      await Future<void>.delayed(const Duration(milliseconds: 2));
    }
    throw StateError('Missing desktop approval');
  }

  void dispose() {
    tools.detach(engine, view);
  }
}
