import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/widgets.dart';
import 'package:get/get.dart';

import '../components/app_icon.dart';
import '../components/app_icon_button.dart';
import '../theme/app_theme.dart';

class const RdpFullscreenToolbar({
  required final List<Widget> controls,
  required final bool holdOpen,
  required final VoidCallback onRefocus,
  final Widget? status,
  final String? notice,
  super.key,
}) extends StatefulWidget {
  @override
  State<RdpFullscreenToolbar> createState() => _RdpFullscreenToolbarState();
}

class _RdpFullscreenToolbarState extends State<RdpFullscreenToolbar> {
  Timer? _hideTimer;
  bool _visible = true;
  bool _hovered = false;
  bool _pinned = false;

  @override
  void initState() {
    super.initState();
    _scheduleHide();
  }

  @override
  void didUpdateWidget(RdpFullscreenToolbar oldWidget) {
    super.didUpdateWidget(oldWidget);
    final newNotice =
        widget.notice != null && widget.notice != oldWidget.notice;
    if (newNotice || widget.holdOpen != oldWidget.holdOpen) {
      if (newNotice || widget.holdOpen) _visible = true;
      _scheduleHide(delay: Duration(seconds: newNotice ? 5 : 2));
    }
  }

  void _scheduleHide({Duration delay = const Duration(seconds: 2)}) {
    _hideTimer?.cancel();
    if (!_visible || _hovered || _pinned || widget.holdOpen) return;
    _hideTimer = Timer(delay, () {
      if (mounted) setState(() => _visible = false);
    });
  }

  @override
  void dispose() {
    _hideTimer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => CustomMultiChildLayout(
    delegate: _FullscreenLayout(),
    children: [
      LayoutId(id: _Part.toolbar, child: _toolbar(context)),
      if (widget.status case final status?)
        LayoutId(id: _Part.status, child: status),
    ],
  );

  Widget _toolbar(BuildContext context) => MouseRegion(
    onEnter: (_) {
      _hovered = true;
      if (!_visible) setState(() => _visible = true);
      _scheduleHide();
    },
    onExit: (_) {
      _hovered = false;
      _scheduleHide();
    },
    child: Listener(
      behavior: HitTestBehavior.opaque,
      child: !_visible
          ? Semantics(
              label: '显示全屏工具栏'.tr,
              button: true,
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () {
                  setState(() => _visible = true);
                  _scheduleHide();
                },
                child: SizedBox(
                  key: const ValueKey('rdp-fullscreen-reveal'),
                  width: 140,
                  height: 16,
                  child: Center(
                    child: Container(
                      width: 100,
                      height: 4,
                      decoration: BoxDecoration(
                        color: AppTheme.surface(context).withValues(alpha: 0.8),
                        borderRadius: BorderRadius.circular(4),
                      ),
                    ),
                  ),
                ),
              ),
            )
          : Container(
              key: const ValueKey('rdp-fullscreen-toolbar'),
              padding: const EdgeInsets.fromLTRB(8, 4, 6, 4),
              decoration: BoxDecoration(
                color: AppTheme.surface(context).withValues(alpha: 0.97),
                border: Border.all(color: AppTheme.border(context)),
                borderRadius: const BorderRadius.vertical(
                  bottom: Radius.circular(10),
                ),
                boxShadow: const [
                  BoxShadow(color: Color(0x40000000), blurRadius: 12),
                ],
              ),
              child: Wrap(
                alignment: WrapAlignment.center,
                crossAxisAlignment: WrapCrossAlignment.center,
                spacing: 4,
                runSpacing: 2,
                children: [
                  AppIconButton(
                    key: const ValueKey('rdp-fullscreen-pin'),
                    semanticLabel: (_pinned ? '取消固定工具栏' : '固定工具栏').tr,
                    tooltip: (_pinned ? '取消固定工具栏' : '固定工具栏').tr,
                    icon: AppIcon(
                      _pinned ? AppIcons.pinOff : AppIcons.pin,
                      size: 15,
                    ),
                    onPressed: () {
                      setState(() => _pinned = !_pinned);
                      _scheduleHide();
                      widget.onRefocus();
                    },
                  ),
                  ...widget.controls,
                ],
              ),
            ),
    ),
  );
}

enum _Part { toolbar, status }

/// Measure the real toolbar, including wraps, localization and its collapsed
/// handle. Only move the status below it when both occupy the same corner.
class _FullscreenLayout extends MultiChildLayoutDelegate {
  @override
  void performLayout(Size size) {
    final bar = layoutChild(_Part.toolbar, BoxConstraints.loose(size));
    final left = (size.width - bar.width) / 2;
    positionChild(_Part.toolbar, Offset(left, 0));
    if (!hasChild(_Part.status)) return;
    const inset = AppTheme.desktopStatusInset;
    final status = layoutChild(
      _Part.status,
      BoxConstraints(
        maxWidth: math.max(0, size.width - 2 * inset),
        maxHeight: math.max(0, size.height - 2 * inset),
      ),
    );
    final x = size.width - inset - status.width;
    final y = x < left + bar.width + 12
        ? math.max(inset, bar.height + 12)
        : inset;
    positionChild(
      _Part.status,
      Offset(x, math.min(y, size.height - status.height)),
    );
  }

  @override
  bool shouldRelayout(_FullscreenLayout oldDelegate) => false;
}
