import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pagashell/domain/entities/host_label_catalog.dart';
import 'package:pagashell/presentation/hosts/host_color_swatch_picker.dart';
import 'package:pagashell/presentation/hosts/host_tag_combobox.dart';
import 'package:pagashell/presentation/hosts/host_tag_pill.dart';
import 'package:pagashell/presentation/theme/app_theme.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../support/shadcn_test_app.dart';

void main() {
  testWidgets('HostColorSwatchPicker 支持切换预设色块、通过 ColorPicker 录入并保存到色标库', (
    tester,
  ) async {
    int? selected;
    final savedCustom = <int>[];

    await tester.pumpWidget(
      ShadcnTestApp(
        home: shadcn.Scaffold(
          child: StatefulBuilder(
            builder: (context, setState) => Padding(
              padding: const EdgeInsets.all(16),
              child: HostColorSwatchPicker(
                selectedColor: selected,
                paletteColors: [...defaultHostColorValues, ...savedCustom],
                allowCustomPicker: true,
                onSaveCustomColor: (color) async {
                  savedCustom.add(color);
                },
                onSelected: (value) => setState(() => selected = value),
              ),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.byKey(const ValueKey('host-color-swatch-ffdc2626')));
    await tester.pumpAndSettle();
    expect(selected, 0xFFDC2626);

    await tester.tap(find.byKey(const ValueKey('host-color-swatch-none')));
    await tester.pumpAndSettle();
    expect(selected, isNull);

    await tester.tap(find.byKey(const ValueKey('host-color-picker-open')));
    await tester.pumpAndSettle();
    expect(find.text('选择自定义色标'), findsOneWidget);
    expect(find.text('同时保存到色标库'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('host-color-picker-confirm')));
    await tester.pumpAndSettle();
    expect(selected, isNotNull);
  });

  testWidgets('HostTagCombobox 支持下拉点选已有标签、过滤检索与录入新标签', (tester) async {
    final controller = shadcn.ChipEditingController<String>();
    addTearDown(controller.dispose);

    await tester.pumpWidget(
      ShadcnTestApp(
        home: shadcn.Scaffold(
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: HostTagCombobox(
              inputKey: const ValueKey('combo-tags'),
              label: '标签',
              controller: controller,
              availableTags: const ['prod', 'gpu', 'aliyun'],
              tagCounts: const {'prod': 3, 'gpu': 1},
              colorOfTag: (tag) => tag == 'prod' ? 0xFFDC2626 : null,
            ),
          ),
        ),
      ),
    );

    expect(
      find.byKey(const ValueKey('host-tags-dropdown-toggle')),
      findsNothing,
    );

    final inputFinder = find.descendant(
      of: find.byKey(const ValueKey('combo-tags')),
      matching: find.byType(EditableText),
    );
    await tester.tap(inputFinder);
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('host-tags-dropdown-panel')),
      findsOneWidget,
    );

    // 点选已有标签
    await tester.tap(find.byKey(const ValueKey('host-tags-option-prod')));
    await tester.pumpAndSettle();
    expect(controller.chips, ['prod']);

    String currentText() =>
        tester.widget<EditableText>(inputFinder).controller.text;

    // 输入关键词过滤，并从「新建标签」按钮录入新标签
    await tester.enterText(inputFinder, '${currentText()}staging');
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('host-tags-create-option')),
      findsOneWidget,
    );

    await tester.tap(find.byKey(const ValueKey('host-tags-create-option')));
    await tester.pumpAndSettle();
    expect(controller.chips, ['prod', 'staging']);
    final panel = find.byKey(const ValueKey('host-tags-dropdown-panel'));
    expect(panel, findsNothing);

    // 也保留原生回车录入 Chip
    await tester.enterText(inputFinder, '${currentText()}edge');
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(controller.chips, ['prod', 'staging', 'edge']);
    expect(panel, findsNothing);
    expect(tester.widget<EditableText>(inputFinder).focusNode.hasFocus, isTrue);
  });

  testWidgets('HostTagCombobox 换行后标签不重叠，输入框上下留白一致', (tester) async {
    const longTag = '超级长超级长超级长的标签';
    final controller = shadcn.ChipEditingController<String>()
      ..chips = const [longTag, '自用', '测试', '阿里云'];
    addTearDown(controller.dispose);

    await tester.pumpWidget(
      ShadcnTestApp(
        home: shadcn.Scaffold(
          child: Center(
            child: SizedBox(
              width: 320,
              child: HostTagCombobox(
                controller: controller,
                availableTags: const [],
                colorOfTag: (tag) => tag == '阿里云' ? 0xFFEA580C : null,
              ),
            ),
          ),
        ),
      ),
    );

    final firstChip = tester.getRect(find.widgetWithText(shadcn.Chip, longTag));
    final wrappedChip = tester.getRect(find.widgetWithText(shadcn.Chip, '阿里云'));
    final input = tester.getRect(find.byType(EditableText));
    expect(wrappedChip.top, greaterThan(firstChip.bottom));
    expect(firstChip.top, greaterThanOrEqualTo(input.top));
    expect(wrappedChip.bottom, lessThanOrEqualTo(input.bottom));
    final field = tester.getRect(find.byType(shadcn.ChipInput<String>));
    expect(
      firstChip.top - field.top,
      closeTo(field.bottom - wrappedChip.bottom, 1),
    );
  });

  testWidgets('标签弹层不改变下方表单位置，靠近底部时上翻并支持长列表滚动', (tester) async {
    tester.view.physicalSize = const Size(800, 540);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final controller = shadcn.ChipEditingController<String>();
    addTearDown(controller.dispose);
    final tags = List.generate(100, (index) => 'service-$index');
    const followingOption = ValueKey('following-option');

    await tester.pumpWidget(
      ShadcnTestApp(
        home: shadcn.Scaffold(
          child: Align(
            alignment: Alignment.bottomCenter,
            child: SizedBox(
              width: 320,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  HostTagCombobox(
                    controller: controller,
                    availableTags: tags,
                    colorOfTag: (_) => null,
                  ),
                  const SizedBox(height: 12),
                  const SizedBox(key: followingOption, height: 24),
                  const SizedBox(height: 12),
                ],
              ),
            ),
          ),
        ),
      ),
    );

    final field = find.byType(shadcn.ChipInput<String>);
    final next = find.byKey(followingOption);
    final panel = find.byKey(const ValueKey('host-tags-dropdown-panel'));
    final input = find.byType(EditableText);
    final nextBefore = tester.getRect(next);
    await tester.tap(input);
    await tester.pumpAndSettle();

    expect(tester.getRect(next), nextBefore);
    final panelRect = tester.getRect(panel);
    expect(panelRect.width, closeTo(tester.getSize(field).width, 1));
    expect(panelRect.bottom, lessThanOrEqualTo(tester.getTopLeft(field).dy));
    expect(panelRect.top, greaterThanOrEqualTo(0));
    expect(panelRect.height, lessThanOrEqualTo(220));

    final last = find.byKey(const ValueKey('host-tags-option-service-99'));
    expect(last, findsNothing);
    await tester.scrollUntilVisible(
      last,
      140,
      scrollable: find.descendant(of: panel, matching: find.byType(Scrollable)),
    );
    await tester.tap(last);
    await tester.pumpAndSettle();
    expect(controller.chips, ['service-99']);
    expect(tester.widget<EditableText>(input).focusNode.hasFocus, isTrue);
    expect(panel, findsOneWidget);

    await tester.enterText(input, '${controller.text}service-7');
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('host-tags-option-service-7')).hitTestable(),
      findsOneWidget,
    );
    expect(last, findsNothing);
  });

  testWidgets('HostTagCombobox 取消/删除标签后可再次勾选，失焦或点击外部自动收起下拉框', (tester) async {
    final controller = shadcn.ChipEditingController<String>();
    final otherController = TextEditingController();
    addTearDown(controller.dispose);
    addTearDown(otherController.dispose);

    await tester.pumpWidget(
      ShadcnTestApp(
        home: shadcn.Scaffold(
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              children: [
                HostTagCombobox(
                  inputKey: const ValueKey('combo-tags'),
                  label: '标签',
                  controller: controller,
                  availableTags: const ['prod', 'gpu'],
                  colorOfTag: (tag) => tag == 'prod' ? 0xFFDC2626 : null,
                ),
                const SizedBox(height: 120),
                shadcn.TextField(
                  key: const ValueKey('outside-input'),
                  controller: otherController,
                ),
              ],
            ),
          ),
        ),
      ),
    );

    expect(
      find.byKey(const ValueKey('host-tags-dropdown-toggle')),
      findsNothing,
    );

    final inputFinder = find.descendant(
      of: find.byKey(const ValueKey('combo-tags')),
      matching: find.byType(EditableText),
    );

    // 1. 聚焦输入框自动展开下拉；勾选 prod -> 取消勾选 prod -> 再次勾选 prod
    await tester.tap(inputFinder);
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('host-tags-dropdown-panel')),
      findsOneWidget,
    );

    final prodOption = find.byKey(const ValueKey('host-tags-option-prod'));
    final prodChip = find.widgetWithText(shadcn.Chip, 'prod');
    await tester.tap(prodOption);
    await tester.pumpAndSettle();
    expect(prodChip, findsOneWidget);

    final optionPill = find.descendant(
      of: prodOption,
      matching: find.byType(HostTagPill),
    );
    Color? textColorIn(Finder scope) => tester
        .widget<Text>(find.descendant(of: scope, matching: find.text('prod')))
        .style
        ?.color;
    Iterable<BoxDecoration> decorationsIn(Finder scope) => tester
        .widgetList<DecoratedBox>(
          find.descendant(of: scope, matching: find.byType(DecoratedBox)),
        )
        .map((box) => box.decoration)
        .whereType<BoxDecoration>();
    final optionDecoration = decorationsIn(optionPill).single;
    expect(optionDecoration.shape, BoxShape.rectangle);
    expect(textColorIn(prodChip), textColorIn(optionPill));
    expect(
      decorationsIn(prodChip).any((box) => box.shape == BoxShape.circle),
      isFalse,
    );
    final chipDecorations = tester
        .widgetList<shadcn.OverflowDecoratedBox>(
          find.descendant(
            of: prodChip,
            matching: find.byType(shadcn.OverflowDecoratedBox),
          ),
        )
        .map((box) => box.decoration)
        .whereType<BoxDecoration>();
    expect(
      chipDecorations,
      contains(
        isA<BoxDecoration>()
            .having((box) => box.color, 'color', optionDecoration.color)
            .having((box) => box.border, 'border', optionDecoration.border),
      ),
    );

    await tester.tap(prodOption);
    await tester.pumpAndSettle();
    expect(prodChip, findsNothing);

    await tester.tap(prodOption);
    await tester.pumpAndSettle();
    expect(prodChip, findsOneWidget);

    // 2. 通过 Chip 自身 × 按钮删除后，也可从下拉框重新勾选回来
    await tester.tap(
      find.descendant(of: prodChip, matching: find.byType(shadcn.ChipButton)),
    );
    await tester.pumpAndSettle();
    expect(find.widgetWithText(shadcn.Chip, 'prod'), findsNothing);

    await tester.tap(prodOption);
    await tester.pumpAndSettle();
    expect(prodChip, findsOneWidget);

    // 3. 按 Escape 收起下拉框后，再次点击已聚焦的输入框可重新展开
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('host-tags-dropdown-panel')),
      findsNothing,
    );
    await tester.tap(inputFinder);
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('host-tags-dropdown-panel')),
      findsOneWidget,
    );

    // 4. 点击外部输入框（输入框失焦 + TapRegion 外部点击），下拉框立即收起
    await tester.tap(find.byKey(const ValueKey('outside-input')));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('host-tags-dropdown-panel')),
      findsNothing,
    );
  });

  testWidgets('紧凑标签在亮暗主题下都保留淡色，且带色标签不会挤占文字宽度', (tester) async {
    const label = '阿里云测试标签';
    const plain = ValueKey('plain-tag');
    const tinted = ValueKey('tinted-tag');
    for (final theme in [AppTheme.shadcnLight, AppTheme.shadcnDark]) {
      await tester.pumpWidget(
        ShadcnTestApp(
          theme: theme,
          home: const shadcn.Scaffold(
            child: Center(
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  HostTagPill(
                    key: plain,
                    label: label,
                    compact: true,
                    maxWidth: 36,
                  ),
                  SizedBox(width: 8),
                  HostTagPill(
                    key: tinted,
                    label: label,
                    colorValue: 0xFFDC2626,
                    compact: true,
                    maxWidth: 36,
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      Finder tagText(Key key) =>
          find.descendant(of: find.byKey(key), matching: find.text(label));
      expect(
        tester.getSize(tagText(tinted)).width,
        tester.getSize(tagText(plain)).width,
      );
      expect(
        tester.widget<Text>(tagText(tinted)).style?.color,
        isNot(tester.widget<Text>(tagText(plain)).style?.color),
      );
    }
  });
}
