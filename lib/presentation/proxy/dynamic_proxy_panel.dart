import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../application/gateways/gateway_controller.dart';
import '../../application/proxy/clash_extension_script.dart';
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
import '../ssh/host_key_confirmation.dart';
import '../theme/app_theme.dart';
import 'clash_extension_dialog.dart';
import 'proxy_rule_preview_dialog.dart';
import 'proxy_rules_batch_dialog.dart';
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

class _RuleEditor {
  _RuleEditor(ProxyRule rule)
    : type = rule.type,
      value = TextEditingController(text: rule.value),
      focusNode = FocusNode();
  final key = UniqueKey();
  ProxyRuleType type;
  final TextEditingController value;
  final FocusNode focusNode;

  void dispose() {
    value.dispose();
    focusNode.dispose();
  }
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
  List<_RuleEditor> _rules = [];
  final _retired = <_RuleEditor>[];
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
    _retired.addAll(_rules);
    _rules = config.rules.map(_RuleEditor.new).toList();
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
    for (final row in [..._rules, ..._retired]) {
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
      rules: _ruleDraft(),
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
    final installation = controller.tunInstallation;
    final installationAction = controller.tunInstallationAction;
    final changing = installationAction != null;
    final installed = installation == ProxyTunInstallation.installed;
    final isUninstallAction = changing
        ? installationAction == TunInstallationAction.uninstall
        : installed;
    final canEdit = editable && !changing;
    final canChangeInstallation = canEdit && !controller.virtualAdapterInUse;
    final showAction =
        changing ||
        (editable &&
            installation != null &&
            installation != ProxyTunInstallation.unavailable);
    final (actionLabel, actionIcon) = switch (installation) {
      ProxyTunInstallation.installed => ('卸载虚拟网卡'.tr, AppIcons.trash2),
      ProxyTunInstallation.updateRequired => ('更新虚拟网卡'.tr, AppIcons.rotateCw),
      _ => ('安装虚拟网卡'.tr, AppIcons.download),
    };
    final statusLabel = (switch (installationAction) {
      TunInstallationAction.install => '正在安装虚拟网卡',
      TunInstallationAction.update => '正在更新虚拟网卡',
      TunInstallationAction.uninstall => '正在卸载虚拟网卡',
      null => switch (installation) {
        null => '正在检查虚拟网卡',
        ProxyTunInstallation.unavailable => '当前构建缺少虚拟网卡组件',
        ProxyTunInstallation.notInstalled => '虚拟网卡未安装',
        ProxyTunInstallation.updateRequired => '虚拟网卡组件待更新',
        ProxyTunInstallation.installed => '虚拟网卡已安装',
      },
    }).tr;
    final tunHint = '虚拟网卡模式将接替系统全部流量'.tr;
    return Wrap(
      spacing: 16,
      runSpacing: 6,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        shadcn.Checkbox(
          key: const ValueKey('proxy-auto-system'),
          state: _autoSystemProxy
              ? shadcn.CheckboxState.checked
              : shadcn.CheckboxState.unchecked,
          onChanged: editable
              ? (state) {
                  setState(
                    () => _autoSystemProxy =
                        state == shadcn.CheckboxState.checked,
                  );
                  _changed();
                }
              : null,
          trailing: Text('系统代理'.tr),
        ),
        if (_autoSystemProxy)
          shadcn.Checkbox(
            key: const ValueKey('proxy-chain-system'),
            state: _chainSystemProxy
                ? shadcn.CheckboxState.checked
                : shadcn.CheckboxState.unchecked,
            onChanged: editable
                ? (state) {
                    setState(
                      () => _chainSystemProxy =
                          state == shadcn.CheckboxState.checked,
                    );
                    _changed();
                  }
                : null,
            trailing: Text('串联已有系统代理'.tr),
          ),
        Row(
          mainAxisSize: MainAxisSize.min,
          spacing: 6,
          children: [
            shadcn.Checkbox(
              key: const ValueKey('proxy-tun'),
              state: _tunEnabled
                  ? shadcn.CheckboxState.checked
                  : shadcn.CheckboxState.unchecked,
              onChanged: canEdit && (_tunEnabled || (installed && _httpEnabled))
                  ? (state) {
                      setState(
                        () =>
                            _tunEnabled = state == shadcn.CheckboxState.checked,
                      );
                      _changed();
                    }
                  : null,
              trailing: Text('虚拟网卡模式'.tr),
            ),
            shadcn.Tooltip(
              key: const ValueKey('proxy-tun-help'),
              tooltip: (_) => shadcn.TooltipContainer(child: Text(tunHint)),
              child: AppIcon(
                AppIcons.circleHelp,
                size: 14,
                semanticLabel: tunHint,
              ),
            ),
          ],
        ),
        Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (showAction)
              AppIconButton(
                key: ValueKey(
                  isUninstallAction
                      ? 'proxy-tun-uninstall'
                      : 'proxy-tun-install',
                ),
                icon: changing
                    ? const SizedBox.square(
                        dimension: 16,
                        child: shadcn.CircularProgressIndicator(
                          strokeWidth: 1.8,
                        ),
                      )
                    : AppIcon(actionIcon, size: 16),
                semanticLabel: changing ? statusLabel : actionLabel,
                tooltip: changing ? null : actionLabel,
                onPressed: canChangeInstallation
                    ? () => _changeTunInstallation(
                        controller,
                        install: !installed,
                      )
                    : null,
              ),
            Flexible(child: Text(statusLabel)),
          ],
        ),
      ],
    );
  });

  List<ProxyRule> _ruleDraft() => List.unmodifiable([
    for (final row in _rules)
      if (row.value.text.trim().isNotEmpty)
        ProxyRule(type: row.type, value: row.value.text.trim()),
  ]);

  void _addRule() {
    final editor = _RuleEditor(
      const ProxyRule(type: ProxyRuleType.domainSuffix, value: ''),
    );
    setState(() {
      if (_ruleSearch.text.isNotEmpty) _ruleSearch.clear();
      _rules.add(editor);
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (_rulesScroll.hasClients) {
        _rulesScroll.jumpTo(_rulesScroll.position.maxScrollExtent);
      }
      editor.focusNode.requestFocus();
    });
  }

  Future<void> _showBatchEditor() async {
    final updated = await AppNavigation.dialog<List<ProxyRule>>(
      ProxyRulesBatchDialog(rules: _ruleDraft()),
    );
    if (updated == null || !mounted) return;
    setState(() {
      _retired.addAll(_rules);
      _rules = updated.map(_RuleEditor.new).toList();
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

  String? _terminalProxyCommand(TargetPlatform platform) {
    final httpPort = _httpEnabled ? int.tryParse(_http.text.trim()) : null;
    final socksPort = _socksEnabled ? int.tryParse(_socks.text.trim()) : null;
    final validHttp = httpPort != null && httpPort >= 1 && httpPort <= 65535
        ? httpPort
        : null;
    final validSocks = socksPort != null && socksPort >= 1 && socksPort <= 65535
        ? socksPort
        : null;
    if (validHttp == null && validSocks == null) return null;
    if (platform == TargetPlatform.windows) {
      final parts = <String>[
        if (validHttp != null) ...[
          '\$env:HTTP_PROXY="http://127.0.0.1:$validHttp"',
          '\$env:HTTPS_PROXY="http://127.0.0.1:$validHttp"',
        ],
        if (validSocks != null)
          '\$env:ALL_PROXY="socks5h://127.0.0.1:$validSocks"',
      ];
      return parts.join('; ');
    }
    final parts = <String>[
      if (validHttp != null) ...[
        'http_proxy=http://127.0.0.1:$validHttp',
        'https_proxy=http://127.0.0.1:$validHttp',
      ],
      if (validSocks != null) 'all_proxy=socks5h://127.0.0.1:$validSocks',
    ];
    return 'export ${parts.join(' ')}';
  }

  List<(int, _RuleEditor)> _filteredRules() {
    final query = _ruleSearch.text.trim().toLowerCase();
    return [
      for (var i = 0; i < _rules.length; i++)
        if (query.isEmpty ||
            _rules[i].focusNode.hasFocus ||
            _rules[i].value.text.toLowerCase().contains(query) ||
            proxyRuleTypeLabel(_rules[i].type).tr
                .toLowerCase()
                .contains(query) ||
            _rules[i].type.name.toLowerCase().contains(query))
          (i, _rules[i]),
    ];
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
            child: shadcn.Checkbox(
              state: selected
                  ? shadcn.CheckboxState.checked
                  : shadcn.CheckboxState.unchecked,
              onChanged: editable
                  ? (s) {
                      setState(
                        () => onChanged(s == shadcn.CheckboxState.checked),
                      );
                      _changed();
                    }
                  : null,
              trailing: Text(
                name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w500,
                ),
              ),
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
    _RuleEditor row, {
    required bool editable,
    required bool isLast,
    required double selectWidth,
  }) {
    final colors = shadcn.Theme.of(context).colorScheme;
    final type = AppSelectField<ProxyRuleType>(
      initialValue: row.type,
      label: '匹配方式'.tr,
      showLabel: false,
      compact: true,
      items: [
        for (final t in ProxyRuleType.values)
          AppSelectOption(value: t, child: Text(proxyRuleTypeLabel(t).tr)),
      ],
      onChanged: editable
          ? (t) {
              if (t == null) return;
              setState(() => row.type = t);
              if (row.value.text.trim().isNotEmpty) _changed();
            }
          : null,
    );
    final value = AppTextFormField(
      key: const ValueKey('proxy-rule-value'),
      controller: row.value,
      focusNode: row.focusNode,
      enabled: editable,
      compact: true,
      decoration: AppInputDecoration(
        hintText: row.type == ProxyRuleType.ip
            ? '10.0.0.0/16 / 2001:db8::/32'
            : 'example.com',
      ),
      onFieldSubmitted: editable && isLast
          ? (_) {
              if (row.value.text.trim().isNotEmpty) _addRule();
            }
          : null,
      validator: (value) {
        if (value == null || value.trim().isEmpty) return null;
        try {
          ProxyRule(type: row.type, value: value).validate();
        } on StateError catch (e) {
          return e.message.toString().tr;
        }
        return null;
      },
    );
    return Padding(
      key: row.key,
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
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
            child: AppIconButton(
              semanticLabel: '移除规则'.tr,
              tooltip: '移除规则'.tr,
              icon: const AppIcon(AppIcons.trash2, size: 14),
              onPressed: editable
                  ? () {
                      setState(() {
                        _rules.remove(row);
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
  }

  Widget _rulesToolbar({
    required bool editable,
    required List<(int, _RuleEditor)> visible,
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
        if (_rules.isNotEmpty)
          SizedBox(
            width: 136,
            height: AppTheme.inputCompactMinHeight,
            child: shadcn.TextField(
              key: const ValueKey('proxy-rule-search'),
              controller: _ruleSearch,
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
              placeholder: Text(
                '筛选规则'.tr,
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
                if (_ruleSearch.text.isNotEmpty)
                  shadcn.InputFeature.trailing(
                    shadcn.WidgetStatesProvider.boundary(
                      child: AppIconButton(
                        key: const ValueKey('proxy-rule-search-clear'),
                        semanticLabel: '清除筛选'.tr,
                        icon: const AppIcon(AppIcons.x, size: 12),
                        onPressed: _ruleSearch.clear,
                      ),
                    ),
                  ),
              ],
            ),
          ),
        shadcn.OutlineButton(
          onPressed: editable ? _addRule : null,
          size: shadcn.ButtonSize.small,
          leading: const AppIcon(AppIcons.plus, size: 14),
          child: Text('添加规则'.tr),
        ),
        shadcn.OutlineButton(
          key: const ValueKey('proxy-batch-rules'),
          onPressed: editable ? () => unawaited(_showBatchEditor()) : null,
          size: shadcn.ButtonSize.small,
          leading: const AppIcon(AppIcons.squarePen, size: 13),
          child: Text('批量编辑'.tr),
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
    required List<(int, _RuleEditor)> visible,
    required bool scrollInternally,
  }) {
    final colors = shadcn.Theme.of(context).colorScheme;
    final allBlank =
        _rules.isEmpty || _rules.every((row) => row.value.text.trim().isEmpty);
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
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w500,
                    color: colors.mutedForeground,
                  ),
                ),
              ),
              const SizedBox(width: 6),
              SizedBox(
                width: selectWidth,
                child: Text(
                  '匹配方式'.tr,
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w500,
                    color: colors.mutedForeground,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  '匹配内容'.tr,
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w500,
                    color: colors.mutedForeground,
                  ),
                ),
              ),
              const SizedBox(width: 32),
            ],
          ),
        );

        Widget buildRows() => Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            if (allBlank && _rules.isNotEmpty)
              Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 5,
                ),
                decoration: BoxDecoration(
                  border: Border(bottom: BorderSide(color: colors.border)),
                ),
                child: Text(
                  '当前无匹配规则，所有流量将直连'.tr,
                  key: const ValueKey('proxy-empty-rules-hint'),
                  style: TextStyle(fontSize: 12, color: colors.mutedForeground),
                ),
              ),
            for (var i = 0; i < visible.length; i++) ...[
              if (i > 0) Container(height: 1, color: colors.border),
              _ruleRow(
                visible[i].$1,
                visible[i].$2,
                editable: editable,
                isLast: i == visible.length - 1,
                selectWidth: selectWidth,
              ),
            ],
          ],
        );

        Widget body;
        if (_rules.isEmpty) {
          body = Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 18),
            child: Center(
              child: Text(
                '当前无匹配规则，所有流量将直连'.tr,
                key: const ValueKey('proxy-empty-rules-hint'),
                style: TextStyle(fontSize: 12, color: colors.mutedForeground),
              ),
            ),
          );
        } else if (visible.isEmpty) {
          body = Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 18),
            child: Center(
              child: Wrap(
                spacing: 8,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Text(
                    '没有匹配的规则'.tr,
                    style: TextStyle(
                      fontSize: 12,
                      color: colors.mutedForeground,
                    ),
                  ),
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
        } else {
          final rows = buildRows();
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
        ? _filteredRules()
        : const <(int, _RuleEditor)>[];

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
              const AppIcon(AppIcons.proxy, size: 18),
              Text(
                '动态代理'.tr,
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
                      key: const ValueKey('proxy-status-dot'),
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
                    _gateways.hosts.firstWhereOrNull(
                      (h) => h.id == session.host.id,
                    ) ??
                    session.host;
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
                              '经 @gateway'.trParams({
                                'gateway': upstream.label,
                              }),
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
            ],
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
                final configSection = _configSection(
                  routingEditable: routingEditable,
                  listenerEditable: listenerEditable,
                );
                if (pinRulesLayout) {
                  return Form(
                    key: _form,
                    onChanged: _changed,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        configSection,
                        const SizedBox(height: 10),
                        _rulesToolbar(
                          editable: routingEditable,
                          visible: visibleRules,
                        ),
                        const SizedBox(height: 8),
                        Expanded(
                          child: _rulesTable(
                            editable: routingEditable,
                            visible: visibleRules,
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
                        configSection,
                        if (_mode == ProxyMode.rule) ...[
                          const SizedBox(height: 12),
                          _rulesToolbar(
                            editable: routingEditable,
                            visible: visibleRules,
                          ),
                          const SizedBox(height: 8),
                          _rulesTable(
                            editable: routingEditable,
                            visible: visibleRules,
                            scrollInternally: false,
                          ),
                        ],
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
          Builder(
            builder: (context) {
              final platform = shadcn.Theme.of(context).platform;
              final envCommand = _terminalProxyCommand(platform);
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
