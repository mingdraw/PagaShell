import 'dart:async';
import 'dart:convert';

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
import '../ssh/host_key_confirmation.dart';
import '../theme/app_theme.dart';
import 'clash_extension_dialog.dart';
import 'proxy_options.dart';
import 'proxy_rule_editor.dart';
import 'proxy_rule_preview_dialog.dart';
import 'proxy_traffic_status.dart';
import 'v2ray_extension_dialog.dart';

class DynamicProxyPanel extends StatefulWidget {
  const DynamicProxyPanel({
    required this.session,
    this.active = true,
    super.key,
  });
  final Session session;
  final bool active;

  @override
  State<DynamicProxyPanel> createState() => _DynamicProxyPanelState();
}

class _DynamicProxyPanelState extends State<DynamicProxyPanel> {
  final _form = GlobalKey<FormState>();
  late final GatewayController _gateways;
  final _http = TextEditingController();
  final _socks = TextEditingController();
  final _ruleSearch = TextEditingController();
  final _rulesScroll = ScrollController();
  late ProxyMode _mode;
  late bool _httpEnabled, _socksEnabled, _autoSystemProxy, _chainSystemProxy;
  late bool _tunEnabled;
  int _lastValidHttpPort = 18080;
  int _lastValidSocksPort = 1080;
  List<ProxyRuleEditor> _rules = [];
  late String _saved;
  Timer? _timer;
  Future<Host?>? _pendingSave;
  int _revision = 0;
  bool _dirty = false;
  bool _starting = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _gateways = Get.find<GatewayController>();
    _ruleSearch.addListener(_onRuleSearchChanged);
    _load(widget.session.host.proxyConfig);
    unawaited(Get.find<SessionController>().refreshTunInstallation());
  }

  void _onRuleSearchChanged() {
    if (mounted) setState(() {});
  }

  void _load(ProxyConfig config) {
    _saved = jsonEncode(config.toJson());
    _mode = config.mode;
    _httpEnabled = config.httpEnabled || config.httpsEnabled;
    _socksEnabled = config.socks5Enabled;
    _autoSystemProxy = config.autoSystemProxy;
    _chainSystemProxy = config.chainSystemProxy;
    _tunEnabled = config.tunEnabled;
    // 兼容旧配置：只启用 HTTPS 时沿用其端口，否则优先沿用 HTTP 端口。
    _lastValidHttpPort = !config.httpEnabled && config.httpsEnabled
        ? config.httpsPort
        : config.httpPort;
    _lastValidSocksPort = config.socks5Port;
    _http.text = '$_lastValidHttpPort';
    _socks.text = '$_lastValidSocksPort';
    _rules.retire();
    _rules = config.rules.map(ProxyRuleEditor.new).toList();
  }

  @override
  void didUpdateWidget(covariant DynamicProxyPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.active && !oldWidget.active) {
      unawaited(Get.find<SessionController>().refreshTunInstallation());
    }
    if (!_dirty &&
        _pendingSave == null &&
        !_starting &&
        _saved != jsonEncode(widget.session.host.proxyConfig.toJson())) {
      _load(widget.session.host.proxyConfig);
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    _ruleSearch.removeListener(_onRuleSearchChanged);
    final controller = Get.isRegistered<SessionController>()
        ? Get.find<SessionController>()
        : null;
    final canSaveOnDispose =
        !widget.session.phase.isAlive ||
        (controller?.canHotReloadProxy(widget.session.id) ?? false);
    if (_dirty && canSaveOnDispose) {
      try {
        unawaited(_persist(_read()));
      } on StateError {
        // An incomplete draft must not replace the last valid configuration.
      }
    }
    _http.dispose();
    _socks.dispose();
    _ruleSearch.dispose();
    _rulesScroll.dispose();
    for (final row in _rules) {
      row.dispose();
    }
    super.dispose();
  }

  void _changed() {
    _timer?.cancel();
    setState(() {
      _dirty = true;
      _revision++;
      _error = null;
    });
    _timer = Timer(const Duration(milliseconds: 350), () => unawaited(_save()));
  }

  ProxyConfig _read() {
    int port(
      TextEditingController controller, {
      required bool enabled,
      required int fallback,
    }) {
      final number = int.tryParse(controller.text.trim());
      if (number != null && number >= 1 && number <= 65535) {
        return number;
      }
      if (!enabled) return fallback;
      throw StateError('请填写有效的端口（1-65535）');
    }

    final httpPort = port(
      _http,
      enabled: _httpEnabled,
      fallback: _lastValidHttpPort,
    );
    final socksPort = port(
      _socks,
      enabled: _socksEnabled,
      fallback: _lastValidSocksPort,
    );
    _lastValidHttpPort = httpPort;
    _lastValidSocksPort = socksPort;
    final config = ProxyConfig(
      mode: _mode,
      httpEnabled: _httpEnabled,
      httpPort: httpPort,
      httpsEnabled: _httpEnabled,
      httpsPort: httpPort,
      socks5Enabled: _socksEnabled,
      socks5Port: socksPort,
      autoSystemProxy: _autoSystemProxy,
      chainSystemProxy: _chainSystemProxy,
      tunEnabled: _tunEnabled,
      rules: List.unmodifiable(_rules.draft),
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
        setState(() => _tunEnabled = false);
        _changed();
      }
      setState(() => _error = null);
    } on SystemProxyException catch (error) {
      if (mounted) setState(() => _error = error.message);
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
      http: _httpEnabled,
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
      if (_ruleSearch.text.isNotEmpty) _ruleSearch.clear();
      _rules.add(editor);
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_rules.contains(editor)) return;
      if (_rulesScroll.hasClients) {
        _rulesScroll.jumpTo(_rulesScroll.position.maxScrollExtent);
      }
      editor.focusNode.requestFocus();
    });
  }

  List<ProxyRule> get _activeRules {
    final session = widget.session;
    final config = session.host.proxyConfig;
    return session.phase.isAlive && config.mode == ProxyMode.rule
        ? config.rules
        : const [];
  }

  Future<void> _showBatchEditor() async {
    final updated = await _rules.editBatch(active: _activeRules);
    if (updated == null || !mounted) return;
    setState(() {
      _rules.retire();
      _rules = updated.map(ProxyRuleEditor.new).toList();
      _ruleSearch.clear();
    });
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
    _timer?.cancel();
    if (!mounted ||
        widget.session.phase == SessionPhase.stopping ||
        !(_form.currentState?.validate() ?? false)) {
      return null;
    }
    try {
      final config = _read();
      config.validate(forStart: forStart);
      if (!forStart &&
          _pendingSave == null &&
          _saved == jsonEncode(config.toJson())) {
        setState(() => _dirty = false);
        return null;
      }
      return await _persist(config);
    } on StateError catch (e) {
      if (mounted) setState(() => _error = e.message.toString());
      return null;
    }
  }

  Future<Host?> _persist(ProxyConfig config) {
    final previous = _pendingSave;
    final revision = _revision;
    final hostId = widget.session.host.id;
    final future = () async {
      await previous;
      try {
        final host = await _gateways.saveProxyConfig(hostId, config);
        _saved = jsonEncode(config.toJson());
        if (mounted && _revision == revision) {
          setState(() {
            _dirty = false;
            _error = null;
          });
        }
        return host;
      } on Object catch (e) {
        if (mounted && _revision == revision) {
          setState(
            () => _error = switch (e) {
              StateError() => e.message.toString(),
              SshEngineException(:final message) => message,
              _ => '保存失败，请重试',
            },
          );
        }
        return null;
      }
    }();
    _pendingSave = future;
    unawaited(
      future.then((_) {
        if (identical(_pendingSave, future)) _pendingSave = null;
      }),
    );
    return future;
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
          setState(() => _error = error);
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
      setState(() => _error = error.message.toString());
    }
  }

  Widget _protocol(
    String name,
    String scheme,
    bool selected,
    TextEditingController port,
    ValueChanged<bool> onChanged,
    bool editable,
  ) {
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
                      onChanged(checked);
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
      final http = _protocol(
        'HTTP(S)',
        'http',
        _httpEnabled,
        _http,
        (selected) => _httpEnabled = selected,
        editable,
      );
      final socks = _protocol(
        'SOCKS5',
        'socks5',
        _socksEnabled,
        _socks,
        (selected) => _socksEnabled = selected,
        editable,
      );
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
            setState(() => _mode = mode);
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
      final modeGroup = Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            '代理模式'.tr,
            style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w500),
          ),
          const SizedBox(height: 6),
          _modes(routingEditable),
        ],
      );
      final protocolGroup = Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            '协议端口'.tr,
            style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w500),
          ),
          const SizedBox(height: 6),
          _protocols(listenerEditable),
        ],
      );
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
            child: index < _activeRules.length
                ? null
                : AppIconButton(
                    semanticLabel: '移除规则'.tr,
                    tooltip: '移除规则'.tr,
                    icon: const AppIcon(AppIcons.trash2, size: 14),
                    onPressed: editable
                        ? () {
                            setState(() => _rules.remove(row));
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
    final hasQuery = _ruleSearch.text.trim().isNotEmpty;
    final countText = hasQuery
        ? '${visible.length}/${_rules.length}'
        : '${_rules.length}';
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
          filter: _ruleSearch,
          iconColor: colors.mutedForeground,
          showFilter: _rules.isNotEmpty,
          onAdd: editable ? _addRule : null,
          onBatch: editable ? _showBatchEditor : null,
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

        final showHint = _rules.every((row) => row.text.isEmpty);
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
              child: _rules.isEmpty
                  ? directHint
                  : Wrap(
                      spacing: 8,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        Text('没有匹配的规则'.tr, style: hintStyle),
                        shadcn.OutlineButton(
                          key: const ValueKey('proxy-rule-search-reset'),
                          size: shadcn.ButtonSize.small,
                          onPressed: _ruleSearch.clear,
                          child: Text('清除筛选'.tr),
                        ),
                      ],
                    ),
            ),
          );
        } else if (scrollInternally && _rules.length > 24) {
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
              if (_rules.isNotEmpty) ...[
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
        ? _rules.filtered(_ruleSearch.text, keepFocused: true)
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
                httpPort: _httpEnabled ? int.tryParse(_http.text.trim()) : null,
                socksPort: _socksEnabled
                    ? int.tryParse(_socks.text.trim())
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
                  _error?.tr ??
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
