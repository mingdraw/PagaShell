import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:pagashell/app.dart';
import 'package:pagashell/application/forward/global_port_forward_controller.dart';
import 'package:pagashell/application/hosts/host_controller.dart';
import 'package:pagashell/application/proxy/global_dynamic_proxy_controller.dart';
import 'package:pagashell/domain/entities/forward_port.dart';
import 'package:pagashell/domain/entities/global_port_forward_config.dart';
import 'package:pagashell/domain/entities/host.dart';
import 'package:pagashell/presentation/components/app_icon.dart';
import 'package:pagashell/presentation/components/app_icon_button.dart';
import 'package:pagashell/presentation/theme/app_theme.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../support/in_memory_binding.dart';

void main() {
  tearDown(Get.reset);

  Finder button(String id) => find.byKey(ValueKey('global-$id-header-button'));
  Finder dot(String id) => find.byKey(ValueKey('global-$id-header-dot'));

  Future<void> open(WidgetTester tester, String id) async {
    tester.view.physicalSize = const Size(1440, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      PagaShellApp(binding: InMemoryBinding(), platform: TargetPlatform.macOS),
    );
    await tester.pumpAndSettle();
    expect(dot(id), findsNothing);
    await tester.tap(button(id));
    await tester.pumpAndSettle();
  }

  Future<void> check(
    WidgetTester tester,
    String id,
    AppIcons icon,
    String label,
    Color color, {
    Color? tabColor,
  }) async {
    // 启用过程中加载指示器持续动画，等状态和下一帧更新即可。
    await tester.pump();
    await tester.pump();
    final header = tester.widget<AppIconButton>(button(id));
    expect(header.tooltip, label);
    expect(header.semanticLabel, label);
    final decoration =
        tester.widget<Container>(dot(id)).decoration! as BoxDecoration;
    expect(decoration.color, color);
    final tabIcon = find.descendant(
      of: find.byType(shadcn.KeyedTabItem<String>),
      matching: find.byWidgetPredicate((w) => w is AppIcon && w.icon == icon),
    );
    expect(tester.widget<AppIcon>(tabIcon).color, tabColor ?? color);
  }

  testWidgets('动态代理接管期间仅顶栏提示忙碌，恢复失败时页签同步报错', (tester) async {
    await open(tester, 'proxy');
    final proxy = Get.find<GlobalDynamicProxyController>();
    proxy.phase.value = GlobalProxyPhase.running;
    proxy.tunPhase.value = GlobalTakeoverPhase.enabling;
    await check(
      tester,
      'proxy',
      AppIcons.proxy,
      '动态代理：运行中 · 0 网关',
      StatusColors.connecting,
      tabColor: StatusColors.ready,
    );
    proxy.tunPhase.value = GlobalTakeoverPhase.restoreFailed;
    await check(
      tester,
      'proxy',
      AppIcons.proxy,
      '动态代理：待恢复',
      StatusColors.failed,
    );
    proxy.tunPhase.value = GlobalTakeoverPhase.off;
    proxy.phase.value = GlobalProxyPhase.stopped;
    await tester.pumpAndSettle();
    expect(dot('proxy'), findsNothing);
  });

  testWidgets('端口转发每次替换相同服务的快照，顶栏和页签同步反映映射异常与恢复', (tester) async {
    await open(tester, 'forward');
    final forward = Get.find<GlobalPortForwardController>();
    Get.find<HostController>().hosts.assignAll(const [
      Host(id: 'ssh', name: 'ssh', hostname: 'ssh.test'),
    ]);
    const mapping = ForwardPort.local(localPort: 8081, targetPort: 80);
    forward.config.value = const GlobalPortForwardConfig(
      services: [
        GlobalPortForwardServiceEntry(hostId: 'ssh', ports: [mapping]),
      ],
    );
    const ready = PortForwardServiceRuntime(
      hostId: 'ssh',
      phase: PortForwardServicePhase.ready,
      activePorts: [mapping],
    );
    forward.serviceRuntimes['ssh'] = ready.copyWith(
      portErrors: const {(ForwardPortDirection.local, 8081): 'test'},
    );
    const running = '端口转发：运行中 · 1 服务 · 1 映射';
    await check(
      tester,
      'forward',
      AppIcons.arrowLeftRight,
      running,
      StatusColors.connecting,
    );
    forward.serviceRuntimes['ssh'] = ready;
    await check(
      tester,
      'forward',
      AppIcons.arrowLeftRight,
      running,
      StatusColors.ready,
    );
    forward.serviceRuntimes['ssh'] = const PortForwardServiceRuntime(
      hostId: 'ssh',
      phase: PortForwardServicePhase.failed,
    );
    await check(
      tester,
      'forward',
      AppIcons.arrowLeftRight,
      '端口转发：连接异常',
      StatusColors.failed,
    );
    forward.serviceRuntimes.clear();
    await tester.pumpAndSettle();
    expect(dot('forward'), findsNothing);
  });
}
