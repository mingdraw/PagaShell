import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../application/ai/agent_api_codec.dart';
import '../../application/ai/agent_controller.dart';
import '../../application/ai/ai_settings_controller.dart';
import '../../application/mcp/mcp_server_controller.dart';
import '../../application/projects/code_projects_controller.dart';
import '../../application/session/session_controller.dart';
import '../../application/settings/app_password_controller.dart';
import '../../application/settings/settings_controller.dart';
import '../../application/tray/system_tray_controller.dart';
import '../../domain/ai/ai_model.dart';
import '../../domain/entities/app_proxy_settings.dart';
import '../../domain/entities/app_theme_mode.dart';
import '../../domain/entities/settings_tab.dart';
import '../../domain/mcp/mcp_models.dart';
import '../components/app_icon.dart';
import '../components/app_icon_button.dart';
import '../components/app_radio_card_field.dart';
import '../components/app_select_field.dart';
import '../components/app_text_form_field.dart';
import '../localization/app_translations.dart';
import '../navigation/app_notice.dart';
import '../projects/project_center.dart';
import '../theme/app_theme.dart';
import 'about_settings_section.dart';
import 'app_password.dart';
import 'data_migration_settings_section.dart';
import 'glass_style_settings.dart';
import 'host_labels_settings_section.dart';
import 'mcp_settings_section.dart';
import 'quick_commands_settings_section.dart';
import 'rdp_settings_section.dart';
import 'settings_page_layout.dart';
import 'settings_switch.dart';
import 'shortcut_settings_section.dart';
import 'ssh_agent_settings_section.dart';
import 'terminal_settings_section.dart';
import 'trusted_hosts_settings_section.dart';

void openSettingsPage({SettingsTab? tab}) {
  if (Get.isRegistered<SessionController>()) {
    Get.find<SessionController>().openSettings(tab: tab);
  }
}

class SettingsPage extends StatefulWidget {
  const SettingsPage({super.key});

  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<SettingsPage> {
  late final _sessions = Get.find<SessionController>();
  final _form = GlobalKey<FormState>();
  final _url = TextEditingController();
  final _model = TextEditingController();
  final _key = TextEditingController();
  final _modelFocus = FocusNode();
  late final _appSettings = Get.find<SettingsController>();
  late final _settings = Get.find<AiSettingsController>();
  AiModelConfig? _config;
  bool _aiHydrated = false;
  bool _proxyHydrated = false;

  final _proxyForm = GlobalKey<FormState>();
  final _proxyAddress = TextEditingController();
  final _proxyUsername = TextEditingController();
  final _proxyPassword = TextEditingController();
  AppProxyMode _proxyMode = AppProxyMode.auto;
  AppProxyProtocol _proxyProtocol = AppProxyProtocol.http;
  bool _hasSavedProxyPassword = false;
  bool _clearSavedProxyPassword = false;
  bool _obscureProxyPassword = true;
  bool _updatingProxy = false;
  String? _proxyError;
  String? _proxySuccess;

  AiApiFormat _format = AiApiFormat.openai;
  GeminiApiKeyHeader _geminiApiKeyHeader = GeminiApiKeyHeader.xGoogApiKey;
  String _lastModelText = '';
  bool _updating = false;
  bool _saving = false;
  bool _testing = false;
  bool _refreshing = false;
  bool _obscureKey = true;
  bool _showAllModels = false;
  int _refreshGeneration = 0;
  List<String> _models = const [];
  String? _modelsError;
  String? _error;
  String? _success;

  bool get _busy =>
      _saving ||
      _testing ||
      _appSettings.savingProxySettings.value ||
      _appSettings.savingQuickCommands.value;

  @override
  void initState() {
    super.initState();
    _url.addListener(_invalidateModels);
    _key.addListener(_invalidateModels);
    _model.addListener(_modelChanged);
    _modelFocus.addListener(_focusChanged);
    _proxyAddress.addListener(_proxyFieldChanged);
    _proxyUsername.addListener(_proxyFieldChanged);
    _proxyPassword.addListener(_proxyPasswordChanged);
    if (_appSettings.isLoaded.value) {
      _hydrateProxy();
    } else {
      unawaited(
        _appSettings.ready.then((_) {
          if (mounted) setState(_hydrateProxy);
        }),
      );
    }
    if (_settings.isLoaded.value) {
      _hydrateAi();
    } else {
      unawaited(
        _settings.ready.then((_) {
          if (mounted) setState(_hydrateAi);
        }),
      );
    }
  }

  void _hydrateAi() {
    _config = _settings.state.value.apiConfig;
    _syncAiFields(_config);
    _models = List.of(_config?.cachedModels ?? const []);
    _aiHydrated = true;
  }

  void _hydrateProxy() {
    _syncProxyFields(_appSettings.proxySettings.value);
    _proxyHydrated = true;
  }

  void _syncAiFields(AiModelConfig? config) {
    _updating = true;
    _format = config?.format ?? AiApiFormat.openai;
    _geminiApiKeyHeader =
        config?.geminiApiKeyHeader ?? GeminiApiKeyHeader.xGoogApiKey;
    _url.text = config?.baseUrl ?? '';
    _model.text = config?.model ?? '';
    _lastModelText = _model.text;
    _updating = false;
  }

  void _syncProxyFields(AppProxySettings settings) {
    _updatingProxy = true;
    _proxyMode = settings.mode;
    _proxyProtocol = settings.protocol;
    _proxyAddress.text = settings.address;
    _proxyUsername.text = settings.username;
    _proxyPassword.clear();
    _hasSavedProxyPassword = settings.hasSavedPassword;
    _clearSavedProxyPassword = false;
    _updatingProxy = false;
  }

  void _proxyFieldChanged() {
    if (_updatingProxy) return;
    if (_proxyError != null || _proxySuccess != null) {
      setState(() {
        _proxyError = null;
        _proxySuccess = null;
      });
    }
  }

  void _proxyPasswordChanged() {
    if (_updatingProxy) return;
    setState(() {
      if (_proxyPassword.text.isNotEmpty) {
        _clearSavedProxyPassword = false;
      }
      _proxyError = null;
      _proxySuccess = null;
    });
  }

  void _invalidateModels() {
    if (_updating) return;
    ++_refreshGeneration;
    setState(() {
      _models = const [];
      _modelsError = null;
      _refreshing = false;
      _showAllModels = false;
      _success = null;
      _error = null;
    });
  }

  void _modelChanged() {
    if (_updating || _lastModelText == _model.text) return;
    _lastModelText = _model.text;
    setState(() {
      _showAllModels = false;
      _success = null;
      _error = null;
    });
  }

  void _focusChanged() => setState(() {});

  @override
  void dispose() {
    _url.removeListener(_invalidateModels);
    _key.removeListener(_invalidateModels);
    _model.removeListener(_modelChanged);
    _modelFocus.removeListener(_focusChanged);
    _proxyAddress.removeListener(_proxyFieldChanged);
    _proxyUsername.removeListener(_proxyFieldChanged);
    _proxyPassword.removeListener(_proxyPasswordChanged);
    _modelFocus.dispose();
    for (final controller in [
      _url,
      _model,
      _key,
      _proxyAddress,
      _proxyUsername,
      _proxyPassword,
    ]) {
      controller.dispose();
    }
    super.dispose();
  }

  void _selectProxyMode(AppProxyMode mode) {
    if (_busy) return;
    setState(() {
      _proxyMode = mode;
      _proxyError = null;
      _proxySuccess = null;
    });
  }

  Future<void> _saveProxy() async {
    if (_busy) return;
    if (_proxyMode == AppProxyMode.manual &&
        !(_proxyForm.currentState?.validate() ?? false)) {
      return;
    }
    setState(() {
      _proxyError = null;
      _proxySuccess = null;
    });
    try {
      await _appSettings.saveProxySettings(
        mode: _proxyMode,
        protocol: _proxyProtocol,
        address: _proxyAddress.text,
        username: _proxyUsername.text,
        password: _proxyPassword.text,
        clearPassword: _clearSavedProxyPassword,
      );
      if (!mounted) return;
      _syncProxyFields(_appSettings.proxySettings.value);
      setState(() => _proxySuccess = '代理设置已保存');
    } on ProxySettingsException catch (e) {
      if (mounted) setState(() => _proxyError = e.message);
    }
  }

  Future<void> _save() async {
    if (_busy || !_form.currentState!.validate()) return;
    _modelFocus.unfocus();
    ++_refreshGeneration;
    setState(() {
      _saving = true;
      _refreshing = false;
      _error = null;
      _success = null;
    });
    try {
      await _settings.saveApi(
        format: _format,
        baseUrl: _url.text,
        defaultModel: _model.text,
        apiKey: _key.text,
        geminiApiKeyHeader: _geminiApiKeyHeader,
        cachedModels: _models,
      );
      if (!mounted) return;
      _config = _settings.state.value.apiConfig;
      _updating = true;
      _key.clear();
      _updating = false;
      setState(() => _success = 'AI 设置已保存');
    } on AiSettingsException catch (e) {
      if (mounted) setState(() => _error = e.message);
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  String? _required(String? value) =>
      value == null || value.trim().isEmpty ? '必填'.tr : null;

  bool get _canReuseAiKey =>
      _config?.allowsSavedKey(_format, _url.text) ?? false;

  Future<void> _test() async {
    if (_busy) return;
    _modelFocus.unfocus();
    ++_refreshGeneration;
    setState(() {
      _testing = true;
      _refreshing = false;
      _success = null;
      _error = null;
    });
    try {
      await Get.find<AgentController>().testConnection(
        AiModelConfig(
          id: _config?.id ?? '',
          name: _format.label,
          format: _format,
          baseUrl: _url.text.trim(),
          model: _model.text.trim(),
          secretRef: _config?.secretRef ?? '',
          geminiApiKeyHeader: _geminiApiKeyHeader,
        ),
        apiKey: _key.text,
      );
      if (mounted) setState(() => _success = 'AI 模型连接成功');
    } on AgentApiException catch (e) {
      if (mounted) setState(() => _error = e.message);
    } on Object {
      if (mounted) setState(() => _error = 'AI 请求失败，请检查模型配置或凭据存储');
    } finally {
      if (mounted) setState(() => _testing = false);
    }
  }

  Future<void> _refreshModels() async {
    if (_busy || _refreshing) return;
    final generation = ++_refreshGeneration;
    setState(() {
      _refreshing = true;
      _modelsError = null;
      _models = const [];
    });
    try {
      final models = await Get.find<AgentController>().fetchModels(
        format: _format,
        baseUrl: _url.text,
        apiKey: _key.text,
        modelConfigId: _config?.id,
        geminiApiKeyHeader: _geminiApiKeyHeader,
      );
      final ids = models.map((model) => model.id).toList();
      if (!mounted || generation != _refreshGeneration) return;
      final saved = _config;
      if (saved != null &&
          _key.text.trim().isEmpty &&
          saved.format == _format &&
          saved.geminiApiKeyHeader == _geminiApiKeyHeader &&
          saved.modelsUri ==
              AiModelConfig.modelsEndpoint(_url.text, format: _format)) {
        try {
          await _settings.updateCachedModels(saved.id, ids);
          if (mounted && generation == _refreshGeneration) {
            _config = _settings.state.value.apiConfig;
          }
        } on Object {
          // 缓存保存失败不阻断当前表单下拉选择。
        }
      }
      if (!mounted || generation != _refreshGeneration) return;
      setState(() {
        _models = ids;
        _showAllModels = true;
        if (_models.isEmpty) _modelsError = '服务商未返回可用模型，可手动填写模型 ID';
      });
      if (_models.isNotEmpty) _modelFocus.requestFocus();
    } on AgentApiException catch (e) {
      if (mounted && generation == _refreshGeneration) {
        setState(() => _modelsError = e.message);
      }
    } finally {
      if (mounted && generation == _refreshGeneration) {
        setState(() => _refreshing = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) => Obx(() {
    final tab = _sessions.settingsTab.value;
    final savingProxy = _appSettings.savingProxySettings.value;
    final busy = _busy;
    final mcp = Get.isRegistered<McpServerController>()
        ? Get.find<McpServerController>()
        : null;
    final content = switch (tab) {
      SettingsTab.general => _GeneralSettings(
        onLocaleChanged: () {
          if (mounted) setState(() {});
        },
      ),
      SettingsTab.terminal => const TerminalSettingsSection(),
      SettingsTab.shortcuts => ShortcutSettingsSection(settings: _appSettings),
      SettingsTab.rdp => const SettingsSectionCard(child: RdpSettingsSection()),
      SettingsTab.quickCommands => const QuickCommandsSettingsSection(),
      SettingsTab.proxy => SettingsSectionCard(
        title: '代理配置',
        child: _proxySection(context, busy: busy, saving: savingProxy),
      ),
      SettingsTab.ai => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 16,
        children: [
          if (_appSettings.experimentalRemoteCode.value)
            _RemoteCodeSettings(
              access: mcp?.config.accessMode,
              onManage: busy
                  ? null
                  : () => _sessions.selectSettingsTab(SettingsTab.experimental),
            ),
          SettingsSectionCard(
            title: 'AI 模型配置',
            child: _aiModelSection(context, busy: busy),
          ),
          if (mcp != null)
            const SettingsSectionCard(child: McpSettingsSection()),
        ],
      ),
      SettingsTab.dataMigration => const DataMigrationSettingsSection(),
      SettingsTab.security => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 16,
        children: [
          if (Get.isRegistered<AppPasswordController>())
            const AppPasswordSection(),
          SshAgentSettingsSection(settings: _appSettings),
        ],
      ),
      SettingsTab.experimental => _ExperimentalSettings(_appSettings),
      SettingsTab.about => const AboutSettingsSection(),
    };
    return SettingsPageLayout(
      tab: tab,
      onSelected: busy ? null : _sessions.selectSettingsTab,
      trailingSliver: switch (tab) {
        SettingsTab.general => const HostLabelsSettingsSection(),
        SettingsTab.security => const TrustedHostsSettingsSection(),
        _ => null,
      },
      sliver: tab == SettingsTab.quickCommands
          ? content
          : SliverToBoxAdapter(child: content),
    );
  });

  Widget _aiModelSection(BuildContext context, {required bool busy}) {
    if (!_aiHydrated) {
      return const Center(child: shadcn.CircularProgressIndicator());
    }
    if (!_settings.loadFailed.value) return _aiForm(context, busy: busy);
    return Column(
      children: [
        Text('AI 设置读取失败，请重试'.tr),
        if (_settings.loadError.value case final failure?) ...[
          const SizedBox(height: 6),
          Text(
            failure.key.trParams(failure.params),
            style: TextStyle(
              fontSize: 12,
              color: shadcn.Theme.of(context).colorScheme.mutedForeground,
            ),
          ),
        ],
        const SizedBox(height: 12),
        shadcn.OutlineButton(
          onPressed: () async {
            try {
              await _settings.reload();
              if (mounted) setState(_hydrateAi);
            } on Object {
              AppNotice.error('AI 设置读取失败，请重试');
            }
          },
          child: Text('重试'.tr),
        ),
      ],
    );
  }

  Widget _formFooter({
    required Widget? feedback,
    required List<Widget> actions,
  }) => Padding(
    padding: const EdgeInsets.only(top: 20),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 12,
      children: [
        const shadcn.Divider(),
        LayoutBuilder(
          builder: (context, constraints) {
            final buttons = Wrap(
              alignment: WrapAlignment.end,
              spacing: 8,
              runSpacing: 8,
              children: actions,
            );
            if (feedback == null) return buttons;
            if (constraints.maxWidth < 360) {
              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                spacing: 8,
                children: [feedback, buttons],
              );
            }
            return Row(
              spacing: 12,
              children: [
                Expanded(child: feedback),
                buttons,
              ],
            );
          },
        ),
      ],
    ),
  );

  Widget? _feedbackBanner(
    BuildContext context,
    String? error,
    String? success,
  ) {
    if (error != null) {
      return Text(
        error.tr,
        style: TextStyle(
          color: shadcn.Theme.of(context).colorScheme.destructive,
        ),
      );
    }
    if (success == null) return null;
    return Row(
      children: [
        const AppIcon(
          AppIcons.circleCheck,
          size: AppTheme.inputIconSize,
          color: StatusColors.ready,
        ),
        const SizedBox(width: 8),
        Expanded(child: Text(success.tr)),
      ],
    );
  }

  Widget _proxySection(
    BuildContext context, {
    required bool busy,
    required bool saving,
  }) {
    if (!_proxyHydrated) {
      return const Center(child: shadcn.CircularProgressIndicator());
    }
    if (_appSettings.proxyLoadFailed.value) {
      return Column(
        children: [
          Text('代理设置读取失败，请重试'.tr),
          if (_appSettings.proxyLoadError.value case final failure?) ...[
            const SizedBox(height: 6),
            Text(
              failure.key.trParams(failure.params),
              style: TextStyle(
                fontSize: 12,
                color: shadcn.Theme.of(context).colorScheme.mutedForeground,
              ),
            ),
          ],
          const SizedBox(height: 12),
          shadcn.OutlineButton(
            onPressed: () async {
              try {
                await _appSettings.reloadProxySettings();
                if (mounted) setState(_hydrateProxy);
              } on Object {
                AppNotice.error('代理设置读取失败，请重试');
              }
            },
            child: Text('重试'.tr),
          ),
        ],
      );
    }
    final muted = shadcn.Theme.of(context).colorScheme.mutedForeground;
    final modeHint = switch (_proxyMode) {
      AppProxyMode.auto => '自动使用系统代理，未配置系统代理时直接连接。',
      AppProxyMode.off => '不使用代理，直接发起网络请求。',
      AppProxyMode.manual => '通过指定的代理服务器发起应用内网络请求。',
    };
    return Form(
      key: _proxyForm,
      child: Column(
        key: const ValueKey('proxy-settings'),
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          AppRadioCardField<AppProxyMode>(
            key: ValueKey('proxy-mode-${_proxyMode.name}'),
            label: '代理模式'.tr,
            initialValue: _proxyMode,
            items: [
              AppRadioCardOption(
                value: AppProxyMode.auto,
                child: Text('自动'.tr),
              ),
              AppRadioCardOption(
                value: AppProxyMode.off,
                child: Text('关闭代理'.tr),
              ),
              AppRadioCardOption(
                value: AppProxyMode.manual,
                child: Text('手动设置'.tr),
              ),
            ],
            onChanged: busy ? null : _selectProxyMode,
          ),
          const SizedBox(height: 12),
          Text(
            modeHint.tr,
            style: TextStyle(fontSize: 12, height: 1.6, color: muted),
          ),
          if (_proxyMode == AppProxyMode.manual) ...[
            const SizedBox(height: 20),
            AppSelectField<AppProxyProtocol>(
              key: ValueKey('proxy-protocol-${_proxyProtocol.name}'),
              label: '代理协议'.tr,
              initialValue: _proxyProtocol,
              items: [
                for (final protocol in AppProxyProtocol.values)
                  AppSelectOption(value: protocol, child: Text(protocol.label)),
              ],
              onChanged: busy
                  ? null
                  : (value) {
                      if (value == null) return;
                      setState(() {
                        _proxyProtocol = value;
                        _proxyError = null;
                        _proxySuccess = null;
                      });
                    },
            ),
            const SizedBox(height: 16),
            AppTextFormField(
              key: const ValueKey('proxy-address'),
              controller: _proxyAddress,
              enabled: !busy,
              smartPunctuation: false,
              autocorrect: false,
              decoration: AppInputDecoration(
                labelText: '代理地址'.tr,
                hintText: '127.0.0.1:7890',
                helperText: '填写主机与端口，例如 127.0.0.1:7890'.tr,
              ),
              validator: (value) =>
                  AppProxySettings.validateAddress(value ?? '')?.tr,
            ),
            const SizedBox(height: 16),
            AppTextFormField(
              key: const ValueKey('proxy-username'),
              controller: _proxyUsername,
              enabled: !busy,
              smartPunctuation: false,
              autocorrect: false,
              decoration: AppInputDecoration(
                labelText: '用户名'.tr,
                hintText: '可选'.tr,
              ),
              validator: (value) =>
                  AppProxySettings.validateCredential(value ?? '')?.tr,
            ),
            const SizedBox(height: 16),
            AppTextFormField(
              key: const ValueKey('proxy-password'),
              controller: _proxyPassword,
              enabled: !busy,
              obscureText: _obscureProxyPassword,
              enableSuggestions: false,
              autocorrect: false,
              smartPunctuation: false,
              decoration: AppInputDecoration(
                labelText: '密码'.tr,
                hintText: '可选'.tr,
                labelTrailing:
                    _hasSavedProxyPassword &&
                        !_clearSavedProxyPassword &&
                        _proxyPassword.text.isEmpty
                    ? AppIconButton(
                        key: const ValueKey('proxy-password-clear'),
                        density: shadcn.ButtonDensity.compact,
                        icon: const AppIcon(
                          AppIcons.x,
                          size: AppTheme.inputIconSize,
                        ),
                        semanticLabel: '清除已保存密码'.tr,
                        onPressed: busy
                            ? null
                            : () => setState(() {
                                _clearSavedProxyPassword = true;
                                _proxyError = null;
                                _proxySuccess = null;
                              }),
                      )
                    : null,
                helperText:
                    (_clearSavedProxyPassword
                            ? '将在保存后清除已保存密码'
                            : _hasSavedProxyPassword
                            ? '留空则保持不变'
                            : '仅加密保存在本机，留空表示无需认证')
                        .tr,
                suffixIcon: AppIconButton(
                  key: const ValueKey('proxy-password-visibility'),
                  density: shadcn.ButtonDensity.compact,
                  icon: AppIcon(
                    _obscureProxyPassword ? AppIcons.eyeOff : AppIcons.eye,
                    size: AppTheme.inputIconSize,
                  ),
                  semanticLabel: (_obscureProxyPassword ? '显示密码' : '隐藏密码').tr,
                  onPressed: busy
                      ? null
                      : () => setState(
                          () => _obscureProxyPassword = !_obscureProxyPassword,
                        ),
                ),
              ),
              validator: (value) =>
                  AppProxySettings.validateCredential(value ?? '')?.tr,
            ),
          ],
          _formFooter(
            feedback: _feedbackBanner(context, _proxyError, _proxySuccess),
            actions: [
              shadcn.PrimaryButton(
                key: const ValueKey('proxy-save'),
                onPressed: busy ? null : _saveProxy,
                child: Text((saving ? '保存中' : '保存').tr),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _aiForm(BuildContext context, {required bool busy}) => Form(
    key: _form,
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          '使用你自己的第三方 API。聊天内容和主动共享的会话信息会发送到所选服务，API Key 加密保存在本机。'.tr,
          style: TextStyle(
            fontSize: 12,
            height: 1.6,
            color: shadcn.Theme.of(context).colorScheme.mutedForeground,
          ),
        ),
        const SizedBox(height: 16),
        AppSelectField<AiApiFormat>(
          key: const ValueKey('ai-model-format'),
          label: 'API 协议'.tr,
          initialValue: _format,
          items: [
            for (final format in AiApiFormat.values)
              AppSelectOption(value: format, child: Text(format.label)),
          ],
          onChanged: busy
              ? null
              : (value) {
                  if (value == null) return;
                  _invalidateModels();
                  setState(() => _format = value);
                },
        ),
        const SizedBox(height: 16),
        AppTextFormField(
          key: const ValueKey('ai-model-url'),
          controller: _url,
          enabled: !busy,
          smartPunctuation: false,
          autocorrect: false,
          decoration: AppInputDecoration(
            labelText: 'API 地址'.tr,
            hintText: switch (_format) {
              AiApiFormat.anthropic => 'https://api.anthropic.com/v1',
              AiApiFormat.gemini => 'https://api.example.com/gemini/v1beta',
              _ => 'https://api.openai.com/v1',
            },
            helperText:
                (_format == AiApiFormat.gemini
                        ? '填写服务商的 Gemini 兼容地址，保留其版本和路径前缀。'
                        : '支持根地址、/v1 或完整接口地址；本机代理可使用 HTTP。')
                    .tr,
          ),
          validator: (value) => AiModelConfig.validateEndpoint(value ?? '')?.tr,
        ),
        const SizedBox(height: 16),
        if (_format == AiApiFormat.gemini) ...[
          AppSelectField<GeminiApiKeyHeader>(
            key: const ValueKey('ai-gemini-key-header'),
            label: '鉴权请求头'.tr,
            initialValue: _geminiApiKeyHeader,
            items: [
              for (final header in GeminiApiKeyHeader.values)
                AppSelectOption(value: header, child: Text(header.label)),
            ],
            onChanged: busy
                ? null
                : (header) {
                    if (header == null || header == _geminiApiKeyHeader) return;
                    _invalidateModels();
                    setState(() => _geminiApiKeyHeader = header);
                  },
          ),
          const SizedBox(height: 16),
        ],
        AppTextFormField(
          key: const ValueKey('ai-model-key'),
          controller: _key,
          enabled: !busy,
          obscureText: _obscureKey,
          enableSuggestions: false,
          autocorrect: false,
          smartPunctuation: false,
          decoration: AppInputDecoration(
            labelText: 'API Key',
            helperText: (_canReuseAiKey ? '留空保留原 API Key' : '仅加密保存在本机').tr,
            suffixIcon: AppIconButton(
              key: const ValueKey('ai-model-key-visibility'),
              density: shadcn.ButtonDensity.compact,
              icon: AppIcon(
                _obscureKey ? AppIcons.eyeOff : AppIcons.eye,
                size: AppTheme.inputIconSize,
              ),
              semanticLabel: (_obscureKey ? '显示 API Key' : '隐藏 API Key').tr,
              onPressed: busy
                  ? null
                  : () => setState(() => _obscureKey = !_obscureKey),
            ),
          ),
          validator: _canReuseAiKey ? null : _required,
        ),
        const SizedBox(height: 16),
        shadcn.AutoComplete(
          theme: const shadcn.AutoCompleteTheme(
            mode: shadcn.AutoCompleteMode.replaceAll,
            popoverConstraints: BoxConstraints(maxHeight: 200),
          ),
          suggestions: !busy && _modelFocus.hasFocus
              ? _models
                    .where(
                      (model) =>
                          _showAllModels ||
                          (model != _model.text &&
                              model.toLowerCase().contains(
                                _model.text.toLowerCase(),
                              )),
                    )
                    .toList()
              : const [],
          child: AppTextFormField(
            key: const ValueKey('ai-model-id'),
            controller: _model,
            focusNode: _modelFocus,
            enabled: !busy,
            smartPunctuation: false,
            autocorrect: false,
            decoration: AppInputDecoration(
              labelText: '默认模型 ID'.tr,
              labelTrailing: AppIconButton(
                key: const ValueKey('ai-model-refresh'),
                density: shadcn.ButtonDensity.compact,
                icon: _refreshing
                    ? const SizedBox.square(
                        dimension: AppTheme.inputIconSize,
                        child: shadcn.CircularProgressIndicator(),
                      )
                    : const AppIcon(
                        AppIcons.refreshCw,
                        size: AppTheme.inputIconSize,
                      ),
                semanticLabel: (_refreshing ? '正在获取模型' : '刷新模型列表').tr,
                onPressed: busy || _refreshing ? null : _refreshModels,
              ),
              helperText: '从下拉列表选择，或手动填写模型 ID'.tr,
              suffixIcon: AppIconButton(
                key: const ValueKey('ai-model-options'),
                density: shadcn.ButtonDensity.compact,
                icon: const AppIcon(
                  AppIcons.chevronDown,
                  size: AppTheme.inputIconSize,
                ),
                semanticLabel: '选择模型'.tr,
                onPressed: busy || _models.isEmpty
                    ? null
                    : () {
                        _modelFocus.requestFocus();
                        setState(() => _showAllModels = true);
                      },
              ),
            ),
            validator: (value) =>
                AiModelConfig.normalizeModelId(_format, value ?? '').isEmpty
                ? '必填'.tr
                : null,
          ),
        ),
        if (_modelsError != null) ...[
          const SizedBox(height: 8),
          Text(
            _modelsError!.tr,
            style: TextStyle(
              fontSize: 12,
              color: shadcn.Theme.of(context).colorScheme.destructive,
            ),
          ),
        ],
        _formFooter(
          feedback: _feedbackBanner(context, _error, _success),
          actions: [
            shadcn.OutlineButton(
              key: const ValueKey('ai-model-test'),
              onPressed: busy ? null : _test,
              child: Text((_testing ? '正在测试' : '测试连接').tr),
            ),
            shadcn.PrimaryButton(
              key: const ValueKey('ai-model-save'),
              onPressed: busy ? null : _save,
              child: Text((_saving ? '保存中' : '保存').tr),
            ),
          ],
        ),
      ],
    ),
  );
}

class _RemoteCodeSettings extends StatelessWidget {
  const _RemoteCodeSettings({required this.access, required this.onManage});

  final McpAccessMode? access;
  final VoidCallback? onManage;

  @override
  Widget build(BuildContext context) {
    final hint = TextStyle(
      fontSize: 12,
      height: 1.5,
      color: shadcn.Theme.of(context).colorScheme.mutedForeground,
    );
    final mcpHint = switch (access) {
      null => '项目 MCP 仅提供当前项目权限范围内的工具。',
      McpAccessMode.readOnly => 'MCP 处于只读模式，外部工具可查找文件、搜索和读取代码。',
      McpAccessMode.fullAccess => 'MCP 允许外部工具读写代码和执行 Bash，审批由外部工具负责。',
    };
    return SettingsSectionCard(
      key: const ValueKey('ai-remote-code-section'),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 4,
        children: [
          Wrap(
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: 8,
            children: [
              Row(
                mainAxisSize: MainAxisSize.min,
                spacing: 8,
                children: [
                  const AppIcon(AppIcons.code, size: 16),
                  Flexible(
                    child: Text(
                      '远端代码开发'.tr,
                      style: const TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  const AppIcon(
                    AppIcons.circleCheck,
                    size: 14,
                    color: StatusColors.ready,
                  ),
                  Text('已启用'.tr, style: hint),
                ],
              ),
              shadcn.GhostButton(
                key: const ValueKey('ai-remote-code-manage'),
                onPressed: onManage,
                size: shadcn.ButtonSize.small,
                density: shadcn.ButtonDensity.compact,
                trailing: const AppIcon(AppIcons.chevronRight, size: 14),
                child: Text('实验性设置'.tr),
              ),
            ],
          ),
          Text(
            '在 AI 助手中输入 @ 或点击「+」可选择会话或远端项目。PagaCode 项目单独授权。'.tr,
            style: hint,
          ),
          Text(mcpHint.tr, style: hint),
        ],
      ),
    );
  }
}

class _ExperimentalSettings extends StatelessWidget {
  const _ExperimentalSettings(this.settings);
  final SettingsController settings;

  @override
  Widget build(BuildContext context) => Obx(() {
    final loading = !settings.isLoaded.value;
    return SettingsSectionCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SettingsSwitch(
            id: 'experimental-mosh',
            label: 'Mosh 协议'.tr,
            description: '在 SSH 服务的高级选项中显示 Mosh。关闭后保留原配置，新建和重连会话使用普通 SSH。'.tr,
            value: settings.experimentalMosh.value,
            onChanged: loading || settings.savingExperimentalMosh.value
                ? null
                : settings.setExperimentalMosh,
          ),
          const SizedBox(height: 24),
          SettingsSwitch(
            id: 'experimental-remote-code',
            label: '远端代码开发'.tr,
            description: '通过 PagaCode 管理 Windows、macOS 和 Linux 项目，也可直接引用 SSH 终端读写代码、执行 Bash。获准的代码片段会返回给模型或外部工具。'
                .tr,
            value: settings.experimentalRemoteCode.value,
            onChanged: loading || settings.savingExperimentalRemoteCode.value
                ? null
                : settings.setExperimentalRemoteCode,
          ),
          if (settings.experimentalRemoteCode.value &&
              Get.isRegistered<CodeProjectsController>()) ...[
            const SizedBox(height: 12),
            Align(
              alignment: Alignment.centerLeft,
              child: shadcn.OutlineButton(
                key: const ValueKey('settings-open-code-projects'),
                onPressed: openProjectCenter,
                child: Text('打开远端代码开发'.tr),
              ),
            ),
          ],
        ],
      ),
    );
  });
}

class _GeneralSettings extends StatelessWidget {
  const _GeneralSettings({required this.onLocaleChanged});

  final VoidCallback onLocaleChanged;

  @override
  Widget build(BuildContext context) {
    final settings = Get.find<SettingsController>();
    final muted = shadcn.Theme.of(context).colorScheme.mutedForeground;
    final trayLabel = '关闭时最小化到托盘'.tr;
    final idleExitLabel = '最小化后释放 UI 引擎'.tr;
    return Obx(
      () => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 16,
        children: [
          SettingsSectionCard(
            title: '外观与语言',
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                AppRadioCardField<AppThemeMode>(
                  label: '主题模式'.tr,
                  compact: true,
                  initialValue: settings.themeMode.value,
                  items: [
                    AppRadioCardOption(
                      value: AppThemeMode.system,
                      icon: AppIcons.monitor,
                      child: Text('自动'.tr),
                    ),
                    AppRadioCardOption(
                      value: AppThemeMode.light,
                      icon: AppIcons.sun,
                      child: Text('浅色'.tr),
                    ),
                    AppRadioCardOption(
                      value: AppThemeMode.dark,
                      icon: AppIcons.moon,
                      child: Text('深色'.tr),
                    ),
                    AppRadioCardOption(
                      value: AppThemeMode.glass,
                      icon: AppIcons.layers,
                      child: Text('玻璃'.tr),
                    ),
                  ],
                  onChanged: (value) async {
                    try {
                      await settings.setThemeMode(value);
                    } on Object {
                      AppNotice.error('主题模式保存失败，请重试');
                    }
                  },
                ),
                if (settings.isGlassTheme) ...[
                  const SizedBox(height: 16),
                  GlassStyleSettings(settings: settings),
                ],
                const SizedBox(height: 20),
                AppSelectField<Locale>(
                  label: '语言'.tr,
                  initialValue:
                      AppTranslations.localeForLanguageCode(
                        settings.languageCode.value,
                      ) ??
                      Get.locale ??
                      AppTranslations.defaultLocale,
                  items: const [
                    AppSelectOption(
                      value: AppTranslations.defaultLocale,
                      child: Text('简体中文'),
                    ),
                    AppSelectOption(
                      value: AppTranslations.traditionalChineseLocale,
                      child: Text('繁體中文'),
                    ),
                    AppSelectOption(
                      value: AppTranslations.englishLocale,
                      child: Text('English'),
                    ),
                  ],
                  onChanged: settings.savingLanguage.value
                      ? null
                      : (value) async {
                          if (value == null) return;
                          final code = AppTranslations.languageCodeForLocale(
                            value,
                          );
                          try {
                            await settings.setLanguageCode(
                              code,
                              prepare: () async {
                                await AppTranslations.prepareLocale(value);
                                AppTranslations.registerLoaded();
                              },
                            );
                            if (settings.languageCode.value != code) return;
                            await Get.updateLocale(value);
                            if (Get.isRegistered<SystemTrayController>()) {
                              Get.find<SystemTrayController>().refreshMenu();
                            }
                            onLocaleChanged();
                          } on Object {
                            AppNotice.error('语言设置保存失败，请重试');
                          }
                        },
                ),
              ],
            ),
          ),
          SettingsSectionCard(
            title: '窗口行为',
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            trayLabel,
                            style: const TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w500,
                            ),
                          ),
                          const SizedBox(height: 4),
                          Text(
                            '开启后，关闭窗口会将应用隐藏到系统托盘，端口转发、X11 转发和动态代理将继续运行。'.tr,
                            style: TextStyle(fontSize: 12, color: muted),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 16),
                    Semantics(
                      label: trayLabel,
                      child: shadcn.Switch(
                        key: const ValueKey('minimize-to-tray-on-close'),
                        value: settings.minimizeToTrayOnClose.value,
                        onChanged: settings.savingMinimizeToTrayOnClose.value
                            ? null
                            : (value) async {
                                try {
                                  await settings.setMinimizeToTrayOnClose(
                                    value,
                                  );
                                } on Object {
                                  AppNotice.error('保存失败，请重试');
                                }
                              },
                      ),
                    ),
                  ],
                ),
                if (settings.minimizeToTrayOnClose.value) ...[
                  const SizedBox(height: 16),
                  const shadcn.Divider(),
                  const SizedBox(height: 16),
                  Row(
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              idleExitLabel,
                              style: const TextStyle(
                                fontSize: 13,
                                fontWeight: FontWeight.w500,
                              ),
                            ),
                            const SizedBox(height: 4),
                            Text(
                              '窗口隐藏到托盘且无活动交互会话后，等待指定时间再退出界面进程以降低内存占用，后台服务不受影响。'
                                  .tr,
                              style: TextStyle(fontSize: 12, color: muted),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(width: 16),
                      SizedBox(
                        width: 156,
                        child: AppSelectField<int>(
                          key: const ValueKey('tray-idle-exit-minutes'),
                          label: idleExitLabel,
                          showLabel: false,
                          compact: true,
                          initialValue: settings.trayIdleExitMinutes.value,
                          items: [
                            for (final minutes
                                in SettingsController.trayIdleExitOptions)
                              AppSelectOption(
                                value: minutes,
                                child: Text(_trayIdleExitLabel(minutes).tr),
                              ),
                          ],
                          onChanged: settings.savingTrayIdleExitMinutes.value
                              ? null
                              : (value) async {
                                  if (value == null) return;
                                  try {
                                    await settings.setTrayIdleExitMinutes(
                                      value,
                                    );
                                  } on Object {
                                    AppNotice.error('保存失败，请重试');
                                  }
                                },
                        ),
                      ),
                    ],
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }
}

String _trayIdleExitLabel(int minutes) => switch (minutes) {
  0 => '立即',
  1 => '1 分钟',
  5 => '5 分钟',
  15 => '15 分钟',
  30 => '30 分钟',
  -1 => '从不',
  _ => '5 分钟',
};
