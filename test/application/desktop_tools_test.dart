import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:pagashell/application/rdp/desktop_tools.dart';
import 'package:pagashell/application/session/session_controller.dart';
import 'package:pagashell/domain/rdp/rdp_engine.dart';
import 'package:pagashell/domain/rdp/rdp_network_stats.dart';
import 'package:pagashell/domain/ssh/ssh_engine.dart';

import '../support/desktop_fixture.dart';
import '../support/fake_rdp_engine.dart';
import '../support/fake_vnc_engine.dart';

class _Ssh extends Fake implements SshEngine {}

void main() {
  late SessionController sessions;
  late DesktopTools tools;
  late DesktopFixture app;
  setUp(() {
    sessions = SessionController(engine: _Ssh());
    tools = DesktopTools(true.obs, sessions)..onInit();
    app = DesktopFixture(sessions, tools);
  });
  tearDown(() {
    tools.onClose();
    sessions.onClose();
  });

  const click = {'action': 'click', 'x': 1, 'y': 0};
  const text = {'text': '你好, RDP!'};

  for (final caller in [DesktopFixture.agent, DesktopFixture.mcp]) {
    testWidgets('${caller.mcp ? "MCP" : "Agent"} 连续控制跨越 24 小时仍可操作，且只由原调用方持有', (
      tester,
    ) async {
      await app.call(
        DesktopTool.screenshot,
        caller: caller,
        grant: DesktopGrant.control,
      );
      expect(app.view.blocksLocalInput, isTrue);
      await tester.pump(const Duration(days: 1));
      expect(app.view.continuous, isTrue);
      final other = caller.mcp ? DesktopFixture.agent : DesktopFixture.mcp;
      tools.revoke(other);
      expect(
        (await app.call(DesktopTool.screenshot, caller: other)).denied,
        isTrue,
      );
      final current = await app.call(DesktopTool.screenshot, caller: caller);
      expect(current.image, DesktopFixture.image);
      expect(app.view.prompt.value, isNull);
      final input = await app.call(
        DesktopTool.mouse,
        values: click,
        caller: caller,
      );
      expect(input.data['input_sent'], true);
      tools.revoke(caller);
      expect(app.view.active, isFalse);
      expect(app.view.blocksLocalInput, isFalse);
      expect(tools.mayShare(caller, app.session, app.token!), false);
    });
  }

  testWidgets('逐次批准输入长时间运行后仍可升级为连续控制', (tester) async {
    await app.call(DesktopTool.screenshot, grant: DesktopGrant.ask);
    expect(app.view.blocksLocalInput, isTrue);
    await tester.pump(const Duration(hours: 12));
    await app.call(DesktopTool.screenshot);
    final upgraded = await app.call(
      DesktopTool.mouse,
      values: click,
      grant: DesktopGrant.control,
    );
    expect(upgraded.data['input_sent'], true);
    await tester.pump(const Duration(hours: 1));
    expect(app.view.continuous, isTrue);
    expect(
      (await app.call(DesktopTool.screenshot)).image,
      DesktopFixture.image,
    );
    app.view.stop();
    expect(app.view.blocksLocalInput, isFalse);
  });

  testWidgets('逐次批准在全屏、分辨率变化时继续锁定，旧输入预览失效', (tester) async {
    await app.call(DesktopTool.screenshot, grant: DesktopGrant.ask);
    await tester.pump(const Duration(minutes: 4));
    app.view.cancelPendingApproval();
    expect(app.view.blocksLocalInput, isTrue);
    final pending = app.call(DesktopTool.mouse, values: click);
    final old = app.view.prompt.value!;
    app.view.resetObservation();
    expect((await pending).denied, isTrue);
    app.view.decide(old, DesktopGrant.control);
    expect(app.view.grant.value, DesktopGrant.ask);
    expect(app.view.prompt.value, isNull);
    expect(app.view.blocksLocalInput, isTrue);
    expect(app.sent, isEmpty);
    expect((await app.call(DesktopTool.mouse, values: click)).denied, isTrue);
    expect(
      (await app.call(DesktopTool.screenshot)).image,
      DesktopFixture.image,
    );
    await tester.pump(const Duration(days: 1));
    expect(app.view.blocksLocalInput, isTrue);
    app.view.stop();
  });

  for (final caller in [DesktopFixture.agent, DesktopFixture.mcp]) {
    for (final mode in [DesktopGrant.observe, DesktopGrant.ask]) {
      testWidgets(
        '${caller.mcp ? "MCP" : "Agent"} ${mode.name} 后台跨天监控仍有效，权限范围不变',
        (tester) async {
          await app.call(DesktopTool.screenshot, caller: caller, grant: mode);
          app
            ..backgroundReady = true
            ..visible = false;
          await tester.pump(const Duration(days: 1));
          expect(app.view.blocksLocalInput, mode == DesktopGrant.ask);
          expect(app.view.grant.value, mode);
          app.view.cancelPendingApproval();
          app.view.resetObservation();
          tools.resetObservations(caller);
          expect(
            (await app.call(DesktopTool.screenshot, caller: caller)).image,
            DesktopFixture.image,
          );
          expect(app.view.prompt.value, isNull);
          final input = app.call(
            DesktopTool.mouse,
            values: click,
            caller: caller,
          );
          if (mode == DesktopGrant.ask) {
            final stale = app.view.prompt.value!;
            await tester.pump(const Duration(seconds: 61));
            app.view.decide(stale, DesktopGrant.control);
          }
          expect((await input).denied, isTrue);
          expect(app.sent, isEmpty);
          expect(app.view.grant.value, mode);
          expect(app.view.prompt.value, isNull);
          expect(
            (await app.call(DesktopTool.screenshot, caller: caller)).image,
            DesktopFixture.image,
          );
          if (mode == DesktopGrant.ask) {
            final approved = await app.call(
              DesktopTool.mouse,
              values: click,
              caller: caller,
              grant: mode,
            );
            expect(approved.data['input_sent'], isTrue);
            expect(app.view.grant.value, mode);
          }
          tools.revoke(caller);
          expect(app.view.active, isFalse);
          expect(app.view.blocksLocalInput, isFalse);
        },
      );
    }
  }

  test('已授权的连接短暂截图失败时保留键鼠锁，旧坐标不能继续操作', () async {
    await app.call(DesktopTool.screenshot, grant: DesktopGrant.control);
    final gate = Completer<void>();
    app.pendingCapture = gate.future;
    final pending = app.call(DesktopTool.screenshot);
    await Future<void>.delayed(Duration.zero);
    gate.completeError(StateError('surface changed'));
    expect((await pending).data['error'], 'desktop_capture_failed');
    expect(app.view.blocksLocalInput, isTrue);
    expect((await app.call(DesktopTool.mouse, values: click)).denied, isTrue);
    app.pendingCapture = null;
    expect(
      (await app.call(DesktopTool.screenshot)).image,
      DesktopFixture.image,
    );
    expect(
      (await app.call(DesktopTool.mouse, values: click)).data['input_sent'],
      isTrue,
    );
    app.view.stop();
  });

  test('同一任务追加要求和分辨率变化仅使旧图失效，拒绝过期的在途截图', () async {
    await app.call(DesktopTool.screenshot, grant: DesktopGrant.control);
    tools.resetObservations(DesktopFixture.agent);
    expect(app.view.continuous, true);
    expect((await app.call(DesktopTool.mouse, values: click)).denied, true);
    final gate = Completer<void>();
    app.pendingCapture = gate.future;
    final pending = app.call(DesktopTool.screenshot);
    await Future<void>.delayed(Duration.zero);
    app.view.resetObservation();
    gate.complete();
    final stale = await pending;
    expect(stale.image, isNull);
    expect(stale.data['error'], 'screen_changed_take_screenshot');
    expect(app.view.continuous, isTrue);
    expect(
      (await app.call(DesktopTool.screenshot)).image,
      DesktopFixture.image,
    );
  });

  test(
    'first screenshot waits for the new viewer, still requires local approval',
    () async {
      app.dispose();
      final waiting = app.call(DesktopTool.screenshot);
      expect(app.view.active, isFalse);
      tools.attach(app.engine, app.view);
      final request = await app.prompt();
      expect(app.captures, isEmpty);
      app.view.decide(request, DesktopGrant.observe);
      expect((await waiting).image, DesktopFixture.image);
    },
  );

  test(
    'switching targets before a new viewer exists cannot grant hidden access',
    () async {
      app.dispose();
      final waiting = app.call(DesktopTool.screenshot);
      sessions.activeSessionId.value = 'another-desktop';
      tools.attach(app.engine, app.view);
      expect((await waiting).denied, isTrue);
      expect(app.view.active, isFalse);
      expect(app.captures, isEmpty);
    },
  );

  test(
    'a cursor blink during MCP verification is sampled before dispatch',
    () async {
      await app.call(
        DesktopTool.screenshot,
        caller: DesktopFixture.mcp,
        grant: DesktopGrant.control,
      );
      final result = await tools.call(
        DesktopTool.mouse,
        app.args(DesktopTool.mouse, click),
        target: app.session,
        caller: DesktopFixture.mcp,
        canControl: true,
        valid: () => true,
        verifyRequest: () async {
          app.revision++;
          return true;
        },
      );
      expect(app.samples, 1);
      expect(app.sent, hasLength(1));
      expect(result.data['input_sent'], true);
    },
  );

  test(
    'status reads cached telemetry without consent, capture or input',
    () async {
      final vnc = DesktopFixture(sessions, tools, vnc: true, id: 'vnc');
      (vnc.engine as FakeVncSession).emitNetworkStats(
        const RdpNetworkStats(rttMs: 29, fps: 23, packetLossPermille: 13),
      );
      final status = await vnc.call(DesktopTool.status, control: false);
      expect(status.data, containsPair('protocol', 'vnc'));
      expect(status.data['network'], containsPair('packet_loss_percent', 1.3));
      expect(status.data['network'], containsPair('rtt_ms', 29));
      expect(status.data['can_request_input'], isFalse);
      expect(status.data['width'], 2560);
      expect(status.image, isNull);
      expect(jsonEncode(status.data), isNot(contains('private-')));
      expect(vnc.view.active, isFalse);
      expect(vnc.captures, isEmpty);
      expect(vnc.samples, 0);
      expect(vnc.sent, isEmpty);
      expect((await app.call(DesktopTool.status)).data['protocol'], 'rdp');
    },
  );

  test(
    'disallow hidden or wrong target, stale grants and unapproved input',
    () async {
      final wrong = await app.call(
        DesktopTool.screenshot,
        values: {'session_id': 'other'},
      );
      expect(wrong.denied, isTrue);
      app.visible = false;
      expect((await app.call(DesktopTool.screenshot)).denied, isTrue);
      app.visible = true;
      app.size = null;
      expect((await app.call(DesktopTool.screenshot)).denied, isTrue);
      app.size = (width: 300, height: 400);
      expect(
        (await app.call(
          DesktopTool.type,
          values: {...text, 'frame_id': 'fake'},
        )).denied,
        isTrue,
      );
      final pending = app.call(DesktopTool.screenshot);
      final prompt = app.view.prompt.value!;
      expect(app.captures, isEmpty);
      app.view.decide(prompt, null);
      expect((await pending).denied, isTrue);
      final second = app.call(DesktopTool.screenshot, control: false);
      app.view.decide(prompt, DesktopGrant.control);
      expect(app.view.prompt.value, isNotNull);
      app.view.decide(app.view.prompt.value!, DesktopGrant.control);
      expect((await second).denied, isTrue);
      expect(app.view.active, isFalse);
      expect(app.captures, isEmpty);
      expect(app.sent, isEmpty);
    },
  );

  test(
    'observe is a hard limit and caller, frame and grant are isolated',
    () async {
      final shot = await app.call(
        DesktopTool.screenshot,
        grant: DesktopGrant.observe,
      );
      expect(shot.image, DesktopFixture.image);
      expect(shot.data['width'], 1280);
      expect(shot.data['height'], 720);
      expect(jsonEncode(shot.data), isNot(contains(DesktopFixture.image)));
      expect(
        (await app.call(DesktopTool.mouse, values: click)).data['error'],
        'desktop_observation_only',
      );
      expect(
        (await app.call(
          DesktopTool.type,
          caller: DesktopFixture.mcp,
          values: text,
        )).denied,
        isTrue,
      );
      await app.call(DesktopTool.release, caller: DesktopFixture.mcp);
      tools.revokeMcp();
      expect(app.view.active, isTrue);
      expect(
        tools.mayShare(DesktopFixture.agent, app.session, app.token!),
        isTrue,
      );
      expect(
        tools.mayShare(DesktopFixture.mcp, app.session, app.token!),
        isFalse,
      );
      final released = await app.call(DesktopTool.release);
      expect(released.data['released'], isTrue);
      expect(
        tools.mayShare(DesktopFixture.agent, app.session, app.token!),
        isFalse,
      );
      expect((await app.call(DesktopTool.mouse, values: click)).denied, isTrue);
      expect(app.sent, isEmpty);
    },
  );

  test(
    'one-shot approval, zoom coordinates, double-click and consumed token',
    () async {
      await app.call(DesktopTool.screenshot, grant: DesktopGrant.ask);
      final old = app.token;
      final zoom = await app.call(
        DesktopTool.zoom,
        values: {'x': 10, 'y': 7, 'width': 200, 'height': 120},
      );
      expect(app.captures.last, (x: 20, y: 14, width: 400, height: 240));
      expect(zoom.data['width'], 400);
      expect(
        (await app.call(
          DesktopTool.mouse,
          values: {...click, 'frame_id': old},
        )).denied,
        isTrue,
      );
      final pending = app.call(
        DesktopTool.mouse,
        values: {
          'action': 'double_click',
          'x': 399,
          'y': 239,
          'button': 'right',
        },
      );
      expect(app.sent, isEmpty);
      final approval = app.view.prompt.value!;
      expect(approval.preview, contains('419, 253'));
      expect(
        (await app.call(DesktopTool.screenshot)).data['error'],
        'desktop_busy',
      );
      app.view.decide(approval, DesktopGrant.ask);
      expect((await pending).data['input_sent'], isTrue);
      final events = app.sent.single.events.cast<RdpPointerInput>();
      expect(events.map((e) => e.flags), [
        0x0800,
        0xa000,
        0x2000,
        0xa000,
        0x2000,
      ]);
      expect(events.every((e) => e.x == 419 && e.y == 253), isTrue);
      expect((await app.call(DesktopTool.mouse, values: click)).denied, isTrue);
      expect(app.sent, hasLength(1));
      app.revision++;
      final next = await app.call(DesktopTool.wait);
      expect(next.data['timed_out'], isFalse);
      final type = app.call(DesktopTool.type, values: text);
      final request = app.view.prompt.value!;
      expect(request.preview, text['text']);
      app.view.decide(request, null);
      expect((await type).denied, isTrue);
      expect(app.view.active, isFalse);
      expect(app.sent, hasLength(1));
    },
  );

  for (final vnc in [false, true]) {
    test(
      '${vnc ? "VNC" : "RDP"} balanced keyboard, Unicode, drag, move and wheel',
      () async {
        final target = vnc
            ? DesktopFixture(sessions, tools, vnc: true, id: 'vnc')
            : app;
        await target.call(DesktopTool.screenshot, grant: DesktopGrant.control);
        final key = await target.call(
          DesktopTool.keyboard,
          values: {
            'keys': ['Ctrl', 'Shift', 'Esc'],
          },
        );
        expect(key.data['input_sent'], isTrue);
        final keys = target.sent.single.events.cast<RdpKeyInput>();
        final expected = vnc ? [0xffe3, 0xffe1, 0xff1b] : [0x1d, 0x2a, 0x01];
        expect(keys.map((e) => e.scanCode), [
          ...expected,
          ...expected.reversed,
        ]);
        expect(keys.map((e) => e.down), [
          true,
          true,
          true,
          false,
          false,
          false,
        ]);
        await target.call(DesktopTool.screenshot);
        await target.call(
          DesktopTool.keyboard,
          values: {
            'keys': ['Win', 'ArrowUp'],
          },
        );
        final up = target.sent.last.events[1] as RdpKeyInput;
        expect(up.extended, !vnc);
        expect(up.scanCode, vnc ? 0xff52 : 0x48);
        await target.call(DesktopTool.screenshot);
        await target.call(DesktopTool.type, values: text);
        expect(target.sent.last.text, text['text']);
        expect(target.sent.last.events, isEmpty);
        await target.call(DesktopTool.screenshot);
        await target.call(
          DesktopTool.mouse,
          values: {...click, 'action': 'drag', 'end_x': 1279, 'end_y': 719},
        );
        final drag = target.sent.last.events.cast<RdpPointerInput>();
        expect((drag.first.x, drag.first.y), (3, 1));
        expect(drag[1].flags, 0x9000);
        expect(
          (drag.last.x, drag.last.y, drag.last.flags),
          (2559, 1439, 0x1000),
        );
        await target.call(DesktopTool.screenshot);
        await target.call(
          DesktopTool.mouse,
          values: {...click, 'action': 'move'},
        );
        expect(
          (target.sent.last.events.single as RdpPointerInput).flags,
          0x800,
        );
        await target.call(DesktopTool.screenshot);
        await target.call(
          DesktopTool.mouse,
          values: {
            ...click,
            'action': 'scroll',
            'ticks': 8,
            'horizontal': true,
          },
        );
        final wheel = target.sent.last.events.cast<RdpPointerInput>().skip(1);
        expect(
          wheel.every((e) => e.flags == 0x500 && e.wheel <= (vnc ? 960 : 255)),
          isTrue,
        );
        expect(wheel.fold<int>(0, (total, e) => total + e.wheel), 960);
        expect(target.samples, 0);
      },
    );
  }

  test(
    'strict validation rejects malformed, sensitive and unbounded actions',
    () async {
      await app.call(DesktopTool.screenshot, grant: DesktopGrant.control);
      for (final (tool, values) in <(DesktopTool, Map<String, dynamic>)>[
        (DesktopTool.mouse, {...click, 'x': 1280}),
        (DesktopTool.mouse, {...click, 'x': 1.5}),
        (DesktopTool.mouse, {...click, 'action': 'drag'}),
        (DesktopTool.mouse, {...click, 'action': 'scroll', 'ticks': 9}),
        (DesktopTool.mouse, {...click, 'action': 'move', 'button': 'right'}),
        (DesktopTool.zoom, {'x': 1279, 'y': 0, 'width': 2, 'height': 1}),
        (DesktopTool.wait, {'timeout_ms': 100, 'settle_ms': 200}),
        (DesktopTool.screenshot, {'max_edge': 1601}),
        (DesktopTool.screenshot, {'desktopClientId': 2}),
        (DesktopTool.type, {'text': 'a\nb'}),
        (DesktopTool.type, {'text': '\u202esecret'}),
        (DesktopTool.type, {'text': 'password=very-secret'}),
        (DesktopTool.type, {'text': 'x' * 1025}),
        (
          DesktopTool.keyboard,
          {
            'keys': ['ctrl', 'control', 'Esc'],
          },
        ),
        (
          DesktopTool.keyboard,
          {
            'keys': ['Ctrl', 'V'],
          },
        ),
        (
          DesktopTool.keyboard,
          {
            'keys': ['shift', 'insert'],
          },
        ),
        (
          DesktopTool.keyboard,
          {
            'keys': ['ctrl', 'alt', 'del'],
          },
        ),
        (
          DesktopTool.keyboard,
          {
            'keys': ['a', 'b'],
          },
        ),
        (
          DesktopTool.keyboard,
          {
            'keys': ['unknown'],
          },
        ),
      ]) {
        final result = await app.call(tool, values: values);
        expect(result.isError, isTrue, reason: values.toString());
        expect(result.image, isNull);
      }
      expect(app.sent, isEmpty);
      expect(app.captures, hasLength(1));
      expect(
        (await app.call(DesktopTool.type, values: text, control: false)).denied,
        isTrue,
      );
    },
  );

  test(
    'scene changes and resizing invalidate input, minor changes are tolerated',
    () async {
      await app.call(DesktopTool.screenshot, grant: DesktopGrant.control);
      app.revision++;
      app.sample = Uint8List.fromList(List.filled(64, 255));
      expect(
        (await app.call(DesktopTool.mouse, values: click)).data['error'],
        'screen_changed_take_screenshot',
      );
      expect(app.samples, 1);
      expect(app.sent, isEmpty);
      await app.call(DesktopTool.screenshot);
      app.size = (width: 1920, height: 1080);
      expect((await app.call(DesktopTool.mouse, values: click)).denied, isTrue);
      app.sample = Uint8List(400);
      await app.call(DesktopTool.screenshot);
      app.revision++;
      app.sample = Uint8List(400)..[0] = 255;
      expect(
        (await app.call(DesktopTool.mouse, values: click)).isError,
        isFalse,
      );
      expect(app.sent, hasLength(1));
    },
  );

  test('small overlay on the intended target invalidates a click and consumes the stale frame', () async {
    app.sample = Uint8List(128 * 72 * 4);
    await app.call(DesktopTool.screenshot, grant: DesktopGrant.control);
    final before = app.sample;
    app.sample = Uint8List.fromList(before)..fillRange(0, 12, 255);
    app.revision++;
    final blocked = await app.call(DesktopTool.mouse, values: click);
    expect(blocked.data['error'], 'screen_changed_take_screenshot');
    app.sample = before;
    app.revision++;
    expect((await app.call(DesktopTool.mouse, values: click)).denied, isTrue);
    expect(app.sent, isEmpty);
  });

  test(
    'no polling capture while waiting and bounded timeout returns a new image',
    () async {
      await app.call(DesktopTool.screenshot, grant: DesktopGrant.control);
      final first = app.token;
      final wait = await app.call(
        DesktopTool.wait,
        values: {'timeout_ms': 100},
      );
      expect(wait.data['timed_out'], isTrue);
      expect(app.token, isNot(first));
      expect(wait.image, DesktopFixture.image);
      final stable = await app.call(
        DesktopTool.wait,
        values: {'wait_for': 'stable', 'settle_ms': 100, 'timeout_ms': 300},
      );
      expect(stable.data['timed_out'], isFalse);
      expect(app.captures, hasLength(3));
      expect(app.samples, 0);
      final pending = app.call(DesktopTool.wait);
      await app.call(DesktopTool.release);
      expect((await pending).denied, isTrue);
      expect(app.captures, hasLength(3));
    },
  );

  test(
    'stop, feature change and client disconnect revoke outstanding work',
    () async {
      final prompt = app.call(DesktopTool.screenshot);
      tools.enabled.value = false;
      expect((await prompt).denied, isTrue);
      expect((await app.call(DesktopTool.status)).denied, isTrue);
      tools.enabled.value = true;
      final pause = Completer<void>();
      app.pendingCapture = pause.future;
      final shot = app.call(
        DesktopTool.screenshot,
        grant: DesktopGrant.control,
        caller: DesktopFixture.mcp,
      );
      await Future<void>.delayed(Duration.zero);
      expect(app.captures, hasLength(1));
      tools.revokeMcp();
      pause.complete();
      expect((await shot).image, isNull);
      await app.call(DesktopTool.screenshot, grant: DesktopGrant.control);
      final barrier = Completer<void>();
      app.pendingInput = barrier.future;
      final input = app.call(DesktopTool.mouse, values: click);
      app.view.stop();
      barrier.complete();
      expect((await input).denied, isTrue);
      expect(app.sent, isEmpty);
      expect(app.view.active, isFalse);
    },
  );

  test(
    'a small new prompt can redirect typing anywhere on the desktop',
    () async {
      app.sample = Uint8List(128 * 72 * 4);
      await app.call(DesktopTool.screenshot, grant: DesktopGrant.control);
      app.sample = Uint8List.fromList(app.sample)..fillRange(1024, 1056, 255);
      app.revision++;
      final result = await app.call(DesktopTool.type, values: text);
      expect(result.data['error'], 'screen_changed_take_screenshot');
      expect(app.sent, isEmpty);
    },
  );

  test('an update after checking the scene cancels unsent gestures', () async {
    await app.call(DesktopTool.screenshot, grant: DesktopGrant.control);
    final gate = Completer<void>();
    app.pendingInput = gate.future;
    final input = app.call(DesktopTool.mouse, values: click);
    await Future<void>.delayed(Duration.zero);
    app.revision++;
    gate.complete();
    expect((await input).data['error'], 'screen_changed_take_screenshot');
    expect(app.sent, isEmpty);
    expect((await app.call(DesktopTool.mouse, values: click)).denied, isTrue);
  });

  test('a reconnected tab with the same id cannot inherit access or a queued gesture', () async {
    await app.call(DesktopTool.screenshot, grant: DesktopGrant.control);
    final barrier = Completer<void>();
    app.pendingInput = barrier.future;
    final input = app.call(DesktopTool.mouse, values: click);
    sessions.sessions[0] = desktopSession(FakeRdpSession());
    barrier.complete();
    expect((await input).denied, isTrue);
    expect(app.sent, isEmpty);
    expect(app.view.active, isFalse);
    expect((await app.call(DesktopTool.status)).denied, isTrue);
  });
}
