import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../application/gateways/gateway_controller.dart';
import '../../application/proxy/clash_extension_script.dart';
import '../../application/proxy/terminal_proxy_command.dart';
import '../../application/proxy/v2ray_extension_config.dart';
import '../../application/session/session.dart';
import '../../application/session/session_controller.dart';
import '../../domain/entities/host.dart';
import '../../domain/entities/proxy_config.dart';
import '../../domain/gateways/gateway_chain.dart';
import '../../domain/proxy/dynamic_proxy_engine.dart';
import '../../domain/proxy/proxy_tun.dart';
import '../../domain/proxy/system_proxy.dart';
import '../../domain/ssh/ssh_engine.dart';
import '../components/app_copy_button.dart';
import '../components/app_icon.dart';
import '../components/app_icon_button.dart';
import '../components/app_select_field.dart';
import '../components/app_text_form_field.dart';
import '../localization/app_translations.dart';
import '../navigation/app_navigation.dart';
import '../navigation/app_notice.dart';
import '../shell/connect_flow.dart';
import '../shell/session_presentation.dart';
import '../src/find_optional.dart';
import '../ssh/host_key_confirmation.dart';
import '../theme/app_theme.dart';
import 'clash_extension_dialog.dart';
import 'proxy_options.dart';
import 'proxy_rule_editor.dart';
import 'proxy_rule_preview_dialog.dart';
import 'proxy_traffic_status.dart';
import 'src/rule_draft.dart';
import 'v2ray_extension_dialog.dart';

class const DynamicProxyPanel({
  required final Session session,
  final bool active = true,
  super.key,
}) extends StatefulWidget {
  @override
  State<DynamicProxyPanel> createState() => _DynamicProxyPanelState();
}

/// 配置保存时只裁掉规则两端空白。冻结规则值以便检测外部原地修改列表。
class _SavedConfig {
  _SavedConfig(this.config)
    : rules = [for (final rule in config.rules) (rule.type, rule.value.trim())];

  final ProxyConfig config;
  final List<(ProxyRuleType, String)> rules;

  bool matches(ProxyConfig next) {
    if (config.mode != next.mode ||
        !config.sameListenerSettings(next) ||
        rules.length != next.rules.length) {
      return false;
    }
    for (var i = 0; i < rules.length; i++) {
      final rule = next.rules[i];
      if (rules[i].$1 != rule.type || rules[i].$2 != rule.value.trim()) {
        return false;
      }
    }
    return true;
  }
}

class _Listener {
  final input = TextEditingController();
  late bool enabled;
  late int lastValid;

  void load(bool selected, int port) {
    enabled = selected;
    lastValid = port;
    input.text = '$port';
  }

  int get port {
    final value = int.tryParse(input.text.trim());
    if (value != null && value >= 1 && value <= 65535) return value;
    if (!enabled) return lastValid;
    throw StateError('请填写有效的端口（1-65535）');
  }
}

class _DynamicProxyPanelState extends State<DynamicProxyPanel>
    with RuleDraft<DynamicProxyPanel> {
  final _form = GlobalKey<FormState>();
  late final GatewayController _gateways;
  final _http = _Listener();
  final _socks = _Listener();
  final _rulesScroll = ScrollController();
  late ProxyMode _mode;
  late bool _autoSystemProxy, _chainSystemProxy, _tunEnabled;
  late _SavedConfig _saved;
  Future<Host?>? _pendingSave;
  bool _starting = false;

  @override
  List<ProxyRule> get sourceRules => widget.session.host.proxyConfig.rules;

  @override
  void initState() {
    super.initState();
    _gateways = Get.find<GatewayController>();
    _load(widget.session.host.proxyConfig);
    unawaited(Get.find<SessionController>().refreshTunInstallation());
  }

  void _load(ProxyConfig config) {
    _saved = _SavedConfig(config);
    _mode = config.mode;
    _autoSystemProxy = config.autoSystemProxy;
    _chainSystemProxy = config.chainSystemProxy;
    _tunEnabled = config.tunEnabled;
    // 兼容旧配置：只启用 HTTPS 时沿用其端口，否则优先沿用 HTTP 端口。
    _http.load(
      config.httpEnabled || config.httpsEnabled,
      !config.httpEnabled && config.httpsEnabled
          ? config.httpsPort
          : config.httpPort,
    );
    _socks.load(config.socks5Enabled, config.socks5Port);
    resetRows(config.rules);
  }

  @override
  void didUpdateWidget(covariant DynamicProxyPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.active && !oldWidget.active) {
      unawaited(Get.find<SessionController>().refreshTunInstallation());
    }
    if (pendingEdit == null &&
        _pendingSave == null &&
        !_starting &&
        !_saved.matches(widget.session.host.proxyConfig)) {
      _load(widget.session.host.proxyConfig);
    }
  }

  @override
  void dispose() {
    final controller = findOptional<SessionController>();
    final canSaveOnDispose =
        !widget.session.phase.isAlive ||
        (controller?.canHotReloadProxy(widget.session.id) ?? false);
    if (pendingEdit != null && canSaveOnDispose) {
      try {
        unawaited(_persist(_read()));
      } on StateError {
        // An incomplete draft must not replace the last valid configuration.
      }
    }
    _http.input.dispose();
    _socks.input.dispose();
    _rulesScroll.dispose();
    super.dispose();
  }

  void _changed() {
    saveLater(350, _save);
    setState(() => saveError = null);
  }

  ProxyConfig _read() {
    // 两个端口都通过校验后再同时更新禁用协议的回退值。
    final httpPort = _http.port;
    final socksPort = _socks.port;
    _http.lastValid = httpPort;
    _socks.lastValid = socksPort;
    final config = ProxyConfig(
      mode: _mode,
      httpEnabled: _http.enabled,
      httpPort: httpPort,
      httpsEnabled: _http.enabled,
      httpsPort: httpPort,
      socks5Enabled: _socks.enabled,
      socks5Port: socksPort,
      autoSystemProxy: _autoSystemProxy,
      chainSystemProxy: _chainSystemProxy,
      tunEnabled: _tunEnabled,
      rules: List.unmodifiable(rows.draft),
    );
    config.validate();
    return config;
  }

  Future<void> _changeTunInstallation(
    SessionController controller, {
    required bool install,
  }) async {
    try {
      await controller.changeTunInstallation(install: install);
      if (!mounted) return;
      if (!install && _tunEnabled) {
        _tunEnabled = false;
        _changed();
      } else {
        setState(() => saveError = null);
      }
    } on SystemProxyException catch (error) {
      if (mounted) setState(() => saveError = error.message);
    }
  }

  Widget _proxyOptions(
    SessionController controller, {
    required bool editable,
  }) => Obx(() {
    ValueChanged<bool>? update(ValueChanged<bool> apply) => !editable
        ? null
        : (value) {
            apply(value);
            _changed();
          };
    return proxyOptions(
      context,
      system: _autoSystemProxy,
      chain: _chainSystemProxy,
      tun: _tunEnabled,
      http: _http.enabled,
      installation: controller.tunInstallation,
      installationAction: controller.tunInstallationAction,
      inUse: controller.networkHelperInUse,
      sharedHelper: controller.hasSharedNetworkHelper,
      onSystem: update((value) => _autoSystemProxy = value),
      onChain: update((value) => _chainSystemProxy = value),
      onTun: update((value) => _tunEnabled = value),
      onInstall: !editable
          ? null
          : (install) => _changeTunInstallation(controller, install: install),
    );
  });

  void _addRule() {
    final editor = ProxyRuleEditor();
    setState(() {
      if (ruleSearch.text.isNotEmpty) ruleSearch.clear();
      rows.add(editor);
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !rows.contains(editor)) return;
      if (_rulesScroll.hasClients) {
        _rulesScroll.jumpTo(_rulesScroll.position.maxScrollExtent);
      }
      editor.focusNode.requestFocus();
    });
  }

  @override
  List<ProxyRule> get activeRules {
    final session = widget.session;
    final config = session.host.proxyConfig;
    return session.phase.isAlive && config.mode == ProxyMode.rule
        ? config.rules
        : const [];
  }

  @override
  void onBatchChanged() {
    ruleSearch.clear();
    _changed();
  }

  void _showRulePreview() {
    if (!(_form.currentState?.validate() ?? false)) return;
    try {
      final config = _read();
      unawaited(
        AppNavigation.dialog<void>(ProxyRulePreviewDialog(config: config)),
      );
    } on StateError catch (error) {
      AppNotice.error(error.message.toString());
    }
  }

  Future<Host?> _save({bool forStart = false}) async {
    saveTimer?.cancel();
    if (!mounted ||
        widget.session.phase == SessionPhase.stopping ||
        !(_form.currentState?.validate() ?? false)) {
      return null;
    }
    try {
      final config = _read();
      if (forStart) config.validate(forStart: true);
      if (!forStart && _pendingSave == null && _saved.matches(config)) {
        setState(() => pendingEdit = null);
        return null;
      }
      return await _persist(config);
    } on StateError catch (e) {
      if (mounted) setState(() => saveError = e.message.toString());
      return null;
    }
  }

  Future<Host?> _persist(ProxyConfig config) {
    final previous = _pendingSave;
    final edit = pendingEdit;
    final hostId = widget.session.host.id;
    // 同一草稿可能先自动保存，再因启动而保存。只让更新的编辑阻止旧结果回填。
    bool current() => mounted && (pendingEdit == null || pendingEdit == edit);
    late final Future<Host?> request;
    request = () async {
      await previous;
      try {
        final host = await _gateways.saveProxyConfig(hostId, config);
        _saved = _SavedConfig(config);
        if (current()) {
          setState(() {
            pendingEdit = null;
            saveError = null;
          });
        }
        return host;
      } on Object catch (e) {
        if (current()) {
          setState(
            () => saveError = switch (e) {
              StateError(:final message) ||
              SshEngineException(:final message) => message,
              _ => '保存失败，请重试',
            },
          );
        }
        return null;
      } finally {
        if (identical(_pendingSave, request)) _pendingSave = null;
      }
    }();
    return _pendingSave = request;
  }

  Future<void> _start() async {
    if (_starting || widget.session.phase.isAlive) return;
    setState(() => _starting = true);
    try {
      if (_tunEnabled) {
        final controller = Get.find<SessionController>();
        await controller.refreshTunInstallation();
        if (!mounted) return;
        final error = switch (controller.tunInstallation) {
          ProxyTunInstallation.installed => null,
          ProxyTunInstallation.updateRequired
              when controller.hasSharedNetworkHelper =>
            null,
          ProxyTunInstallation.unavailable
              when controller.hasSharedNetworkHelper =>
            '当前构建缺少网络助手',
          _ when controller.hasSharedNetworkHelper => '请先安装网络助手',
          ProxyTunInstallation.updateRequired => '请先更新虚拟网卡组件',
          ProxyTunInstallation.unavailable => '当前构建缺少虚拟网卡组件',
          _ => '请先安装虚拟网卡组件',
        };
        if (error != null) {
          setState(() => saveError = error);
          return;
        }
      }
      final host = await _save(forStart: true);
      if (host == null || !mounted) return;
      await connectToHost(
        context,
        host,
        kind: SessionKind.dynamicProxy,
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

  void _showProxyExport(Widget Function(Host, ProxyConfig) buildDialog) {
    if (_autoSystemProxy || !(_form.currentState?.validate() ?? false)) return;
    try {
      final dialog = buildDialog(widget.session.host, _read());
      unawaited(AppNavigation.dialog<void>(dialog));
    } on StateError catch (error) {
      setState(() => saveError = error.message.toString());
    }
  }

  Widget _protocol(
    String name,
    String scheme,
    _Listener listener,
    bool editable,
  ) {
    final selected = listener.enabled;
    final port = listener.input;
    final colors = shadcn.Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
      decoration: BoxDecoration(
        color: colors.card,
        border: Border.all(color: colors.border),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Row(
        children: [
          Expanded(
            child: proxyCheckbox(
              selected,
              Text(
                name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w500,
                ),
              ),
              editable
                  ? (checked) {
                      listener.enabled = checked;
                      _changed();
                    }
                  : null,
            ),
          ),
          const SizedBox(width: 6),
          SizedBox(
            width: 72,
            child: AppTextFormField(
              key: ValueKey('proxy-$name-port'),
              controller: port,
              enabled: editable && selected,
              compact: true,
              decoration: AppInputDecoration(hintText: '端口'.tr),
              validator: (s) {
                if (!selected) return null;
                final n = int.tryParse(s?.trim() ?? '');
                return n == null || n < 1 || n > 65535 ? '1-65535' : null;
              },
            ),
          ),
          ValueListenableBuilder<TextEditingValue>(
            valueListenable: port,
            builder: (context, value, _) {
              final n = int.tryParse(value.text.trim());
              if (!selected || n == null || n < 1 || n > 65535) {
                return const SizedBox.shrink();
              }
              return Padding(
                padding: const EdgeInsets.only(left: 2),
                child: AppCopyButton(
                  key: ValueKey('proxy-copy-$scheme'),
                  text: '$scheme://127.0.0.1:$n',
                  size: 13,
                  semanticLabel: '复制代理地址'.tr,
                ),
              );
            },
          ),
        ],
      ),
    );
  }

  Widget _protocols(bool editable) => LayoutBuilder(
    builder: (context, constraints) {
      final http = _protocol('HTTP(S)', 'http', _http, editable);
      final socks = _protocol('SOCKS5', 'socks5', _socks, editable);
      if (constraints.maxWidth < 460) {
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [http, const SizedBox(height: 6), socks],
        );
      }
      return Row(
        children: [
          Expanded(child: http),
          const SizedBox(width: 8),
          Expanded(child: socks),
        ],
      );
    },
  );

  Widget _modeCard(ProxyMode mode, bool editable) {
    final colors = shadcn.Theme.of(context).colorScheme;
    final (label, description) = switch (mode) {
      ProxyMode.rule => ('规则', '命中任一规则走网关，其余请求由本机直连'),
      ProxyMode.global => ('全局', '所有请求通过当前网关连接目标'),
    };
    return Semantics(
      checked: _mode == mode,
      inMutuallyExclusiveGroup: true,
      enabled: editable,
      child: shadcn.RadioCard<ProxyMode>(
        key: ValueKey('proxy-mode-${mode.name}'),
        value: mode,
        enabled: editable,
        theme: const shadcn.RadioCardTheme(
          padding: EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              label.tr,
              style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
            ),
            const SizedBox(height: 2),
            Text(
              description.tr,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 11, color: colors.mutedForeground),
            ),
          ],
        ),
      ),
    );
  }

  Widget _modes(bool editable) => shadcn.RadioGroup<ProxyMode>(
    value: _mode,
    enabled: editable,
    onChanged: editable
        ? (mode) {
            _mode = mode;
            _changed();
          }
        : null,
    child: LayoutBuilder(
      builder: (context, constraints) {
        final rule = _modeCard(ProxyMode.rule, editable);
        final global = _modeCard(ProxyMode.global, editable);
        if (constraints.maxWidth < 340) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [rule, const SizedBox(height: 6), global],
          );
        }
        return IntrinsicHeight(
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Expanded(child: rule),
              const SizedBox(width: 8),
              Expanded(child: global),
            ],
          ),
        );
      },
    ),
  );

  Widget _configSection({
    required bool routingEditable,
    required bool listenerEditable,
  }) => LayoutBuilder(
    builder: (context, constraints) {
      Widget group(String label, Widget controls) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        spacing: 6,
        children: [
          Text(
            label.tr,
            style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w500),
          ),
          controls,
        ],
      );
      final modeGroup = group('代理模式', _modes(routingEditable));
      final protocolGroup = group('协议端口', _protocols(listenerEditable));
      if (constraints.maxWidth >= 960) {
        return Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(flex: 10, child: modeGroup),
            const SizedBox(width: 10),
            Expanded(flex: 11, child: protocolGroup),
          ],
        );
      }
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [modeGroup, const SizedBox(height: 10), protocolGroup],
      );
    },
  );

  Widget _ruleRow(
    int index,
    ProxyRuleEditor row, {
    required List<AppSelectOption<ProxyRuleType>> options,
    required bool editable,
    required bool isLast,
    required double selectWidth,
  }) {
    final colors = shadcn.Theme.of(context).colorScheme;
    final type = row.typeField(
      options,
      editable
          ? (t) {
              setState(() => row.type = t);
              if (row.text.isNotEmpty) _changed();
            }
          : null,
    );
    final value = ProxyRuleValue(
      row,
      enabled: editable,
      onSubmit: editable && isLast ? _addRule : null,
    );
    return Container(
      key: row.key,
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      decoration: isLast
          ? null
          : BoxDecoration(
              border: Border(bottom: BorderSide(color: colors.border)),
            ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 26,
            child: Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Text(
                '${index + 1}',
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 11,
                  color: colors.mutedForeground,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ),
          ),
          const SizedBox(width: 6),
          SizedBox(width: selectWidth, child: type),
          const SizedBox(width: 8),
          Expanded(child: value),
          const SizedBox(width: 4),
          SizedBox(
            width: 28,
            height: 28,
            child: index < activeRules.length
                ? null
                : AppIconButton(
                    semanticLabel: '移除规则'.tr,
                    tooltip: '移除规则'.tr,
                    icon: const AppIcon(AppIcons.trash2, size: 14),
                    onPressed: editable
                        ? () {
                            rows.remove(row);
                            [row].retire();
                            _changed();
                          }
                        : null,
                  ),
          ),
        ],
      ),
    );
  }

  Widget _rulesToolbar({
    required bool editable,
    required List<(int, ProxyRuleEditor)> visible,
  }) {
    final colors = shadcn.Theme.of(context).colorScheme;
    final hasQuery = ruleSearch.text.trim().isNotEmpty;
    final countText = hasQuery
        ? '${visible.length}/${rows.length}'
        : '${rows.length}';
    return Wrap(
      crossAxisAlignment: WrapCrossAlignment.center,
      spacing: 6,
      runSpacing: 6,
      children: [
        Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              '代理规则'.tr,
              style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
            ),
            const SizedBox(width: 6),
            Container(
              key: const ValueKey('proxy-rule-count'),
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
        ...proxyRuleActions(
          filter: ruleSearch,
          iconColor: colors.mutedForeground,
          showFilter: rows.isNotEmpty,
          onAdd: editable ? _addRule : null,
          onBatch: editable ? editBatch : null,
        ),
        shadcn.OutlineButton(
          key: const ValueKey('proxy-test-rules'),
          onPressed: _showRulePreview,
          size: shadcn.ButtonSize.small,
          child: Text('测试代理规则'.tr),
        ),
      ],
    );
  }

  Widget _rulesTable({
    required bool editable,
    required List<(int, ProxyRuleEditor)> visible,
    required bool scrollInternally,
  }) {
    final colors = shadcn.Theme.of(context).colorScheme;
    final hintStyle = TextStyle(fontSize: 12, color: colors.mutedForeground);
    final headerStyle = hintStyle.copyWith(fontWeight: FontWeight.w500);
    final directHint = Text(
      '当前无匹配规则，所有流量将直连'.tr,
      key: const ValueKey('proxy-empty-rules-hint'),
      style: hintStyle,
    );
    final options = ProxyRuleEditor.options();
    return LayoutBuilder(
      builder: (context, constraints) {
        final selectWidth = constraints.maxWidth < 480 ? 116.0 : 128.0;
        final headerRow = Container(
          color: AppTheme.surface(context),
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
          child: Row(
            children: [
              SizedBox(
                width: 26,
                child: Text(
                  '#',
                  textAlign: TextAlign.center,
                  style: headerStyle.copyWith(fontSize: 11),
                ),
              ),
              const SizedBox(width: 6),
              SizedBox(
                width: selectWidth,
                child: Text('匹配方式'.tr, style: headerStyle),
              ),
              const SizedBox(width: 8),
              Expanded(child: Text('匹配内容'.tr, style: headerStyle)),
              const SizedBox(width: 32),
            ],
          ),
        );

        final showHint = rows.every((row) => row.text.isEmpty);
        final count = visible.length + (showHint ? 1 : 0);
        Widget buildRow(int position) {
          if (showHint && position == 0) {
            return Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
              decoration: BoxDecoration(
                border: Border(bottom: BorderSide(color: colors.border)),
              ),
              child: directHint,
            );
          }
          final (index, row) = visible[showHint ? position - 1 : position];
          return _ruleRow(
            index,
            row,
            options: options,
            editable: editable,
            isLast: position == count - 1,
            selectWidth: selectWidth,
          );
        }

        Widget body;
        if (visible.isEmpty) {
          body = Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 18),
            child: Center(
              child: rows.isEmpty
                  ? directHint
                  : Wrap(
                      spacing: 8,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        Text('没有匹配的规则'.tr, style: hintStyle),
                        shadcn.OutlineButton(
                          key: const ValueKey('proxy-rule-search-reset'),
                          size: shadcn.ButtonSize.small,
                          onPressed: ruleSearch.clear,
                          child: Text('清除筛选'.tr),
                        ),
                      ],
                    ),
            ),
          );
        } else if (scrollInternally && rows.length > 24) {
          // Keep small forms mounted for validation and keyboard traversal.
          // Larger forms still validate the full draft in _read.
          body = ListView.builder(
            controller: _rulesScroll,
            padding: EdgeInsets.zero,
            itemCount: count,
            itemBuilder: (_, i) => buildRow(i),
            findChildIndexCallback: proxyRowLookup(
              visible,
              offset: showHint ? 1 : 0,
            ),
          );
        } else {
          final rows = Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: List.generate(count, buildRow),
          );
          body = scrollInternally
              ? SingleChildScrollView(controller: _rulesScroll, child: rows)
              : rows;
        }

        return Container(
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
              if (rows.isNotEmpty) ...[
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
    final controller = Get.find<SessionController>();
    final listenerEditable = !session.phase.isAlive && !_starting;
    final canHotReload = controller.canHotReloadProxy(session.id);
    final routingEditable = (listenerEditable || canHotReload) && !_starting;
    final busy = session.phase.isBusy || _starting;
    final colors = shadcn.Theme.of(context).colorScheme;
    final (status, statusColor) = controller.proxyNeedsCleanup(session.id)
        ? ('系统代理待恢复', StatusColors.failed)
        : switch (session.phase) {
            SessionPhase.ready => ('正在监听', StatusColors.ready),
            SessionPhase.closed => ('未启用', StatusColors.closed),
            SessionPhase.failed => ('代理失败', StatusColors.failed),
            SessionPhase.stopping => ('正在停止', StatusColors.connecting),
            SessionPhase.hostKeyPending => (
              '等待确认主机指纹',
              StatusColors.connecting,
            ),
            _ => ('正在连接', StatusColors.connecting),
          };
    final showHostKey =
        session.phase == SessionPhase.hostKeyPending &&
        session.hostKeyReview != null;
    final visibleRules = _mode == ProxyMode.rule
        ? rows.filtered(ruleSearch.text, keepFocused: true)
        : const <(int, ProxyRuleEditor)>[];

    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          WorkspaceCenter.proxy.panelHeading(
            status.tr,
            statusColor,
            dotKey: const ValueKey('proxy-status-dot'),
            trailing: Obx(() {
              final host = _gateways.byId(session.host.id) ?? session.host;
              final upstream = host.gatewayId == null
                  ? null
                  : describeGatewayChain(
                      host.id,
                      _gateways.hosts,
                      upstreamOnly: true,
                    );
              return Wrap(
                spacing: 6,
                runSpacing: 4,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Text(
                    '关联网关：@name'.trParams({'name': host.name}),
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12,
                      color: colors.mutedForeground,
                    ),
                  ),
                  if (upstream != null)
                    Container(
                      key: const ValueKey('proxy-gateway-upstream-badge'),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 6,
                        vertical: 1,
                      ),
                      decoration: BoxDecoration(
                        color: colors.muted,
                        borderRadius: BorderRadius.circular(4),
                      ),
                      child: Text(
                        upstream.error?.tr ??
                            '经 @gateway'.trParams({'gateway': upstream.label}),
                        style: TextStyle(
                          fontSize: 11,
                          color: upstream.error == null
                              ? colors.mutedForeground
                              : colors.destructive,
                        ),
                      ),
                    ),
                ],
              );
            }),
          ),
          const SizedBox(height: 4),
          Text(
            '监听地址：127.0.0.1；支持手动配置或自动设置系统网络代理'.tr,
            style: TextStyle(fontSize: 12, color: colors.mutedForeground),
          ),
          if (session.phase == SessionPhase.ready)
            Container(
              margin: const EdgeInsets.only(top: 6),
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
              decoration: BoxDecoration(
                color: AppTheme.surface(context),
                border: Border.all(color: colors.border),
                borderRadius: BorderRadius.circular(6),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                spacing: 3,
                children: [
                  if (session.proxySession
                      case final DynamicProxyTrafficSource source)
                    ProxyTrafficStatus(
                      key: ObjectKey(source),
                      source: source,
                      active: widget.active,
                      compact: true,
                    ),
                  if (session.chainedUpstream case final upstream?
                      when upstream.hasEndpoint)
                    Text(
                      '未命中规则转发至原系统代理：@target（停止后自动恢复）'.trParams({
                        'target': upstream.displaySummary,
                      }),
                      key: const ValueKey('proxy-chained-upstream-hint'),
                      style: TextStyle(
                        fontSize: 12,
                        color: colors.mutedForeground,
                      ),
                    ),
                  if (session.host.proxyConfig.usesTun &&
                      !controller.proxyNeedsCleanup(session.id))
                    Text(
                      '虚拟网卡模式已启用'.tr,
                      style: TextStyle(
                        fontSize: 12,
                        color: colors.mutedForeground,
                      ),
                    ),
                  Text(
                    (canHotReload
                            ? '运行中协议端口与系统代理已锁定，代理模式与规则支持热更新'
                            : '运行中配置已锁定，停止代理后可修改')
                        .tr,
                    key: const ValueKey('proxy-locked-hint'),
                    style: TextStyle(
                      fontSize: 12,
                      color: colors.mutedForeground,
                    ),
                  ),
                ],
              ),
            ),
          const SizedBox(height: 10),
          Expanded(
            child: LayoutBuilder(
              builder: (context, constraints) {
                final pinRulesLayout =
                    _mode == ProxyMode.rule &&
                    !showHostKey &&
                    constraints.maxHeight >= 280;
                late final rules = _rulesTable(
                  editable: routingEditable,
                  visible: visibleRules,
                  scrollInternally: pinRulesLayout,
                );
                final form = Form(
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
                      _configSection(
                        routingEditable: routingEditable,
                        listenerEditable: listenerEditable,
                      ),
                      if (_mode == ProxyMode.rule) ...[
                        SizedBox(height: pinRulesLayout ? 10 : 12),
                        _rulesToolbar(
                          editable: routingEditable,
                          visible: visibleRules,
                        ),
                        const SizedBox(height: 8),
                        if (pinRulesLayout) Expanded(child: rules) else rules,
                      ],
                    ],
                  ),
                );
                return pinRulesLayout
                    ? form
                    : SingleChildScrollView(child: form);
              },
            ),
          ),
          const SizedBox(height: 10),
          Container(height: 1, color: colors.border),
          const SizedBox(height: 8),
          Builder(
            builder: (context) {
              final platform = shadcn.Theme.of(context).platform;
              final envCommand = terminalProxyCommand(
                windows: platform == TargetPlatform.windows,
                httpPort: _http.enabled
                    ? int.tryParse(_http.input.text.trim())
                    : null,
                socksPort: _socks.enabled
                    ? int.tryParse(_socks.input.text.trim())
                    : null,
              );
              final needsCleanup = controller.proxyNeedsCleanup(session.id);
              final action = needsCleanup
                  ? shadcn.PrimaryButton(
                      key: const ValueKey('proxy-retry-cleanup'),
                      onPressed: session.phase == SessionPhase.stopping
                          ? null
                          : () => unawaited(controller.stopProxy(session.id)),
                      leading: const AppIcon(AppIcons.rotateCw, size: 16),
                      child: Text('重试恢复系统代理'.tr),
                    )
                  : session.phase.isAlive
                  ? shadcn.OutlineButton(
                      onPressed: session.phase == SessionPhase.stopping
                          ? null
                          : () => controller.stopProxy(session.id),
                      leading: const AppIcon(AppIcons.square, size: 16),
                      child: Text('停止代理'.tr),
                    )
                  : shadcn.PrimaryButton(
                      onPressed: busy ? null : _start,
                      leading: const AppIcon(AppIcons.play, size: 16),
                      child: Text((busy ? '正在连接' : '启动代理').tr),
                    );
              final error =
                  saveError?.tr ??
                  (session.error == null
                      ? null
                      : AppTranslations.error(session.error!));
              final actions = Wrap(
                spacing: 12,
                runSpacing: 8,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  action,
                  if (!needsCleanup &&
                      session.phase == SessionPhase.failed &&
                      session.hostKeyFailure?.hasChanged == true)
                    shadcn.OutlineButton(
                      key: const ValueKey('clear-host-key-and-retry'),
                      onPressed: busy ? null : _clearHostKeyAndRetry,
                      leading: const AppIcon(AppIcons.trash2, size: 16),
                      child: Text('清除指纹并重试'.tr),
                    ),
                  if (envCommand != null)
                    shadcn.OutlineButton(
                      key: const ValueKey('proxy-copy-env'),
                      onPressed: () {
                        unawaited(
                          Clipboard.setData(ClipboardData(text: envCommand)),
                        );
                        AppNotice.success('已复制终端代理命令'.tr);
                      },
                      leading: const AppIcon(AppIcons.terminal, size: 16),
                      child: Text('复制终端代理命令'.tr),
                    ),
                  if (!_autoSystemProxy) ...[
                    shadcn.OutlineButton(
                      key: const ValueKey('proxy-clash-script'),
                      onPressed: () => _showProxyExport(
                        (host, config) => ClashExtensionDialog(
                          script: ClashExtensionScript.fromConfig(host, config),
                        ),
                      ),
                      leading: const AppIcon(AppIcons.code, size: 16),
                      child: Text('Clash 扩展脚本'.tr),
                    ),
                    shadcn.OutlineButton(
                      key: const ValueKey('proxy-v2ray-config'),
                      onPressed: () => _showProxyExport(
                        (host, config) => V2RayExtensionDialog(
                          config: V2RayExtensionConfig(host, config),
                        ),
                      ),
                      leading: const AppIcon(AppIcons.code, size: 16),
                      child: Text('v2rayN 扩展配置'.tr),
                    ),
                  ],
                  if (error != null)
                    Text(error, style: TextStyle(color: colors.destructive)),
                ],
              );
              return Column(
                spacing: 10,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  _proxyOptions(controller, editable: listenerEditable),
                  actions,
                ],
              );
            },
          ),
        ],
      ),
    );
  }
}
