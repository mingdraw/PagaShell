import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../application/settings/app_shortcuts.dart';
import '../../application/settings/settings_controller.dart';

export '../../application/settings/app_shortcuts.dart';

AppShortcutBindings shortcutBindingsOf(BuildContext context) {
  final platform = shadcn.Theme.of(context).platform;
  return Get.isRegistered<SettingsController>()
      ? Get.find<SettingsController>().shortcutBindings(platform)
      : AppShortcutBindings(platform);
}

class ShortcutBindingBuilder extends StatelessWidget {
  const ShortcutBindingBuilder({required this.builder, super.key});

  final Widget Function(AppShortcutBindings bindings) builder;

  @override
  Widget build(BuildContext context) => Get.isRegistered<SettingsController>()
      ? Obx(() => builder(shortcutBindingsOf(context)))
      : builder(shortcutBindingsOf(context));
}
