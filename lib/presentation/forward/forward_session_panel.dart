import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../application/gateways/gateway_controller.dart';
import '../../application/session/session.dart';
import '../../application/session/session_controller.dart';
import '../../domain/entities/forward_port.dart';
import '../../domain/entities/host.dart';
import '../components/app_copy_button.dart';
import '../components/app_icon.dart';
import '../components/app_icon_button.dart';
import '../components/app_select_field.dart';
import '../components/app_text_form_field.dart';
import '../localization/app_translations.dart';
import '../shell/connect_flow.dart';
import '../ssh/host_key_confirmation.dart';
import '../theme/app_theme.dart';

class ForwardSessionPanel extends StatefulWidget {
  const ForwardSessionPanel({required this.session, super.key});
  final Session session;

  @override
  State<ForwardSessionPanel> createState() => _ForwardSessionPanelState();
}

class _PortEditors {
  _PortEditors(ForwardPort? port)
    : local = TextEditingController(text: port?.localPort.toString() ?? ''),
      host = TextEditingController(text: port?.targetHost ?? '127.0.0.1'),
      target = TextEditingController(text: port?.targetPort.toString() ?? ''),
      note = TextEditingController(text: port?.note ?? ''),
      bindHost = port?.bindHost ?? ForwardPort.loopbackBindHost,
      enabled = port?.enabled ?? true;
  final key = UniqueKey();
  final TextEditingController local;
  final TextEditingController host;
  final TextEditingController target;
  final TextEditingController note;
  final FocusNode localFocus = FocusNode();
  final FocusNode hostFocus = FocusNode();
  final FocusNode targetFocus = FocusNode();
  final FocusNode noteFocus = FocusNode();
  String bindHost;
  bool enabled;

  bool get isBlank => local.text.trim().isEmpty && target.text.trim().isEmpty;

  bool get hasFocus =>
      localFocus.hasFocus ||
      hostFocus.hasFocus ||
      targetFocus.hasFocus ||
      noteFocus.hasFocus;

  void dispose() {
    local.dispose();
    host.dispose();
    target.dispose();
    note.dispose();
    localFocus.dispose();
    hostFocus.dispose();
    targetFocus.dispose();
    noteFocus.dispose();
  }
}

class _ForwardSessionPanelState extends State<ForwardSessionPanel> {
  final _form = GlobalKey<FormState>();
  final _search = TextEditingController();
  final _listScroll = ScrollController();
  late final GatewayController _hosts;
  late List<_PortEditors> _ports;
  late List<ForwardPort> _savedPorts;
  final _retired = <_PortEditors>[];
  Timer? _saveTimer;
  Future<Host?>? _pendingSave;
  int _revision = 0;
  bool _dirty = false;
  bool _starting = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _hosts = Get.find<GatewayController>();
    _search.addListener(_onSearchChanged);
    _savedPorts = widget.session.host.forwardPorts;
    _ports = _savedPorts.map(_PortEditors.new).toList();
  }

  void _onSearchChanged() {
    if (mounted) setState(() {});
  }

  @override
  void didUpdateWidget(covariant ForwardSessionPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!_dirty &&
        _pendingSave == null &&
        !_starting &&
        !listEquals(_savedPorts, widget.session.host.forwardPorts)) {
      _savedPorts = widget.session.host.forwardPorts;
      _retired.addAll(_ports);
      _ports = _savedPorts.map(_PortEditors.new).toList();
    }
  }

  @override
  void dispose() {
    _saveTimer?.cancel();
    _search.removeListener(_onSearchChanged);
    // 关闭页签前保留最后一份有效输入，避免防抖时间内的修改丢失。
    if (_dirty && !widget.session.phase.isAlive) {
      try {
        final ports = _readPorts();
        if (!listEquals(_savedPorts, ports) || _pendingSave != null) {
          unawaited(_persist(ports));
        }
      } on StateError {
        // 未填完整或无效的草稿不覆盖已保存配置。
      }
    }
    _search.dispose();
    _listScroll.dispose();
    for (final port in [..._ports, ..._retired]) {
      port.dispose();
    }
    super.dispose();
  }

  void _changed() {
    _saveTimer?.cancel();
    setState(() {
      _revision++;
      _dirty = true;
      _error = null;
    });
    _saveTimer = Timer(const Duration(milliseconds: 350), () {
      unawaited(_save());
    });
  }

  void _addMapping() {
    final editor = _PortEditors(null);
    setState(() {
      if (_search.text.isNotEmpty) _search.clear();
      _ports.add(editor);
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (_listScroll.hasClients) {
        _listScroll.jumpTo(_listScroll.position.maxScrollExtent);
      }
      editor.localFocus.requestFocus();
    });
  }

  String? _port(String? value) {
    final number = int.tryParse(value?.trim() ?? '');
    return number == null || number < 1 || number > 65535 ? '1-65535' : null;
  }

  List<ForwardPort> _readPorts() {
    final ports = <ForwardPort>[];
    for (final row in _ports) {
      if (row.isBlank) continue;
      final local = int.tryParse(row.local.text.trim());
      final target = int.tryParse(row.target.text.trim());
      if (local == null || target == null) {
        throw StateError('请填写有效的端口（1-65535）');
      }
      ports.add(
        ForwardPort(
          localPort: local,
          bindHost: row.bindHost,
          targetHost: row.host.text.trim(),
          targetPort: target,
          enabled: row.enabled,
          note: row.note.text.trim(),
        ),
      );
    }
    ForwardPort.validateAll(ports);
    return ports;
  }

  Future<Host?> _save({bool forStart = false}) async {
    _saveTimer?.cancel();
    if (!mounted || !(_form.currentState?.validate() ?? false)) return null;
    try {
      final ports = _readPorts();
      ForwardPort.validateAll(ports, allowEmpty: !forStart);
      if (!forStart && _pendingSave == null && listEquals(_savedPorts, ports)) {
        setState(() => _dirty = false);
        return null;
      }
      return await _persist(ports);
    } on StateError catch (e) {
      if (mounted) setState(() => _error = e.message.toString());
      return null;
    }
  }

  Future<Host?> _persist(List<ForwardPort> ports) {
    final previous = _pendingSave;
    final revision = _revision;
    final hostId = widget.session.host.id;
    final save = () async {
      // 串行写入，慢写入期间继续输入也不会被较旧的结果覆盖。
      await previous;
      try {
        final saved = await _hosts.saveForwardPorts(hostId, ports);
        _savedPorts = ports;
        if (mounted && revision == _revision) {
          setState(() {
            _dirty = false;
            _error = null;
          });
        }
        return saved;
      } on StateError catch (e) {
        if (mounted && revision == _revision) {
          setState(() => _error = e.message.toString());
        }
      } on Object {
        if (mounted && revision == _revision) {
          setState(() => _error = '保存失败，请重试');
        }
      }
      return null;
    }();
    _pendingSave = save;
    unawaited(
      save.then((_) {
        if (identical(_pendingSave, save)) _pendingSave = null;
      }),
    );
    return save;
  }

  Future<void> _start() async {
    if (_starting || widget.session.phase.isAlive) return;
    setState(() => _starting = true);
    try {
      final host = await _save(forStart: true);
      if (host == null || !mounted) return;
      await connectToHost(
        context,
        host,
        kind: SessionKind.portForward,
        forwardSessionId: widget.session.id,
      );
    } finally {
      if (mounted) setState(() => _starting = false);
    }
  }

  Future<void> _clearHostKeyAndRetry() async {
    if (_starting || widget.session.phase.isBusy) return;
    final controller = Get.find<SessionController>();
    if (await controller.clearGatewayHostKey(widget.session.id) && mounted) {
      await _start();
    }
  }

  List<(int, _PortEditors)> _filteredPorts() {
    final query = _search.text.trim().toLowerCase();
    return [
      for (var i = 0; i < _ports.length; i++)
        if (query.isEmpty ||
            _ports[i].hasFocus ||
            _ports[i].local.text.toLowerCase().contains(query) ||
            _ports[i].host.text.toLowerCase().contains(query) ||
            _ports[i].target.text.toLowerCase().contains(query) ||
            _ports[i].note.text.toLowerCase().contains(query) ||
            _ports[i].bindHost.toLowerCase().contains(query))
          (i, _ports[i]),
    ];
  }

  Widget _toolbar({
    required bool editable,
    required List<(int, _PortEditors)> visible,
  }) {
    final colors = shadcn.Theme.of(context).colorScheme;
    final hasQuery = _search.text.trim().isNotEmpty;
    final countText = hasQuery
        ? '${visible.length}/${_ports.length}'
        : '${_ports.length}';
    return Wrap(
      crossAxisAlignment: WrapCrossAlignment.center,
      spacing: 6,
      runSpacing: 6,
      children: [
        Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              '端口映射'.tr,
              style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
            ),
            const SizedBox(width: 6),
            Container(
              key: const ValueKey('forward-count'),
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
              decoration: BoxDecoration(
                color: AppTheme.surface(context),
                border: Border.all(color: colors.border),
                borderRadius: BorderRadius.circular(10),
              ),
              child: Text(
                countText,
                style: TextStyle(
                  fontSize: 11,
                  color: colors.mutedForeground,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ),
          ],
        ),
        if (_ports.isNotEmpty)
          SizedBox(
            width: 156,
            height: AppTheme.inputCompactMinHeight,
            child: shadcn.TextField(
              key: const ValueKey('forward-search'),
              controller: _search,
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
              placeholder: Text(
                '筛选映射'.tr,
                style: const TextStyle(fontSize: AppTheme.inputCompactFontSize),
              ),
              style: const TextStyle(fontSize: AppTheme.inputCompactFontSize),
              features: [
                shadcn.InputFeature.leading(
                  AppIcon(
                    AppIcons.search,
                    size: 13,
                    color: colors.mutedForeground,
                  ),
                ),
                if (_search.text.isNotEmpty)
                  shadcn.InputFeature.trailing(
                    shadcn.WidgetStatesProvider.boundary(
                      child: AppIconButton(
                        key: const ValueKey('forward-search-clear'),
                        semanticLabel: '清除筛选'.tr,
                        icon: const AppIcon(AppIcons.x, size: 12),
                        onPressed: _search.clear,
                      ),
                    ),
                  ),
              ],
            ),
          ),
        shadcn.OutlineButton(
          size: shadcn.ButtonSize.small,
          leading: const AppIcon(AppIcons.plus, size: 14),
          onPressed: editable ? _addMapping : null,
          child: Text('添加映射'.tr),
        ),
      ],
    );
  }

  Widget _mappingRow(
    _PortEditors row,
    int index, {
    required bool editable,
    required bool wide,
    required bool isLast,
    required double bindWidth,
  }) {
    final colors = shadcn.Theme.of(context).colorScheme;
    final checkbox = Padding(
      padding: const EdgeInsets.only(top: 4),
      child: Semantics(
        label: '启用映射'.tr,
        checked: row.enabled,
        enabled: editable,
        child: shadcn.Checkbox(
          key: ValueKey('forward-enabled-$index'),
          state: row.enabled
              ? shadcn.CheckboxState.checked
              : shadcn.CheckboxState.unchecked,
          onChanged: editable
              ? (state) {
                  setState(
                    () => row.enabled = state == shadcn.CheckboxState.checked,
                  );
                  _changed();
                }
              : null,
        ),
      ),
    );
    final bindHost = AppSelectField<String>(
      key: ValueKey('forward-bind-$index'),
      initialValue: row.bindHost,
      label: '监听地址'.tr,
      showLabel: false,
      compact: true,
      items: [
        AppSelectOption(
          value: ForwardPort.loopbackBindHost,
          child: Text('仅本机 (127.0.0.1)'.tr),
        ),
        AppSelectOption(
          value: ForwardPort.anyBindHost,
          child: Text('所有网卡 (0.0.0.0)'.tr),
        ),
      ],
      onChanged: editable
          ? (value) {
              if (value == null) return;
              setState(() => row.bindHost = value);
              _changed();
            }
          : null,
    );
    final local = Semantics(
      label: '本地端口'.tr,
      child: AppTextFormField(
        key: ValueKey('forward-local-$index'),
        controller: row.local,
        focusNode: row.localFocus,
        enabled: editable,
        compact: true,
        decoration: AppInputDecoration(hintText: '本地端口'.tr),
        validator: (value) {
          if (row.isBlank) return null;
          final error = _port(value);
          if (error != null) return error;
          final number = int.parse(value!.trim());
          return _ports
                      .where((p) => int.tryParse(p.local.text.trim()) == number)
                      .length >
                  1
              ? '本地端口不能重复'.tr
              : null;
        },
      ),
    );
    final host = Semantics(
      label: '目标地址'.tr,
      child: AppTextFormField(
        key: ValueKey('forward-host-$index'),
        controller: row.host,
        focusNode: row.hostFocus,
        enabled: editable,
        compact: true,
        decoration: const AppInputDecoration(hintText: '127.0.0.1'),
        validator: (value) => row.isBlank || (value?.trim().isNotEmpty ?? false)
            ? null
            : '请填写有效的目标地址'.tr,
      ),
    );
    final target = Semantics(
      label: '目标端口'.tr,
      child: AppTextFormField(
        key: ValueKey('forward-target-$index'),
        controller: row.target,
        focusNode: row.targetFocus,
        enabled: editable,
        compact: true,
        decoration: AppInputDecoration(hintText: '目标端口'.tr),
        validator: (value) => row.isBlank ? null : _port(value),
      ),
    );
    final note = Semantics(
      label: '备注'.tr,
      child: AppTextFormField(
        key: ValueKey('forward-note-$index'),
        controller: row.note,
        focusNode: row.noteFocus,
        enabled: editable,
        compact: true,
        decoration: AppInputDecoration(hintText: '备注'.tr),
        onFieldSubmitted: editable && isLast
            ? (_) {
                if (!row.isBlank) _addMapping();
              }
            : null,
        validator: (value) {
          if (row.isBlank || value == null) return null;
          final trimmed = value.trim();
          if (trimmed.length > 200 ||
              trimmed.contains('\n') ||
              trimmed.contains('\r')) {
            return '备注长度不能超过 200 个字符'.tr;
          }
          return null;
        },
      ),
    );
    final actions = SizedBox(
      width: 56,
      child: Row(
        mainAxisAlignment: MainAxisAlignment.end,
        children: [
          ValueListenableBuilder<TextEditingValue>(
            valueListenable: row.local,
            builder: (context, value, _) {
              final port = int.tryParse(value.text.trim());
              if (port == null || port < 1 || port > 65535) {
                return const SizedBox(width: 26);
              }
              return SizedBox(
                width: 26,
                height: 28,
                child: AppCopyButton(
                  key: ValueKey('forward-copy-$port'),
                  text: '127.0.0.1:$port',
                  size: 13,
                  semanticLabel: '复制本地地址'.tr,
                ),
              );
            },
          ),
          const SizedBox(width: 2),
          SizedBox(
            width: 28,
            height: 28,
            child: AppIconButton(
              icon: const AppIcon(AppIcons.trash2, size: 14),
              semanticLabel: '移除映射'.tr,
              tooltip: '移除映射'.tr,
              onPressed: editable
                  ? () {
                      setState(() {
                        _ports.remove(row);
                        _retired.add(row);
                      });
                      _changed();
                    }
                  : null,
            ),
          ),
        ],
      ),
    );
    final arrow = Padding(
      padding: const EdgeInsets.fromLTRB(4, 7, 4, 0),
      child: AppIcon(
        AppIcons.arrowRight,
        size: 13,
        color: colors.mutedForeground,
      ),
    );

    if (wide) {
      return Padding(
        key: row.key,
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SizedBox(width: 24, child: Center(child: checkbox)),
            const SizedBox(width: 6),
            Expanded(
              child: Opacity(
                opacity: row.enabled ? 1 : 0.6,
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    SizedBox(width: bindWidth, child: bindHost),
                    const SizedBox(width: 6),
                    SizedBox(width: 78, child: local),
                    arrow,
                    Expanded(flex: 3, child: host),
                    const SizedBox(width: 6),
                    SizedBox(width: 78, child: target),
                    const SizedBox(width: 6),
                    Expanded(flex: 3, child: note),
                  ],
                ),
              ),
            ),
            const SizedBox(width: 4),
            actions,
          ],
        ),
      );
    }

    return Padding(
      key: row.key,
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              SizedBox(width: 24, child: Center(child: checkbox)),
              const SizedBox(width: 6),
              Expanded(
                child: Opacity(
                  opacity: row.enabled ? 1 : 0.6,
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      SizedBox(width: 76, child: local),
                      arrow,
                      Expanded(child: host),
                      const SizedBox(width: 6),
                      SizedBox(width: 76, child: target),
                    ],
                  ),
                ),
              ),
              const SizedBox(width: 4),
              actions,
            ],
          ),
          const SizedBox(height: 5),
          Padding(
            padding: const EdgeInsets.only(left: 30),
            child: Opacity(
              opacity: row.enabled ? 1 : 0.6,
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  SizedBox(width: bindWidth, child: bindHost),
                  const SizedBox(width: 6),
                  Expanded(child: note),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _mappingsTable({
    required bool editable,
    required List<(int, _PortEditors)> visible,
    required bool scrollInternally,
  }) {
    final colors = shadcn.Theme.of(context).colorScheme;
    return LayoutBuilder(
      builder: (context, constraints) {
        final wide = constraints.maxWidth >= 720;
        final bindWidth = wide ? 142.0 : 146.0;
        final headerRow = Container(
          color: AppTheme.surface(context),
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
          child: Row(
            children: [
              const SizedBox(width: 24),
              const SizedBox(width: 6),
              Expanded(
                child: Row(
                  children: [
                    SizedBox(
                      width: bindWidth,
                      child: Text(
                        '监听地址'.tr,
                        style: TextStyle(
                          fontSize: 11.5,
                          fontWeight: FontWeight.w500,
                          color: colors.mutedForeground,
                        ),
                      ),
                    ),
                    const SizedBox(width: 6),
                    SizedBox(
                      width: 78,
                      child: Text(
                        '本地端口'.tr,
                        style: TextStyle(
                          fontSize: 11.5,
                          fontWeight: FontWeight.w500,
                          color: colors.mutedForeground,
                        ),
                      ),
                    ),
                    const SizedBox(width: 21),
                    Expanded(
                      flex: 3,
                      child: Text(
                        '目标地址'.tr,
                        style: TextStyle(
                          fontSize: 11.5,
                          fontWeight: FontWeight.w500,
                          color: colors.mutedForeground,
                        ),
                      ),
                    ),
                    const SizedBox(width: 6),
                    SizedBox(
                      width: 78,
                      child: Text(
                        '目标端口'.tr,
                        style: TextStyle(
                          fontSize: 11.5,
                          fontWeight: FontWeight.w500,
                          color: colors.mutedForeground,
                        ),
                      ),
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      flex: 3,
                      child: Text(
                        '备注'.tr,
                        style: TextStyle(
                          fontSize: 11.5,
                          fontWeight: FontWeight.w500,
                          color: colors.mutedForeground,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 60),
            ],
          ),
        );

        Widget buildRows() => Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            for (var i = 0; i < visible.length; i++) ...[
              if (i > 0) Container(height: 1, color: colors.border),
              _mappingRow(
                visible[i].$2,
                visible[i].$1,
                editable: editable,
                wide: wide,
                isLast: i == visible.length - 1,
                bindWidth: bindWidth,
              ),
            ],
          ],
        );

        Widget body;
        if (_ports.isEmpty) {
          body = Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 20),
            child: Center(
              child: Text(
                '暂无端口映射，添加后可手动启动转发'.tr,
                style: TextStyle(fontSize: 12, color: colors.mutedForeground),
              ),
            ),
          );
        } else if (visible.isEmpty) {
          body = Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 20),
            child: Center(
              child: Wrap(
                spacing: 8,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Text(
                    '没有匹配的映射'.tr,
                    style: TextStyle(
                      fontSize: 12,
                      color: colors.mutedForeground,
                    ),
                  ),
                  shadcn.OutlineButton(
                    key: const ValueKey('forward-search-reset'),
                    size: shadcn.ButtonSize.small,
                    onPressed: _search.clear,
                    child: Text('清除筛选'.tr),
                  ),
                ],
              ),
            ),
          );
        } else {
          final rows = buildRows();
          body = scrollInternally
              ? SingleChildScrollView(controller: _listScroll, child: rows)
              : rows;
        }

        return Container(
          key: const ValueKey('forward-table'),
          decoration: BoxDecoration(
            color: colors.card,
            border: Border.all(color: colors.border),
            borderRadius: BorderRadius.circular(8),
          ),
          clipBehavior: Clip.antiAlias,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: scrollInternally
                ? MainAxisSize.max
                : MainAxisSize.min,
            children: [
              if (_ports.isNotEmpty && wide) ...[
                headerRow,
                Container(height: 1, color: colors.border),
              ],
              if (scrollInternally) Expanded(child: body) else body,
            ],
          ),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final session = widget.session;
    final running = session.phase == SessionPhase.ready;
    final stopping = session.phase == SessionPhase.stopping;
    final connecting = session.phase.isAlive && !running && !stopping;
    final busy = session.phase.isBusy || _starting;
    final editable = !session.phase.isAlive && !_starting;
    final colors = shadcn.Theme.of(context).colorScheme;
    final (status, statusColor) = switch (session.phase) {
      SessionPhase.ready => ('正在监听', StatusColors.ready),
      SessionPhase.failed => ('转发失败', StatusColors.failed),
      SessionPhase.closed => ('未启用', StatusColors.closed),
      SessionPhase.stopping => ('正在停止', StatusColors.connecting),
      SessionPhase.hostKeyPending => ('等待确认主机指纹', StatusColors.connecting),
      _ => ('正在连接', StatusColors.connecting),
    };
    final showHostKey =
        session.phase == SessionPhase.hostKeyPending &&
        session.hostKeyReview != null;
    final visible = _filteredPorts();
    final controller = Get.find<SessionController>();

    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Wrap(
            spacing: 8,
            runSpacing: 4,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              const AppIcon(AppIcons.arrowLeftRight, size: 18),
              Text(
                '端口转发'.tr,
                style: const TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w600,
                ),
              ),
              shadcn.OutlineBadge(
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Container(
                      key: const ValueKey('forward-status-dot'),
                      width: 6,
                      height: 6,
                      decoration: BoxDecoration(
                        color: statusColor,
                        shape: BoxShape.circle,
                      ),
                    ),
                    const SizedBox(width: 6),
                    Text(status.tr),
                  ],
                ),
              ),
              Obx(() {
                final host =
                    _hosts.hosts.firstWhereOrNull(
                      (h) => h.id == session.host.id,
                    ) ??
                    session.host;
                return Text(
                  '关联网关：@name'.trParams({'name': host.name}),
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 12, color: colors.mutedForeground),
                );
              }),
            ],
          ),
          const SizedBox(height: 4),
          Text(
            (session.host.gatewayType == GatewayType.page
                    ? '目标地址由内网 Client 访问，127.0.0.1 指 Client 本机'
                    : '目标地址由 SSH 网关访问，127.0.0.1 指网关本机')
                .tr,
            style: TextStyle(color: colors.mutedForeground, fontSize: 11.5),
          ),
          if (running)
            Container(
              margin: const EdgeInsets.only(top: 6),
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
              decoration: BoxDecoration(
                color: AppTheme.surface(context),
                border: Border.all(color: colors.border),
                borderRadius: BorderRadius.circular(6),
              ),
              child: Text(
                '运行中配置已锁定，停止转发后可修改'.tr,
                key: const ValueKey('forward-locked-hint'),
                style: TextStyle(color: colors.mutedForeground, fontSize: 11.5),
              ),
            ),
          const SizedBox(height: 10),
          Expanded(
            child: LayoutBuilder(
              builder: (context, constraints) {
                final pinTable = !showHostKey && constraints.maxHeight >= 200;
                if (pinTable) {
                  return Form(
                    key: _form,
                    onChanged: _changed,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        _toolbar(editable: editable, visible: visible),
                        const SizedBox(height: 8),
                        Expanded(
                          child: _mappingsTable(
                            editable: editable,
                            visible: visible,
                            scrollInternally: true,
                          ),
                        ),
                      ],
                    ),
                  );
                }
                return SingleChildScrollView(
                  child: Form(
                    key: _form,
                    onChanged: _changed,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        if (showHostKey)
                          Padding(
                            padding: const EdgeInsets.only(bottom: 12),
                            child: HostKeyConfirmation(
                              review: session.hostKeyReview!,
                              onDecision: (trust) => controller.confirmHostKey(
                                session.id,
                                trust: trust,
                              ),
                            ),
                          ),
                        _toolbar(editable: editable, visible: visible),
                        const SizedBox(height: 8),
                        _mappingsTable(
                          editable: editable,
                          visible: visible,
                          scrollInternally: false,
                        ),
                      ],
                    ),
                  ),
                );
              },
            ),
          ),
          const SizedBox(height: 10),
          Container(height: 1, color: colors.border),
          const SizedBox(height: 8),
          Wrap(
            spacing: 12,
            runSpacing: 8,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              if (running || stopping)
                shadcn.OutlineButton(
                  onPressed: stopping
                      ? null
                      : () => controller.stopForward(session.id),
                  child: _ForwardButtonContent(
                    loading: stopping,
                    icon: AppIcons.square,
                    label: '停止转发'.tr,
                  ),
                )
              else
                shadcn.PrimaryButton(
                  onPressed: busy ? null : _start,
                  child: _ForwardButtonContent(
                    loading: busy,
                    icon: AppIcons.play,
                    label: '启动转发'.tr,
                  ),
                ),
              if (connecting)
                shadcn.OutlineButton(
                  key: const ValueKey('forward-cancel-connect'),
                  onPressed: () => controller.stopForward(session.id),
                  child: Text('取消连接'.tr),
                ),
              if (session.phase == SessionPhase.failed &&
                  session.hostKeyFailure?.hasChanged == true)
                shadcn.OutlineButton(
                  key: const ValueKey('clear-host-key-and-retry'),
                  onPressed: busy ? null : _clearHostKeyAndRetry,
                  leading: const AppIcon(AppIcons.trash2, size: 16),
                  child: Text('清除指纹并重试'.tr),
                ),
              if (_error != null || session.error != null)
                Text(
                  _error?.tr ?? AppTranslations.error(session.error!),
                  style: TextStyle(color: colors.destructive),
                ),
            ],
          ),
        ],
      ),
    );
  }
}

class _ForwardButtonContent extends StatelessWidget {
  const _ForwardButtonContent({
    required this.loading,
    required this.icon,
    required this.label,
  });
  final bool loading;
  final AppIcons icon;
  final String label;

  @override
  Widget build(BuildContext context) => Semantics(
    label: label,
    child: Stack(
      alignment: Alignment.center,
      children: [
        Opacity(
          opacity: loading ? 0 : 1,
          child: ExcludeSemantics(
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                AppIcon(icon, size: 16),
                const SizedBox(width: 8),
                Text(label),
              ],
            ),
          ),
        ),
        if (loading)
          shadcn.ComponentTheme<shadcn.CircularProgressIndicatorTheme>(
            data: shadcn.CircularProgressIndicatorTheme(
              size: 16,
              strokeWidth: 2,
              color: IconTheme.of(context).color,
            ),
            child: const shadcn.CircularProgressIndicator(),
          ),
      ],
    ),
  );
}
