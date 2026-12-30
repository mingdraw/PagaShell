import 'dart:math' as math;

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../application/rdp/desktop_tools.dart';
import '../components/app_icon.dart';
import '../components/app_icon_button.dart';
import '../theme/app_theme.dart';

String _source(DesktopCaller? caller) =>
    caller != null && caller.mcp ? 'MCP #${caller.identity}' : 'Agent';

String _stopLabel(DesktopGrant? grant) => switch (grant) {
  null => '拒绝'.tr,
  DesktopGrant.observe => '停止共享'.tr,
  DesktopGrant.ask || DesktopGrant.control => '停止控制'.tr,
};

/// Approval stays on the target screen. The main tab can always revoke it.
class const DesktopAccessStatus(
  final DesktopView view, {
  final bool inTab = false,
  super.key,
}) extends StatelessWidget {
  @override
  Widget build(BuildContext context) => inTab
      ? StreamBuilder<void>(
          stream: view.tabChanges,
          builder: (_, _) => _status(),
        )
      : _status();

  Widget _status() {
    final request = view.prompt.value;
    final grant = view.grant.value;
    if (request == null && grant == null) return const SizedBox.shrink();
    final message = request != null
        ? '请在全屏窗口中确认桌面请求'.tr
        : switch (grant!) {
            DesktopGrant.observe => '正在观察'.tr,
            DesktopGrant.ask =>
              (view.autoMouse ? '鼠标控制，键盘需批准' : '正在观察，输入需批准').tr,
            DesktopGrant.control => '正在控制'.tr,
          };
    return Padding(
      padding: EdgeInsets.only(top: inTab ? 16 : 0),
      child: Wrap(
        spacing: 8,
        runSpacing: 6,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          const AppIcon(AppIcons.monitor, size: 16),
          Text('${_source(request?.caller ?? view.caller)} · $message'),
          shadcn.DestructiveButton(
            key: ValueKey(inTab ? 'desktop-tab-stop' : 'desktop-control-stop'),
            onPressed: view.stop,
            size: shadcn.ButtonSize.small,
            child: Text(_stopLabel(grant)),
          ),
        ],
      ),
    );
  }
}

/// Only the prompt covers the viewport. Ongoing status lives in the toolbar
/// or in the dedicated fullscreen control layer.
class const DesktopAccessOverlay(final DesktopView view, {super.key})
    extends StatelessWidget {
  @override
  Widget build(BuildContext context) => Obx(() {
    final request = view.prompt.value;
    if (request == null) return const SizedBox.shrink();
    if (view.pendingMcpShare && view.size() == null) {
      return const SizedBox.shrink();
    }
    final access = view.grant.value;
    final colors = shadcn.Theme.of(context).colorScheme;
    return SafeArea(
      minimum: const EdgeInsets.all(8),
      child: Align(
        alignment: Alignment.bottomCenter,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 490),
          child: SingleChildScrollView(
            child: shadcn.Card(
              theme: const shadcn.CardTheme(padding: EdgeInsets.all(14)),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                spacing: 8,
                children: [
                  Text(
                    '${_source(request.caller)} · ${request.target} · ${request.tool.label.tr}',
                    style: const TextStyle(fontWeight: FontWeight.w600),
                  ),
                  Text(request.purpose),
                  if (request.preview case final preview?)
                    Text(
                      preview,
                      style: const TextStyle(fontFamily: 'monospace'),
                    ),
                  Text(
                    (request.caller.mcp
                            ? '截图会返回给当前 MCP 客户端，可能被转发给模型。'
                            : '截图会发送给当前配置的模型服务。')
                        .tr,
                    style: TextStyle(color: colors.mutedForeground),
                  ),
                  if (request.caller.mcp && !view.authorized)
                    Text(
                      '无法确认 MCP 客户端模型的识图能力，请使用支持图像输入的多模态模型。'.tr,
                      style: const TextStyle(color: StatusColors.connecting),
                    ),
                  Text(
                    request.caller.mcp
                        ? '共享不限时，直到当前 MCP 客户端断开或主动停止共享。'.tr
                        : '共享不限时，直到当前 Agent 任务结束或主动停止共享。'.tr,
                  ),
                  if (request.canControl)
                    Text('控制期间，本机鼠标和键盘无法操作此桌面。请先点击「停止控制」再手动操作。'.tr),
                  if (request.autoMouse)
                    Text(
                      '「只读自动」下选择「逐次批准输入」后，普通鼠标操作无需再确认。按键、文字和按住 Ctrl 等键的鼠标操作仍需逐次批准。'
                          .tr,
                    ),
                  Text(
                    '切换窗口或最小化后仍会共享。输入密码或验证码前请先停止共享。'.tr,
                    style: TextStyle(color: colors.mutedForeground),
                  ),
                  Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    children: [
                      shadcn.OutlineButton(
                        key: const ValueKey('desktop-control-deny'),
                        onPressed: () => view.decide(request, null),
                        size: shadcn.ButtonSize.small,
                        child: Text(_stopLabel(access)),
                      ),
                      if (!request.tool.input)
                        shadcn.OutlineButton(
                          key: const ValueKey('desktop-control-observe'),
                          onPressed: () =>
                              view.decide(request, DesktopGrant.observe),
                          size: shadcn.ButtonSize.small,
                          child: Text('仅观察'.tr),
                        ),
                      if (request.canControl) ...[
                        shadcn.PrimaryButton(
                          key: const ValueKey('desktop-control-ask'),
                          onPressed: () =>
                              view.decide(request, DesktopGrant.ask),
                          size: shadcn.ButtonSize.small,
                          child: Text(
                            (request.tool.input ? '批准本次输入' : '逐次批准输入').tr,
                          ),
                        ),
                        shadcn.OutlineButton(
                          key: const ValueKey('desktop-control-allow'),
                          onPressed: () =>
                              view.decide(request, DesktopGrant.control),
                          size: shadcn.ButtonSize.small,
                          child: Text('授权连续控制'.tr),
                        ),
                      ],
                    ],
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  });
}

/// Painted in the remote image's coordinate space, outside the captured pixels.
/// Tool gestures never move the OS pointer or use its most recent position.
class const DesktopToolPointer({
  required final ValueListenable<Offset?> position,
  required final Size viewport,
  required final bool mcp,
  super.key,
}) extends StatelessWidget {
  @override
  Widget build(BuildContext context) => IgnorePointer(
    child: ValueListenableBuilder<Offset?>(
      valueListenable: position,
      builder: (_, point, _) => point == null
          ? const SizedBox.shrink()
          : CustomPaint(
              key: const ValueKey('desktop-tool-pointer'),
              painter: _ToolPointerPainter(point, mcp, viewport),
            ),
    ),
  );
}

class _ToolPointerPainter(
  final Offset point,
  final bool mcp,
  final Size viewport,
) extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    if (viewport.isEmpty || !viewport.isFinite || size.isEmpty) return;
    // The hotspot stays in remote pixels. Undo the containing FittedBox's
    // scale for the arrow and label, even on a 4K desktop in a small tab.
    final scale = math.max(
      size.width / viewport.width,
      size.height / viewport.height,
    );
    final label = TextPainter(
      text: TextSpan(
        text: mcp ? 'MCP' : 'Agent',
        style: const TextStyle(
          color: AppTheme.desktopToolOutline,
          fontSize: 13,
          fontWeight: FontWeight.w700,
        ),
      ),
      textDirection: TextDirection.ltr,
    )..layout();
    final fill = Paint()..color = AppTheme.desktopToolPointer;
    final edge = Paint()
      ..style = PaintingStyle.stroke
      ..strokeJoin = StrokeJoin.round
      ..strokeWidth = 2
      ..color = AppTheme.desktopToolOutline;
    final left = point.dx + (label.width + 36) * scale > size.width;
    final above = point.dy + (label.height + 30) * scale > size.height;
    canvas.save();
    canvas.clipRect(Offset.zero & size);
    canvas.translate(point.dx, point.dy);
    canvas.scale(scale);
    canvas.save();
    canvas.scale(left ? -1 : 1, above ? -1 : 1);
    final arrow = Path()
      ..lineTo(19, 12)
      ..lineTo(10, 13)
      ..lineTo(5, 21)
      ..close();
    canvas
      ..drawPath(arrow, fill)
      ..drawPath(arrow, edge)
      ..restore();
    final badge = RRect.fromRectAndRadius(
      Rect.fromLTWH(
        left ? -label.width - 27 : 13,
        above ? -label.height - 23 : 17,
        label.width + 14,
        label.height + 6,
      ),
      const Radius.circular(6),
    );
    canvas
      ..drawRRect(badge, fill)
      ..drawRRect(badge, edge);
    label.paint(canvas, Offset(badge.left + 7, badge.top + 3));
    label.dispose();
    canvas.restore();
  }

  @override
  bool shouldRepaint(_ToolPointerPainter old) =>
      old.point != point || old.mcp != mcp || old.viewport != viewport;
}

/// Locate a pending sharing request or stop a desktop running offstage.
class const DesktopBackgroundShares(
  final DesktopTools tools, {
  required final ValueChanged<String> onShow,
  super.key,
}) extends StatefulWidget {
  @override
  State<DesktopBackgroundShares> createState() =>
      _DesktopBackgroundSharesState();
}

class _DesktopBackgroundSharesState extends State<DesktopBackgroundShares> {
  // Keep the active desktop's toolbar and stop button reachable, even when
  // another approved desktop is still running in the background.
  bool _bottom = true;

  Widget _share(DesktopView view) => StreamBuilder<void>(
    key: ObjectKey(view),
    stream: view.tabChanges,
    builder: (_, _) {
      final target = view.target;
      if (target == null) return const SizedBox.shrink();
      final message = switch (view.grant.value) {
        null => '查看共享请求',
        _ when view.prompt.value != null => '等待批准输入',
        DesktopGrant.ask when view.autoMouse => '鼠标控制，键盘需批准',
        DesktopGrant.control => '后台控制',
        DesktopGrant.observe || DesktopGrant.ask => '后台观察',
      };
      return Row(
        children: [
          Expanded(
            child: shadcn.GhostButton(
              key: ValueKey('desktop-background-show-${target.id}'),
              size: shadcn.ButtonSize.small,
              onPressed: () => widget.onShow(target.id),
              child: Text(
                '${_source(view.caller)} · ${message.tr} · ${target.title}',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
          ),
          shadcn.DestructiveButton(
            key: ValueKey('desktop-background-stop-${target.id}'),
            size: shadcn.ButtonSize.small,
            onPressed: view.stop,
            child: Text(_stopLabel(view.grant.value)),
          ),
        ],
      );
    },
  );

  @override
  Widget build(BuildContext context) => StreamBuilder<void>(
    stream: widget.tools.backgroundChanges,
    builder: (_, _) {
      final shares = widget.tools.background.toList(growable: false);
      if (shares.isEmpty) return const SizedBox.shrink();
      final move = _bottom ? '将共享状态移到顶部'.tr : '将共享状态移到底部'.tr;
      return SafeArea(
        minimum: const EdgeInsets.fromLTRB(
          8,
          AppTheme.windowHeaderHeight + 8,
          8,
          8,
        ),
        child: Align(
          alignment: _bottom ? Alignment.bottomRight : Alignment.topRight,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 362, maxHeight: 180),
            child: shadcn.Card(
              theme: const shadcn.CardTheme(padding: EdgeInsets.all(6)),
              child: Row(
                children: [
                  AppIconButton(
                    key: const ValueKey('desktop-background-move'),
                    tooltip: move,
                    semanticLabel: move,
                    icon: AppIcon(
                      _bottom ? AppIcons.chevronUp : AppIcons.chevronDown,
                      size: 16,
                    ),
                    onPressed: () => setState(() => _bottom = !_bottom),
                  ),
                  Expanded(
                    child: SingleChildScrollView(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        spacing: 4,
                        children: [for (final view in shares) _share(view)],
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
    },
  );
}
