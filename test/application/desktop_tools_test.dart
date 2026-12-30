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

  DesktopFixture withText(FakeDesktopText reader, {bool vnc = false}) {
    final service = DesktopTools(true.obs, sessions, textRecognizer: reader)
      ..onInit();
    addTearDown(service.onClose);
    return DesktopFixture(sessions, service, id: 'capture', vnc: vnc);
  }

  test('识别不重复截图，局部采用详细识别，失败时可继续看图', () async {
    final reader = FakeDesktopText();
    final subject = withText(reader);
    final first = await subject.call(
      DesktopTool.screenshot,
      grant: DesktopGrant.observe,
    );
    expect(first.text.matches, ['UNIT1234-XY']);
    expect(first.data.toString(), isNot(contains('UNIT1234')));
    reader.lines = [ocrLine('容量 16 GB')];
    final detail = await subject.call(
      DesktopTool.zoom,
      values: {'x': 10, 'y': 20, 'width': 160, 'height': 80},
    );
    expect(detail.text.matches, ['容量 16 GB']);
    expect(reader.calls, [false, true]);
    expect(subject.captures, hasLength(2));
    reader.fail = true;
    final fallback = await subject.call(DesktopTool.screenshot);
    expect(fallback.text.fields, isEmpty);
    expect(fallback.image, DesktopFixture.image);
    expect(subject.captures, hasLength(3));
    expect(subject.sent, isEmpty);
  });

  test('VNC 识别中断开 MCP 不发布图文，未排队等待旧识别的另一个会话仍可观察', () async {
    final gate = Completer<void>();
    final reader = FakeDesktopText()..pending = gate.future;
    final vnc = withText(reader, vnc: true);
    final pending = vnc.call(
      DesktopTool.screenshot,
      grant: DesktopGrant.observe,
      caller: DesktopFixture.mcp,
      control: false,
    );
    await reader.started.future;
    final other = DesktopFixture(sessions, vnc.tools, id: 'other-rdp');
    final result = await other.call(
      DesktopTool.screenshot,
      grant: DesktopGrant.observe,
    );
    expect(result.image, DesktopFixture.image);
    expect(result.text.fields, isEmpty);
    expect(reader.calls, hasLength(1));
    vnc.tools.revoke(DesktopFixture.mcp);
    gate.complete();
    final cancelled = await pending;
    expect(cancelled.denied, isTrue);
    expect(cancelled.text.fields, isEmpty);
    expect(cancelled.image, isNull);
    expect(reader.strips, isEmpty);
    expect(vnc.view.active, isFalse);
    expect(other.view.active, isTrue);
  });

  testWidgets('超时回退截图，迟到的识别不复读或重放输入', (tester) async {
    final gate = Completer<void>();
    final reader = FakeDesktopText()..pending = gate.future;
    final subject = withText(reader);
    final pending = subject.call(
      DesktopTool.screenshot,
      grant: DesktopGrant.control,
    );
    await tester.pump();
    expect(reader.started.isCompleted, isTrue);
    await tester.pump(const Duration(milliseconds: 1150));
    final result = await pending;
    expect(result.image, DesktopFixture.image);
    expect(result.text.fields, isEmpty);
    gate.complete();
    await tester.pump();
    expect(reader.strips, isEmpty);
    final moved = await subject.call(
      DesktopTool.mouse,
      values: {...click, 'action': 'move'},
    );
    expect(moved.data['input_sent'], isTrue);
    expect(reader.calls, hasLength(1));
    expect(subject.sent, hasLength(1));
    expect(subject.captures, hasLength(1));
  });

  for (final vnc in [false, true]) {
    testWidgets('${vnc ? "VNC" : "RDP"} 只读自动配合逐次批准只放行鼠标，每次按键和文字仍要确认', (
      tester,
    ) async {
      final target = vnc
          ? DesktopFixture(sessions, tools, vnc: true, id: 'vnc')
          : app;
      final first = await target.call(
        DesktopTool.screenshot,
        autoMouse: true,
        grant: DesktopGrant.ask,
      );
      expect(first.data['access'], 'ask');
      expect(first.data['auto_mouse'], true);
      final status = await target.call(DesktopTool.status);
      expect(status.data['can_request_input'], true);
      expect(status.data['auto_mouse'], true);
      final other = await target.call(
        DesktopTool.status,
        caller: DesktopFixture.mcp,
      );
      expect(other.data['can_request_screenshot'], false);
      expect(other.data['can_request_input'], false);
      expect(other.data, isNot(contains('auto_mouse')));
      expect(other.data, isNot(contains('access')));
      expect(target.view.blocksLocalInput, isTrue);
      target
        ..visible = false
        ..backgroundReady = true;
      await tester.pump(const Duration(days: 1));
      for (final action in [
        'move',
        'click',
        'double_click',
        'drag',
        'scroll',
      ]) {
        await target.call(DesktopTool.screenshot);
        final pending = target.call(
          DesktopTool.mouse,
          values: {
            'action': action,
            'x': 50,
            'y': 60,
            if (action == 'drag') ...{'end_x': 120, 'end_y': 150},
            if (action == 'scroll') 'ticks': 2,
          },
        );
        expect(target.view.prompt.value, isNull);
        expect((await pending).data['input_sent'], isTrue);
        expect(
          (await target.call(DesktopTool.mouse, values: click)).denied,
          isTrue,
        );
      }
      expect(target.sent, hasLength(5));
      for (final tool in [
        DesktopTool.keyboard,
        DesktopTool.type,
        DesktopTool.keyboard,
      ]) {
        await target.call(DesktopTool.screenshot);
        final count = target.sent.length;
        final pending = target.call(
          tool,
          autoMouse: true,
          values: tool == DesktopTool.type
              ? text
              : {
                  'keys': ['Esc'],
                },
        );
        final request = target.view.prompt.value!;
        expect(request.autoMouse, isFalse);
        expect(target.sent, hasLength(count));
        target.view.decide(request, DesktopGrant.ask);
        expect((await pending).data['input_sent'], isTrue);
        expect(target.sent, hasLength(count + 1));
        expect(target.view.grant.value, DesktopGrant.ask);
      }
      await target.call(DesktopTool.screenshot);
      expect(
        (await target.call(
          DesktopTool.mouse,
          values: click,
        )).data['input_sent'],
        true,
      );
      tools.revoke(DesktopFixture.agent);
      expect(target.view.blocksLocalInput, isFalse);
      expect(target.view.active, isFalse);
    });
  }

  for (final vnc in [false, true]) {
    test('${vnc ? "VNC" : "RDP"} 修饰键拖动与重复导航逐次确认，三击可直接操作', () async {
      final target = vnc
          ? DesktopFixture(sessions, tools, vnc: true, id: 'vnc')
          : app;
      await target.call(
        DesktopTool.screenshot,
        grant: DesktopGrant.ask,
        autoMouse: true,
      );
      final drag = target.call(
        DesktopTool.mouse,
        values: {
          ...click,
          'action': 'drag',
          'modifiers': ['Control', 'Shift'],
          'end_x': 40,
          'end_y': 25,
        },
      );
      final prompt = target.view.prompt.value!;
      expect(prompt.preview, contains('ctrl + shift + drag'));
      expect(target.sent, isEmpty);
      target.view.decide(prompt, DesktopGrant.ask);
      expect((await drag).data['input_sent'], true);
      final events = target.sent.single.events;
      final ctrl = vnc ? 0xffe3 : 0x1d;
      final shift = vnc ? 0xffe1 : 0x2a;
      expect(events.whereType<RdpKeyInput>().map((e) => (e.scanCode, e.down)), [
        (ctrl, true),
        (shift, true),
        (shift, false),
        (ctrl, false),
      ]);
      expect(
        events.sublist(2, events.length - 2).every((e) => e is RdpPointerInput),
        true,
      );
      expect(events.whereType<RdpPointerInput>().last.x, 81);
      await target.call(DesktopTool.screenshot);
      final repeated = target.call(
        DesktopTool.keyboard,
        values: {
          'keys': ['Shift', 'ArrowRight'],
          'repeat': 12,
        },
      );
      final keys = target.view.prompt.value!;
      expect(keys.preview, 'shift + right × 12');
      target.view.decide(keys, DesktopGrant.ask);
      expect((await repeated).data['input_sent'], true);
      final right = vnc ? 0xff53 : 0x4d;
      expect(
        target.sent.last.events.cast<RdpKeyInput>().map(
          (e) => (e.scanCode, e.down),
        ),
        [
          (shift, true),
          for (var i = 0; i < 12; i++) ...[(right, true), (right, false)],
          (shift, false),
        ],
      );
      await target.call(DesktopTool.screenshot);
      final triple = target.call(
        DesktopTool.mouse,
        values: {...click, 'action': 'triple_click'},
      );
      expect(target.view.prompt.value, isNull);
      expect((await triple).data['input_sent'], true);
      expect(
        target.sent.last.events.cast<RdpPointerInput>().map((e) => e.flags),
        [0x0800, 0x9000, 0x1000, 0x9000, 0x1000, 0x9000, 0x1000],
      );
    });
  }

  test('MCP 和普通逐次审批不能跳过鼠标预览，后续调用不会扩大原有授权', () async {
    for (final caller in [DesktopFixture.agent, DesktopFixture.mcp]) {
      for (final canControl in [false, true]) {
        final pending = app.call(
          DesktopTool.screenshot,
          caller: caller,
          control: canControl,
          autoMouse: caller.mcp || !canControl,
        );
        final prompt = app.view.prompt.value!;
        expect(prompt.autoMouse, isFalse);
        app.view.decide(prompt, DesktopGrant.ask);
        final result = await pending;
        expect(result.denied, !canControl);
        if (canControl) {
          final mouse = app.call(
            DesktopTool.mouse,
            caller: caller,
            values: click,
            autoMouse: true,
          );
          expect(app.view.prompt.value?.tool, DesktopTool.mouse);
          app.view.stop();
          expect((await mouse).denied, true);
        }
        expect(app.view.active, isFalse);
      }
    }
    expect(app.captures, hasLength(2));
    await app.call(
      DesktopTool.screenshot,
      autoMouse: true,
      grant: DesktopGrant.observe,
    );
    expect(
      (await app.call(
        DesktopTool.mouse,
        values: click,
        autoMouse: true,
      )).denied,
      true,
    );
    expect(
      (await app.call(DesktopTool.status)).data['can_request_input'],
      false,
    );
    expect(app.sent, isEmpty);
  });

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
      var checks = 0;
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
          if (++checks == 1) app.revision++;
          return true;
        },
      );
      expect(checks, 2);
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
        (
          DesktopTool.mouse,
          {
            ...click,
            'modifiers': ['Ctrl', 'Control'],
          },
        ),
        (
          DesktopTool.mouse,
          {
            ...click,
            'modifiers': ['a'],
          },
        ),
        (DesktopTool.mouse, {...click, 'modifiers': <String>[]}),
        (DesktopTool.mouse, {...click, 'observe': 'unexpected'}),
        (DesktopTool.mouse, {...click, 'auto_mouse': true}),
        (
          DesktopTool.mouse,
          {
            ...click,
            'keys': ['Enter'],
          },
        ),
        (
          DesktopTool.keyboard,
          {
            'keys': ['Enter'],
            'repeat': 2,
          },
        ),
        (
          DesktopTool.keyboard,
          {
            'keys': ['Left'],
            'repeat': 0,
          },
        ),
        (
          DesktopTool.keyboard,
          {
            'keys': ['Left'],
            'repeat': 13,
          },
        ),
        (DesktopTool.wait, {'timeout_ms': 30001}),
        (DesktopTool.wait, {'observe': 'none'}),
        (DesktopTool.screenshot, {'observe': 'same'}),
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
      app.sample = Uint8List.fromList(List.filled(app.sample.length, 255));
      expect(
        (await app.call(DesktopTool.mouse, values: click)).data['error'],
        'screen_changed_take_screenshot',
      );
      expect(app.samples, 1);
      expect(app.sent, isEmpty);
      await app.call(DesktopTool.screenshot);
      app.size = (width: 1920, height: 1080);
      expect((await app.call(DesktopTool.mouse, values: click)).denied, isTrue);
      app.sample = Uint8List(256 * 144 * 4);
      await app.call(DesktopTool.screenshot);
      app.revision++;
      app.sample = Uint8List(app.sample.length)..[0] = 255;
      expect(
        (await app.call(DesktopTool.mouse, values: click)).isError,
        isFalse,
      );
      expect(app.sent, hasLength(1));
    },
  );

  test('small overlay on the intended target invalidates a click and consumes the stale frame', () async {
    app.size = (width: 1280, height: 720);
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

  test('显式只要回执时不取图，仍消耗该帧的输入权限', () async {
    app.onInput = () => app.revision++;
    for (final (tool, values) in <(DesktopTool, Map<String, dynamic>)>[
      (DesktopTool.mouse, click),
      (
        DesktopTool.keyboard,
        {
          'keys': ['Tab'],
        },
      ),
      (DesktopTool.type, text),
    ]) {
      await app.call(
        DesktopTool.screenshot,
        grant: app.captures.isEmpty ? DesktopGrant.control : null,
      );
      final captures = app.captures.length;
      final sent = app.sent.length;
      final args = {...values, 'observe': 'none'};
      final receipt = await app.call(tool, values: args);
      expect(receipt.data['input_sent'], true);
      expect(receipt.image, isNull);
      expect((await app.call(tool, values: args)).denied, true);
      expect(app.captures, hasLength(captures));
      expect(app.sent, hasLength(sent + 1));
    }
  });

  test('操作并回看保留局部坐标，切回全图后旧帧不能重放', () async {
    app.onInput = () => app.revision++;
    await app.call(DesktopTool.screenshot, grant: DesktopGrant.control);
    await app.call(
      DesktopTool.zoom,
      values: {'x': 100, 'y': 50, 'width': 200, 'height': 100},
    );
    final old = app.token;
    final crop = app.captures.last;
    expect(crop, (x: 200, y: 100, width: 400, height: 200));
    final result = await app.call(
      DesktopTool.mouse,
      values: {...click, 'observe': 'same'},
    );
    expect(result.data, containsPair('input_sent', true));
    expect(result.data['timed_out'], false);
    expect(result.image, isNotNull);
    expect(app.captures.last, crop);
    expect(app.token, isNot(old));
    final start = app.sent.single.events.first as RdpPointerInput;
    expect((start.x, start.y), (201, 100));
    expect(
      (await app.call(
        DesktopTool.mouse,
        values: {...click, 'frame_id': old},
      )).denied,
      true,
    );
    final full = await app.call(
      DesktopTool.keyboard,
      values: {
        'keys': ['Tab'],
        'repeat': 2,
        'observe': 'screen',
      },
    );
    expect(full.data['input_sent'], true);
    expect((full.data['width'], full.data['height']), (1280, 720));
    expect(app.captures.last, (x: 0, y: 0, width: 2560, height: 1440));
    expect(app.sent, hasLength(2));
    expect(app.captures, hasLength(4));
  });

  test('监控省略相同 PNG，像素有细微变化时返回新图，不能重新使用已消耗的输入权限', () async {
    app.digest = 'initial';
    await app.call(DesktopTool.screenshot, grant: DesktopGrant.control);
    final original = app.token;
    const wait = {'observe': 'changes', 'timeout_ms': 100};
    final unchanged = await app.call(DesktopTool.wait, values: wait);
    expect(unchanged.image, isNull);
    expect(unchanged.data['unchanged'], true);
    expect(unchanged.data['timed_out'], true);
    expect(app.token, isNot(original));
    expect(app.captures, hasLength(1));
    app.onInput = () => app.revision++;
    final receipt = await app.call(
      DesktopTool.type,
      values: {...text, 'observe': 'changes'},
    );
    expect(receipt.data['input_sent'], true);
    expect(receipt.data['observe_again'], true);
    expect(receipt.data['unchanged'], true);
    expect(receipt.image, isNull);
    expect(app.captures, hasLength(2));
    expect((await app.call(DesktopTool.mouse, values: click)).denied, true);
    expect(app.sent, hasLength(1));
    // Deliberately leave the safety thumbnail unchanged.
    app.revision++;
    app.digest = 'one pixel changed';
    final changed = await app.call(DesktopTool.wait, values: wait);
    expect(changed.image, isNotNull);
    expect(changed.data, isNot(contains('unchanged')));
    expect(app.captures, hasLength(3));
    app.onInput = null;
    expect(
      (await app.call(DesktopTool.mouse, values: click)).data['input_sent'],
      true,
    );
    final pending = app.call(
      DesktopTool.wait,
      values: {...wait, 'timeout_ms': 30000},
    );
    await Future<void>.delayed(Duration.zero);
    app.view.stop();
    expect((await pending).denied, true);
    expect(app.captures, hasLength(3));
  });

  test('局部监控在一次等待中合并区域外的重绘，直到区域内容更新', () async {
    app.digest = 'same region';
    await app.call(DesktopTool.screenshot, grant: DesktopGrant.observe);
    await app.call(
      DesktopTool.zoom,
      values: {'x': 40, 'y': 60, 'width': 100, 'height': 80},
    );
    final crop = app.captures.last;
    app.revision++;
    var done = false;
    final pending = app
        .call(
          DesktopTool.wait,
          values: {'timeout_ms': 350, 'observe': 'changes'},
        )
        .whenComplete(() => done = true);
    for (var i = 0; i < 5; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 15));
      app.revision++;
    }
    expect(app.captures, hasLength(3));
    expect(done, false);
    app.digest = 'new region';
    app.revision++;
    final result = await pending;
    expect(result.image, isNotNull);
    expect(result.data['timed_out'], false);
    expect(app.captures.skip(1), [crop, crop, crop]);
    expect((result.data['width'], result.data['height']), (200, 160));
    expect(app.sent, isEmpty);
  });

  test('操作后停止控制与截图异常均保留已发送回执，不能重试输入或泄露画面', () async {
    for (final stop in [true, false]) {
      app.onInput = () => app.revision++;
      await app.call(DesktopTool.screenshot, grant: DesktopGrant.control);
      final barrier = Completer<void>();
      app.pendingCapture = barrier.future;
      final count = app.captures.length;
      final input = app.call(
        DesktopTool.mouse,
        values: {...click, 'observe': 'screen'},
      );
      for (var i = 0; i < 100 && app.captures.length == count; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(app.captures, hasLength(count + 1));
      if (stop) {
        app.view.stop();
        barrier.complete();
      } else {
        barrier.completeError(StateError('failed'));
      }
      final result = await input;
      expect(result.data['input_sent'], true);
      expect(result.isError, true);
      expect(result.image, isNull);
      expect(result.denied, stop);
      expect((await app.call(DesktopTool.mouse, values: click)).denied, true);
      app.pendingCapture = null;
      app.view.stop();
    }
    expect(app.sent, hasLength(2));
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
      app.size = (width: 1280, height: 720);
      app.sample = Uint8List(128 * 72 * 4);
      await app.call(DesktopTool.screenshot, grant: DesktopGrant.control);
      app.sample = Uint8List.fromList(app.sample)..fillRange(1024, 1056, 255);
      app.revision++;
      final result = await app.call(DesktopTool.type, values: text);
      expect(result.data['error'], 'screen_changed_take_screenshot');
      expect(app.sent, isEmpty);
    },
  );

  for (final vnc in [false, true]) {
    test('${vnc ? "VNC" : "RDP"} 动态指标允许导航，弹窗、文本和确认键仍需新画面', () async {
      final target = vnc
          ? DesktopFixture(sessions, tools, vnc: true, id: 'vnc')
          : app;
      target.size = (width: 1280, height: 720);
      target.sample = Uint8List(128 * 72 * 4);
      await target.call(DesktopTool.screenshot, grant: DesktopGrant.control);
      for (final keys in [
        ['Ctrl', 'Shift', 'Esc'],
        ['Down'],
        ['Tab'],
        ['PageUp'],
        ['Enter'],
        ['Delete'],
        ['A'],
        ['Ctrl', 'A'],
        ['Alt', 'Tab'],
      ]) {
        await target.call(DesktopTool.screenshot);
        final values = Uint8List.fromList(target.sample);
        for (var i = 0; i < 64; i++) {
          final p = ((i % 8) * 13 + 6 + (i ~/ 8) * 7 * 128) * 4;
          values[p] ^= 255;
        }
        target.sample = values;
        target.revision++;
        final reply = await target.call(
          DesktopTool.keyboard,
          values: {'keys': keys},
        );
        if (['Esc', 'Down', 'Tab', 'PageUp'].contains(keys.last) &&
            keys.first != 'Alt') {
          expect(reply.data['input_sent'], true, reason: keys.join('+'));
        } else {
          expect(
            reply.data['error'],
            'screen_changed_take_screenshot',
            reason: keys.join('+'),
          );
        }
      }
      expect(target.sent, hasLength(4));
      await target.call(DesktopTool.screenshot);
      final before = target.token;
      final changed = Uint8List.fromList(target.sample);
      for (var y = 39; y < 42; y++) {
        changed.fillRange((y * 128 + 72) * 4, (y * 128 + 75) * 4, 255);
      }
      target.sample = changed;
      target.revision++;
      final fresh = await target.call(
        DesktopTool.keyboard,
        values: {
          'keys': ['Ctrl', 'Shift', 'Esc'],
          'observe': 'screen',
        },
      );
      expect(fresh.data['input_sent'], false);
      expect(fresh.data['reason'], 'screen_changed');
      expect(fresh.denied, isFalse);
      expect(fresh.image, isNotNull);
      expect(target.token, isNot(before));
      expect(target.sent, hasLength(4));
      final stale = await target.call(
        DesktopTool.mouse,
        values: {...click, 'frame_id': before},
      );
      expect(stale.data['input_sent'], false);
      expect(stale.needsNewFrame, isTrue);
      expect(target.sent, hasLength(4));
    });
  }

  test('高反差焦点和细小纵向遮挡使已观察的按键失效', () async {
    app.size = (width: 1280, height: 720);
    app.sample = Uint8List(128 * 72 * 4);
    await app.call(DesktopTool.screenshot, grant: DesktopGrant.control);
    for (final (keys, width, height) in [
      (['Enter'], 2, 2),
      (['Ctrl', 'Shift', 'Esc'], 2, 2),
      (['Tab'], 1, 6),
      (['PageDown'], 6, 1),
    ]) {
      await app.call(DesktopTool.screenshot);
      final next = Uint8List.fromList(app.sample);
      for (var y = 0; y < height; y++) {
        final start = ((30 + y) * 128 + 50) * 4;
        for (var i = start; i < start + width * 4; i++) {
          next[i] ^= 255;
        }
      }
      app.sample = next;
      app.revision++;
      final result = await app.call(
        DesktopTool.keyboard,
        values: {'keys': keys},
      );
      expect(result.needsNewFrame, isTrue, reason: keys.join('+'));
    }
    expect(app.sent, isEmpty);
  });

  test('同一调用方重新授权也不会恢复旧授权关联的上下文', () async {
    expect(tools.grantGuard(DesktopFixture.agent, app.session), isNull);
    await app.call(DesktopTool.screenshot, grant: DesktopGrant.ask);
    final first = tools.grantGuard(DesktopFixture.agent, app.session)!;
    expect(first(), isTrue);
    expect(tools.grantGuard(DesktopFixture.mcp, app.session), isNull);
    await app.call(DesktopTool.screenshot);
    expect(first(), isTrue);
    app.view.stop();
    expect(first(), isFalse);
    await app.call(DesktopTool.screenshot, grant: DesktopGrant.control);
    expect(first(), isFalse);
    expect(tools.grantGuard(DesktopFixture.agent, app.session)!(), isTrue);
  });

  test('MCP 参数错误会指出缺失字段，场景变化按原协议拒绝且不附图', () async {
    await app.call(
      DesktopTool.screenshot,
      caller: DesktopFixture.mcp,
      grant: DesktopGrant.control,
    );
    final missing = await app.call(
      DesktopTool.mouse,
      caller: DesktopFixture.mcp,
    );
    expect(missing.data['missing'], ['x', 'y', 'action']);
    expect(missing.data['input_sent'], isFalse);
    expect(missing.denied, isFalse);
    app.revision++;
    app.sample = Uint8List.fromList(app.sample)..fillRange(0, 16, 255);
    final changed = await app.call(
      DesktopTool.mouse,
      caller: DesktopFixture.mcp,
      values: {...click, 'observe': 'screen'},
    );
    expect(changed.data['input_sent'], isFalse);
    expect(changed.needsNewFrame, true);
    expect(changed.denied, true);
    expect(changed.image, isNull);
    expect(app.captures, hasLength(1));
    expect(app.sent, isEmpty);
  });

  for (final repaint in [true, false]) {
    test('复核排队操作时再次验证 MCP，重绘=$repaint，撤销后不发送也不回图', () async {
      await app.call(
        DesktopTool.screenshot,
        caller: DesktopFixture.mcp,
        grant: DesktopGrant.control,
      );
      final gate = Completer<void>();
      app.pendingInput = gate.future;
      var checks = 0;
      final call = tools.call(
        DesktopTool.mouse,
        app.args(DesktopTool.mouse, {...click, 'observe': 'screen'}),
        target: app.session,
        caller: DesktopFixture.mcp,
        canControl: true,
        valid: () => true,
        verifyRequest: () async => ++checks < 2,
      );
      await Future<void>.delayed(Duration.zero);
      expect(checks, 1);
      if (repaint) app.revision++;
      gate.complete();
      final result = await call;
      expect(result.denied, isTrue);
      expect(result.image, isNull);
      expect(checks, 2);
      expect(app.sent, isEmpty);
      expect(
        tools.mayShare(DesktopFixture.mcp, app.session, app.token!),
        false,
      );
    });
  }

  test('远程输入已发出但底层结果未知时绝不再发手势', () async {
    await app.call(DesktopTool.screenshot, grant: DesktopGrant.control);
    app.onInput = () {
      app.revision++;
      throw TimeoutException('transport');
    };
    final uncertain = await app.call(
      DesktopTool.mouse,
      values: {...click, 'observe': 'same'},
    );
    expect(uncertain.data['error'], 'input_outcome_unknown_do_not_retry');
    expect(uncertain.data.containsKey('input_sent'), false);
    expect(uncertain.image, isNull);
    expect(app.sent, hasLength(1));
    expect(
      (await app.call(DesktopTool.mouse, values: click)).needsNewFrame,
      true,
    );
    expect(app.sent, hasLength(1));
  });

  test('只有明确未送出的排队操作可复核相同内容的重绘，且只发送一次', () async {
    await app.call(DesktopTool.screenshot, grant: DesktopGrant.control);
    final gate = Completer<void>();
    app.pendingInput = gate.future;
    final input = app.call(DesktopTool.mouse, values: click);
    await Future<void>.delayed(Duration.zero);
    app.revision++;
    gate.complete();
    expect((await input).data['input_sent'], isTrue);
    expect(app.samples, 1);
    expect(app.sent, hasLength(1));
    expect((await app.call(DesktopTool.mouse, values: click)).denied, isTrue);
    expect(app.sent, hasLength(1));
  });

  test('an overlay after checking the scene cancels unsent gestures', () async {
    await app.call(DesktopTool.screenshot, grant: DesktopGrant.control);
    final gate = Completer<void>();
    app.pendingInput = gate.future;
    final input = app.call(DesktopTool.mouse, values: click);
    await Future<void>.delayed(Duration.zero);
    app.sample = Uint8List.fromList(app.sample)..fillRange(0, 12, 255);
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
