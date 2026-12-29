import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:pagashell/presentation/rdp/rdp_window_platform.dart';

/// Run a real ViewAnchor and migrate widgets between render trees. The test
/// engine only renders its implicit view, so discard secondary scenes.
class _View extends TestFlutterView {
  _View(TestFlutterView main, this.viewId)
    : super(
        view: main,
        platformDispatcher: main.platformDispatcher,
        display: main.display,
      );

  @override
  final int viewId;

  @override
  void render(ui.Scene scene, {ui.Size? size}) {}

  @override
  void updateSemantics(ui.SemanticsUpdate update) {}
}

class FakeRdpWindows(final TestFlutterView main) implements RdpWindowPlatform {
  static FakeRdpWindows install(WidgetTester tester) {
    final fake = FakeRdpWindows(tester.view);
    Get.put<RdpWindowPlatform>(fake);
    return fake;
  }

  static FakeRdpWindows get instance =>
      Get.find<RdpWindowPlatform>() as FakeRdpWindows;

  int _nextId = 10;
  int? focused;
  final windows = <int, String>{};
  final calls = <(int, String)>[];
  void Function(int, String)? _onEvent;
  Completer<bool>? showing;
  Completer<bool>? leaving;
  bool failShow = false;
  bool failLeave = false;
  bool useChannel = false;

  @override
  void listen(void Function(int, String)? onEvent) => _onEvent = onEvent;

  void emit(String event, [int? viewId]) {
    final id = viewId ?? windows.keys.single;
    if (event == 'focus') {
      if (focused != null && focused != id) emit('blur', focused);
      focused = id;
    } else if (focused == id && (event == 'blur' || event == 'hide')) {
      focused = null;
    }
    _onEvent?.call(id, event);
  }

  @override
  Future<ui.FlutterView> create(String title) async {
    final id = ++_nextId;
    windows[id] = title;
    calls.add((id, 'create'));
    return _View(main, id);
  }

  @override
  Future<bool> action(int id, String method) async {
    calls.add((id, method));
    if (!windows.containsKey(id)) return false;
    if (useChannel && !await RdpWindowPlatform().action(id, method)) {
      return false;
    }
    switch (method) {
      case 'show':
        if (failShow || !await (showing?.future ?? Future.value(true))) {
          return false;
        }
        emit('focus', id);
      case 'activate':
        emit('focus', id);
      case 'leave':
        if (failLeave || !await (leaving?.future ?? Future.value(true))) {
          return false;
        }
        emit('blur', id);
      case 'destroy':
        windows.remove(id);
        if (focused == id) focused = null;
      default:
        throw StateError('Unknown window method $method');
    }
    return true;
  }
}
