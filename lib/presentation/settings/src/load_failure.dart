import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../../application/settings/settings_load_error.dart';

class const SettingsLoadFailure({
  required final String message,
  required final SettingsLoadError? failure,
  required final VoidCallback onRetry,
  super.key,
}) extends StatelessWidget {
  @override
  Widget build(BuildContext context) => Column(
    children: [
      Text(message.tr),
      if (failure case final detail?) ...[
        const SizedBox(height: 6),
        Text(
          detail.key.trParams(detail.params),
          style: TextStyle(
            fontSize: 12,
            color: shadcn.Theme.of(context).colorScheme.mutedForeground,
          ),
        ),
      ],
      const SizedBox(height: 12),
      shadcn.OutlineButton(onPressed: onRetry, child: Text('重试'.tr)),
    ],
  );
}
