import 'package:flutter/widgets.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../theme/app_theme.dart';
import 'app_icon.dart';

class AppRadioCardOption<T> {
  const AppRadioCardOption({
    required this.value,
    required this.child,
    this.icon,
  });

  final T value;
  final Widget child;
  final AppIcons? icon;
}

/// 等宽的 shadcn Radio Card 选项，与 Flutter 核心 Form 校验互通。
/// 父组件通过 initialValue 提供当前已接受的值。
class AppRadioCardField<T> extends FormField<T> {
  AppRadioCardField({
    required String label,
    required List<AppRadioCardOption<T>> items,
    required ValueChanged<T>? onChanged,
    bool compact = false,
    super.initialValue,
    super.validator,
    super.key,
  }) : assert(items.isNotEmpty),
       super(
         enabled: onChanged != null,
         builder: (state) => Column(
           crossAxisAlignment: CrossAxisAlignment.stretch,
           children: [
             Text(
               label,
               style: const TextStyle(
                 fontSize: AppTheme.inputFontSize,
                 fontWeight: FontWeight.w500,
               ),
             ),
             const SizedBox(height: 6),
             shadcn.RadioGroup<T>(
               value: state.value,
               enabled: onChanged != null,
               onChanged: onChanged == null
                   ? null
                   : (value) {
                       onChanged(value);
                       if (state.mounted) state.didChange(state.value);
                     },
               child: _layout(
                 compact: compact,
                 cards: [
                   for (final item in items)
                     Semantics(
                       checked: state.value == item.value,
                       inMutuallyExclusiveGroup: true,
                       enabled: onChanged != null,
                       child: shadcn.RadioCard<T>(
                         value: item.value,
                         enabled: onChanged != null,
                         theme: shadcn.RadioCardTheme(
                           padding: compact
                               ? AppTheme.compactTypeRadioCardPadding
                               : AppTheme.typeRadioCardPadding,
                         ),
                         child: DefaultTextStyle.merge(
                           style: const TextStyle(
                             fontSize: AppTheme.inputFontSize,
                           ),
                           child: Center(
                             child: Row(
                               mainAxisSize: MainAxisSize.min,
                               children: [
                                 if (item.icon case final icon?) ...[
                                   AppIcon(icon, size: AppTheme.inputIconSize),
                                   SizedBox(width: compact ? 4 : 6),
                                 ],
                                 Flexible(
                                   child: DefaultTextStyle.merge(
                                     maxLines: 2,
                                     overflow: TextOverflow.ellipsis,
                                     child: item.child,
                                   ),
                                 ),
                               ],
                             ),
                           ),
                         ),
                       ),
                     ),
                 ],
               ),
             ),
             if (state.hasError) ...[
               const SizedBox(height: 6),
               Text(
                 state.errorText!,
                 style: TextStyle(
                   fontSize: 12,
                   color: shadcn.Theme.of(state.context)
                       .colorScheme
                       .destructive,
                 ),
               ),
             ],
           ],
         ),
       );

  static Widget _layout({required bool compact, required List<Widget> cards}) {
    Widget row(List<Widget> children, int columns) => Row(
      spacing: compact ? 6 : 8,
      children: [
        for (final card in children) Expanded(child: card),
        for (var i = children.length; i < columns; i++) const Spacer(),
      ],
    );
    if (!compact) return row(cards, cards.length);
    return LayoutBuilder(
      builder: (context, constraints) {
        // Give the longest protocol label enough room as text scaling changes.
        final fontSize = MediaQuery.textScalerOf(context)
            .scale(AppTheme.inputFontSize);
        final minWidth =
            AppTheme.inputIconSize +
            4 +
            AppTheme.compactTypeRadioCardPadding.horizontal +
            4 * fontSize;
        final capacity = ((constraints.maxWidth + 6) / (minWidth + 6))
            .floor()
            .clamp(1, cards.length);
        final rows = (cards.length / capacity).ceil();
        final columns = (cards.length / rows).ceil();
        if (rows == 1) return row(cards, columns);
        return Column(
          spacing: 8,
          children: [
            for (var i = 0; i < cards.length; i += columns)
              row(cards.skip(i).take(columns).toList(), columns),
          ],
        );
      },
    );
  }

  @override
  FormFieldState<T> createState() => _AppRadioCardFieldState<T>();
}

class _AppRadioCardFieldState<T> extends FormFieldState<T> {
  @override
  void didUpdateWidget(covariant AppRadioCardField<T> oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.initialValue != widget.initialValue &&
        value != widget.initialValue) {
      setValue(widget.initialValue);
    }
  }
}
