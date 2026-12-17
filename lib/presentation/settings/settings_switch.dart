import 'package:flutter/widgets.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../navigation/app_notice.dart';

class SettingsSwitch extends StatelessWidget {
  const SettingsSwitch({
    super.key,
    required this.id,
    required this.label,
    required this.description,
    required this.value,
    required this.onChanged,
    this.error = '保存失败，请重试',
  });

  final String id;
  final String label;
  final String description;
  final bool value;
  final Future<void> Function(bool)? onChanged;
  final String error;

  @override
  Widget build(BuildContext context) {
    final save = onChanged;
    final muted = shadcn.Theme.of(context).colorScheme.mutedForeground;
    return Row(
      children: [
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                label,
                style: const TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w500,
                ),
              ),
              const SizedBox(height: 4),
              Text(description, style: TextStyle(fontSize: 12, color: muted)),
            ],
          ),
        ),
        const SizedBox(width: 16),
        Semantics(
          label: label,
          child: shadcn.Switch(
            key: ValueKey(id),
            value: value,
            onChanged: save == null
                ? null
                : (next) async {
                    try {
                      await save(next);
                    } on Object {
                      AppNotice.error(error);
                    }
                  },
          ),
        ),
      ],
    );
  }
}
