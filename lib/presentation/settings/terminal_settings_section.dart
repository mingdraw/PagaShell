import 'package:file_selector/file_selector.dart';
import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../application/session/recording_library.dart';
import '../../application/settings/settings_controller.dart';
import '../../domain/entities/terminal_appearance.dart';
import '../components/app_select_field.dart';
import '../navigation/app_notice.dart';
import '../terminal/terminal_appearance_style.dart';
import 'terminal_appearance_preview.dart';

class TerminalSettingsSection extends StatefulWidget {
  const TerminalSettingsSection({super.key});

  @override
  State<TerminalSettingsSection> createState() =>
      _TerminalSettingsSectionState();
}

class _TerminalSettingsSectionState extends State<TerminalSettingsSection> {
  static const _fontSizePresets = <double>[
    8,
    9,
    10,
    11,
    12,
    13,
    14,
    15,
    16,
    18,
    20,
    22,
    24,
  ];

  late final _settings = Get.find<SettingsController>();
  late final _systemFonts = _settings.listSystemMonospaceFonts();

  Future<void> _save(Future<void> operation) async {
    try {
      await operation;
    } on Object {
      AppNotice.error('保存失败，请重试');
    }
  }

  void _change(TerminalAppearance Function(TerminalAppearance) update) {
    _save(_settings.updateTerminalAppearance(update));
  }

  String _sizeLabel(double size) =>
      size == size.round() ? '${size.round()}' : '$size';

  AppSelectField<T> _select<T>({
    required String label,
    required T value,
    required Iterable<T> values,
    required String Function(T) labelFor,
    required ValueChanged<T> onChanged,
    Key? key,
  }) => AppSelectField<T>(
    key: key,
    label: label.tr,
    initialValue: value,
    items: [
      for (final choice in values)
        AppSelectOption(value: choice, child: Text(labelFor(choice))),
    ],
    onChanged: (choice) {
      if (choice != null) onChanged(choice);
    },
  );

  Widget _fontPicker(String selected) => FutureBuilder<List<String>>(
    future: _systemFonts,
    builder: (context, snapshot) {
      const builtIn = TerminalAppearance.builtInFonts;
      final system = (snapshot.data ?? const <String>[])
          .where(
            (family) => !builtIn.any(
              (name) => name.toLowerCase() == family.toLowerCase(),
            ),
          )
          .toList();
      return AppSelectField<String>(
        label: '终端字体'.tr,
        initialValue: selected,
        items: [
          for (final family in [...builtIn, ...system])
            AppSelectOption(value: family, child: Text(family)),
        ],
        onChanged: (family) {
          if (family != null) {
            _change((value) => value.copyWith(fontFamily: family));
          }
        },
        popupBuilder: _fontPopup(system).call,
      );
    },
  );

  shadcn.SelectPopup<String> _fontPopup(List<String> system) {
    final groups = [
      ('内置字体', TerminalAppearance.builtInFonts),
      if (system.isNotEmpty) ('本机等宽字体', system),
    ];
    return shadcn.SelectPopup<String>(
      items: shadcn.SelectItemList(
        children: [
          for (final (index, (label, families)) in groups.indexed) ...[
            if (index > 0)
              const Padding(
                padding: EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                child: shadcn.Divider(),
              ),
            _FontGroupHeader(label.tr),
            for (final family in families)
              shadcn.SelectItemButton<String>(
                value: family,
                child: Padding(
                  padding: const EdgeInsetsDirectional.only(start: 12),
                  child: Text(family, overflow: TextOverflow.ellipsis),
                ),
              ),
          ],
        ],
      ),
    );
  }

  String _weightLabel(TerminalFontWeight weight) {
    final name = switch (weight) {
      TerminalFontWeight.regular => '常规',
      TerminalFontWeight.medium => '中等',
      TerminalFontWeight.semiBold => '半粗',
    };
    return '${name.tr} (${weight.value})';
  }

  String _paletteLabel(TerminalColorSchemeId palette) => switch (palette) {
    TerminalColorSchemeId.pagaDark => 'Paga Dark',
    TerminalColorSchemeId.campbell => 'Campbell (Windows Terminal)',
    TerminalColorSchemeId.oneHalfDark => 'One Half Dark',
    TerminalColorSchemeId.catppuccinMocha => 'Catppuccin Mocha',
    TerminalColorSchemeId.tokyoNight => 'Tokyo Night',
    TerminalColorSchemeId.pureBlack => 'Pure Black',
  };

  @override
  Widget build(BuildContext context) {
    final theme = shadcn.Theme.of(context);
    final muted = theme.colorScheme.mutedForeground;
    final dpr = MediaQuery.devicePixelRatioOf(context);
    final closeLabel = '断开后自动关闭窗格'.tr;
    return Obx(() {
      final fontSize = _settings.terminalFontSize.value;
      final appearance = _settings.terminalAppearance.value;
      final sizes = _fontSizePresets.contains(fontSize)
          ? _fontSizePresets
          : ([..._fontSizePresets, fontSize]..sort());
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            '终端预览'.tr,
            style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w500),
          ),
          const SizedBox(height: 6),
          TerminalAppearancePreview(
            textStyle: appearance.textStyle(fontSize, theme.platform, dpr),
            theme: appearance.colorSchemeId.theme,
            cursorType: appearance.cursorType,
          ),
          const SizedBox(height: 14),
          _fontPicker(appearance.fontFamily),
          const SizedBox(height: 12),
          LayoutBuilder(
            builder: (context, constraints) {
              const gap = 12.0;
              final width = constraints.maxWidth >= 360
                  ? (constraints.maxWidth - gap) / 2
                  : constraints.maxWidth;
              return Wrap(
                spacing: gap,
                runSpacing: gap,
                children: [
                  for (final field in <Widget>[
                    _select<double>(
                      key: ValueKey(
                        'terminal-font-size-${_sizeLabel(fontSize)}',
                      ),
                      label: '终端字号',
                      value: fontSize,
                      values: sizes,
                      labelFor: (size) => '${_sizeLabel(size)} pt',
                      onChanged: (size) =>
                          _save(_settings.setTerminalFontSize(size)),
                    ),
                    _select<TerminalFontWeight>(
                      label: '字体粗细',
                      value: appearance.fontWeight,
                      values: TerminalFontWeight.values,
                      labelFor: _weightLabel,
                      onChanged: (weight) => _change(
                        (value) => value.copyWith(fontWeight: weight),
                      ),
                    ),
                    _select<double>(
                      label: '行高',
                      value: appearance.lineHeight,
                      values: TerminalAppearance.lineHeights,
                      labelFor: (height) => height.toStringAsFixed(2),
                      onChanged: (height) => _change(
                        (value) => value.copyWith(lineHeight: height),
                      ),
                    ),
                    _select<TerminalCursorStyle>(
                      label: '光标样式',
                      value: appearance.cursorStyle,
                      values: TerminalCursorStyle.values,
                      labelFor: (cursor) => (switch (cursor) {
                        TerminalCursorStyle.block => '方块',
                        TerminalCursorStyle.bar => '竖线',
                        TerminalCursorStyle.underline => '下划线',
                      }).tr,
                      onChanged: (cursor) => _change(
                        (value) => value.copyWith(cursorStyle: cursor),
                      ),
                    ),
                  ])
                    SizedBox(width: width, child: field),
                ],
              );
            },
          ),
          const SizedBox(height: 12),
          _select<TerminalColorSchemeId>(
            label: '终端配色',
            value: appearance.colorSchemeId,
            values: TerminalColorSchemeId.values,
            labelFor: _paletteLabel,
            onChanged: (palette) =>
                _change((value) => value.copyWith(colorSchemeId: palette)),
          ),
          const SizedBox(height: 20),
          Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      closeLabel,
                      style: const TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      '开启后关闭断开的 SSH 窗格；最后一个窗格断开时关闭标签。未开启时保留历史输出并提示重连。'.tr,
                      style: TextStyle(fontSize: 12, color: muted),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 16),
              Semantics(
                label: closeLabel,
                child: shadcn.Switch(
                  key: const ValueKey('close-terminal-on-disconnect'),
                  value: _settings.closeTerminalOnDisconnect.value,
                  onChanged: _settings.savingCloseTerminalOnDisconnect.value
                      ? null
                      : (value) => _save(
                          _settings.setCloseTerminalOnDisconnect(value),
                        ),
                ),
              ),
            ],
          ),
          if (Get.isRegistered<RecordingLibrary>()) ...[
            const SizedBox(height: 20),
            _RecordingDirectory(library: Get.find<RecordingLibrary>()),
          ],
        ],
      );
    });
  }
}

class _RecordingDirectory extends StatefulWidget {
  const _RecordingDirectory({required this.library});
  final RecordingLibrary library;

  @override
  State<_RecordingDirectory> createState() => _RecordingDirectoryState();
}

class _RecordingDirectoryState extends State<_RecordingDirectory> {
  bool _saving = false;

  Future<void> _change({bool reset = false}) async {
    setState(() => _saving = true);
    try {
      final library = widget.library;
      final folder = reset
          ? null
          : await getDirectoryPath(initialDirectory: library.directory.value);
      if (!mounted || (!reset && folder == null)) return;
      await library.setDirectory(folder);
    } on Object {
      if (mounted) AppNotice.error('保存失败，请重试'.tr);
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<void>(
    future: widget.library.load(),
    builder: (context, snapshot) => Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: 8,
      children: [
        Text(
          '会话录制保存目录'.tr,
          style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w500),
        ),
        if (snapshot.hasError)
          Text('无法读取录制设置'.tr)
        else
          Obx(
            () => Text(
              widget.library.directory.value,
              style: TextStyle(
                fontSize: 12,
                color: shadcn.Theme.of(context).colorScheme.mutedForeground,
              ),
            ),
          ),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            shadcn.OutlineButton(
              key: const ValueKey('recording-directory-choose'),
              onPressed: _saving ? null : () => _change(),
              child: Text('选择目录…'.tr),
            ),
            shadcn.GhostButton(
              key: const ValueKey('recording-directory-reset'),
              onPressed: _saving ? null : () => _change(reset: true),
              child: Text('恢复默认'.tr),
            ),
          ],
        ),
      ],
    ),
  );
}

class _FontGroupHeader extends StatelessWidget {
  const _FontGroupHeader(this.label);

  final String label;

  @override
  Widget build(BuildContext context) {
    final colors = shadcn.Theme.of(context).colorScheme;
    return Semantics(
      header: true,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(4, 2, 4, 2),
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: colors.muted,
            borderRadius: BorderRadius.circular(4),
          ),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
            child: Text(
              label,
              style: TextStyle(
                color: colors.mutedForeground,
                fontSize: 12,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ),
      ),
    );
  }
}
