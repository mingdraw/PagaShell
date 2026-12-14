import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' show PointMode;

import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../../application/gateways/gateway_controller.dart';
import '../../../application/hosts/host_controller.dart';
import '../../../application/identities/identity_controller.dart';
import '../../../application/session/session.dart';
import '../../../application/session/session_controller.dart';
import '../../../application/settings/settings_controller.dart';
import '../../../domain/entities/host.dart';
import '../../../domain/entities/host_label_catalog.dart';
import '../../components/app_brand_icon.dart';
import '../../components/app_icon.dart';
import '../../components/app_icon_button.dart';
import '../../components/app_list_row.dart';
import '../../components/app_menu.dart';
import '../../hosts/host_edit_dialog.dart';
import '../../hosts/host_tag_pill.dart';
import '../../settings/settings_page.dart';
import '../../settings/shortcut_bindings.dart';
import '../../theme/app_theme.dart';
import '../command_palette.dart';
import '../connect_flow.dart';

/// 空工作区启动台：以居中命令启动栏、Bento 快捷动作区与最近连接卡片为核心入口。
class WelcomeView extends StatelessWidget {
  const WelcomeView({super.key});

  List<Host> _recentHosts() {
    final hosts = Get.find<HostController>();
    if (hosts.hosts.isEmpty) return const [];
    final recentIds = <String>[
      if (Get.isRegistered<SessionController>())
        ...Get.find<SessionController>().recentHostIds,
      if (Get.isRegistered<SettingsController>())
        ...Get.find<SettingsController>().sidebarState.value.recentHostIds,
    ];
    final result = <Host>[];
    final seen = <String>{};
    for (final id in recentIds) {
      final host = hosts.byId(id);
      if (host != null && seen.add(id)) {
        result.add(host);
        if (result.length >= 6) break;
      }
    }
    return result;
  }

  @override
  Widget build(BuildContext context) {
    final colors = shadcn.Theme.of(context).colorScheme;

    return Stack(
      fit: StackFit.expand,
      children: [
        Positioned.fill(
          child: IgnorePointer(
            child: RepaintBoundary(
              child: CustomPaint(
                painter: _WelcomeBackdropPainter(
                  glowColor: AppTheme.welcomeBackdropGlow(context),
                  secondaryGlowColor: AppTheme.welcomeBackdropSecondaryGlow(
                    context,
                  ),
                  dotColor: AppTheme.welcomeBackdropDot(context),
                ),
              ),
            ),
          ),
        ),
        Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.symmetric(horizontal: 28, vertical: 28),
            child: ConstrainedBox(
              constraints: const BoxConstraints(
                maxWidth: AppTheme.welcomeMaxWidth,
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                mainAxisSize: MainAxisSize.min,
                children: [
                  const _WelcomeHeader(),
                  const SizedBox(height: 22),
                  const _WelcomeCommandBar(),
                  const SizedBox(height: 10),
                  const _WelcomeActionDeck(),
                  if (Get.isRegistered<HostController>())
                    Obx(() {
                      final hosts = _recentHosts();
                      if (hosts.isEmpty) return const SizedBox.shrink();
                      final catalog = Get.isRegistered<SettingsController>()
                          ? Get.find<SettingsController>()
                                .hostLabelCatalog
                                .value
                          : const HostLabelCatalog.empty();
                      return _WelcomeRecentSection(
                        hosts: hosts,
                        catalog: catalog,
                      );
                    }),
                  const SizedBox(height: 24),
                  Center(
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        AppIcon(
                          AppIcons.shieldCheck,
                          size: 13,
                          color: colors.mutedForeground.withValues(alpha: 0.78),
                        ),
                        const SizedBox(width: 6),
                        Flexible(
                          child: Text(
                            '数据保存在本机 · AI 按需连接外部 API'.tr,
                            textAlign: TextAlign.center,
                            style: TextStyle(
                              fontSize: 11.5,
                              color: colors.mutedForeground.withValues(
                                alpha: 0.78,
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }
}

class _WelcomeBackdropPainter extends CustomPainter {
  const _WelcomeBackdropPainter({
    required this.glowColor,
    required this.secondaryGlowColor,
    required this.dotColor,
  });

  final Color glowColor;
  final Color secondaryGlowColor;
  final Color dotColor;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    final maxDim = math.max(size.width, size.height);

    final glowCenter = Offset(size.width * 0.44, size.height * 0.08);
    final glowRadius = maxDim * 0.68;
    final glowRect = Rect.fromCircle(center: glowCenter, radius: glowRadius);
    final glowPaint = Paint()
      ..shader = RadialGradient(
        colors: [
          glowColor,
          glowColor.withValues(alpha: glowColor.a * 0.34),
          glowColor.withValues(alpha: 0),
        ],
        stops: const [0.0, 0.46, 1.0],
      ).createShader(glowRect);
    canvas.drawRect(Offset.zero & size, glowPaint);

    final secondaryCenter = Offset(size.width * 0.62, size.height * 0.14);
    final secondaryRadius = maxDim * 0.56;
    final secondaryRect = Rect.fromCircle(
      center: secondaryCenter,
      radius: secondaryRadius,
    );
    final secondaryPaint = Paint()
      ..shader = RadialGradient(
        colors: [
          secondaryGlowColor,
          secondaryGlowColor.withValues(alpha: secondaryGlowColor.a * 0.30),
          secondaryGlowColor.withValues(alpha: 0),
        ],
        stops: const [0.0, 0.48, 1.0],
      ).createShader(secondaryRect);
    canvas.drawRect(Offset.zero & size, secondaryPaint);

    const step = 24.0;
    final dotCenter = Offset(size.width * 0.5, size.height * 0.28);
    final dotRadius = maxDim * 0.50;
    final dotRect = Rect.fromCircle(center: dotCenter, radius: dotRadius);
    final minX = math.max(0.0, dotCenter.dx - dotRadius);
    final maxX = math.min(size.width, dotCenter.dx + dotRadius);
    final minY = math.max(0.0, dotCenter.dy - dotRadius);
    final maxY = math.min(size.height, dotCenter.dy + dotRadius);
    final startX = (minX / step).floor() * step + step * 0.5;
    final startY = (minY / step).floor() * step + step * 0.5;
    final radiusSq = dotRadius * dotRadius;
    final points = <Offset>[];
    for (var y = startY; y <= maxY; y += step) {
      final dy = y - dotCenter.dy;
      for (var x = startX; x <= maxX; x += step) {
        final dx = x - dotCenter.dx;
        if (dx * dx + dy * dy <= radiusSq) {
          points.add(Offset(x, y));
        }
      }
    }
    if (points.isEmpty) return;
    final dotPaint = Paint()
      ..strokeWidth = 1.6
      ..strokeCap = StrokeCap.round
      ..shader = RadialGradient(
        colors: [
          dotColor,
          dotColor.withValues(alpha: dotColor.a * 0.45),
          dotColor.withValues(alpha: 0),
        ],
        stops: const [0.0, 0.52, 1.0],
      ).createShader(dotRect);
    canvas.drawPoints(PointMode.points, points, dotPaint);
  }

  @override
  bool shouldRepaint(_WelcomeBackdropPainter oldDelegate) =>
      oldDelegate.glowColor != glowColor ||
      oldDelegate.secondaryGlowColor != secondaryGlowColor ||
      oldDelegate.dotColor != dotColor;
}

class _WelcomeHeader extends StatelessWidget {
  const _WelcomeHeader();

  @override
  Widget build(BuildContext context) {
    final colors = shadcn.Theme.of(context).colorScheme;
    final isDark = colors.brightness == Brightness.dark;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        Container(
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(15),
            border: Border.all(
              color: isDark ? const Color(0xFF2E2E35) : colors.border,
            ),
            boxShadow: AppTheme.welcomeBrandFrameShadow(context),
          ),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(14),
            child: const AppBrandIcon(size: AppTheme.welcomeBrandIconSize),
          ),
        ),
        const SizedBox(height: 14),
        Text(
          '连接你的下一台服务器'.tr,
          textAlign: TextAlign.center,
          style: TextStyle(
            fontSize: 22,
            fontWeight: FontWeight.w600,
            letterSpacing: -0.5,
            height: 1.25,
            color: colors.foreground,
          ),
        ),
        const SizedBox(height: 9),
        const _WelcomeWorkspacePill(),
      ],
    );
  }
}

class _WelcomeWorkspacePill extends StatelessWidget {
  const _WelcomeWorkspacePill();

  @override
  Widget build(BuildContext context) {
    final hasControllers =
        Get.isRegistered<HostController>() ||
        Get.isRegistered<IdentityController>() ||
        Get.isRegistered<GatewayController>();

    Widget buildPill() {
      final hostCount = Get.isRegistered<HostController>()
          ? Get.find<HostController>().hosts.length
          : 0;
      final identityCount = Get.isRegistered<IdentityController>()
          ? Get.find<IdentityController>().identities.length
          : 0;
      final gatewayCount = Get.isRegistered<GatewayController>()
          ? Get.find<GatewayController>().hosts.length
          : 0;
      final colors = shadcn.Theme.of(context).colorScheme;
      final isDark = colors.brightness == Brightness.dark;
      final metrics = <String>[
        if (hostCount > 0) '@count 台服务'.trParams({'count': '$hostCount'}),
        if (identityCount > 0)
          '@count 项凭证'.trParams({'count': '$identityCount'}),
        if (gatewayCount > 0) '@count 个网关'.trParams({'count': '$gatewayCount'}),
      ];

      return Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
        decoration: BoxDecoration(
          color: AppTheme.surface(context)
              .withValues(alpha: isDark ? 0.72 : 0.85),
          border: Border.all(color: colors.border),
          borderRadius: BorderRadius.circular(999),
        ),
        child: Wrap(
          alignment: WrapAlignment.center,
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: 6,
          runSpacing: 4,
          children: [
            Container(
              width: 6,
              height: 6,
              decoration: BoxDecoration(
                color: StatusColors.ready,
                shape: BoxShape.circle,
                boxShadow: [
                  BoxShadow(
                    color: StatusColors.ready.withValues(alpha: 0.4),
                    blurRadius: 6,
                  ),
                ],
              ),
            ),
            Text(
              '本地工作区'.tr,
              style: TextStyle(
                fontSize: 11.5,
                fontWeight: FontWeight.w500,
                color: colors.foreground.withValues(alpha: 0.80),
              ),
            ),
            for (final metric in metrics) ...[
              Text(
                '·',
                style: TextStyle(
                  fontSize: 11.5,
                  color: colors.mutedForeground.withValues(alpha: 0.65),
                ),
              ),
              Text(
                metric,
                style: TextStyle(
                  fontSize: 11.5,
                  color: colors.mutedForeground,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ],
          ],
        ),
      );
    }

    return hasControllers ? Obx(buildPill) : buildPill();
  }
}

class _WelcomeCommandBar extends StatefulWidget {
  const _WelcomeCommandBar();

  @override
  State<_WelcomeCommandBar> createState() => _WelcomeCommandBarState();
}

class _WelcomeCommandBarState extends State<_WelcomeCommandBar> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final colors = shadcn.Theme.of(context).colorScheme;
    final isDark = colors.brightness == Brightness.dark;

    return MouseRegion(
      onEnter: (_) {
        if (!_hovered) setState(() => _hovered = true);
      },
      onExit: (_) {
        if (_hovered) setState(() => _hovered = false);
      },
      child: AnimatedContainer(
        duration: AppTheme.welcomeHoverDuration,
        curve: Curves.easeOutCubic,
        decoration: BoxDecoration(
          color: AppTheme.welcomeCommandBarBackground(
            context,
            hovered: _hovered,
          ),
          border: Border.all(
            color: AppTheme.welcomeCommandBarBorder(context, hovered: _hovered),
          ),
          borderRadius: BorderRadius.circular(14),
          boxShadow: AppTheme.welcomeCommandBarShadow(
            context,
            hovered: _hovered,
          ),
        ),
        child: AppSurfaceAction(
          key: const ValueKey('welcome-command-bar'),
          hoverColor: const Color(0x00000000),
          borderRadius: BorderRadius.circular(14),
          onTap: () => unawaited(showCommandPalette(context)),
          child: LayoutBuilder(
            builder: (context, constraints) {
              final showShortcut = constraints.maxWidth >= 420;
              return Padding(
                padding: EdgeInsets.fromLTRB(showShortcut ? 16 : 12, 7, 7, 7),
                child: Row(
                  children: [
                    AppIcon(
                      AppIcons.search,
                      size: 17,
                      color: _hovered
                          ? colors.foreground
                          : colors.mutedForeground,
                    ),
                    const SizedBox(width: 11),
                    Expanded(
                      child: Text(
                        '搜索服务、输入 user@host:port 临时连接…'.tr,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 13.5,
                          color: _hovered
                              ? colors.foreground.withValues(alpha: 0.82)
                              : colors.mutedForeground,
                        ),
                      ),
                    ),
                    const SizedBox(width: 10),
                    if (showShortcut)
                      ShortcutBindingBuilder(
                        builder: (bindings) {
                          final label = bindings.label(AppShortcut.palette);
                          if (label.isEmpty) return const SizedBox.shrink();
                          return Padding(
                            padding: const EdgeInsets.only(right: 8),
                            child: _KeycapBadge(label),
                          );
                        },
                      ),
                    shadcn.ButtonStyleOverride(
                      decoration: (_, states, _) {
                        final hovered = states.contains(WidgetState.hovered);
                        final pressed = states.contains(WidgetState.pressed);
                        final bg = pressed
                            ? colors.foreground.withValues(alpha: 0.82)
                            : hovered
                            ? colors.foreground.withValues(alpha: 0.88)
                            : colors.foreground;
                        return BoxDecoration(
                          color: bg,
                          borderRadius: BorderRadius.circular(9),
                          boxShadow: isDark
                              ? null
                              : const [
                                  BoxShadow(
                                    color: Color(0x14000000),
                                    blurRadius: 8,
                                    offset: Offset(0, 2),
                                  ),
                                ],
                        );
                      },
                      padding: (_, _, _) => const EdgeInsets.symmetric(
                        horizontal: 13,
                        vertical: 8,
                      ),
                      textStyle: (_, _, style) => style.copyWith(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w500,
                        color: colors.background,
                      ),
                      iconTheme: (_, _, style) =>
                          style.copyWith(size: 14, color: colors.background),
                      child: shadcn.PrimaryButton(
                        onPressed: () => unawaited(showCommandPalette(context)),
                        leading: const AppIcon(AppIcons.arrowUpRight, size: 14),
                        child: Text('快速连接'.tr),
                      ),
                    ),
                  ],
                ),
              );
            },
          ),
        ),
      ),
    );
  }
}

typedef _WelcomeActionSpec = ({
  Key key,
  AppIcons icon,
  Color accent,
  String title,
  String subtitle,
  String shortcut,
  VoidCallback onTap,
});

class _WelcomeActionDeck extends StatelessWidget {
  const _WelcomeActionDeck();

  @override
  Widget build(BuildContext context) {
    final sessions = Get.isRegistered<SessionController>()
        ? Get.find<SessionController>()
        : null;
    final hasLocalTerminal = sessions?.canOpenLocalTerminal() ?? false;

    return ShortcutBindingBuilder(
      key: const ValueKey('welcome-actions'),
      builder: (bindings) {
        final items = <_WelcomeActionSpec>[
          (
            key: const ValueKey('welcome-action-new-service'),
            icon: AppIcons.plus,
            accent: AppTheme.welcomeNewServiceAccent(context),
            title: '新建服务'.tr,
            subtitle: '添加 SSH、RDP、VNC 或跳板服务'.tr,
            shortcut: bindings.label(AppShortcut.newService),
            onTap: () => unawaited(showHostEditDialog(context)),
          ),
          if (hasLocalTerminal)
            (
              key: const ValueKey('welcome-action-local-terminal'),
              icon: AppIcons.terminal,
              accent: AppTheme.welcomeLocalTerminalAccent(context),
              title: '本地终端'.tr,
              subtitle: '打开本机命令行终端'.tr,
              shortcut: bindings.label(AppShortcut.localTerminal),
              onTap: () => unawaited(sessions!.openLocalTerminal()),
            ),
          (
            key: const ValueKey('welcome-action-settings'),
            icon: AppIcons.settings,
            accent: AppTheme.welcomeSettingsAccent(context),
            title: '打开设置'.tr,
            subtitle: '外观、快捷键与安全'.tr,
            shortcut: bindings.label(AppShortcut.settings),
            onTap: openSettingsPage,
          ),
        ];

        Widget tileFor(_WelcomeActionSpec spec) => _WelcomeActionTile(
          key: spec.key,
          icon: spec.icon,
          accent: spec.accent,
          title: spec.title,
          subtitle: spec.subtitle,
          shortcut: spec.shortcut,
          onTap: spec.onTap,
        );

        return LayoutBuilder(
          builder: (context, constraints) {
            const spacing = 10.0;
            final width = constraints.maxWidth;
            if (items.length == 3) {
              if (width >= 540) {
                return Row(
                  children: [
                    Expanded(child: tileFor(items[0])),
                    const SizedBox(width: spacing),
                    Expanded(child: tileFor(items[1])),
                    const SizedBox(width: spacing),
                    Expanded(child: tileFor(items[2])),
                  ],
                );
              }
              if (width >= 400) {
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      children: [
                        Expanded(child: tileFor(items[0])),
                        const SizedBox(width: spacing),
                        Expanded(child: tileFor(items[1])),
                      ],
                    ),
                    const SizedBox(height: spacing),
                    tileFor(items[2]),
                  ],
                );
              }
            } else if (items.length == 2 && width >= 400) {
              return Row(
                children: [
                  Expanded(child: tileFor(items[0])),
                  const SizedBox(width: spacing),
                  Expanded(child: tileFor(items[1])),
                ],
              );
            }
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: spacing,
              children: [for (final item in items) tileFor(item)],
            );
          },
        );
      },
    );
  }
}

class _WelcomeActionTile extends StatefulWidget {
  const _WelcomeActionTile({
    required this.icon,
    required this.accent,
    required this.title,
    required this.subtitle,
    required this.shortcut,
    required this.onTap,
    super.key,
  });

  final AppIcons icon;
  final Color accent;
  final String title;
  final String subtitle;
  final String shortcut;
  final VoidCallback onTap;

  @override
  State<_WelcomeActionTile> createState() => _WelcomeActionTileState();
}

class _WelcomeActionTileState extends State<_WelcomeActionTile> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final colors = shadcn.Theme.of(context).colorScheme;
    final isDark = colors.brightness == Brightness.dark;
    final borderColor = _hovered
        ? widget.accent.withValues(alpha: isDark ? 0.42 : 0.35)
        : AppTheme.welcomeCardBorder(context, hovered: false);

    final tileRadius = BorderRadius.circular(10);

    return MouseRegion(
      onEnter: (_) {
        if (!_hovered) setState(() => _hovered = true);
      },
      onExit: (_) {
        if (_hovered) setState(() => _hovered = false);
      },
      child: shadcn.Tooltip(
        tooltip: (_) => shadcn.TooltipContainer(child: Text(widget.subtitle)),
        child: AnimatedContainer(
          duration: AppTheme.welcomeHoverDuration,
          curve: Curves.easeOutCubic,
          decoration: BoxDecoration(
            color: AppTheme.welcomeCardBackground(context, hovered: _hovered),
            border: Border.all(color: borderColor),
            borderRadius: tileRadius,
            boxShadow: AppTheme.welcomeCardShadow(context, hovered: _hovered),
          ),
          child: AppSurfaceAction(
            hoverColor: const Color(0x00000000),
            borderRadius: tileRadius,
            onTap: widget.onTap,
            child: LayoutBuilder(
              builder: (context, constraints) {
                final innerWidth = constraints.maxWidth - 22;
                final maxKeycapWidth = math.max(0.0, innerWidth - 67);
                return Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 11,
                    vertical: 8,
                  ),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.center,
                    children: [
                      AnimatedContainer(
                        duration: AppTheme.welcomeHoverDuration,
                        curve: Curves.easeOutCubic,
                        width: 26,
                        height: 26,
                        decoration: BoxDecoration(
                          color: widget.accent.withValues(
                            alpha: isDark
                                ? (_hovered ? 0.22 : 0.14)
                                : (_hovered ? 0.14 : 0.09),
                          ),
                          border: Border.all(
                            color: widget.accent.withValues(
                              alpha: isDark ? 0.32 : 0.22,
                            ),
                          ),
                          borderRadius: BorderRadius.circular(7),
                        ),
                        child: Center(
                          child: AppIcon(
                            widget.icon,
                            size: 14,
                            color: widget.accent,
                          ),
                        ),
                      ),
                      const SizedBox(width: 9),
                      Expanded(
                        child: Text(
                          widget.title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w500,
                            color: colors.foreground,
                          ),
                        ),
                      ),
                      if (widget.shortcut.isNotEmpty) ...[
                        const SizedBox(width: 8),
                        ConstrainedBox(
                          constraints: BoxConstraints(maxWidth: maxKeycapWidth),
                          child: _KeycapBadge(widget.shortcut),
                        ),
                      ],
                    ],
                  ),
                );
              },
            ),
          ),
        ),
      ),
    );
  }
}

class _WelcomeRecentSection extends StatelessWidget {
  const _WelcomeRecentSection({required this.hosts, required this.catalog});

  final List<Host> hosts;
  final HostLabelCatalog catalog;

  @override
  Widget build(BuildContext context) {
    final theme = shadcn.Theme.of(context);
    final colors = theme.colorScheme;

    return Padding(
      key: const ValueKey('welcome-recent-hosts'),
      padding: const EdgeInsets.only(top: 24),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              AppIcon(
                AppIcons.history,
                size: 13.5,
                color: colors.mutedForeground,
              ),
              const SizedBox(width: 6),
              Text(
                '最近连接'.tr,
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w600,
                  color: colors.mutedForeground,
                ),
              ),
              const SizedBox(width: 6),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
                decoration: BoxDecoration(
                  color: colors.muted,
                  border: Border.all(color: colors.border),
                  borderRadius: BorderRadius.circular(999),
                ),
                child: Text(
                  '${hosts.length}',
                  style: theme.typography.mono.copyWith(
                    fontSize: 10.5,
                    fontWeight: FontWeight.w500,
                    color: colors.mutedForeground,
                  ),
                ),
              ),
              const Spacer(),
              shadcn.GhostButton(
                size: shadcn.ButtonSize.small,
                onPressed: () => unawaited(showCommandPalette(context)),
                trailing: AppIcon(
                  AppIcons.chevronRight,
                  size: 13,
                  color: colors.mutedForeground,
                ),
                child: Text(
                  '查看全部'.tr,
                  style: TextStyle(fontSize: 12, color: colors.mutedForeground),
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          LayoutBuilder(
            builder: (context, constraints) {
              const spacing = 12.0;
              final columns =
                  constraints.maxWidth >=
                      AppTheme.welcomeRecentTwoColumnMinWidth
                  ? 2
                  : 1;
              if (columns == 1) {
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  spacing: 10,
                  children: [
                    for (final host in hosts)
                      _WelcomeHostCard(host: host, catalog: catalog),
                  ],
                );
              }
              final rows = <Widget>[];
              for (var i = 0; i < hosts.length; i += 2) {
                final first = hosts[i];
                final second = i + 1 < hosts.length ? hosts[i + 1] : null;
                rows.add(
                  IntrinsicHeight(
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Expanded(
                          child: _WelcomeHostCard(
                            host: first,
                            catalog: catalog,
                          ),
                        ),
                        const SizedBox(width: spacing),
                        Expanded(
                          child: second == null
                              ? const SizedBox.shrink()
                              : _WelcomeHostCard(
                                  host: second,
                                  catalog: catalog,
                                ),
                        ),
                      ],
                    ),
                  ),
                );
              }
              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                spacing: spacing,
                children: rows,
              );
            },
          ),
        ],
      ),
    );
  }
}

class _WelcomeHostCard extends StatefulWidget {
  const _WelcomeHostCard({required this.host, required this.catalog});

  final Host host;
  final HostLabelCatalog catalog;

  @override
  State<_WelcomeHostCard> createState() => _WelcomeHostCardState();
}

class _WelcomeHostCardState extends State<_WelcomeHostCard> {
  bool _hovered = false;

  void _onMenuAction(String action) {
    final host = widget.host;
    switch (action) {
      case 'connect':
        unawaited(connectToHost(context, host));
      case 'new-session':
        unawaited(connectToHost(context, host, forceNew: true));
      case 'open-transfer':
        unawaited(connectToHost(context, host, kind: SessionKind.fileTransfer));
      case 'edit':
        unawaited(showHostEditDialog(context, host: host));
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = shadcn.Theme.of(context);
    final colors = theme.colorScheme;
    final host = widget.host;
    final isSsh = host.serviceType == ServiceType.ssh;
    final serviceIcon = AppIcons.forServiceType(host.serviceType);
    final iconStyle = AppTheme.welcomeHostIconStyle(
      context,
      host.colorValue,
      hovered: _hovered,
    );
    final actions = [
      ('connect', '连接'.tr),
      ('new-session', '新建会话'.tr),
      if (isSsh) ('open-transfer', '文件传输'.tr),
      ('edit', '编辑'.tr),
    ];
    final visibleTags = host.tags.take(2).toList(growable: false);
    final overflowCount = host.tags.length - visibleTags.length;

    return MouseRegion(
      onEnter: (_) {
        if (!_hovered) setState(() => _hovered = true);
      },
      onExit: (_) {
        if (_hovered) setState(() => _hovered = false);
      },
      child: shadcn.ContextMenu(
        items: appMenuItems(
          actions,
          _onMenuAction,
          icons: {'connect': serviceIcon},
        ),
        child: AnimatedContainer(
          duration: AppTheme.welcomeHoverDuration,
          curve: Curves.easeOutCubic,
          decoration: BoxDecoration(
            color: AppTheme.welcomeCardBackground(context, hovered: _hovered),
            border: Border.all(
              color: AppTheme.welcomeCardBorder(
                context,
                hovered: _hovered,
                accent: iconStyle.accent,
              ),
            ),
            borderRadius: BorderRadius.circular(AppTheme.welcomeHostCardRadius),
            boxShadow: AppTheme.welcomeCardShadow(context, hovered: _hovered),
          ),
          child: AppSurfaceAction(
            key: ValueKey('welcome-host-${host.id}'),
            hoverColor: const Color(0x00000000),
            borderRadius: BorderRadius.circular(AppTheme.welcomeHostCardRadius),
            onTap: () => unawaited(connectToHost(context, host)),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 11),
              child: Row(
                children: [
                  if (iconStyle.accent case final accent?) ...[
                    AnimatedContainer(
                      duration: AppTheme.welcomeHoverDuration,
                      curve: Curves.easeOutCubic,
                      width: 3,
                      height: 24,
                      decoration: BoxDecoration(
                        color: accent.withValues(alpha: _hovered ? 0.95 : 0.65),
                        borderRadius: BorderRadius.circular(999),
                      ),
                    ),
                    const SizedBox(width: 9),
                  ],
                  AnimatedContainer(
                    duration: AppTheme.welcomeHoverDuration,
                    curve: Curves.easeOutCubic,
                    width: 38,
                    height: 38,
                    decoration: BoxDecoration(
                      color: iconStyle.background,
                      border: Border.all(color: iconStyle.border),
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Center(
                      child: AppIcon(
                        serviceIcon,
                        size: 18,
                        color: iconStyle.foreground,
                      ),
                    ),
                  ),
                  const SizedBox(width: 11),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Row(
                          children: [
                            Flexible(
                              child: Text(
                                host.name,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 13.5,
                                  fontWeight: FontWeight.w600,
                                  color: colors.foreground,
                                ),
                              ),
                            ),
                            const SizedBox(width: 6),
                            _WelcomeProtocolPill(label: host.serviceType.label),
                            if (host.gatewayId != null) ...[
                              const SizedBox(width: 4),
                              AppIcon(
                                AppIcons.network,
                                size: 11,
                                color: colors.mutedForeground,
                              ),
                            ],
                          ],
                        ),
                        const SizedBox(height: 3),
                        Text(
                          host.address,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.typography.mono.copyWith(
                            fontSize: 11.5,
                            color: colors.mutedForeground,
                            height: 1.3,
                          ),
                        ),
                        if (visibleTags.isNotEmpty) ...[
                          const SizedBox(height: 6),
                          Wrap(
                            spacing: 5,
                            runSpacing: 4,
                            children: [
                              for (final tag in visibleTags)
                                HostTagPill(
                                  label: tag,
                                  colorValue: widget.catalog.tagColorOf(tag),
                                  compact: true,
                                ),
                              if (overflowCount > 0)
                                HostTagOverflowPill(
                                  overflowCount: overflowCount,
                                  allTags: host.tags,
                                ),
                            ],
                          ),
                        ],
                      ],
                    ),
                  ),
                  const SizedBox(width: 6),
                  AnimatedSize(
                    duration: const Duration(milliseconds: 140),
                    curve: Curves.easeOutCubic,
                    child: _hovered && isSsh
                        ? Padding(
                            padding: const EdgeInsets.only(right: 2),
                            child: AppIconButton(
                              key: ValueKey('welcome-host-sftp-${host.id}'),
                              semanticLabel: '文件传输'.tr,
                              tooltip: '文件传输'.tr,
                              density: shadcn.ButtonDensity.compact,
                              icon: AppIcon(
                                AppIcons.folderOpen,
                                size: 14,
                                color: colors.mutedForeground,
                              ),
                              onPressed: () => unawaited(
                                connectToHost(
                                  context,
                                  host,
                                  kind: SessionKind.fileTransfer,
                                ),
                              ),
                            ),
                          )
                        : const SizedBox.shrink(),
                  ),
                  AnimatedSlide(
                    offset: _hovered ? const Offset(0.18, 0) : Offset.zero,
                    duration: AppTheme.welcomeHoverDuration,
                    curve: Curves.easeOutCubic,
                    child: AppIcon(
                      AppIcons.arrowRight,
                      size: 14,
                      color: _hovered
                          ? colors.foreground
                          : colors.mutedForeground.withValues(alpha: 0.65),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _WelcomeProtocolPill extends StatelessWidget {
  const _WelcomeProtocolPill({required this.label});

  final String label;

  @override
  Widget build(BuildContext context) {
    final theme = shadcn.Theme.of(context);
    final colors = theme.colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1.5),
      decoration: BoxDecoration(
        color: colors.muted,
        border: Border.all(color: colors.border),
        borderRadius: BorderRadius.circular(4),
      ),
      child: Text(
        label,
        style: theme.typography.mono.copyWith(
          fontSize: 9.5,
          fontWeight: FontWeight.w600,
          height: 1.1,
          color: colors.mutedForeground,
        ),
      ),
    );
  }
}

class _KeycapBadge extends StatelessWidget {
  const _KeycapBadge(this.text);

  final String text;

  @override
  Widget build(BuildContext context) {
    final theme = shadcn.Theme.of(context);
    final colors = theme.colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 5.5, vertical: 2),
      decoration: BoxDecoration(
        color: AppTheme.welcomeKeycapBackground(context),
        border: Border.all(color: AppTheme.welcomeKeycapBorder(context)),
        borderRadius: BorderRadius.circular(5),
        boxShadow: [
          BoxShadow(
            color: AppTheme.welcomeKeycapShadow(context),
            offset: const Offset(0, 1),
          ),
        ],
      ),
      child: Text(
        text,
        maxLines: 1,
        softWrap: false,
        overflow: TextOverflow.ellipsis,
        style: theme.typography.mono.copyWith(
          fontSize: 10.5,
          fontWeight: FontWeight.w500,
          height: 1.1,
          color: colors.mutedForeground,
        ),
      ),
    );
  }
}
