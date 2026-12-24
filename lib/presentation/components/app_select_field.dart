import 'package:flutter/widgets.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../theme/app_theme.dart';

class AppSelectOption<T> {
  const AppSelectOption({required this.value, required this.child});
  final T value;
  final Widget child;
}

/// shadcn Select 与 Flutter 核心 Form 校验互通。
/// 父组件通过 initialValue 提供当前已接受的值。
class AppSelectField<T> extends FormField<T> {
  AppSelectField({
    required String label,
    required List<AppSelectOption<T>> items,
    required ValueChanged<T?>? onChanged,
    bool inlineLabel = false,
    bool showLabel = true,
    bool compact = false,
    bool canUnselect = false,
    WidgetBuilder? popupBuilder,
    super.initialValue,
    super.validator,
    super.key,
  }) : super(
         enabled: onChanged != null,
         builder: (state) {
           final colors = shadcn.Theme.of(state.context).colorScheme;
           final fontSize = compact
               ? AppTheme.inputCompactFontSize
               : AppTheme.inputFontSize;
           final labelText = Text(
             label,
             style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w500),
           );
           final select = shadcn.OverlayAnchor(
             anchor: state,
             child: ConstrainedBox(
               constraints: BoxConstraints(
                 minHeight: compact
                     ? AppTheme.inputCompactMinHeight
                     : AppTheme.inputMinHeight,
               ),
               child: shadcn.Select<T>(
                 theme: shadcn.SelectTheme(
                   adaptiveOverlay: false,
                   padding: compact ? AppTheme.inputCompactPadding : null,
                   overlayConfiguration: shadcn.PopoverConfiguration(
                     anchor: shadcn.LinkedAnchor(state),
                     alignment: Alignment.topCenter,
                     offset: const Offset(0, 4),
                     widthConstraint: shadcn.PopoverConstraint.anchorFixedSize,
                   ),
                 ),
                 value: state.value,
                 // 此版本 Select 的默认值会覆盖 SelectTheme.canUnselect。
                 // ignore: deprecated_member_use
                 canUnselect: canUnselect,
                 enabled: onChanged != null,
                 placeholder: Text(label, style: TextStyle(fontSize: fontSize)),
                 itemBuilder: (_, value) => DefaultTextStyle.merge(
                   maxLines: 1,
                   overflow: TextOverflow.ellipsis,
                   style: compact ? TextStyle(fontSize: fontSize) : null,
                   child: items
                       .firstWhere(
                         (item) => item.value == value,
                         orElse: () => AppSelectOption(
                           value: value,
                           child: Text('$value'),
                         ),
                       )
                       .child,
                 ),
                 popup:
                     popupBuilder ??
                     (_) => buildPopup(
                       items.length,
                       (index) => items[index],
                       compact: compact,
                     ),
                 onChanged: (value) {
                   onChanged?.call(value);
                   if (state.mounted) state.didChange(state.value);
                 },
               ),
             ),
           );
           final input = Column(
             crossAxisAlignment: CrossAxisAlignment.stretch,
             mainAxisSize: MainAxisSize.min,
             children: [
               showLabel ? select : Semantics(label: label, child: select),
               if (state.hasError) ...[
                 const SizedBox(height: 6),
                 Text(
                   state.errorText!,
                   style: TextStyle(fontSize: 12, color: colors.destructive),
                 ),
               ],
             ],
           );
           if (!showLabel) return input;
           if (inlineLabel) {
             return Row(
               crossAxisAlignment: CrossAxisAlignment.start,
               children: [
                 Flexible(
                   child: Padding(
                     padding: const EdgeInsets.only(top: 8),
                     child: labelText,
                   ),
                 ),
                 const SizedBox(width: 12),
                 Expanded(flex: 2, child: input),
               ],
             );
           }
           return Column(
             crossAxisAlignment: CrossAxisAlignment.stretch,
             children: [labelText, const SizedBox(height: 6), input],
           );
         },
       );

  /// 按弹层的可见范围创建选项，避免字段重建时构建整份菜单。
  static Widget buildPopup<V>(
    int count,
    AppSelectOption<V> Function(int) itemAt, {
    bool compact = false,
  }) => Builder(
    builder: (context) => shadcn.SelectPopup<V>(
      surfaceOpacity: AppTheme.overlayOpacity(context),
      items: shadcn.SelectItemBuilder(
        childCount: count,
        builder: (_, index) {
          final item = itemAt(index);
          return shadcn.SelectItemButton<V>(
            value: item.value,
            child: DefaultTextStyle.merge(
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: compact
                  ? const TextStyle(fontSize: AppTheme.inputCompactFontSize)
                  : null,
              child: item.child,
            ),
          );
        },
      ),
    ),
  );

  @override
  FormFieldState<T> createState() => _AppSelectFieldState<T>();
}

class _AppSelectFieldState<T> extends FormFieldState<T> {
  @override
  void didUpdateWidget(covariant AppSelectField<T> oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.initialValue != widget.initialValue &&
        value != widget.initialValue) {
      setValue(widget.initialValue);
    }
  }
}
