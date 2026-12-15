import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../../application/gateways/gateway_controller.dart';
import '../../../application/hosts/host_controller.dart';
import '../../../application/identities/identity_controller.dart';
import '../../../application/session/session_controller.dart';
import '../../components/app_brand_icon.dart';
import '../../components/app_icon.dart';
import '../../components/app_list_row.dart';
import '../../hosts/host_edit_dialog.dart';
import '../../settings/settings_page.dart';
import '../../settings/shortcut_bindings.dart';
import '../../theme/app_theme.dart';
import '../command_palette.dart';
import 'welcome_artwork.dart';
import 'welcome_quick_connect.dart';

/// 常驻工作区的欢迎页布局。快速连接和下方列表使用独立的搜索状态。
class WelcomeView extends StatelessWidget {
  const WelcomeView({
    required this.contentBuilder,
    required this.quickConnectFocus,
    required this.listCapacity,
    super.key,
  });

  final Widget Function(bool compact) contentBuilder;
  final FocusNode quickConnectFocus;
  final int listCapacity;

  @override
  Widget build(BuildContext context) {
    final colors = shadcn.Theme.of(context).colorScheme;
    return Stack(
      fit: StackFit.expand,
      children: [
        const WelcomeBackdrop(),
        LayoutBuilder(
          builder: (context, size) {
            final compact = size.maxHeight < 700 || size.maxWidth < 560;
            final inset = size.maxWidth < 400
                ? 12.0
                : compact
                ? 18.0
                : 32.0;
            // 为最长的列表预留空间，切换面板或筛选时保持搜索框和导航位置。
            final rows = listCapacity.clamp(2, AppTheme.welcomeVisibleRows);
            final rowHeight = compact
                ? AppTheme.welcomeCompactRowHeight
                : AppTheme.welcomeRowHeight;
            final targetHeight = (compact ? 266 : 334) + rows * rowHeight;
            final top = math.max(
              compact ? 9.0 : 22.0,
              (size.maxHeight - targetHeight) / 2,
            );
            return Align(
              alignment: Alignment.topCenter,
              child: SingleChildScrollView(
                key: const PageStorageKey('welcome-scroll'),
                primary: false,
                padding: EdgeInsets.fromLTRB(
                  inset,
                  top,
                  inset,
                  compact ? 9 : 22,
                ),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(
                    maxWidth: AppTheme.welcomeMaxWidth,
                  ),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      _WelcomeHeader(compact: compact),
                      SizedBox(height: compact ? 8 : 16),
                      WelcomeQuickConnect(focusNode: quickConnectFocus),
                      SizedBox(height: compact ? 4 : 8),
                      const _WelcomeActions(),
                      SizedBox(height: compact ? 6 : 20),
                      contentBuilder(compact),
                      SizedBox(height: compact ? 10 : 22),
                      Row(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          AppIcon(
                            AppIcons.shieldCheck,
                            size: 13,
                            color: colors.mutedForeground,
                          ),
                          const SizedBox(width: 6),
                          Flexible(
                            child: Text(
                              '数据保存在本机 · AI 按需连接外部 API'.tr,
                              textAlign: TextAlign.center,
                              style: TextStyle(
                                fontSize: 11.5,
                                color: colors.mutedForeground,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
            );
          },
        ),
      ],
    );
  }
}

class _WelcomeHeader extends StatelessWidget {
  const _WelcomeHeader({required this.compact});

  final bool compact;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, size) {
      final narrow = size.maxWidth < 440;
      final artWidth = (size.maxWidth - 412).clamp(0.0, 288.0);
      final showArt =
          artWidth >= 172 && MediaQuery.textScalerOf(context).scale(14) <= 16;
      return ConstrainedBox(
        constraints: BoxConstraints(minHeight: compact ? 60 : 106),
        child: Row(
          children: [
            if (size.maxWidth >= 300) ...[
              AppBrandIcon(
                size: narrow
                    ? 46
                    : compact
                    ? 54
                    : AppTheme.welcomeBrandIconSize,
              ),
              SizedBox(width: narrow ? 8 : 14),
            ],
            Expanded(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '连接你的下一台服务器'.tr,
                    style: TextStyle(
                      fontSize: narrow
                          ? 19
                          : compact
                          ? 22
                          : 25,
                      letterSpacing: -0.55,
                      height: 1.26,
                      fontWeight: FontWeight.w600,
                      color: shadcn.Theme.of(context).colorScheme.foreground,
                    ),
                  ),
                  const SizedBox(height: 7),
                  const _WorkspaceSummary(),
                ],
              ),
            ),
            if (showArt)
              SizedBox(
                width: artWidth,
                height: compact ? 60 : 106,
                child: const WelcomeNetworkArt(),
              ),
          ],
        ),
      );
    },
  );
}

class _WorkspaceSummary extends StatelessWidget {
  const _WorkspaceSummary();

  @override
  Widget build(BuildContext context) {
    final hosts = Get.isRegistered<HostController>()
        ? Get.find<HostController>()
        : null;
    final identities = Get.isRegistered<IdentityController>()
        ? Get.find<IdentityController>()
        : null;
    final gateways = Get.isRegistered<GatewayController>()
        ? Get.find<GatewayController>()
        : null;
    final colors = shadcn.Theme.of(context).colorScheme;
    Widget summary() {
      final hostCount = hosts?.hosts.length ?? 0;
      final identityCount = identities?.identities.length ?? 0;
      final gatewayCount = gateways?.hosts.length ?? 0;
      final metrics = [
        if (hostCount > 0) '@count 台服务'.trParams({'count': '$hostCount'}),
        if (identityCount > 0)
          '@count 项凭证'.trParams({'count': '$identityCount'}),
        if (gatewayCount > 0) '@count 个网关'.trParams({'count': '$gatewayCount'}),
      ];
      return DefaultTextStyle.merge(
        style: TextStyle(
          fontSize: 12,
          height: 1.4,
          color: colors.mutedForeground,
          fontFeatures: const [FontFeature.tabularFigures()],
        ),
        child: Wrap(
          spacing: 8,
          runSpacing: 3,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  width: 6,
                  height: 6,
                  decoration: BoxDecoration(
                    color: AppTheme.welcomeAccent(context),
                    shape: BoxShape.circle,
                  ),
                ),
                const SizedBox(width: 6),
                Flexible(child: Text('本地工作区'.tr)),
              ],
            ),
            for (final metric in metrics)
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Text('·'),
                  const SizedBox(width: 8),
                  Flexible(child: Text(metric)),
                ],
              ),
          ],
        ),
      );
    }

    return hosts == null && identities == null && gateways == null
        ? summary()
        : Obx(summary);
  }
}

class _WelcomeActions extends StatelessWidget {
  const _WelcomeActions();

  @override
  Widget build(BuildContext context) {
    final sessions = Get.isRegistered<SessionController>()
        ? Get.find<SessionController>()
        : null;
    return ShortcutBindingBuilder(
      key: const ValueKey('welcome-actions'),
      builder: (bindings) {
        final actions = [
          (
            key: 'new-service',
            icon: AppIcons.plus,
            color: AppTheme.welcomeAccent(context),
            title: '新建服务'.tr,
            description: '添加 SSH、RDP、VNC 或 Telnet 服务'.tr,
            shortcut: bindings.label(AppShortcut.newService),
            onTap: () => unawaited(showHostEditDialog(context)),
          ),
          if (sessions?.canOpenLocalTerminal() ?? false)
            (
              key: 'local-terminal',
              icon: AppIcons.terminal,
              color: AppTheme.welcomeLocalTerminalAccent(context),
              title: '本地终端'.tr,
              description: '打开本机命令行终端'.tr,
              shortcut: bindings.label(AppShortcut.localTerminal),
              onTap: () => unawaited(sessions!.openLocalTerminal()),
            ),
          (
            key: 'command-palette',
            icon: AppIcons.keyboard,
            color: AppTheme.welcomeCommandAccent(context),
            title: '命令面板'.tr,
            description: '搜索服务、切换会话或执行操作'.tr,
            shortcut: bindings.label(AppShortcut.palette),
            onTap: () => unawaited(showCommandPalette(context)),
          ),
          (
            key: 'settings',
            icon: AppIcons.settings,
            color: AppTheme.welcomeSettingsAccent(context),
            title: '打开设置'.tr,
            description: '外观、快捷键与安全'.tr,
            shortcut: bindings.label(AppShortcut.settings),
            onTap: openSettingsPage,
          ),
        ];
        return LayoutBuilder(
          builder: (context, size) {
            final textScale = MediaQuery.textScalerOf(context).scale(13) / 13;
            final shortKeys =
                shadcn.Theme.of(context).platform == TargetPlatform.macOS &&
                actions.every((action) => action.shortcut.length <= 3);
            double widthPerAction(int count) =>
                (size.maxWidth - (count - 1)) / count / textScale;

            // 四个操作排不下时分成两行，避免截断名称或挤占下方列表。
            const minWidth = 118.0;
            final twoRows = actions.length == 4 && widthPerAction(4) < minWidth;
            final cellWidth = widthPerAction(twoRows ? 2 : actions.length);
            final stacked = cellWidth < minWidth;
            final iconAbove = !stacked && cellWidth < 152;
            // 较长的组合键移到操作名下方。紧凑布局只在悬停时提示键位。
            final inlineKeys = stacked || cellWidth >= (shortKeys ? 194 : 272);
            final keysBelow = !inlineKeys && !twoRows && cellWidth >= 194;
            final showKeys = inlineKeys || keysBelow;
            final padding = iconAbove
                ? const EdgeInsets.all(2)
                : EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: twoRows || keysBelow ? 4 : 10,
                  );
            final tiles = actions
                .map<Widget>((action) {
                  final label = Flex(
                    direction: iconAbove ? Axis.vertical : Axis.horizontal,
                    mainAxisSize: MainAxisSize.min,
                    spacing: iconAbove ? 3 : 8,
                    children: [
                      AppIcon(action.icon, size: 16, color: action.color),
                      Flexible(
                        child: Text(
                          action.title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: iconAbove ? 12 : 13,
                            fontWeight: FontWeight.w500,
                          ),
                        ),
                      ),
                    ],
                  );
                  return shadcn.Tooltip(
                    tooltip: (_) => shadcn.TooltipContainer(
                      child: Text(
                        showKeys || action.shortcut.isEmpty
                            ? action.description
                            : '${action.description}  ·  ${action.shortcut}',
                      ),
                    ),
                    child: AppSurfaceAction(
                      key: ValueKey('welcome-action-${action.key}'),
                      onTap: action.onTap,
                      borderRadius: BorderRadius.circular(8),
                      hoverColor: action.color.withValues(alpha: 0.09),
                      child: Padding(
                        padding: padding,
                        child: Flex(
                          direction: keysBelow
                              ? Axis.vertical
                              : Axis.horizontal,
                          mainAxisSize: MainAxisSize.min,
                          mainAxisAlignment: stacked
                              ? MainAxisAlignment.start
                              : MainAxisAlignment.center,
                          spacing: keysBelow ? 4 : 10,
                          children: [
                            Flexible(
                              fit: stacked ? FlexFit.tight : FlexFit.loose,
                              child: label,
                            ),
                            if (showKeys && action.shortcut.isNotEmpty)
                              _Keycap(
                                action.shortcut,
                                maxWidth: shortKeys ? 84 : 114,
                              ),
                          ],
                        ),
                      ),
                    ),
                  );
                })
                .toList(growable: false);
            if (stacked) return Column(children: tiles);
            Widget row(List<Widget> items) => Row(
              children: [
                for (var i = 0; i < items.length; i++) ...[
                  if (i > 0)
                    Container(
                      height: 15,
                      width: 1,
                      color: AppTheme.welcomeBorder(context),
                    ),
                  Expanded(child: items[i]),
                ],
              ],
            );
            if (!twoRows) return row(tiles);
            return Column(
              spacing: AppTheme.dashboardOptionGap,
              children: [row(tiles.sublist(0, 2)), row(tiles.sublist(2))],
            );
          },
        );
      },
    );
  }
}

class _Keycap extends StatelessWidget {
  const _Keycap(this.label, {required this.maxWidth});
  final String label;
  final double maxWidth;

  @override
  Widget build(BuildContext context) {
    final theme = shadcn.Theme.of(context);
    final colors = theme.colorScheme;
    return Container(
      constraints: BoxConstraints(maxWidth: maxWidth),
      padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
      decoration: BoxDecoration(
        color: colors.foreground.withValues(alpha: 0.035),
        border: Border.all(color: colors.foreground.withValues(alpha: 0.1)),
        borderRadius: BorderRadius.circular(5),
      ),
      child: FittedBox(
        fit: BoxFit.scaleDown,
        child: Text(
          label,
          maxLines: 1,
          style: theme.typography.mono.copyWith(
            color: colors.mutedForeground,
            fontSize: 11,
            height: 1.18,
            fontWeight: FontWeight.w500,
          ),
        ),
      ),
    );
  }
}
